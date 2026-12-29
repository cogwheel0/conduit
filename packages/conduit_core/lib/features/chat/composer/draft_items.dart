import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/attachments/attached_for_now.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show messageBoxesProvider;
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
import 'package:uuid/uuid.dart';

/// Stores what the app's message boxes hold beside their words with the drafts
/// of those words, and gives it back when such a draft is shown again: after a
/// restart, or once its account is open again. The host keeps it alive.
final draftItemsProvider = Provider<DraftItems>((ref) {
  final items = DraftItems._(ref);
  ref.onDispose(items._dispose);
  return items;
});

/// The files, or the context, that a box holds.
typedef _Held = ({
  List<FileUploadState> files,
  List<ChatContextAttachment> beside,
});

/// A draft whose items were read, and are stored from then on. Work on it goes
/// on after its account was left: it knows its own store.
final class _Draft {
  _Draft(this.context, this.stored);

  ComposerDraftContext context;

  /// As it was last written.
  List<String> stored;

  /// Its files as they are stored, by their ids.
  final files = <String, StoredComposerFile>{};

  /// Those a later version of the app wrote: they stay.
  late final List<String> unreadable = [
    for (final payload in stored)
      if (StoredComposerItem.decode(payload) == null) payload,
  ];

  /// Its chat was deleted: nothing of it is stored or shown any more.
  bool gone = false;
}

/// What a draft holds could not be read: nothing is put to it.
final class _DraftUnread implements Exception {
  const _DraftUnread();
}

/// The reading of a draft's items, until they are in the boxes.
final class _Reading {
  _Reading(this.context);

  final ComposerDraftContext context;
  bool over = false;

  /// What its boxes held as their account was left before that.
  _Held? left;
}

