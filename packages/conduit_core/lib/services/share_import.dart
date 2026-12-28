import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show messageBoxesProvider;
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directModelRegistryProvider;
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:conduit_core/utils/debug_logger.dart';

const int _maxSharedAttachmentCount = 6;
const int _maxSharedImageAttachmentSizeMB = 20;

enum SharedPayloadProcessResult { processed, consumed, retry }

enum ShareAdmission { wait, process, acknowledge }

bool shareComposerReady({required bool chatReady, required bool hasModel}) =>
    chatReady && hasModel;

/// Process-local terminal fence for durable native share records.
///
/// Once the composer owns a payload, retry only the acknowledgement.
/// Native storage retains the record across process restarts.
final class NativeShareProcessingFence {
  final Set<String> _terminalIds = <String>{};

  ShareAdmission admit(
    IncomingShare payload, {
    required bool Function() ready,
  }) {
    if (!payload.hasAnything) return ShareAdmission.wait;
    if (!shouldProcess(payload)) return ShareAdmission.acknowledge;
    return ready() ? ShareAdmission.process : ShareAdmission.wait;
  }

  Future<bool> acknowledge({
    required SharedPayloadProcessResult result,
    required IncomingShare payload,
    required Future<bool> Function(String id) send,
  }) async {
    final id = payload.id;
    if (result == SharedPayloadProcessResult.retry || id == null) return false;
    _terminalIds.add(id);
    if (!await send(id)) return false;
    _terminalIds.remove(id);
    return true;
  }

  bool shouldProcess(IncomingShare payload) {
    final id = payload.id;
    return id == null || !_terminalIds.contains(id);
  }
}

typedef SharedIncomingFileStager =
    Future<IncomingSharedFileStageResult> Function(String filePath);
typedef SharedStagedFileRollback =
    Future<ShareStagingFileCleanupResult> Function(String filePath);
typedef LegacyPluginSourceRootResolver = Future<Directory?> Function();

final class _PreparedSharedAttachment {
  const _PreparedSharedAttachment({
    required this.attachment,
    required this.fileSize,
    required this.ordinal,
  });

  final LocalAttachment attachment;
  final int fileSize;

  /// Its place in the share, whatever became of the others: its receipt goes
  /// by it.
  final int ordinal;
}

final class _PreparedSharedAttachmentBatch {
  _PreparedSharedAttachmentBatch({
    required this.prepared,
    required List<String> copiedStagingPaths,
    required List<IncomingSharedSourceDeletionLease> copiedSourceLeases,
    required Future<ShareStagingFileCleanupResult> Function(String filePath)
    rollbackStagedFile,
    required Future<bool> Function(
      IncomingSharedSourceDeletionLease sourceLease,
    )
    cleanupCopiedSource,
  }) : _copiedStagingPaths = copiedStagingPaths,
       _copiedSourceLeases = copiedSourceLeases,
       _rollbackStagedFile = rollbackStagedFile,
       _cleanupCopiedSource = cleanupCopiedSource;

  final List<_PreparedSharedAttachment> prepared;
  final List<String> _copiedStagingPaths;
  final List<IncomingSharedSourceDeletionLease> _copiedSourceLeases;
  final Future<ShareStagingFileCleanupResult> Function(String filePath)
  _rollbackStagedFile;
  final Future<bool> Function(IncomingSharedSourceDeletionLease sourceLease)
  _cleanupCopiedSource;
  bool _committed = false;

  bool get isCommitted => _committed;
  bool get hasRollbackArtifacts => _copiedStagingPaths.isNotEmpty;

  List<LocalAttachment> get attachments =>
      prepared.map((entry) => entry.attachment).toList(growable: false);

  /// Transfers one newly-created staging path to a durable upload owner.
  /// It must no longer participate in a later whole-batch rollback.
  void transferStagedPath(String filePath) {
    _copiedStagingPaths.remove(filePath);
  }

