import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/attachments/attached_for_now.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatDatabaseProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/attachment_upload_retry.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:conduit_core/services/stored_file_names.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:riverpod/riverpod.dart';

/// Stores what the app's message boxes hold beside their words with the drafts
/// of those words, and gives it back when such a draft is shown again: after a
/// restart, or once its account is open again. The host keeps it alive.
final draftItemsProvider = Provider<DraftItems>((ref) {
  final items = DraftItems._(ref);
  ref.onDispose(items._dispose);
  return items;
});

/// A temporary chat's are never stored, nor is a file that the app's own
/// storage did not take.
class DraftItems implements DraftBoxesWatcher {
  DraftItems._(this._ref) {
    _boxes.watcher = this;
    // Through the container: a provider nothing listens to hears nothing.
    final container = _ref.container;
    _heard = [
      container.listen(composerDraftContextProvider, (_, _) {
        _unread.clear();
        changed();
      }).close,
      container.listen(isAuthenticatedProvider2, (_, _) => changed()).close,
      container.listen(selectedModelProvider, (_, _) => changed()).close,
      DatabaseManager.deletions.listen((_) => unawaited(sweep())).cancel,
    ];
    changed();
  }

  final Ref _ref;
  late final List<void Function()> _heard;
  late final DraftBoxes _boxes = _ref.read(draftBoxesProvider);

  /// Starts the upload, or the preparing, of a file that came back.
  void Function(FileUploadState file)? resume;

  /// Whether an upload or a send still reads the file at a path.
  bool Function(String filePath)? inUse;

  final _contexts = <BoxDraft, ComposerDraftContext>{};

  /// What is stored of the drafts read so far, as it was last written.
  final _stored = <BoxDraft, List<String>>{};
  final _reading = <BoxDraft>{};

  /// Drafts that could not be read: not tried again, nor written over, until
  /// another draft is shown.
  final _unread = <BoxDraft>{};
  /// Files that came back and go on by themselves, once their draft is shown
  /// with a model of the place they were attached for.
  final _waiting = <FileUploadState>[];

  /// By its path, what is stored of a file that is gone from this device.
  final _missing = <String, String>{};
  final _awaited = <ComposerDraftStore>{};

  /// By its path, the name under which a file is kept.
  final _kept = <String, Future<String?>>{};

  /// The files that drafts named in this run.
  final _named = <String>{};
  final _began = DateTime.now();
  Future<void> _work = Future<void>.value();
  int _epoch = 0;
  bool _due = false;
  bool _disposed = false;

  void _dispose() {
    _disposed = true;
    for (final end in _heard) {
      end();
    }
    if (identical(_boxes.watcher, this)) _boxes.watcher = null;
  }