/// A temporary chat's items are never stored, nor is a file that the app's own
/// storage did not take. For all others:
///
/// * What is stored of an item only ever gains ([StoredComposerFile.updatedBy]).
///   One that can't be told now, for whatever reason, stays as it is stored. It
///   goes when the person sends it, takes it out, or deletes its chat, and with
///   its account.
/// * A stored upload goes once the item says what it told.
/// * That a server may have a file is not forgotten by another try.
/// * An item is known by its own id, not by its path or name.
/// * Leaving an account ends nothing that is being stored for it, and its
///   storage is closed after that ([ComposerDraftStore.whileOpen]).
/// * A kept copy goes only when nothing names it: no draft or upload stored for
///   any account, no box, and nothing on its way to be stored ([sweep]).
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

  final _drafts = <BoxDraft, _Draft>{};
  final _reading = <BoxDraft, _Reading>{};

  /// Drafts that could not be read: not tried again, nor written over, until
  /// another draft is shown.
  final _unread = <BoxDraft>{};

  /// Files that came back and go on by themselves, once their draft is shown
  /// with a model of the place they were attached for.
  final _waiting = <FileUploadState>[];

  final _awaited = <ComposerDraftStore>{};

  /// What is on its way to be stored, whether or not a box still holds it.
  final _onTheWay = <_Held>{};

  /// By a file's id, the name of the copy kept of it.
  final _kept = <String, String>{};

  /// The files that drafts named in this run.
  final _named = <String>{};
  final _began = DateTime.now();

  /// The reads and writes, one after the other. No clean-up is among them: it
  /// waits for the storage of an account to close, which waits for these.
  Future<void> _work = Future<void>.value();
  Future<void> _sweeps = Future<void>.value();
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
    Future<void> work;
    do {
      await Future<void>.microtask(() {});
      await (work = _work);
    } while (_due || !identical(work, _work));
    await _sweeps;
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

  static BoxDraft _draftOf(String chat, ComposerDraftContext context) => (
    chat: chat,
    newChat: '',
    temporary: false,
    owner: context.owner.backend == 'hermes' ? context.owner.principal : '',
  );

  /// The drafts here, or on their way, of the chat [scopedId].
  List<BoxDraft> _draftsOf(String scopedId) => [
    for (final box in {..._drafts.keys, ..._reading.keys})
      if (box.chat == scopedId) box,
  ];

  @override
  void moved(String from, String to) {
    for (final box in _draftsOf(from)) {
      // Read again under its new id.
      _reading.remove(box)?.over = true;
      final draft = _drafts.remove(box);
      if (draft == null) continue;
      final context = draft.context;
      draft.context = (
        owner: context.owner,
        scope: context.scope,
        chatId: ChatStorageIdentity.parse(to).rawId,
        store: context.store,
        temporary: context.temporary,
      );
      _drafts[_draftOf(to, context)] = draft;
    }
    changed();
  }

  @override
  void leaving() {
    _store();
    for (final MapEntry(key: draft, value: reading) in _reading.entries) {
      final left = _heldBy(draft);
      _onTheWay.add(left);
      reading
        ..left = left
        ..over = true;
    }
    _drafts.clear();
    _reading.clear();
    _unread.clear();
    _waiting.clear();
    changed();
  }

  @override
  void forgotten(String scopedId, {String? owner}) {
    final boxes = [
      for (final box in _draftsOf(scopedId))
        if (box.owner == (owner ?? box.owner)) box,
    ];
    for (final box in boxes) {
      final draft = _drafts.remove(box)?..gone = true;
      final reading = _reading.remove(box)?..over = true;
      // Its own place, as a Hermes session's is its connection's: what was on
      // its way there by now goes, too.
      final context = (draft?.context ?? reading?.context)!;
      _whileOpen(
        context.store!,
        () => context.store!.putItems(context.scope, context.chatId, const []),
      );
    }
    if (boxes.isEmpty) {
      final identity = ChatStorageIdentity.parse(scopedId);
      final database = switch (identity.storage) {
        ChatStorageKind.openWebUi => _ref.read(appDatabaseProvider),
        ChatStorageKind.libreChat => _ref.read(libreChatDatabaseProvider),
        _ => _ref.read(directLocalDatabaseProvider),
      };
      _then(
        () async => database?.trackComposerDraftWrite(
          () => database.composerItemsDao.replace(
            'chat',
            identity.rawId,
            const [],
          ),
        ),
      );
    }
    unawaited(sweep());
  }

  @override
  void clearedHermes(bool Function(BoxDraft draft) went) {
    for (final box in {..._drafts.keys, ..._reading.keys}.where(went)) {
      _drafts.remove(box)?.gone = true;
      _reading.remove(box)?.over = true;
    }
  }

  @override
  bool keeps(String filePath) => [..._drafts.keys, ..._reading.keys].any(
    (draft) => _heldBy(draft).files.any((file) => file.file.path == filePath),
  );

  /// Has the draft of the stored chat [scopedId], which lies at [context], here
  /// for [append], though no box has shown it since its account is in use.
  void readFor(String scopedId, ComposerDraftContext context) {
    final box = _draftOf(scopedId, context);
    final store = context.store;
    if (store == null ||
        _drafts.containsKey(box) ||
        _reading.containsKey(box)) {
      return;
    }
    final reading = _reading[box] = _Reading(context);
    final uploads = _ref.read(attachmentUploadQueueProvider);
    _whileOpen(store, () => _read(box, context, reading, uploads));
  }

  /// Puts messages that were not sent into the draft of their chat [scopedId],
  /// behind its words: their [texts], and beside them their [files] as they are,
  /// uploads and all, and [beside]. All of it is stored when this is done, or
  /// nothing, which it then throws: a [StateError] where the chat has no draft.
  /// The answer are the files that can't be stored. What was kept of them as they
  /// waited ([instead]) goes in the same write.
  Future<List<FileUploadState>> append(
    String scopedId, {
    required List<String> texts,
    required List<FileUploadState> files,
    required List<ChatContextAttachment> beside,
    Set<String> instead = const {},
  }) async {
    final box = _draftsOf(scopedId).firstOrNull;
    final context = (_drafts[box]?.context ?? _reading[box]?.context);
    final store = context?.store;
    if (box == null || context == null || store == null) {
      throw StateError('The chat has no draft here.');
    }
    final boxes = _ref.read(messageBoxesProvider);
    final more = (files: files, beside: beside);
    _onTheWay.add(more);
    final lost = <FileUploadState>[];
    final before = _work;
    final write = store.whileOpen(() async {
      await before;
      final draft = _drafts[box];
      if (draft == null) throw const _DraftUnread();
      final held = _heldBy(box);
      final both = (
        files: [...held.files, ...files],
        beside: [
          ...held.beside,
          for (final item in beside)
            if (held.beside.every((there) => there.id != item.id)) item,
        ],
      );
      final items = await _payloads(draft, both);
      final (:scope, :chatId, store: _, owner: _, temporary: _) = draft.context;
      late void Function() inBoxes;
      await store.putWithWords(scope, chatId, items, (row) {
        final draft = boxes.withMessages(store, chatId, row, texts);
        inBoxes = draft.stored;
        return draft.row;
      }, stored: () => inBoxes(), instead: instead);
      _wrote(draft, items);
      lost.addAll([
        for (final file in files)
          if (!draft.files.containsKey(file.storedId)) file,
      ]);
      _boxes
        ..restore<FileUploadState>(box, files)
        ..restore<ChatContextAttachment>(
          box,
          both.beside.sublist(held.beside.length),
        );
    });
    _work = write.then<void>((_) {}, onError: (Object _) {});
    try {
      await write;
    } finally {
      _onTheWay.remove(more);
    }
    return lost;
  }

  /// What a message that waits holds beside its words, as a draft stores it.
  /// [known] is what was stored of it before.
  Future<List<String>> storedAs(
    List<FileUploadState> files,
    List<ChatContextAttachment> beside, {
    List<String> known = const [],
  }) async {
    final held = (files: files, beside: beside);
    _onTheWay.add(held);
    try {
      return await _encoded(held, _filesIn(known));
    } finally {
      _onTheWay.remove(held);
    }
  }

  _Held _heldBy(BoxDraft draft) => (
    files: [...?_boxes.drafts<FileUploadState>()[draft]],
    beside: [...?_boxes.drafts<ChatContextAttachment>()[draft]],
  );

  /// Deletes the kept files that no draft needs any more: a deleted chat's, or
  /// those of an account that signed out.
  @override
  Future<void> sweep() => _sweeps = _sweeps
      .then((_) => _work)
      .then((_) => _sweep())
      .catchError((Object error) => _failed(error));

  Future<void> _sweep() => sweepStagedFiles(
    runBegan: _began,
    named: _named,
    storedNames: () async {
      // Before the stored ones are read: what is here now can be stored, and
      // be out of here, by the time they are.
      final here = _here();
      return {...here, ...await _ref.read(storedFileNamesProvider)(), ..._here()};
    },
    inUse: inUse,
  );

  /// The names of the files that the boxes hold, and of those on their way to
  /// be stored.
  Set<String> _here() => {
    for (final file in [
      ..._boxes.held<FileUploadState>(),
      for (final held in _ref.read(queuedDraftAttachmentsProvider)) held.upload,
      for (final held in _onTheWay) ...held.files,
    ]) ...{path.basename(file.file.path), ?_kept[file.storedId]},
  };

  Future<void> _then(Future<void> Function() work) =>
      _work = _work.then((_) => work()).catchError(_failed);

  /// [_then] for the storage of [store], which stays open until it is done.
  void _whileOpen(ComposerDraftStore store, Future<void> Function() work) {
    final before = _work;
    // Begun at once, though its turn comes later: that keeps it open.
    _work = store.whileOpen(() async {
      await before;
      await work();
    }).catchError(_failed);
  }

  void _failed(Object error) => DebugLogger.warning(
    'draft-items-not-stored',
    scope: 'chat/draft-items',
    data: {'errorType': error.runtimeType.toString()},
  );

  void _look() {
    final context = _ref.read(composerDraftContextProvider);
    // Brings both boxes to the chat open now.
    _ref.read(attachedFilesProvider);
    _ref.read(contextAttachmentsProvider);
    final shown = _boxes.shownBy<FileUploadState>();
    if (shown == null) return;
    final store = _isOpen(context.store) ? context.store : null;
    if (store == null || shown.temporary) {
      _drafts.remove(shown);
    } else {
      final known = _drafts[shown];
      if (known != null && known.context.store == store) {
        known.context = context;
      } else if (!_unread.contains(shown) && !_reading.containsKey(shown)) {
        _drafts.remove(shown);
        final reading = _reading[shown] = _Reading(context);
        // As it is now: another account can be in use by the time it is asked.
        final uploads = _ref.read(attachmentUploadQueueProvider);
        _whileOpen(store, () => _read(shown, context, reading, uploads));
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
    for (final MapEntry(key: box, value: draft) in _drafts.entries) {
      final held = _heldBy(box);
      final store = draft.context.store!;
      _onTheWay.add(held);
      _whileOpen(store, () async {
        try {
          final items = await _payloads(draft, held);
          if (draft.gone || _same(draft.stored, items)) return;
          final before = {...draft.files};
          await _put(draft, items);
          if (before.keys.any((id) => !draft.files.containsKey(id))) {
            unawaited(sweep());
          }
        } on StateError {
          _awaitChat(draft);
          rethrow;
        } finally {
          _onTheWay.remove(held);
        }
      });
    }
  }

  Future<List<String>> _payloads(_Draft draft, _Held held) async => [
    ...await _encoded(held, draft.files),
    ...draft.unreadable,
  ];

  Future<List<String>> _encoded(
    _Held held,
    Map<String, StoredComposerFile> stored,
  ) async {
    final files = <String, StoredComposerFile>{};
    for (final file in held.files) {
      final id = file.storedId;
      final known = stored[id];
      final now = await _fileOf(file, id, known);
      if ((now == null ? known : known?.updatedBy(now) ?? now)
          case final stored?) {
        files[id] = stored;
      }
    }
    return [
      for (final file in files.values) file.encode(),
      for (final attachment in held.beside)
        StoredComposerContext(attachment).encode(),
    ];
  }

  Future<void> _put(_Draft draft, List<String> items) async {
    final (:store, :scope, :chatId, owner: _, temporary: _) = draft.context;
    await store!.putItems(scope, chatId, items);
    _wrote(draft, items);
  }

  static void _wrote(_Draft draft, List<String> items) {
    draft.stored = items;
    draft.files
      ..clear()
      ..addAll(_filesIn(items));
  }

  static Map<String, StoredComposerFile> _filesIn(List<String> payloads) => {
    for (final payload in payloads)
      if (StoredComposerItem.decode(payload)
          case final StoredComposerFile file when file.id != null)
        file.id!: file,
  };

  /// The chat of [draft] isn't stored, or not yet, as one that Save Chat has
  /// just made: looks again once the chats there change.
  void _awaitChat(_Draft draft) {
    final store = draft.context.store!;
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
    // It may have come before that was heard.
    store.holdsChat(draft.context.chatId).then((there) {
      if (there) changed();
    }).ignore();
  }

  /// Whether [files] have [stored] among them, by its id or its server's.
  static bool _holds(List<FileUploadState> files, StoredComposerFile stored) =>
      files.any(
        (file) =>
            file.storedId == stored.id ||
            stored.fileId != null && file.fileId == stored.fileId,
      );

  static bool _same(List<String> one, List<String> other) =>
      one.length == other.length &&
      one.indexed.every((item) => item.$2 == other[item.$1]);

  /// What can be told of [file] now; null when neither it nor its id on a server
  /// is there.
  Future<StoredComposerFile?> _fileOf(
    FileUploadState file,
    String id,
    StoredComposerFile? known,
  ) async {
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
    // Not there to be looked at: what its state says is of that alone.
    if (!uploaded && !await file.file.exists()) return null;
    var kept = known?.kept ?? _kept[id];
    if (kept == null && !file.isRemote) {
      kept = await keptFileName(at) ?? await keepCopyOf(at);
      if (kept != null) _kept[id] = kept;
    }
    if (kept == null && !uploaded) return null;
    if (kept != null) _named.add(kept);
    final failed = !uploaded && file.status == FileUploadStatus.failed;
    return StoredComposerFile(
      id: id,
      name: file.fileName,
      size: file.fileSize,
      kept: kept,
      source: kept != null && path.basename(at) == kept ? null : at,
      fileId: uploaded ? file.fileId : null,
      failed: failed,
      unsure: failed && uploadOutcomeUnknown(file.error),
      error: failed ? file.error : null,
      refusal: failed ? file.refusal : null,
      isImage: file.isImage,
      destination: to?.destination,
      account: to?.account,
    );
  }

  Future<void> _read(
    BoxDraft box,
    ComposerDraftContext context,
    _Reading reading,
    AttachmentUploadQueue? queue,
  ) async {
    try {
      final store = context.store!;
      final draft = _Draft(
        context,
        await store.readItems(context.scope, context.chatId),
      );
      final uploads = draft.stored.isEmpty
          ? const <AttachmentQueueData>[]
          : await store.uploads();
      final files = <FileUploadState>[];
      final beside = <ChatContextAttachment>[];
      final again = <FileUploadState>[];
      final now = <String>[];
      final told = <String>[];
      for (final payload in draft.stored) {
        switch (StoredComposerItem.decode(payload)) {
          case final StoredComposerFile stored:
            final (:file, :rows) = _withUploads(stored, uploads);
            told.addAll(rows);
            now.add(file.encode());
            final state = await _back(file);
            files.add(state);
            if (state.status == FileUploadStatus.pending) again.add(state);
          case StoredComposerContext(:final attachment):
            beside.add(attachment);
            now.add(payload);
          case null:
            now.add(payload);
        }
      }
      draft.files.addAll(_filesIn(now));
      if (!reading.over || reading.left != null) {
        await _settle(draft, now, told, queue);
      }
      if (reading.left case final left?) {
        // Its account was left meanwhile: what came into its boxes until then
        // goes to what is stored, and is there with it.
        final since = await _payloads(draft, left);
        await _put(draft, [
          for (final payload in draft.stored)
            if (switch (StoredComposerItem.decode(payload)) {
              final StoredComposerFile file => !_holds(left.files, file),
              StoredComposerContext(:final attachment) =>
                left.beside.every((item) => item.id != attachment.id),
              null => false,
            })
              payload,
          ...since,
        ]);
      }
      if (reading.over || _disposed) return;
      final near = _heldBy(box);
      files.removeWhere(
        (file) => near.files.any(
          (held) =>
              held.storedId == file.storedId ||
              file.fileId != null && held.fileId == file.fileId,
        ),
      );
      beside.removeWhere(
        (item) => near.beside.any((held) => held.id == item.id),
      );
      _drafts[box] = draft;
      _waiting.addAll(again.where(files.contains));
      _boxes
        ..restore<FileUploadState>(box, files)
        ..restore<ChatContextAttachment>(box, beside);
    } catch (_) {
      if (!reading.over) _unread.add(box);
      rethrow;
    } finally {
      _onTheWay.remove(reading.left);
      if (!reading.over) {
        _reading.remove(box);
        changed();
      }
    }
  }

  /// Stores what [uploads] told of [draft]'s files as [now], and only then lets
  /// those go: how far a file had come is always told by one of the two.
  Future<void> _settle(
    _Draft draft,
    List<String> now,
    List<String> uploads,
    AttachmentUploadQueue? queue,
  ) async {
    if (uploads.isEmpty) return;
    try {
      if (!_same(draft.stored, now)) await _put(draft, now);
      await queue?.ready;
      for (final upload in uploads) {
        await queue?.remove(upload);
      }
    } catch (error) {
      _failed(error);
    }
  }

  /// [file] with what its stored [uploads] say of it, and their ids.
  ({StoredComposerFile file, List<String> rows}) _withUploads(
    StoredComposerFile file,
    List<AttachmentQueueData> uploads,
  ) {
    var fileId = file.fileId;
    var failed = file.failed;
    var error = file.error;
    // LibreChat deletes what isn't sent within the hour: nothing is left twice
    // where one goes up again. Only a try that failed waits for Try Again.
    var unsure =
        file.unsure &&
        (failed || file.destination != AttachmentDestination.libreChat);
    final rows = <String>[];
    if (fileId == null) {
      final names = {
        if (file.source case final source?) path.basename(source),
        ?file.kept,
      };
      for (final row in uploads) {
        if (!names.contains(path.basename(row.sourcePath ?? row.filePath))) {
          continue;
        }
        rows.add(row.id);
        fileId ??= row.fileId;
        if (row.status == QueuedAttachmentStatus.uploading.name) {
          unsure = true;
        } else if (row.status != QueuedAttachmentStatus.pending.name) {
          failed = true;
          error ??= row.lastError;
        }
      }
      if (uploadOutcomeUnknown(error)) unsure = true;
    }
    return (
      file: file.told(
        id: file.id ?? const Uuid().v4(),
        fileId: fileId,
        failed: failed,
        unsure: unsure,
        error: error,
      ),
      rows: rows,
    );
  }

  /// [file] as the box shows it again. It waits to go on by itself unless a
  /// server may have it.
  Future<FileUploadState> _back(StoredComposerFile file) async {
    final id = file.id!;
    final source = file.source;
    final kept = file.kept == null ? null : await keptFile(file.kept!);
    if (file.kept case final name?) {
      _named.add(name);
      _kept[id] = name;
    }
    final at = source != null && (kept == null || File(source).existsSync())
        ? File(source)
        // Where the app's own storage can't be found now, a place of its own.
        : kept ?? File(path.join(id, file.name));
    final uploaded = file.fileId != null;
    final missing = !uploaded && !at.existsSync();
    // One that found another model went nowhere: it goes on with its own.
    final elsewhere =
        file.refusal?.reason == FileRefusalReason.attachedForAnotherModel;
    final failed = missing || file.unsure || file.failed && !elsewhere;
    final refused = uploadRefusalIn(file.error);
    return FileUploadState(
      file: at,
      fileName: file.name,
      fileSize: file.size,
      progress: uploaded ? 1 : 0,
      status: uploaded
          ? FileUploadStatus.completed
          : failed
          ? FileUploadStatus.failed
          : FileUploadStatus.pending,
      fileId: file.fileId,
      // What another try ran into says less than that a server may have it,
      // unless a server said it.
      error: uploaded || !failed
          ? null
          : file.unsure && refused == null
          ? kUploadOutcomeUnknownError
          : file.error,
      serverReason: refused?.reason,
      refusal: uploaded || !failed || elsewhere ? null : file.refusal,
      refusedForGood: refused != null || missing,
      isImage: file.isImage,
      attachedFor: switch (file.destination) {
        final destination? => AttachedFor(destination, account: file.account),
        null => null,
      },
    )..storedId = id;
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