  Future<void> commit() async {
    if (_committed) return;
    // Publish ownership before deleting any retryable plugin source.
    _committed = true;
    for (final sourceLease in _copiedSourceLeases) {
      try {
        final removed = await _cleanupCopiedSource(sourceLease);
        if (!removed) {
          DebugLogger.log(
            'ShareReceiver: copied source cleanup deferred',
            scope: 'share/receiver',
          );
        }
      } catch (error) {
        // Keeping a duplicate source is safer than retrying a payload whose
        // staged copy is already visible in the composer.
        DebugLogger.log(
          'ShareReceiver: copied source cleanup failed',
          scope: 'share/receiver',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    }
  }

  Future<bool> rollback() async {
    if (_committed) return true;
    // Forget each path only after its unlink is confirmed. A later retry then
    // targets only retained artifacts instead of misclassifying an already
    // removed path as a fresh rollback failure.
    for (final stagedPath in _copiedStagingPaths.reversed.toList()) {
      var removed = false;
      try {
        final result = await _rollbackStagedFile(stagedPath);
        removed = result == ShareStagingFileCleanupResult.removed;
        if (result == ShareStagingFileCleanupResult.notOwned) {
          // This batch created the UUID path. If it vanished before rollback,
          // the rollback goal is already satisfied; an extant but no-longer-
          // owned path must remain visible for diagnostics.
          removed =
              await FileSystemEntity.type(stagedPath, followLinks: false) ==
              FileSystemEntityType.notFound;
        }
        if (!removed) {
          DebugLogger.warning(
            'shared-payload-staging-rollback-deferred',
            scope: 'share/receiver',
            data: {'result': result.name},
          );
        }
      } catch (error) {
        DebugLogger.warning(
          'shared-payload-staging-rollback-failed',
          scope: 'share/receiver',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
      if (removed) _copiedStagingPaths.remove(stagedPath);
    }
    return _copiedStagingPaths.isEmpty;
  }
}

typedef _SharedAttachmentPreparation = ({
  bool shouldRetry,
  _PreparedSharedAttachmentBatch batch,
});

Future<bool> _rollbackSharedAttachmentBatchForRetry(
  _PreparedSharedAttachmentBatch batch,
) async {
  // A transient unlink failure must not be silently discarded: retry once in
  // a fresh event-loop turn, then surface the retained copy for diagnostics.
  for (var attempt = 0; attempt < 2; attempt++) {
    if (await batch.rollback()) return true;
    if (attempt == 0) await Future<void>.delayed(Duration.zero);
  }
  DebugLogger.warning(
    'shared-payload-staging-rollback-incomplete',
    scope: 'share/receiver',
  );
  return false;
}

final class _SharedFileCandidate {
  const _SharedFileCandidate({
    required this.ordinal,
    required this.filePath,
    required this.displayName,
    required this.fileSize,
    this.sourceDeletionLease,
  });

  final int ordinal;
  final String filePath;
  final String displayName;
  final int fileSize;
  final IncomingSharedSourceDeletionLease? sourceDeletionLease;
}

/// Lightweight payload for a share event
class IncomingShare {
  final String? id;
  final String? text;
  final List<String> filePaths;
  final bool isLegacyPluginPayload;
  const IncomingShare({
    this.id,
    this.text,
    this.filePaths = const [],
    this.isLegacyPluginPayload = false,
  });
  Map<String, Object?> toMap() => {
    if (id != null) 'id': id,
    if (text != null) 'text': text,
    'filePaths': filePaths,
  };

  bool get isValidNativeImport =>
      hasAnything && (id?.trim().isNotEmpty ?? false);

  bool get hasAnything =>
      (text != null && text!.trim().isNotEmpty) || filePaths.isNotEmpty;
}

/// The shared chat [payload] is a link to, when it is that and nothing else:
/// a link with words around it, or beside files, is text for a message.
ChatLink? chatLinkIn(IncomingShare payload) =>
    payload.filePaths.isEmpty ? parseChatLink(payload.text ?? '') : null;

/// Retains ownership of staging copies whose rollback could not yet finish.
///
/// Native payload IDs survive reconstruction, while plugin payloads are held
/// as the same object by the host. Keeping both key forms
/// makes the next processing attempt drain the old batch before it is allowed
/// to create another set of staging copies.
final class _DeferredSharedRollbackRegistry {
  final Map<String, _PreparedSharedAttachmentBatch> _byPayloadId =
      <String, _PreparedSharedAttachmentBatch>{};
  final HashMap<IncomingShare, _PreparedSharedAttachmentBatch> _byIdentity =
      HashMap<IncomingShare, _PreparedSharedAttachmentBatch>.identity();

  _PreparedSharedAttachmentBatch? batchFor(IncomingShare payload) {
    final id = payload.id;
    return id == null ? _byIdentity[payload] : _byPayloadId[id];
  }

  void retain(IncomingShare payload, _PreparedSharedAttachmentBatch batch) {
    final id = payload.id;
    if (id == null) {
      _byIdentity[payload] = batch;
    } else {
      _byPayloadId[id] = batch;
    }
  }

  void release(IncomingShare payload, _PreparedSharedAttachmentBatch batch) {
    final id = payload.id;
    if (id == null) {
      if (identical(_byIdentity[payload], batch)) {
        _byIdentity.remove(payload);
      }
    } else if (identical(_byPayloadId[id], batch)) {
      _byPayloadId.remove(id);
    }
  }
}

/// Process-local bridge between durable Drift receipts and the native ack.
///
/// After a restart the native payload is still present until ack, so processing
/// reconstructs the same identity-derived keys (payload id + item ordinal)
/// before acknowledgement.
final class _NativeShareReceiptRegistry {
  final Map<String, Set<String>> _byPayloadId = <String, Set<String>>{};

  void retain(String payloadId, Iterable<String> receiptKeys) {
    _byPayloadId[payloadId] = receiptKeys.toSet();
  }

  Set<String> keysFor(String payloadId) =>
      Set<String>.unmodifiable(_byPayloadId[payloadId] ?? const <String>{});

  void release(String payloadId) => _byPayloadId.remove(payloadId);
}

class SharedAttachmentImportStatus {
  final String? id;
  final int expectedFileCount;
  final bool isInProgress;
  final List<String> errors;
  final bool preparedComposer;

  const SharedAttachmentImportStatus({
    this.id,
    required this.expectedFileCount,
    required this.isInProgress,
    this.errors = const [],
    this.preparedComposer = false,
  });

  factory SharedAttachmentImportStatus.fromMap(dynamic value) {
    if (value is! Map) return nullStatus;

    final rawId = value['id'];
    final rawCount = value['expectedFileCount'];
    final rawInProgress = value['isInProgress'];
    final rawErrors = value['errors'];

    return SharedAttachmentImportStatus(
      id: rawId is String && rawId.isNotEmpty ? rawId : null,
      expectedFileCount: rawCount is num ? rawCount.toInt() : 0,
      isInProgress: rawInProgress == true,
      errors: rawErrors is List
          ? rawErrors
                .whereType<String>()
                .where((error) => error.trim().isNotEmpty)
                .toList(growable: false)
          : const [],
    );
  }

  SharedAttachmentImportStatus copyWith({
    String? id,
    int? expectedFileCount,
    bool? isInProgress,
    List<String>? errors,
    bool? preparedComposer,
  }) {
    return SharedAttachmentImportStatus(
      id: id ?? this.id,
      expectedFileCount: expectedFileCount ?? this.expectedFileCount,
      isInProgress: isInProgress ?? this.isInProgress,
      errors: errors ?? this.errors,
      preparedComposer: preparedComposer ?? this.preparedComposer,
    );
  }

  static const nullStatus = SharedAttachmentImportStatus(
    expectedFileCount: 0,
    isInProgress: false,
  );

  bool get hasPlaceholders => isInProgress && expectedFileCount > 0;
  bool get hasErrors => errors.isNotEmpty;
  bool get isEmpty => !hasPlaceholders && !hasErrors;
}

final sharedAttachmentImportStatusProvider =
    NotifierProvider<
      SharedAttachmentImportStatusNotifier,
      SharedAttachmentImportStatus
    >(SharedAttachmentImportStatusNotifier.new);

class SharedAttachmentImportStatusNotifier
    extends Notifier<SharedAttachmentImportStatus> {
  @override
  SharedAttachmentImportStatus build() =>
      SharedAttachmentImportStatus.nullStatus;

  void set(SharedAttachmentImportStatus status) {
    final keepPreparedComposer =
        state.preparedComposer && state.id != null && state.id == status.id;
    state = keepPreparedComposer
        ? status.copyWith(preparedComposer: true)
        : status;
  }

  void markComposerPrepared(String? id) {
    if (id != null && state.id != id) {
      return;
    }
    state = state.copyWith(preparedComposer: true);
  }

  void clear({String? id}) {
    if (id != null && state.id != id) {
      return;
    }
    state = SharedAttachmentImportStatus.nullStatus;
  }
}

final shareImportProvider = Provider(ShareImport.new);

/// A host retains the same session across retries. An incomplete rollback
/// must drain before another copy of the payload can enter the tray.
final class ShareImport {
  ShareImport(this.ref);

  final Ref ref;
  final fence = NativeShareProcessingFence();
  final _rollbackRegistry = _DeferredSharedRollbackRegistry();
  final _receipts = _NativeShareReceiptRegistry();

  /// The server's model a native share went to the queue for, until all of its
  /// files are in: a retry sends the rest there too, while the same account
  /// ([openWebUiAuthSessionEpochProvider]) is signed in.
  final _queuedFor = <String, ({Model model, Object session})>{};

  /// The share, or its id, that went into a new chat last, and which new chat
  /// that is. Tried again, it goes into that chat, with the model chosen there
  /// meanwhile, and a word of it only once.
  ({Object share, Object draft, bool worded})? _opened;

  /// Whether the new chat a share went into last is the one open.
  bool get _stillOpen =>
      ref.read(activeConversationProvider) == null &&
      identical(
        _opened?.draft,
        ref.read(chatPicksSessionProvider.notifier).conversation,
      );

  /// Whether the open new chat still holds what was shared into it: the next
  /// share joins it, with the model and settings chosen there.
  bool get unsentIsOpen =>
      _stillOpen &&
      (ref.read(attachedFilesProvider).isNotEmpty ||
          ref.read(prefilledInputTextProvider) != null ||
          ref.read(messageBoxesProvider).holdGiven);

  /// Whether [payload], tried before, would find its new chat's default model
  /// still being worked out and none chosen by hand. A host tries it again only
  /// once that is over: an attempt brings the chat to the front.
  bool waitsForDefault(IncomingShare payload) =>
      _opened?.share == (payload.id ?? payload) &&
      !ref.read(isManualModelSelectionProvider) &&
      ref.read(defaultModelProvider).isLoading;

  /// The share, or its id, whose link was found to be text ([leaveAsText]).
  Object? _text;

  /// The chat to open for [payload], when it is that chat's link
  /// ([chatLinkIn]) and not known to be on no account's server.
  ChatLink? linkToOpen(IncomingShare payload) =>
      _text == (payload.id ?? payload) ? null : chatLinkIn(payload);

  /// No account is on the server of [payload]'s link: it goes into a message.
  void leaveAsText(IncomingShare payload) => _text = payload.id ?? payload;

  /// Whether [payload] can be taken now: opening a chat needs no model,
  /// a message does.
  bool canTake(
    IncomingShare payload, {
    required bool chatReady,
    required bool hasModel,
  }) => linkToOpen(payload) != null
      ? chatReady
      : shareComposerReady(chatReady: chatReady, hasModel: hasModel) &&
            !waitsForDefault(payload);

  /// Release the queue receipts only after native storage has removed this
  /// exact import. A failed release leaves terminal rows for orphan cleanup.
  Future<bool> acknowledge({
    required IncomingShare payload,
    required SharedPayloadProcessResult result,
    required Future<bool> Function(String id) send,
    required Future<void> Function(Set<String>) release,
  }) async {
    if (!await fence.acknowledge(
      result: result,
      payload: payload,
      send: send,
    )) {
      return false;
    }
    final id = payload.id!;
    final keys = _receipts.keysFor(id);
    if (keys.isEmpty) return true;
    try {
      await release(keys);
      _receipts.release(id);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-share-receipt-release-failed',
        scope: 'share/receiver',
        error: error,
        stackTrace: stackTrace,
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    return true;
  }

  /// Waits for the new chat's default model while it is being worked out, or
  /// until the user chooses one. Not for ever: a change of account can leave
  /// the default's future without an answer, and no other share is taken in
  /// meanwhile. Throws then, whatever model is shown: it may be the last
  /// chat's. Where the default fails, the one shown is the new chat's.
  Future<void> _defaultSettled() async {
    if (ref.read(isManualModelSelectionProvider)) return;
    final chosen = Completer<void>();
    final byHand = ref.container.listen(isManualModelSelectionProvider, (
      _,
      manual,
    ) {
      if (manual && !chosen.isCompleted) chosen.complete();
    });
    var stillUnknown = false;
    try {
      await Future.any<void>([
        ref.read(defaultModelProvider.future),
        chosen.future,
      ]).timeout(kDefaultModelWait, onTimeout: () => stillUnknown = true);
    } catch (_) {
      // Said where models are listed; one may still be chosen.
    } finally {
      byHand.close();
    }
    if (stillUnknown) throw StateError('The default model is not known yet.');
  }

  /// Takes [payload] into a new chat. One that came while [after] was still on
  /// its way joins it there: words below its words, files beside its files. A
  /// new chat of its own would take both away again.
  Future<SharedPayloadProcessResult> process(
    IncomingShare payload, {
    IncomingShare? after,
    required bool Function() attachmentsAvailable,
    required MediaUploadCoordinator Function() uploads,
    void Function(List<String> names)? onTemporaryChatNotAllowed,
    void Function(List<String> names)? onUploadsNotAllowed,
    NativeShareStagingRootResolver? nativeStagingRootResolver,
    SharedIncomingFileStager? incomingFileStager,
    SharedStagedFileRollback? stagedFileRollback,
    LegacyPluginSourceRootResolver? legacyPluginSourceRootResolver,
  }) async {
    final deferredRollback = _rollbackRegistry.batchFor(payload);
    if (deferredRollback != null) {
      final rolledBack = await _rollbackSharedAttachmentBatchForRetry(
        deferredRollback,
      );
      if (!rolledBack) {
        // Do not create another copy set while this payload still owns artifacts
        // from its previous attempt.
        return SharedPayloadProcessResult.retry;
      }
      _rollbackRegistry.release(payload, deferredRollback);
    }

    _PreparedSharedAttachmentBatch? attachmentBatch;
    try {
      final text = payload.text?.trim();
      final hasText = text != null && text.isNotEmpty;
      var attachments = const <LocalAttachment>[];

      // Resolve and stage the complete attachment set before touching chat
      // state. Transient filesystem/ownership failures leave the payload
      // retryable, while confirmed missing or invalid files are consumed.
      if (payload.filePaths.isNotEmpty) {
        if (attachmentsAvailable()) {
          final preparation = await _prepareSharedAttachments(
            payload.filePaths,
            nativeImportId: payload.id,
            nativeStagingRootResolver: nativeStagingRootResolver,
            incomingFileStager: incomingFileStager,
            stagedFileRollback: stagedFileRollback,
            isLegacyPluginPayload: payload.isLegacyPluginPayload,
            legacyPluginSourceRootResolver: legacyPluginSourceRootResolver,
          );
          attachmentBatch = preparation.batch;
          if (preparation.shouldRetry) {
            if (attachmentBatch.hasRollbackArtifacts) {
              _rollbackRegistry.retain(payload, attachmentBatch);
            }
            return SharedPayloadProcessResult.retry;
          }
          attachments = attachmentBatch.attachments;
        } else {
          return SharedPayloadProcessResult.retry;
        }
      }

      if (attachments.isEmpty && !hasText) {
        await attachmentBatch?.commit();
        DebugLogger.log(
          'ShareReceiver: consumed shared payload with no usable content',
          scope: 'share/receiver',
        );
        return SharedPayloadProcessResult.consumed;
      }

      // Start a fresh chat context but do NOT auto-send. If the native import
      // already prepared the composer for this payload, keep the user's draft.
      final importStatus = ref.read(sharedAttachmentImportStatusProvider);
      final shouldUsePreparedComposer =
          payload.id != null &&
          importStatus.id == payload.id &&
          importStatus.preparedComposer;
      final share = payload.id ?? payload;
      final elsewhere = ref.read(activeConversationProvider) != null;
      final last = _stillOpen ? _opened : null;
      final again = last != null && last.share == share;
      final behind =
          last != null && after != null && last.share == (after.id ?? after);
      if (!(again || behind || unsentIsOpen || shouldUsePreparedComposer) ||
          attachments.isNotEmpty && elsewhere) {
        final moved = ref.read(frontRequestsProvider).moving();
        startNewChat(ref);
        moved();
      }
      final opened = _opened = (
        share: share,
        draft: ref.read(chatPicksSessionProvider.notifier).conversation,
        worded: again && last.worded,
      );

      // Prefer attaching files to the composer so user can add text before sending
      if (attachments.isNotEmpty) {
        final nativePayloadId = payload.id;
        // Where the files go is decided here, once for the share.
        final earlier = _queuedFor.remove(nativePayloadId);
        final queuedFor =
            earlier?.session == ref.read(openWebUiAuthSessionEpochProvider)
            ? earlier?.model
            : null;
        if (queuedFor == null) await _defaultSettled();
        final session = ref.read(openWebUiAuthSessionEpochProvider);
        final model = queuedFor ?? ref.read(selectedModelProvider);
        if (model == null ||
            queuedFor == null && ref.read(activeConversationProvider) != null) {
          // Handed back: the receiver waits for a model, and the next attempt
          // opens a new chat if the user went to another one.
          throw StateError('The new chat has no model, or is not open.');
        }
        final ownership = nativeShareOwnership(
          model,
          directSource: ref
              .read(directModelRegistryProvider)
              .resolve(model)
              ?.source,
        );
        if (ref.read(activeConversationProvider) == null &&
            refusedAsTemporary(ref.read, model)) {
          // No upload would take them, now or at another attempt. Only the
          // copies made here go: what was shared may be in the queue still, from
          // an attempt before the right went.
          if (attachmentBatch!.hasRollbackArtifacts &&
              !await _rollbackSharedAttachmentBatchForRetry(attachmentBatch)) {
            _rollbackRegistry.retain(payload, attachmentBatch);
            return SharedPayloadProcessResult.retry;
          }
          await attachmentBatch.commit();
          onTemporaryChatNotAllowed?.call([
            for (final attachment in attachments) attachment.displayName,
          ]);
        }
        // Plugin shares have no exact-ID record to deduplicate after restart.
        else if (nativePayloadId == null ||
            ownership == NativeShareOwnership.composer) {
          ref.read(attachedFilesProvider.notifier).addFiles(attachments);
          // Each upload reads the model as it starts, so all start before
          // anything is waited for.
          final committed = attachmentBatch!.commit();
          for (final prepared in attachmentBatch.prepared) {
            final attachment = prepared.attachment;
            unawaited(
              uploads()
                  .upload(
                    filePath: attachment.file.path,
                    fileName: attachment.displayName,
                    fileSize: prepared.fileSize,
                  )
                  .catchError(
                    (Object error) => DebugLogger.warning(
                      'shared-attachment-upload-failed',
                      scope: 'share/receiver',
                      data: {'errorType': error.runtimeType.toString()},
                    ),
                  ),
            );
          }
          await committed;
        } else {
          if (ownership == NativeShareOwnership.durableQueue) {
            _queuedFor[nativePayloadId] = (model: model, session: session);
          }
          final mediaUpload = uploads();
          final receiptKeys = <String>[];
          final notAllowed = <String>[];
          // Once for the share, however many files it has.
          await accountPermissionsRead(ref.read);
          for (final prepared in attachmentBatch!.prepared) {
            if (ref.read(openWebUiAuthSessionEpochProvider) != session) {
              // The queue is another account's by now.
              throw StateError('The account changed.');
            }
            final attachment = prepared.attachment;
            final NativeShareUploadAcceptance acceptance;
            try {
              acceptance = await mediaUpload.enqueueNativeShareUpload(
                filePath: attachment.file.path,
                fileName: attachment.displayName,
                fileSize: prepared.fileSize,
                identity: NativeShareUploadIdentity(
                  payloadId: nativePayloadId,
                  itemOrdinal: prepared.ordinal,
                  model: model,
                ),
                publishAttachment: attachment,
              );
            } on UploadsNotAllowedException {
              if (ref.read(openWebUiAuthSessionEpochProvider) != session) {
                // Refused to the account that came meanwhile.
                throw StateError('The account changed.');
              }
              // No other attempt would take it either: the share goes on
              // without it, and with what the queue has of it.
              notAllowed.add(attachment.displayName);
              continue;
            }
            receiptKeys.add(acceptance.receiptKey);
            if (acceptance.providedPathOwned) {
              // A later item may still fail. Transfer only this accepted copy so
              // whole-batch rollback cannot unlink a path already owned by Drift.
              attachmentBatch.transferStagedPath(attachment.file.path);
            }
          }

          // Same-process/restart joins may have created extra staging copies that
          // were intentionally not republished. Remove those before committing
          // native sources; a failed unlink keeps the payload retryable.
          if (attachmentBatch.hasRollbackArtifacts) {
            final duplicatesRemoved =
                await _rollbackSharedAttachmentBatchForRetry(attachmentBatch);
            if (!duplicatesRemoved) {
              _rollbackRegistry.retain(payload, attachmentBatch);
              return SharedPayloadProcessResult.retry;
            }
          }

          // Every attachment now has a persisted row/receipt (or joined one),
          // or is left out for good.
          // Only this whole-payload boundary permits native source cleanup + ack.
          await attachmentBatch.commit();
          _receipts.retain(nativePayloadId, receiptKeys);
          _queuedFor.remove(nativePayloadId);
          if (notAllowed.isNotEmpty) onUploadsNotAllowed?.call(notAllowed);
        }
      }

      // Prefill text in the composer (do not auto-send) and request focus
      if (hasText && !opened.worded) {
        ref.read(prefilledInputTextProvider.notifier).add(text);
        _opened = (share: share, draft: opened.draft, worded: true);
        // Bump focus trigger to ensure input focuses after navigation/build
        final current = ref.read(inputFocusTriggerProvider);
        ref.read(inputFocusTriggerProvider.notifier).set(current + 1);
      }
      // Do NOT create a server chat here. The chat is created on first send
      // (with server syncing + title generation) in chat_providers.dart.
      return SharedPayloadProcessResult.processed;
    } catch (error) {
      final wasCommitted = attachmentBatch?.isCommitted ?? false;
      if (!wasCommitted) {
        final batch = attachmentBatch;
        if (batch != null) {
          final rolledBack = await _rollbackSharedAttachmentBatchForRetry(
            batch,
          );
          if (!rolledBack) {
            _rollbackRegistry.retain(payload, batch);
          }
        }
      }
      DebugLogger.warning(
        'shared-payload-processing-failed',
        scope: 'share/receiver',
        data: {
          'errorType': error.runtimeType.toString(),
          'attachmentsCommitted': wasCommitted,
        },
      );
      return wasCommitted
          ? SharedPayloadProcessResult.processed
          : SharedPayloadProcessResult.retry;
    }
  }
}

final _nativeStagedItemPrefix = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}-\d+-',
  caseSensitive: false,
);

/// Recovers the sender's file name from a native share staging path.
///
/// Android (`uniqueStagingFileName`) and iOS (`nativeShareStagedFileName`)
/// stage each item as `<importId>-<itemId>-<ordinal>-<name>`. The prefix is
/// stripped only when it carries this payload's own import ID, so unrelated
/// file names pass through unchanged.
String sharedAttachmentDisplayName(String filePath, {String? nativeImportId}) {
  final basename = path.basename(filePath);
  final importId = nativeImportId?.trim().toLowerCase();
  if (importId == null || importId.isEmpty) return basename;
  final importPrefix = '$importId-';
  if (basename.length <= importPrefix.length ||
      basename.substring(0, importPrefix.length).toLowerCase() !=
          importPrefix) {
    return basename;
  }
  final remainder = basename.substring(importPrefix.length);
  final itemPrefix = _nativeStagedItemPrefix.matchAsPrefix(remainder);
  if (itemPrefix == null || itemPrefix.end == remainder.length) {
    return basename;
  }
  return remainder.substring(itemPrefix.end);
}

Future<_SharedAttachmentPreparation> _prepareSharedAttachments(
  List<String> filePaths, {
  String? nativeImportId,
  NativeShareStagingRootResolver? nativeStagingRootResolver,
  SharedIncomingFileStager? incomingFileStager,
  SharedStagedFileRollback? stagedFileRollback,
  bool isLegacyPluginPayload = false,
  LegacyPluginSourceRootResolver? legacyPluginSourceRootResolver,
}) async {
  final candidates = <_SharedFileCandidate>[];
  final prepared = <_PreparedSharedAttachment>[];
  final copiedStagingPaths = <String>[];
  final copiedSourceLeases = <IncomingSharedSourceDeletionLease>[];

  _PreparedSharedAttachmentBatch buildBatch() {
    return _PreparedSharedAttachmentBatch(
      prepared: prepared,
      copiedStagingPaths: copiedStagingPaths,
      copiedSourceLeases: copiedSourceLeases,
      rollbackStagedFile:
          stagedFileRollback ??
          (filePath) => deleteShareStagingFileWithResult(
            filePath,
            nativeStagingRootResolver: nativeStagingRootResolver,
          ),
      cleanupCopiedSource: deleteIncomingSharedSourceIfSafe,
    );
  }

  Future<_SharedAttachmentPreparation> retryPreparation() async {
    final batch = buildBatch();
    await _rollbackSharedAttachmentBatchForRetry(batch);
    return (shouldRetry: true, batch: batch);
  }

  // Validate every candidate before applying the attachment cap. Missing,
  // malformed, or oversized entries must not consume a slot that a later
  // valid file could use.
  for (final (ordinal, filePath) in filePaths.indexed) {
    final displayName = sharedAttachmentDisplayName(
      filePath,
      nativeImportId: nativeImportId,
    );

    final FileSystemEntityType initialType;
    try {
      initialType = await FileSystemEntity.type(filePath, followLinks: false);
    } on FileSystemException catch (error) {
      DebugLogger.warning(
        'shared-file-type-inspection-failed',
        scope: 'share/receiver',
        data: {'errorType': error.runtimeType.toString()},
      );
      return retryPreparation();
    }
    if (initialType == FileSystemEntityType.notFound) {
      continue;
    }
    if (initialType != FileSystemEntityType.file) {
      DebugLogger.warning(
        'shared-file-rejected-non-regular',
        scope: 'share/receiver',
        data: {'type': initialType.toString()},
      );
      continue;
    }

    final int fileSize;
    try {
      fileSize = await File(filePath).length();
    } catch (error) {
      FileSystemEntityType currentType;
      try {
        currentType = await FileSystemEntity.type(filePath, followLinks: false);
      } on FileSystemException {
        currentType = initialType;
      }
      if (currentType == FileSystemEntityType.notFound) {
        continue;
      }
      DebugLogger.warning(
        'shared-file-size-inspection-failed',
        scope: 'share/receiver',
        data: {'errorType': error.runtimeType.toString()},
      );
      return retryPreparation();
    }

    final ownership = await classifyShareStagingPath(
      filePath,
      nativeStagingRootResolver: nativeStagingRootResolver,
    );
    if (ownership == ShareStagingPathOwnership.indeterminate) {
      DebugLogger.warning(
        'shared-file-ownership-indeterminate',
        scope: 'share/receiver',
      );
      return retryPreparation();
    }

    final isImage = _isSharedImagePath(displayName);
    if (isImage &&
        !validateFileSize(fileSize, _maxSharedImageAttachmentSizeMB)) {
      DebugLogger.log(
        'ShareReceiver: rejected oversized shared image',
        scope: 'share/receiver',
        data: {'size': fileSize, 'maxSizeMB': _maxSharedImageAttachmentSizeMB},
      );
      final cleaned = await _cleanupRejectedSharedFile(
        filePath,
        ownership: ownership,
        nativeStagingRootResolver: nativeStagingRootResolver,
      );
      if (!cleaned) {
        return retryPreparation();
      }
      continue;
    }

    if (candidates.length >= _maxSharedAttachmentCount) {
      DebugLogger.log(
        'ShareReceiver: rejected shared file after count cap',
        scope: 'share/receiver',
        data: {'maxCount': _maxSharedAttachmentCount},
      );
      final cleaned = await _cleanupRejectedSharedFile(
        filePath,
        ownership: ownership,
        nativeStagingRootResolver: nativeStagingRootResolver,
      );
      if (!cleaned) {
        return retryPreparation();
      }
      continue;
    }

    IncomingSharedSourceDeletionLease? sourceDeletionLease;
    if (isLegacyPluginPayload &&
        ownership == ShareStagingPathOwnership.notOwned) {
      try {
        final trustedRoot = await legacyPluginSourceRootResolver?.call();
        if (trustedRoot != null) {
          sourceDeletionLease = await createIncomingSharedSourceDeletionLease(
            filePath,
            trustedPluginRoot: trustedRoot,
          );
        }
      } catch (error) {
        // Cleanup authority is optional. A failed root lookup must retain the
        // source, not turn an otherwise valid share into a retry loop.
        DebugLogger.log(
          'ShareReceiver: plugin source lease unavailable',
          scope: 'share/receiver',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    }

    candidates.add(
      _SharedFileCandidate(
        ordinal: ordinal,
        filePath: filePath,
        displayName: displayName,
        fileSize: fileSize,
        sourceDeletionLease: sourceDeletionLease,
      ),
    );
  }

  for (final candidate in candidates) {
    try {
      final result = incomingFileStager != null
          ? await incomingFileStager(candidate.filePath)
          : await stageIncomingSharedFileWithResult(
              candidate.filePath,
              nativeStagingRootResolver: nativeStagingRootResolver,
              deletePluginSourceAfterCopy: false,
            );
      if (result.copied) {
        copiedStagingPaths.add(result.file.path);
        final sourceLease = candidate.sourceDeletionLease;
        if (sourceLease != null) copiedSourceLeases.add(sourceLease);
      }
      prepared.add(
        _PreparedSharedAttachment(
          attachment: LocalAttachment(
            file: result.file,
            displayName: candidate.displayName,
          ),
          fileSize: candidate.fileSize,
          ordinal: candidate.ordinal,
        ),
      );
    } catch (error) {
      DebugLogger.warning(
        'shared-file-staging-failed',
        scope: 'share/receiver',
        data: {'errorType': error.runtimeType.toString()},
      );
      return retryPreparation();
    }
  }

  return (shouldRetry: false, batch: buildBatch());
}

Future<bool> _cleanupRejectedSharedFile(
  String filePath, {
  required ShareStagingPathOwnership ownership,
  NativeShareStagingRootResolver? nativeStagingRootResolver,
}) async {
  switch (ownership) {
    case ShareStagingPathOwnership.indeterminate:
      return false;
    case ShareStagingPathOwnership.notOwned:
      // This source is not owned by Conduit, so rejection is complete without
      // unlinking it. Do not turn a deliberately retained caller-owned file
      // into a retry loop merely because there was no cleanup to perform.
      return true;
    case ShareStagingPathOwnership.owned:
      final result = await deleteShareStagingFileWithResult(
        filePath,
        nativeStagingRootResolver: nativeStagingRootResolver,
      );
      if (result == ShareStagingFileCleanupResult.removed) return true;
      if (result == ShareStagingFileCleanupResult.failed) return false;
      // A concurrent unlink makes a formerly owned path resolve as not-owned.
      // Confirm absence before consuming the native payload.
      try {
        return await FileSystemEntity.type(filePath, followLinks: false) ==
            FileSystemEntityType.notFound;
      } on FileSystemException {
        return false;
      }
  }
}

bool _isSharedImagePath(String filePath) {
  return allSupportedImageFormats.contains(
    path.extension(filePath).toLowerCase(),
  );
}

Future<List<LocalAttachment>> stageSharedAttachments(
  List<String> filePaths, {
  NativeShareStagingRootResolver? nativeStagingRootResolver,
  SharedIncomingFileStager? incomingFileStager,
  bool isLegacyPluginPayload = false,
  LegacyPluginSourceRootResolver? legacyPluginSourceRootResolver,
}) async {
  final preparation = await _prepareSharedAttachments(
    filePaths,
    nativeStagingRootResolver: nativeStagingRootResolver,
    incomingFileStager: incomingFileStager,
    isLegacyPluginPayload: isLegacyPluginPayload,
    legacyPluginSourceRootResolver: legacyPluginSourceRootResolver,
  );
  if (preparation.shouldRetry) {
    throw const FileSystemException(
      'Shared attachment preparation requires retry',
    );
  }
  await preparation.batch.commit();
  return preparation.batch.attachments;
}