  /// Done once what the boxes hold now is stored.
  @visibleForTesting
  Future<void> get settled async {
    changed();
    while (_due || _reading.isNotEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    await _work;
  }

  @override
  void changed() {
    if (_due || _disposed) return;
    _due = true;
    scheduleMicrotask(() {
      _due = false;
      if (!_disposed) _look();
    });
  }

  @override
  void moved(String from, String to) {
    BoxDraft of(String chat) => (chat: chat, newChat: '', temporary: false);
    if (_contexts.remove(of(from)) case final context?) {
      _contexts[of(to)] = (
        owner: context.owner,
        scope: context.scope,
        chatId: ChatStorageIdentity.parse(to).rawId,
        store: context.store,
        temporary: context.temporary,
      );
    }
    if (_stored.remove(of(from)) case final stored?) _stored[of(to)] = stored;
    changed();
  }

  @override
  void leaving() {
    _epoch++;
    _contexts.clear();
    _stored.clear();
    _reading.clear();
    _unread.clear();
    _waiting.clear();
    changed();
  }

  @override
  void forgotten(String scopedId) {
    final identity = ChatStorageIdentity.parse(scopedId);
    final database = switch (identity.storage) {
      ChatStorageKind.openWebUi => _ref.read(appDatabaseProvider),
      ChatStorageKind.libreChat => _ref.read(libreChatDatabaseProvider),
      _ => _ref.read(directLocalDatabaseProvider),
    };
    _then(() async {
      await database?.trackComposerDraftWrite(
        () => database.composerItemsDao.replace(
          'chat',
          identity.rawId,
          const [],
        ),
      );
      await _sweep();
    });
  }

  @override
  bool keeps(String filePath) => _stored.values.any(
    (stored) => stored.any(
      (payload) => StoredComposerItem.fileNames(
        payload,
      ).contains(path.basename(filePath)),
    ),
  );

  /// Deletes the kept files that no draft needs any more: a deleted chat's, or
  /// those of an account that signed out.
  Future<void> sweep() => _then(_sweep);

  Future<void> _sweep() async {
    final inBoxes = {
      for (final file in _boxes.held<FileUploadState>())
        path.basename(file.file.path),
      for (final held in _ref.read(queuedDraftAttachmentsProvider))
        path.basename(held.upload.file.path),
    };
    await sweepStagedFiles(
      runBegan: _began,
      named: _named,
      storedNames: () async => {
        ...inBoxes,
        ...await _ref.read(storedFileNamesProvider)(),
      },
      inUse: inUse,
    );
  }

  Future<void> _then(Future<void> Function() work) =>
      _work = _work.then((_) => work()).catchError((Object error) {
        DebugLogger.warning(
          'draft-items-not-stored',
          scope: 'chat/draft-items',
          data: {'errorType': error.runtimeType.toString()},
        );
      });

  void _look() {
    final context = _ref.read(composerDraftContextProvider);
    // Brings both boxes to the chat open now.
    _ref.read(attachedFilesProvider);
    _ref.read(contextAttachmentsProvider);
    final shown = _boxes.shownBy<FileUploadState>();
    if (shown == null) return;
    final store = _isOpen(context.store) ? context.store : null;
    if (store == null || shown.temporary) {
      _contexts.remove(shown);
      _stored.remove(shown);
    } else {
      if (_contexts[shown] case final known? when known.store != store) {
        _stored.remove(shown);
      }
      _contexts[shown] = context;
      if (!_stored.containsKey(shown) &&
          !_unread.contains(shown) &&
          _reading.add(shown)) {
        final epoch = _epoch;
        _then(() => _read(shown, context, epoch));
      }
    }
    _store();
    _resumeWaiting();
  }

  /// An Open WebUI account's drafts are shown, and its files uploaded, only
  /// while its session lasts.
  bool _isOpen(ComposerDraftStore? store) {
    if (store == null || _ref.read(isAuthenticatedProvider2)) {
      return store != null;
    }
    final account = _ref.read(appDatabaseProvider);
    return account == null || store != composerDraftStoreOf(_ref, account);
  }

  void _store() {
    final files = _boxes.drafts<FileUploadState>();
    final contexts = _boxes.drafts<ChatContextAttachment>();
    for (final draft in _stored.keys) {
      final context = _contexts[draft];
      if (context == null) continue;
      final (held, beside) = ([...?files[draft]], [...?contexts[draft]]);
      _then(() async {
        final items = [
          for (final file in held)
            ?(await _fileOf(file))?.encode() ?? _missing[file.file.path],
          for (final attachment in beside)
            StoredComposerContext(attachment).encode(),
        ];
        final before = _stored[draft];
        if (before == null || _same(before, items)) return;
        try {
          await context.store!.saveItems(context.scope, context.chatId, items);
        } on StateError {
          _awaitChat(context.store!);
          rethrow;
        }
        if (_stored.containsKey(draft)) _stored[draft] = items;
        await _dropCopies(before);
      });
    }
  }

  /// The chat of some items isn't stored, or not yet, as one that Save Chat has
  /// just made: looks again once the chats of [store] change.
  void _awaitChat(ComposerDraftStore store) {
    if (!_awaited.add(store)) return;
    store.chatsChanged.then(
      (_) {
        _awaited.remove(store);
        changed();
      },
      // Its database was closed.
      onError: (Object _) {
        _awaited.remove(store);
      },
    ).ignore();
  }

  /// A file that lay elsewhere has a copy here for its draft, which goes when
  /// no box holds the file any more, and no draft names the copy.
  Future<void> _dropCopies(List<String> before) async {
    for (final payload in before) {
      final file = StoredComposerItem.decode(payload);
      if (file is! StoredComposerFile || file.source == null) continue;
      final held = _boxes.held<FileUploadState>();
      if (held.any((other) => other.file.path == file.source)) continue;
      _kept.remove(file.source);
      final copy = file.kept == null ? null : await keptFile(file.kept!);
      if (copy == null ||
          keeps(copy.path) ||
          held.any((other) => other.file.path == copy.path) ||
          (inUse?.call(copy.path) ?? false)) {
        continue;
      }
      if (await copy.exists()) await copy.delete();
    }
  }

  static bool _same(List<String> one, List<String> other) =>
      one.length == other.length &&
      one.indexed.every((item) => item.$2 == other[item.$1]);

  /// Null for a file that can't be kept.
  Future<StoredComposerFile?> _fileOf(FileUploadState file) async {
    final to = file.attachedFor;
    // Another backend's id names what is only in this run's memory. LibreChat
    // deletes a file that isn't sent within the hour, and a message that names
    // it then goes out without it, unsaid.
    final uploaded = switch (to?.destination) {
      AttachmentDestination.hermes ||
      AttachmentDestination.device ||
      AttachmentDestination.libreChat => false,
      _ => file.fileId != null,
    };
    final at = file.file.path;
    final kept = file.isRemote ? null : await (_kept[at] ??= _keep(at));
    if (kept == null && !uploaded) return null;
    if (kept != null) _named.add(kept);
    final failed = !uploaded && file.status == FileUploadStatus.failed;
    return StoredComposerFile(
      name: file.fileName,
      size: file.fileSize,
      kept: kept,
      source: kept != null && path.basename(at) == kept ? null : at,
      fileId: uploaded ? file.fileId : null,
      failed: failed,
      error: failed ? file.error : null,
      refusal: failed ? file.refusal : null,
      isImage: file.isImage,
      destination: to?.destination,
      account: to?.account,
    );
  }

  static Future<String?> _keep(String at) async =>
      await keptFileName(at) ?? await keepCopyOf(at);

  Future<void> _read(
    BoxDraft draft,
    ComposerDraftContext context,
    int epoch,
  ) async {
    try {
      final stored = await context.store!.readItems(
        context.scope,
        context.chatId,
      );
      final uploads = stored.isEmpty
          ? const <AttachmentQueueData>[]
          : await context.store!.uploads();
      final files = <FileUploadState>[];
      final beside = <ChatContextAttachment>[];
      final again = <FileUploadState>[];
      final now = [...stored];
      final settledUploads = <String>[];
      for (final (at, payload) in stored.indexed) {
        switch (StoredComposerItem.decode(payload)) {
          case final StoredComposerFile file:
            final (state, :goesOn, :rows) = await _back(file, uploads);
            files.add(state);
            if (state.refusedForGood && !state.file.existsSync()) {
              _missing[state.file.path] = payload;
            }
            if (rows.isNotEmpty) {
              now[at] = (await _fileOf(state))?.encode() ?? payload;
              settledUploads.addAll(rows);
            }
            if (goesOn) again.add(state);
          case StoredComposerContext(:final attachment):
            beside.add(attachment);
          case null:
        }
      }
      if (epoch != _epoch || _disposed) return;
      final told = await _settle(context, stored, now, settledUploads);
      if (epoch != _epoch || _disposed) return;
      final there = _boxes.drafts<FileUploadState>()[draft] ?? const [];
      files.removeWhere(
        (file) => there.any((held) => held.file.path == file.file.path),
      );
      final near = _boxes.drafts<ChatContextAttachment>()[draft] ?? const [];
      beside.removeWhere((item) => near.any((held) => held.id == item.id));
      _stored[draft] = told ? now : stored;
      _waiting.addAll(again.where(files.contains));
      _boxes
        ..restore<FileUploadState>(draft, files)
        ..restore<ChatContextAttachment>(draft, beside);
    } catch (_) {
      if (epoch == _epoch) _unread.add(draft);
      rethrow;
    } finally {
      if (epoch == _epoch) {
        _reading.remove(draft);
        changed();
      }
    }
  }

  /// Stores what the [uploads] of [draft]'s files say of them, and only then
  /// lets those go: how far a file had come is always told by one of the two.
  Future<bool> _settle(
    ComposerDraftContext draft,
    List<String> before,
    List<String> now,
    List<String> uploads,
  ) async {
    if (uploads.isEmpty) return false;
    try {
      if (!_same(before, now)) {
        await draft.store!.saveItems(draft.scope, draft.chatId, now);
      }
      final queue = _ref.read(attachmentUploadQueueProvider);
      await queue?.ready;
      for (final upload in uploads) {
        await queue?.remove(upload);
      }
      return true;
    } catch (error) {
      DebugLogger.warning(
        'draft-uploads-not-settled',
        scope: 'chat/draft-items',
        data: {'errorType': error.runtimeType.toString()},
      );
      return false;
    }
  }

  /// [file] as the box shows it again, whether it goes on by itself, and the
  /// stored uploads that told of it. What may be on a server already never goes
  /// on.
  Future<(FileUploadState, {bool goesOn, List<String> rows})> _back(
    StoredComposerFile file,
    List<AttachmentQueueData> uploads,
  ) async {
    final source = file.source;
    final kept = file.kept == null ? null : await keptFile(file.kept!);
    if (file.kept case final name?) _named.add(name);
    final at = source != null && (kept == null || File(source).existsSync())
        ? File(source)
        : kept ?? File(file.name);
    if (kept != null && at.path != kept.path) {
      _kept[at.path] = Future.value(file.kept);
    }
    final rows = <String>[];
    var fileId = file.fileId;
    // One that found another model went nowhere: it goes on with its own.
    var failed =
        file.failed &&
        file.refusal?.reason != FileRefusalReason.attachedForAnotherModel;
    var error = file.error;
    if (fileId == null) {
      final names = {
        path.basename(at.path),
        if (source != null) path.basename(source),
        ?file.kept,
      };
      for (final row in uploads.where(
        (row) => names.contains(path.basename(row.sourcePath ?? row.filePath)),
      )) {
        fileId ??= row.fileId;
        if (row.status == QueuedAttachmentStatus.uploading.name) {
          failed = true;
          error = kUploadOutcomeUnknownError;
        } else if (row.status != QueuedAttachmentStatus.pending.name) {
          failed = true;
          error ??= row.lastError;
        }
        rows.add(row.id);
      }
      // No stored upload says how far one to LibreChat had come.
      if (!failed && file.destination == AttachmentDestination.libreChat) {
        failed = true;
        error = kUploadOutcomeUnknownError;
      }
    }
    final missing = fileId == null && !at.existsSync();
    failed = failed || missing;
    final uploaded = fileId != null;
    final refused = uploadRefusalIn(error);
    final state = FileUploadState(
      file: at,
      fileName: file.name,
      fileSize: file.size,
      progress: uploaded ? 1 : 0,
      status: uploaded
          ? FileUploadStatus.completed
          : failed
          ? FileUploadStatus.failed
          : FileUploadStatus.pending,
      fileId: fileId,
      error: uploaded ? null : error,
      serverReason: refused?.reason,
      refusal: uploaded || !failed ? null : file.refusal,
      refusedForGood: refused != null || missing,
      isImage: file.isImage,
      attachedFor: switch (file.destination) {
        final destination? => AttachedFor(destination, account: file.account),
        null => null,
      },
    );
    return (state, goesOn: !uploaded && !failed, rows: rows);
  }

  /// Files that came back go on once their draft is shown with a model of their
  /// place. With another they say so, as they would if they were sent on.
  void _resumeWaiting() {
    final model = _ref.read(selectedModelProvider);
    if (_waiting.isEmpty || model == null) return;
    final now = attachedForNow(_ref.read, model);
    final box = _ref.read(attachedFilesProvider.notifier);
    final shown = _ref.read(attachedFilesProvider);
    for (final file in [..._waiting]) {
      if (!shown.any((held) => identical(held, file))) continue;
      final elsewhere = file.attachedFor?.isElsewhere(now) ?? false;
      final said = file.status == FileUploadStatus.failed;
      if (elsewhere && said) continue;
      _waiting.remove(file);
      var goes = file;
      if (elsewhere != said) {
        goes = FileUploadState(
          file: file.file,
          fileName: file.fileName,
          fileSize: file.fileSize,
          progress: 0,
          status: elsewhere ? FileUploadStatus.failed : FileUploadStatus.pending,
          refusal: elsewhere
              ? FileRefusal(
                  FileRefusalReason.attachedForAnotherModel,
                  name: file.fileName,
                )
              : null,
          isImage: file.isImage,
          attachedFor: file.attachedFor,
        );
        box.updateFileState(file.file.path, goes, of: file);
      }
      if (elsewhere) {
        _waiting.add(goes);
      } else {
        resume?.call(goes);
      }
    }
  }
}
