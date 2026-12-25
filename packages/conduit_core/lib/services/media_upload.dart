import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:riverpod/riverpod.dart';
import 'package:synchronized/synchronized.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/features/chat/attachments/attached_for_now.dart';
import 'package:conduit_core/features/chat/attachments/other_model_files.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_image_limits.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_service.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart'
    show AttachedFor, AttachmentDestination;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show attachmentRouteForChat, chatTurnModel;
import 'package:conduit_core/features/chat/services/chat_send_route.dart'
    show ChatSendRefusal;
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:conduit_core/utils/debug_logger.dart';

part 'media_upload_queue.dart';
part 'media_upload_preparation.dart';

typedef DirectImageDataUrlEncoder = Future<String?> Function(File file);
typedef ImageUploadConverter = Future<String?> Function(String filePath);
typedef StagingFileCopy = Future<File> Function(
  File source,
  String destinationPath,
);
typedef OwnedStagingConversionReplacer =
    Future<OwnedStagingConversionReplacementResult> Function({
      required String originalPath,
      required String convertedPath,
      bool Function()? canReplace,
    });

const int kUploadImagePrecacheMaxBytes = 4 * 1024 * 1024;
const int _kDirectMaxAggregatePdfBytes = 2 * kDirectMaxLocalDocumentBytes;

String _localDocumentOpaqueId(File file, FileStat stat) => sha256
    .convert(
      utf8.encode(
        '${file.path}\u0000${stat.size}\u0000'
        '${stat.modified.microsecondsSinceEpoch}',
      ),
    )
    .toString();

/// Stable native-import identity used to derive a per-server Drift receipt.
final class NativeShareUploadIdentity {
  const NativeShareUploadIdentity({
    required this.payloadId,
    required this.itemOrdinal,
    this.model,
  });

  final String payloadId;
  final int itemOrdinal;

  /// The model the share was taken for, no part of the receipt. Null reads the
  /// open chat's as the upload starts.
  final Model? model;
}

String nativeShareReceiptKey(NativeShareUploadIdentity identity) {
  if (identity.itemOrdinal < 0) {
    throw ArgumentError.value(
      identity.itemOrdinal,
      'itemOrdinal',
      'must not be negative',
    );
  }
  final payloadDigest = sha256
      .convert(utf8.encode(identity.payloadId))
      .toString();
  // v2 deliberately omits any content checksum. Image conversion rewrites
  // owned staging files in place, so a payload re-delivered after a process
  // death re-encodes to different bytes; a content-derived key would then miss
  // the persisted row and duplicate the upload while leaking its receipt. The
  // native payload id + item ordinal are durable and unique per import item,
  // so they alone identify the row across restarts — even when the same item
  // is re-delivered with genuinely different bytes, the row IS that item.
  return 'native-share-v2:$payloadDigest:${identity.itemOrdinal}';
}

/// Crash-safe acceptance returned to the native share coordinator.
final class NativeShareUploadAcceptance {
  const NativeShareUploadAcceptance({
    required this.receiptKey,
    required this.providedPathOwned,
  });

  final String receiptKey;

  /// Whether the controller/queue now owns the caller's newly staged path.
  /// False means this attempt joined an earlier row and skipped publishing a
  /// duplicate composer attachment; the caller may roll this extra copy back.
  final bool providedPathOwned;
}

/// What the user is told of a file in a chat kept on the device by a Direct
/// connection, while the model chosen is not one of a Direct connection.
const String kDirectChatOtherModelMessage =
    'On-device direct chats can only continue with a direct connection model.';

/// What a file says whose message is a new temporary chat the account may not
/// have.
const String kTemporaryChatNotAllowedMessage =
    'This account may not have temporary chats; turn it off to send.';

/// Whether [file] went nowhere for that reason, and can be tried again as the
/// message box stands now ([MediaUploadCoordinator.retryRefusedAttachment]).
bool isRefusedAsTemporary(FileUploadState file) =>
    file.status == FileUploadStatus.failed &&
    file.error == kTemporaryChatNotAllowedMessage;

/// A file of a message its chat's send will refuse, for [refusal]: it is
/// uploaded nowhere.
final class AttachmentRouteRefusedException implements Exception {
  const AttachmentRouteRefusedException(this.refusal);

  final ChatSendRefusal refusal;

  @override
  String toString() => switch (refusal) {
    ChatSendRefusal.libreChatChatOtherModel =>
      'A LibreChat chat continues only with a LibreChat model.',
    ChatSendRefusal.libreChatModelOtherChat =>
      'A LibreChat model can only continue a LibreChat chat.',
    ChatSendRefusal.libreChatTemporaryChat =>
      'LibreChat keeps every chat; turn off temporary chat to send',
    ChatSendRefusal.temporaryChatNotAllowed => kTemporaryChatNotAllowedMessage,
    ChatSendRefusal.directModelUnavailable => kDirectModelUnavailableMessage,
    ChatSendRefusal.directChatOtherModel ||
    ChatSendRefusal.noModel => kDirectChatOtherModelMessage,
  };
}

enum NativeShareOwnership { composer, durableQueue, unavailable }

/// Only Open WebUI has durable queue receipts, also for a model of its own
/// Direct connections ([directSource]). Direct and Hermes keep their bytes in
/// the composer. LibreChat uploads to its own server without a
/// recoverable receipt, so a native import must remain pending.
NativeShareOwnership nativeShareOwnership(
  Model? model, {
  DirectModelSource? directSource,
}) {
  if (model != null && directSource != DirectModelSource.openWebUi) {
    if (isHermesModel(model) || hasReservedDirectIdentity(model)) {
      return NativeShareOwnership.composer;
    }
    if (isLibreChatModel(model)) return NativeShareOwnership.unavailable;
  }
  return NativeShareOwnership.durableQueue;
}

final class NativeShareDurableOwnershipUnavailable implements Exception {
  const NativeShareDurableOwnershipUnavailable();

  @override
  String toString() =>
      'Native shared files require a server-backed model before import.';
}

typedef UploadImagePrecacheReader = Future<Uint8List?> Function(
  String filePath,
  int maxBytes,
);
typedef MediaUploadAttachmentCleanup = Future<bool> Function(
  String filePath, {
  required Future<void> Function() beforeDeleteAdmission,
  required bool Function() canDelete,
});
typedef MediaUploadCleanupBarrier = Future<void> Function(String filePath);

final uploadImagePrecacheReaderProvider = Provider<UploadImagePrecacheReader>(
  (ref) => (filePath, maxBytes) async {
    final file = File(filePath);
    if (await file.length() > maxBytes) return null;
    final builder = BytesBuilder(copy: false);
    await for (final chunk in file.openRead(0, maxBytes + 1)) {
      builder.add(chunk);
      if (builder.length > maxBytes) return null;
    }
    return builder.takeBytes();
  },
);

enum OwnedStagingConversionReplacementResult { notOwned, replaced, failed }

const _joinedUploadError =
    'This file was uploading for another draft. Retry it to upload it again.';

final ownedStagingConversionReplacerProvider =
    Provider<OwnedStagingConversionReplacer>(
      (ref) => replaceOwnedStagingFileWithConvertedUpload,
    );

/// Cleanup seam for terminal uploads. The boolean is deliberately stronger
/// than "delete attempted": `false` keeps the durable queue row for a later
/// launch to retry.
final terminalAttachmentCleanupProvider =
    Provider<MediaUploadAttachmentCleanup>(
      (ref) =>
          (filePath, {required beforeDeleteAdmission, required canDelete}) =>
              cleanupTerminalAttachmentFile(
                filePath,
                beforeDeleteAdmission: (_) => beforeDeleteAdmission(),
                canDelete: (_) => canDelete(),
              ),
    );

/// Test seam placed after staging ownership/type checks and immediately before
/// the generation admission that guards the actual unlink.
final mediaUploadCleanupBarrierProvider = Provider<MediaUploadCleanupBarrier>(
  (ref) => (_) async {},
);

/// Validates an encoder result without allocating a second decoded image.
/// Returns the current image's decoded byte count for persisted UI metadata.
int validatePreparedDirectImageDataUrl(
  String dataUrl, {
  required int otherImageBytes,
  int maxDecodedImageBytes = kDirectMaxDecodedImageBytes,
}) {
  final decodedBytes = decodedImageByteLength(
    dataUrl,
    maxDecodedBytes: maxDecodedImageBytes,
  );
  if (otherImageBytes + decodedBytes > maxDecodedImageBytes) {
    throw DirectFileRefusedException(
      FileRefusal.over(
        FileRefusalReason.tooLargeTogether,
        maxDecodedImageBytes,
      ),
    );
  }
  return decodedBytes;
}

/// A Direct message's images over their limit together, or the one called
/// [name] over it alone.
DirectFileRefusedException _directImagesTooLarge(String? name) =>
    DirectFileRefusedException(
      FileRefusal.over(
        name == null
            ? FileRefusalReason.tooLargeTogether
            : FileRefusalReason.fileTooLarge,
        kDirectMaxDecodedImageBytes,
        name: name,
      ),
    );

final class MediaAttachmentOwnershipSnapshot {
  const MediaAttachmentOwnershipSnapshot._(this._attachments);

  final List<_MediaAttachmentOwnership> _attachments;

  /// The tray's files as they were when captured.
  List<FileUploadState> get attachments => [
    for (final owner in _attachments) owner.attachment,
  ];
}

typedef _MediaAttachmentOwnership = ({
  FileUploadState attachment,
  UploadAttempt? inflight,
  int? pathGeneration,
});

/// Owns the tray, queued drafts, and durable upload lifetimes. Hosts supply
/// image codecs and the image cache scoped to the original account.
class MediaUploadCoordinator {
  final ImageUploadConverter _convertImage;
  final DirectImageDataUrlEncoder _encodeImage;
  final Future<({int width, int height})?> Function(Uint8List) _imageSize;
  final void Function(String, Uint8List, ApiService?, Object) _cacheImage;

  MediaUploadCoordinator(
    this._ref, {
    required ImageUploadConverter convertImage,
    required DirectImageDataUrlEncoder encodeImage,
    required Future<({int width, int height})?> Function(Uint8List) imageSize,
    required void Function(String, Uint8List, ApiService?, Object) cacheImage,
  }) : _convertImage = convertImage,
       _encodeImage = encodeImage,
       _imageSize = imageSize,
       _cacheImage = cacheImage {
    _ref.listen<List<QueuedDraftAttachment>>(
      queuedDraftAttachmentsProvider,
      _retireReleasedQueuedAttachments,
    );
  }

  final Ref _ref;
  final Lock _localAttachmentPreparationLock = Lock();

  /// In-flight uploads keyed by the ORIGINAL source [filePath] (the key the UI
  /// + cancellation reference, never the converted temp path). Exact-path
  /// duplicates join the same operation: two queue rows must never consume and
  /// clean up the same staging file independently.
  final Map<String, UploadAttempt> _inflight = <String, UploadAttempt>{};

  /// Process-local composer publication fence for durable native receipts.
  /// The Drift row is the restart fence; this map additionally prevents a
  /// partial retry in the same composer from showing the same item twice.
  final Map<String, String> _nativeReceiptComposerPaths = <String, String>{};

  /// Monotonic per-path ABA fence. Cancellation removes the active operation
  /// immediately so a replacement may start without waiting for a slow local
  /// encoder, while this generation prevents that late continuation from
  /// mutating or deleting the replacement attachment.
  final Map<String, int> _pathGenerations = <String, int>{};
  int _nextGeneration = 0;

  /// The finished row of each photo the tray keeps (one compressed as it was
  /// picked), by path. It goes once the photo leaves the tray and is deleted.
  final Map<String, ({AttachmentUploadQueue queue, String id})> _trayHeldRows =
      {};

  @visibleForTesting
  int get debugTrackedPathGenerationCount => _pathGenerations.length;

  /// Captures the exact composer and upload owners present at an auth boundary.
  /// The snapshot can be retired later without touching attachments published
  /// by a session that authenticated in the meantime.
  MediaAttachmentOwnershipSnapshot captureAttachmentOwnership() =>
      _captureOwnership(_ref.read(attachedFilesProvider));

  /// Captures the tray's uploaded files for one message. The message carries
  /// exactly these, and retiring the snapshot once it is admitted removes
  /// exactly these: a file still uploading, or attached afterwards, stays in
  /// the tray for the next message.
  ///
  /// The send holds them until it retires the snapshot or releases it
  /// ([releaseSentAttachments]): one removed from the tray meanwhile keeps its
  /// staged copy, which the send still reads, until the last send holding it
  /// is done.
  MediaAttachmentOwnershipSnapshot captureSentAttachments() {
    final sent = _captureOwnership([
      for (final attachment in _ref.read(attachedFilesProvider))
        if (isSendableTrayFile(attachment)) attachment,
    ]);
    _sending[sent] = {
      for (final owner in sent._attachments) owner.attachment.file.path,
    };
    return sent;
  }

  /// The paths each send not yet done holds ([captureSentAttachments]).
  final Map<MediaAttachmentOwnershipSnapshot, Set<String>> _sending =
      Map.identity();

  /// Paths that left the tray while a send held them, whose cleanup waits for
  /// the last send holding them.
  final Set<String> _removedWhileSent = <String>{};

  bool _sentHolds(String filePath) =>
      _sending.values.any((paths) => paths.contains(filePath));

  MediaAttachmentOwnershipSnapshot _captureOwnership(
    List<FileUploadState> attachments,
  ) {
    return MediaAttachmentOwnershipSnapshot._(<_MediaAttachmentOwnership>[
      for (final attachment in attachments)
        () {
          final filePath = attachment.file.path;
          final inflight = _inflight[filePath];
          if (inflight != null) {
            _captureCurrentAttachment(filePath, inflight);
          }
          return (
            attachment: attachment,
            inflight: inflight,
            pathGeneration: _pathGenerations[filePath],
          );
        }(),
    ]);
  }

  /// The send that took [sent] is done with it without retiring it: files
  /// removed from the tray meanwhile are cleaned up now, as their removal
  /// would have. Nothing is left to release once the snapshot is retired.
  Future<void> releaseSentAttachments(MediaAttachmentOwnershipSnapshot sent) {
    final held = _sending.remove(sent);
    if (held == null) return Future<void>.value();
    final cleanups = <Future<void>>[];
    for (final filePath in held) {
      if (!_removedWhileSent.contains(filePath) || _sentHolds(filePath)) {
        continue;
      }
      _removedWhileSent.remove(filePath);
      if (_currentAttachment(filePath) == null) {
        cleanups.add(cancelUploadsForFile(filePath));
      }
    }
    return Future.wait<void>(cleanups).then<void>((_) {});
  }

  /// Retires only owners captured by [captureAttachmentOwnership].
  Future<void> retireAttachmentOwnership(
    MediaAttachmentOwnershipSnapshot snapshot,
  ) {
    final notifier = _ref.read(attachedFilesProvider.notifier);
    final cleanups = <Future<void>>[];
    final retiredPaths = <String>{};
    _sending.remove(snapshot);

    for (final owner in snapshot._attachments) {
      final latestInflightAttachment = owner.inflight?.attachmentOwner;
      var removed = notifier.removeFileIfIdentical(owner.attachment);
      if (latestInflightAttachment != null &&
          !identical(latestInflightAttachment, owner.attachment)) {
        removed =
            notifier.removeFileIfIdentical(latestInflightAttachment) || removed;
      }
      final removedAttachment = latestInflightAttachment ?? owner.attachment;
      final filePath = owner.attachment.file.path;
      if (!(removed || _removedWhileSent.contains(filePath)) ||
          owner.attachment.isRemote ||
          filePath.startsWith('remote://') ||
          !retiredPaths.add(filePath)) {
        continue;
      }
      // Another send still reads it: its cleanup waits for that one.
      if (_sentHolds(filePath)) {
        _removedWhileSent.add(filePath);
        continue;
      }
      _removedWhileSent.remove(filePath);
      cleanups.add(
        _retireCapturedAttachment(
          filePath: filePath,
          owner: owner,
          removedAttachment: removedAttachment,
        ),
      );
    }

    if (cleanups.isEmpty) return Future<void>.value();
    return Future.wait<void>(cleanups).then<void>((_) {});
  }

  Future<void> _retireCapturedAttachment({
    required String filePath,
    required _MediaAttachmentOwnership owner,
    required FileUploadState removedAttachment,
  }) async {
    var inflight = owner.inflight;
    var generation = owner.pathGeneration;
    final active = _inflight[filePath];

    // An upload can begin after the auth-boundary snapshot but before cleanup.
    // It still belongs to the old attachment only when it captured that exact
    // state object.
    if (inflight == null &&
        active != null &&
        identical(active.attachmentOwner, removedAttachment)) {
      inflight = active;
      generation = active.generation;
    }

    if (inflight != null &&
        identical(_inflight[filePath], inflight) &&
        _pathGenerations[filePath] == generation) {
      _inflight.remove(filePath);
      final hasReplacementAttachment = _currentAttachment(filePath) != null;
      final replacementFence = hasReplacementAttachment
          ? ++_nextGeneration
          : null;
      if (replacementFence != null) {
        // Prevent the old cancel handler from unlinking bytes now referenced by
        // a replacement state object at the same pathname.
        _pathGenerations[filePath] = replacementFence;
      }
      final queueOwnedCleanup = await inflight.cancel();
      if (!queueOwnedCleanup && !hasReplacementAttachment) {
        await _cleanupAttachmentForGeneration(
          targetPath: filePath,
          ownershipPath: filePath,
          inflight: inflight,
          fencePathIdentity: true,
        );
      }
      if (replacementFence != null &&
          _pathGenerations[filePath] == replacementFence &&
          !_inflight.containsKey(filePath)) {
        _pathGenerations.remove(filePath);
      }
      _tryPrunePathGeneration(filePath, inflight);
      return;
    }

    // A replacement operation/generation owns this pathname now. Preserve it.
    final currentGeneration = _pathGenerations[filePath];
    if (_currentAttachment(filePath) != null ||
        _inflight.containsKey(filePath) ||
        (generation != null &&
            currentGeneration != null &&
            currentGeneration != generation)) {
      return;
    }
    await cancelUploadsForFile(filePath);
  }

  /// Uploads [filePath] to the server, driving [attachedFilesProvider] progress
  /// in place. Behavior is identical to the legacy
  /// `task_worker._performUploadMediaInner`: image conversion for unsupported
  /// formats, instant-display byte pre-cache, share-staging cleanup on terminal
  /// status, and `userFilesProvider` sync on completion.
  Future<void> upload({
    required String filePath,
    required String fileName,
    int? fileSize,
    String? mimeType,
    String? checksum,
  }) {
    return _startUpload(
      filePath: filePath,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      checksum: checksum,
    ).inflight.terminalFuture;
  }

  /// Takes durable ownership of an upload without waiting for its terminal
  /// network result.
  ///
  /// The returned future completes only after local/direct preparation has
  /// finished or the OpenWebUI queue row and its lifecycle listener have been
  /// installed. Terminal upload work continues in the background. Preparation
  /// failures update attachment state but retain app-owned staging so the
  /// visible failed attachment remains readable and explicitly retryable.
  Future<void> enqueueUpload({
    required String filePath,
    required String fileName,
    int? fileSize,
    String? mimeType,
    String? checksum,
    LocalAttachment? publishAttachment,
  }) async {
    await _enqueueUploadOwned(
      filePath: filePath,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      checksum: checksum,
      publishAttachment: publishAttachment,
    );
  }

  /// Takes crash-safe ownership for one item in a durable native share.
  ///
  /// Its receipt remains in Drift through terminal upload cleanup and is
  /// released only after the native exact-ID acknowledgement succeeds.
  Future<NativeShareUploadAcceptance> enqueueNativeShareUpload({
    required String filePath,
    required String fileName,
    required NativeShareUploadIdentity identity,
    int? fileSize,
    String? mimeType,
    String? checksum,
    LocalAttachment? publishAttachment,
  }) async {
    final inflight = await _enqueueUploadOwned(
      filePath: filePath,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      checksum: checksum,
      publishAttachment: publishAttachment,
      nativeShareIdentity: identity,
    );
    final receiptKey = inflight.nativeReceiptKey;
    if (receiptKey == null) {
      throw StateError('Native share upload was accepted without a receipt.');
    }
    return NativeShareUploadAcceptance(
      receiptKey: receiptKey,
      providedPathOwned: inflight.providedPathOwned,
    );
  }

  /// Releases receipts after native storage has irreversibly removed the
  /// corresponding payload. A failed release deliberately leaves held rows.
  Future<void> releaseNativeShareReceipts(Iterable<String> receiptKeys) async {
    final uploader = _ref.read(attachmentUploadQueueProvider);
    if (uploader == null) {
      throw StateError('Attachment upload queue is unavailable.');
    }
    await uploader.ready;
    await uploader.releaseDurableReceipts(receiptKeys);
    for (final key in receiptKeys) {
      _nativeReceiptComposerPaths.remove(key);
    }
  }

  /// Garbage-collects receipts stranded by a process death between the native
  /// exact-ID acknowledgement and [releaseNativeShareReceipts].
  ///
  /// Such receipts live only as terminal `receiptHeld` rows: the process-local
  /// key registry died with the old process, so nothing will ever release them
  /// explicitly. Releasing is safe only once native storage authoritatively
  /// reports no pending payloads — a receipt for a payload that IS still
  /// pending natively is exactly the dedupe fence receipts exist to provide.
  ///
  /// [confirmNoPendingNativePayloads] is evaluated after the candidate
  /// snapshot is taken. A payload that arrives afterwards creates its receipts
  /// outside the snapshot (native payload ids are unique per share event), so
  /// the confirmation ordering guarantees a live receipt is never released.
  /// Returns the number of receipts released.
  Future<int> releaseOrphanedNativeShareReceipts({
    required Future<bool> Function() confirmNoPendingNativePayloads,
  }) async {
    final uploader = _ref.read(attachmentUploadQueueProvider);
    if (uploader == null) return 0;
    await uploader.ready;
    final candidates = <String>{
      for (final item in uploader.queue)
        if (item.receiptHeld &&
            item.durableKey != null &&
            item.status.isTerminal)
          item.durableKey!,
    };
    if (candidates.isEmpty) return 0;
    if (!await confirmNoPendingNativePayloads()) return 0;
    await releaseNativeShareReceipts(candidates);
    return candidates.length;
  }

  Future<UploadAttempt> _enqueueUploadOwned({
    required String filePath,
    required String fileName,
    required int? fileSize,
    required String? mimeType,
    required String? checksum,
    required LocalAttachment? publishAttachment,
    NativeShareUploadIdentity? nativeShareIdentity,
  }) {
    var attachmentPublished = false;

    void publishAttachmentOnce(UploadAttempt inflight) {
      final attachment = publishAttachment;
      if (attachment == null || attachmentPublished) return;
      final receiptKey = inflight.nativeReceiptKey;
      if (receiptKey != null) {
        final existingPath = _nativeReceiptComposerPaths[receiptKey];
        if (existingPath != null && _currentAttachment(existingPath) != null) {
          // A prior partial attempt already published this exact native item.
          // Keep the new staging copy rollback-owned by the current batch.
          inflight.markProvidedPathUnowned();
          return;
        }
        if (existingPath != null) {
          _nativeReceiptComposerPaths.remove(receiptKey);
        }
      }
      _ref.read(attachedFilesProvider.notifier).addFiles([attachment]);
      attachmentPublished = true;
      _captureCurrentAttachment(filePath, inflight);
      if (receiptKey != null) {
        _nativeReceiptComposerPaths[receiptKey] = filePath;
      }
    }

    final start = _startUpload(
      filePath: filePath,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      checksum: checksum,
      nativeShareIdentity: nativeShareIdentity,
      onLocalOwnershipAcquired: publishAttachmentOnce,
      onQueueOwnershipAcquired: publishAttachmentOnce,
    );
    final inflight = start.inflight;
    if (start.started) {
      unawaited(
        inflight.terminalFuture.then<void>(
          (_) {},
          onError: (Object error, StackTrace stackTrace) {
            if (inflight.ownershipAccepted) {
              DebugLogger.error(
                'detached-upload-failed',
                scope: 'media/upload',
                error: error,
                stackTrace: stackTrace,
                data: {'fileName': fileName},
              );
            }
          },
        ),
      );
    }
    return () async {
      try {
        await inflight.waitUntilAccepted();
      } catch (error, stackTrace) {
        // Acceptance is the public ownership boundary. A preparation failure
        // must undo a publication before that failure reaches the caller; a
        // separate terminal listener has no ordering guarantee relative to
        // the acceptance future.
        if (attachmentPublished && !inflight.ownershipAccepted) {
          // `_runUploadOwned` settles (and removes itself from `_inflight`)
          // before its error reaches this acceptance waiter. Inspect the exact
          // published state object instead of requiring an active operation;
          // otherwise a successfully-installed failed state looks unowned and
          // is immediately removed again.
          final current = _currentAttachment(filePath);
          final ownsCurrent =
              current != null && identical(current, inflight.attachmentOwner);
          if (error is MediaUploadCancelledException ||
              (ownsCurrent && current.status != FileUploadStatus.failed)) {
            _removeAttachmentIfOwned(filePath, inflight);
          }
        }
        Error.throwWithStackTrace(error, stackTrace);
      }
      return inflight;
    }();
  }

  _UploadStart _startUpload({
    required String filePath,
    required String fileName,
    required int? fileSize,
    required String? mimeType,
    required String? checksum,
    NativeShareUploadIdentity? nativeShareIdentity,
    void Function(UploadAttempt)? onLocalOwnershipAcquired,
    void Function(UploadAttempt)? onQueueOwnershipAcquired,
    FileUploadState? attachment,
  }) {
    final existing = _inflight[filePath];
    if (existing != null && existing.isJoinable) {
      _failJoinedAttachmentWhenSettled(filePath, existing);
      return (inflight: existing, started: false);
    }

    final generation = ++_nextGeneration;
    _pathGenerations[filePath] = generation;
    final inflight = UploadAttempt(generation: generation);
    _inflight[filePath] = inflight;
    if (attachment != null) {
      inflight
        ..captureAttachment(attachment)
        ..attachedFor = attachment.attachedFor;
    } else {
      _captureCurrentAttachment(filePath, inflight);
    }
    final terminal = _runUploadOwned(
      filePath: filePath,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      checksum: checksum,
      nativeShareIdentity: nativeShareIdentity,
      onLocalOwnershipAcquired: onLocalOwnershipAcquired,
      onQueueOwnershipAcquired: onQueueOwnershipAcquired,
      inflight: inflight,
    );
    inflight.bindTerminal(terminal);
    return (inflight: inflight, started: true);
  }

  Future<void> _runUploadOwned({
    required String filePath,
    required String fileName,
    required int? fileSize,
    required String? mimeType,
    required String? checksum,
    required NativeShareUploadIdentity? nativeShareIdentity,
    void Function(UploadAttempt)? onLocalOwnershipAcquired,
    void Function(UploadAttempt)? onQueueOwnershipAcquired,
    required UploadAttempt inflight,
  }) async {
    try {
      await _uploadInner(
        filePath: filePath,
        fileName: fileName,
        fileSize: fileSize,
        mimeType: mimeType,
        checksum: checksum,
        nativeShareIdentity: nativeShareIdentity,
        onLocalOwnershipAcquired: onLocalOwnershipAcquired,
        onQueueOwnershipAcquired: onQueueOwnershipAcquired,
        inflight: inflight,
      );
    } on MediaUploadCancelledException {
      // Explicit removal owns staging cleanup and intentionally does not turn a
      // disappearing composer row into a visible failed attachment.
      rethrow;
    } catch (error) {
      final existing = _ownedAttachment(filePath, inflight);
      if (existing != null && existing.status != FileUploadStatus.completed) {
        _updateAttachmentIfOwned(
          filePath,
          inflight,
          FileUploadState(
            file: existing.file,
            fileName: existing.fileName,
            fileSize: existing.fileSize,
            progress: existing.progress,
            status: FileUploadStatus.failed,
            fileId: existing.fileId,
            error: error.toString(),
            refusal: fileRefusalOf(error),
            isImage: existing.isImage,
            base64DataUrl: existing.base64DataUrl,
          ),
        );
      }
      // Do not delete an app-owned source when preparation failed before a
      // durable queue/local owner accepted it. The composer already references
      // this file and exposes retry/removal UI; deleting it here would turn a
      // recoverable failure (for example a temporarily unavailable queue) into
      // permanent data loss. Terminal queue and explicit removal paths perform
      // cleanup once ownership is settled.
      rethrow;
    } finally {
      inflight.markExecutionSettled();
      if (identical(_inflight[filePath], inflight)) {
        _inflight.remove(filePath);
      }
      _tryPrunePathGeneration(filePath, inflight);
    }
  }

  /// Cancels any in-flight upload for [filePath] and performs the share-staging
  /// cleanup the legacy `task_queue.cancelUploadsForFile` did. Safe to call when
  /// no upload is in flight (still runs the staging cleanup, matching the
  /// legacy "always delete the staged copy" behavior on attachment removal).
  Future<void> cancelUploadsForFile(String filePath) async {
    var inflight = _inflight.remove(filePath);
    if (inflight == null) {
      inflight = UploadAttempt(generation: ++_nextGeneration)
        ..markExecutionSettled();
      _pathGenerations[filePath] = inflight.generation;
    }
    final queueOwnedCleanup = await inflight.cancel();
    if (!queueOwnedCleanup) {
      final cleaned = await _cleanupAttachmentForGeneration(
        targetPath: filePath,
        ownershipPath: filePath,
        inflight: inflight,
        fencePathIdentity: true,
      );
      final held = _trayHeldRows.remove(filePath);
      if (cleaned && held != null) {
        try {
          await held.queue.acknowledgeTerminal(held.id);
        } catch (error, stackTrace) {
          DebugLogger.error(
            'tray-held-upload-acknowledgement-failed',
            scope: 'media/upload',
            error: error,
            stackTrace: stackTrace,
            data: {'id': held.id},
          );
        }
      }
    }
    _tryPrunePathGeneration(filePath, inflight);
  }

  /// Synchronously removes one composer attachment, then retires every local
  /// owner through the controller's durable-queue and generation fences.
  ///
  /// Keeping the notifier state-only is important: a detached pathname unlink
  /// cannot distinguish this retired attachment from different bytes staged at
  /// the same path by a newer generation.
  Future<void> removeAttachment(String filePath) {
    final isRemote = _ref
        .read(attachedFilesProvider)
        .any(
          (attachment) =>
              attachment.file.path == filePath && attachment.isRemote,
        );
    _ref.read(attachedFilesProvider.notifier).removeFile(filePath);
    if (isRemote || filePath.startsWith('remote://')) {
      return Future<void>.value();
    }
    if (_sentHolds(filePath)) {
      _removedWhileSent.add(filePath);
      return Future<void>.value();
    }
    return cancelUploadsForFile(filePath);
  }

  /// Synchronously clears composer state and asynchronously retires all local
  /// attachment owners. Callers may detach the returned cleanup after the
  /// message/navigation ownership transfer that authorized the clear.
  Future<void> clearAttachments() {
    final localPaths = <String>{
      for (final attachment in _ref.read(attachedFilesProvider))
        if (!attachment.isRemote &&
            !attachment.file.path.startsWith('remote://'))
          attachment.file.path,
    };
    _ref.read(attachedFilesProvider.notifier).clearAll();
    final held = localPaths.where(_sentHolds).toSet();
    _removedWhileSent.addAll(held);
    final released = localPaths.difference(held);
    if (released.isEmpty) return Future<void>.value();
    return Future.wait<void>(released.map(cancelUploadsForFile))
        .then<void>((_) {});
  }

  Future<bool> _cleanupAttachmentForGeneration({
    required String targetPath,
    required String ownershipPath,
    required UploadAttempt inflight,
    required bool fencePathIdentity,
  }) async {
    inflight.beginCleanup();
    try {
      final barrier = _ref.read(mediaUploadCleanupBarrierProvider);
      final cleanup = _ref.read(terminalAttachmentCleanupProvider);
      return await cleanup(
        targetPath,
        beforeDeleteAdmission: () async {
          if (fencePathIdentity) await barrier(targetPath);
        },
        canDelete: () {
          if (!fencePathIdentity) return true;
          return inflight.canDeleteSource(
            _pathGenerations[ownershipPath],
            _inflight[ownershipPath],
          );
        },
      );
    } finally {
      inflight.endCleanup();
      _tryPrunePathGeneration(ownershipPath, inflight);
    }
  }

  void _tryPrunePathGeneration(String filePath, UploadAttempt inflight) {
    if (!inflight.executionSettled ||
        inflight.cleanupInProgress ||
        _inflight.containsKey(filePath) ||
        _pathGenerations[filePath] != inflight.generation) {
      return;
    }
    _pathGenerations.remove(filePath);
  }

  bool _isLatestGeneration(String filePath, UploadAttempt inflight) =>
      _pathGenerations[filePath] == inflight.generation;

  bool _isOperationActive(String filePath, UploadAttempt inflight) =>
      inflight.canPublish(_pathGenerations[filePath], _inflight[filePath]);

  void _throwIfOperationNotActive(String filePath, UploadAttempt inflight) {
    if (!_isOperationActive(filePath, inflight)) {
      throw const MediaUploadCancelledException();
    }
  }

  /// The composer's attachment at [filePath].
  FileUploadState? _trayAttachment(String filePath) => _ref
      .read(attachedFilesProvider)
      .where((attachment) => attachment.file.path == filePath)
      .firstOrNull;

  /// Whether a draft queued behind a response holds exactly [attachment]. Its
  /// file left the composer but keeps uploading, and keeps reporting into the
  /// state object it captured wherever that now lives.
  bool _heldByQueuedDraft(FileUploadState attachment) => _ref
      .read(queuedDraftAttachmentsProvider)
      .any((held) => identical(held.upload, attachment));

  /// Whatever holds [filePath], in the tray or a queued draft. Only for asking
  /// whether the pathname is still referenced; an upload resolves its own
  /// attachment by the state it captured, never by this.
  FileUploadState? _currentAttachment(String filePath) =>
      _trayAttachment(filePath) ??
      _ref
          .read(queuedDraftAttachmentsProvider)
          .where((held) => held.upload.file.path == filePath)
          .map((held) => held.upload)
          .firstOrNull;

  /// Cancels uploads whose queued attachment was removed from its draft, or
  /// sent with it. Anything that keeps the pathname (a progress update replaces
  /// the state of the same attachment) is left running.
  void _retireReleasedQueuedAttachments(
    List<QueuedDraftAttachment>? previous,
    List<QueuedDraftAttachment> next,
  ) {
    for (final held in previous ?? const <QueuedDraftAttachment>[]) {
      final released = held.upload;
      final path = released.file.path;
      if (released.isRemote ||
          path.startsWith('remote://') ||
          next.any((entry) => entry.upload.file.path == path) ||
          _currentAttachment(path) != null) {
        continue;
      }
      if (_sentHolds(path)) {
        _removedWhileSent.add(path);
        continue;
      }
      unawaited(
        cancelUploadsForFile(path)
            .catchError((Object error, StackTrace stackTrace) {
              DebugLogger.error(
                'queued-attachment-release-failed',
                scope: 'media/upload',
                error: error,
                stackTrace: stackTrace,
                data: {'fileName': released.fileName},
              );
            }),
      );
    }
  }

  /// An upload captures the composer's state when it starts. A file held by a
  /// queued draft is never captured by pathname: another queue, or another
  /// account, may hold a different file at the same path.
  void _captureCurrentAttachment(String filePath, UploadAttempt inflight) {
    // Once the captured file left the tray for a draft, a tray file at the same
    // pathname is another holder's and must not take over the upload.
    final owner = inflight.attachmentOwner;
    if (owner != null && (_heldByQueuedDraft(owner) || _inTray(owner))) return;
    // Of several at one pathname, the one attached last has no upload yet.
    final attachment =
        _waitingInTray(filePath).lastOrNull ?? _trayAttachment(filePath);
    if (attachment != null) inflight.captureAttachment(attachment);
  }

  bool _inTray(FileUploadState attachment) => _ref
      .read(attachedFilesProvider)
      .any((entry) => identical(entry, attachment));

  /// The composer's attachments at [filePath] whose upload is not over.
  Iterable<FileUploadState> _waitingInTray(String filePath) => _ref
      .read(attachedFilesProvider)
      .where(
        (entry) =>
            entry.file.path == filePath &&
            !entry.isRemote &&
            (entry.status == FileUploadStatus.pending ||
                entry.status == FileUploadStatus.uploading),
      );

  /// A file that joins another one's upload shares its execution. It takes its
  /// result only where both go to the same place ([FileUploadState.follows]).
  /// When that upload settles, a joined file that is still unfinished fails
  /// instead of waiting forever, so it can be retried as an upload of its own
  /// once the pathname is free.
  void _failJoinedAttachmentWhenSettled(
    String filePath,
    UploadAttempt inflight,
  ) {
    final owner = inflight.attachmentOwner;
    final joined = _waitingInTray(filePath).lastOrNull;
    if (joined == null || owner == null || identical(joined, owner)) return;
    // Asked now, for the chat and the model it is attached in; the answer can
    // take a while, and nothing asked later may stand in for it.
    Future<void>? settlingPlace;
    try {
      final asked = chatTurnModel(_ref, _ref.read(activeConversationProvider));
      if (asked is Future<Model?>) {
        settlingPlace = asked.then<void>(
          (model) => joined.attachedFor ??= attachedForNow(_ref.read, model),
          onError: (Object _) {},
        );
      } else {
        joined.attachedFor ??= attachedForNow(_ref.read, asked);
      }
    } catch (_) {
      // Not known: it is not tried again, only taken off.
    }

    void fail() {
      try {
        final failed = FileUploadState(
          file: joined.file,
          fileName: joined.fileName,
          fileSize: joined.fileSize,
          progress: joined.progress,
          status: FileUploadStatus.failed,
          fileId: joined.fileId,
          error: _joinedUploadError,
          isImage: joined.isImage,
          base64DataUrl: joined.base64DataUrl,
          attachedFor: joined.attachedFor,
        );
        if (_heldByQueuedDraft(joined)) {
          _ref
              .read(queuedDraftAttachmentsProvider.notifier)
              .replaceUpload(joined, failed);
        } else if (_inTray(joined)) {
          _ref
              .read(attachedFilesProvider.notifier)
              .updateFileState(filePath, failed, of: joined);
        }
      } catch (error, stackTrace) {
        DebugLogger.error(
          'joined-upload-failure-update-failed',
          scope: 'media/upload',
          error: error,
          stackTrace: stackTrace,
          data: {'fileName': joined.fileName},
        );
      }
    }

    final settling = settlingPlace;
    void failOncePlaced() =>
        settling == null ? fail() : unawaited(settling.then((_) => fail()));
    unawaited(
      inflight.terminalFuture.then<void>(
        (_) => failOncePlaced(),
        onError: (Object _) => failOncePlaced(),
      ),
    );
  }

  /// Tries a file of the tray again that [isRefusedAsTemporary], for the model
  /// chosen now, as it went to none. Only the user asks for it: a switch that
  /// turned by itself, or for another draft, is no word on this file.
  Future<void> retryRefusedAttachment(FileUploadState failed) {
    final filePath = failed.file.path;
    if (!_inTray(failed) ||
        !isRefusedAsTemporary(failed) ||
        !canRetryQueuedUpload(failed, _inflight[filePath])) {
      return Future<void>.value();
    }
    final again = FileUploadState(
      file: failed.file,
      fileName: failed.fileName,
      fileSize: failed.fileSize,
      progress: 0.0,
      status: FileUploadStatus.pending,
      isImage: failed.isImage,
      base64DataUrl: failed.base64DataUrl,
    );
    _ref
        .read(attachedFilesProvider.notifier)
        .updateFileState(filePath, again, of: failed);
    return _startUpload(
      filePath: filePath,
      fileName: failed.fileName,
      fileSize: failed.fileSize,
      mimeType: null,
      checksum: null,
      attachment: again,
    ).inflight.terminalFuture;
  }

  /// Retries the failed upload of a file held by a queued draft as an upload of
  /// its own, reporting into that draft's file. It goes where the file was
  /// attached for, and is refused ([OtherModelFileException]) while its message
  /// would go elsewhere. Does nothing while another upload still runs at the
  /// same pathname; the file stays failed and can be retried once that upload
  /// settles.
  Future<void> retryQueuedAttachment({
    required String queueId,
    required String id,
  }) {
    final held = _ref
        .read(queuedDraftAttachmentsProvider)
        .where((entry) => entry.queueId == queueId && entry.id == id)
        .firstOrNull;
    final failed = held?.upload;
    if (held == null || failed == null || !held.retriesUpload) {
      return Future<void>.value();
    }
    final filePath = failed.file.path;
    if (!canRetryQueuedUpload(failed, _inflight[filePath])) {
      return Future<void>.value();
    }

    // An account still loading when the file was attached is the one in use
    // now: only that account's own queue offers Retry. Settled at the press,
    // before any wait in which another could come.
    final attachedFor = failed.attachedFor!;
    final restarted = FileUploadState(
      file: failed.file,
      fileName: failed.fileName,
      fileSize: failed.fileSize,
      progress: 0.0,
      status: FileUploadStatus.pending,
      isImage: failed.isImage,
      base64DataUrl: failed.base64DataUrl,
      attachedFor: attachedFor.settledBy(
        attachedAtNow(_ref.read, attachedFor.destination),
      ),
    );
    if (!_ref
        .read(queuedDraftAttachmentsProvider.notifier)
        .replaceUpload(failed, restarted)) {
      return Future<void>.value();
    }
    return _startUpload(
      filePath: filePath,
      fileName: failed.fileName,
      fileSize: failed.fileSize,
      mimeType: null,
      checksum: null,
      attachment: restarted,
    ).inflight.terminalFuture;
  }

  FileUploadState? _ownedAttachment(String filePath, UploadAttempt inflight) {
    if (!_isOperationActive(filePath, inflight)) return null;
    final expected = inflight.attachmentOwner;
    if (expected != null && _heldByQueuedDraft(expected)) return expected;
    if (expected != null) return _inTray(expected) ? expected : null;
    final current = _trayAttachment(filePath);
    if (current != null) inflight.captureAttachment(current);
    return current;
  }

  bool _updateAttachmentIfOwned(
    String filePath,
    UploadAttempt inflight,
    FileUploadState newState,
  ) {
    final owned = _ownedAttachment(filePath, inflight);
    if (owned == null) return false;
    newState.attachedFor ??= inflight.attachedFor;
    _throwIfOperationNotActive(filePath, inflight);
    if (newState.status == FileUploadStatus.completed ||
        newState.status == FileUploadStatus.failed) {
      inflight.markNonJoinable();
    }
    if (_heldByQueuedDraft(owned)) {
      _ref
          .read(queuedDraftAttachmentsProvider.notifier)
          .replaceUpload(owned, newState);
    } else {
      _ref
          .read(attachedFilesProvider.notifier)
          .updateFileState(filePath, newState, of: owned);
    }
    inflight.captureAttachment(newState);
    return true;
  }

  void _removeAttachmentIfOwned(String filePath, UploadAttempt inflight) {
    final active = _inflight[filePath];
    if (active != null && !identical(active, inflight)) return;
    final generation = _pathGenerations[filePath];
    if (generation != null && generation != inflight.generation) return;
    final expected = inflight.attachmentOwner;
    if (expected == null) return;
    if (_heldByQueuedDraft(expected)) {
      _ref.read(queuedDraftAttachmentsProvider.notifier).removeUpload(expected);
      return;
    }
    _ref.read(attachedFilesProvider.notifier).removeFileIfIdentical(expected);
  }
}

extension on QueuedAttachmentStatus {
  bool get isTerminal => switch (this) {
    QueuedAttachmentStatus.completed ||
    QueuedAttachmentStatus.failed ||
    QueuedAttachmentStatus.cancelled => true,
    QueuedAttachmentStatus.pending || QueuedAttachmentStatus.uploading => false,
  };
}

bool canRetryQueuedUpload(FileUploadState file, UploadAttempt? running) =>
    file.status == FileUploadStatus.failed &&
    !file.isRemote &&
    running?.isJoinable != true;

/// Tracks an in-flight upload so [MediaUploadCoordinator.cancelUploadsForFile]
/// can stop it.
final class UploadAttempt {
  UploadAttempt({required this.generation});

  final int generation;
  bool _cancelled = false;
  bool _joinable = true;
  bool _cancelHandlerStarted = false;
  Future<void> Function()? _onCancel;
  Future<void>? _cancelHandlerFuture;
  Completer<void>? _cancelHandlerReadiness;
  late final Future<void> terminalFuture;
  final Completer<_UploadAcceptance> _acceptance =
      Completer<_UploadAcceptance>();
  FileUploadState? _attachmentOwner;

  /// Where the file goes, once that is known: a retry begins with it.
  AttachedFor? attachedFor;
  AttachmentUploadQueue? _queueOwner;
  String? _queueItemId;
  String? _nativeReceiptKey;
  bool _providedPathOwned = true;
  bool _ownershipAccepted = false;
  bool _executionSettled = false;
  int _cleanupCount = 0;

  /// A detached attempt may still clean its source, but only the live owner
  /// may publish a result. Reusing the pathname revokes both permissions.
  bool canDeleteSource(int? latest, UploadAttempt? active) =>
      latest == generation && (active == null || identical(active, this));

  bool canPublish(int? latest, UploadAttempt? active) =>
      !_cancelled && latest == generation && identical(active, this);

  bool get isCancelled => _cancelled;
  bool get isJoinable {
    if (_cancelled || !_joinable) return false;
    final queue = _queueOwner;
    final queueItemId = _queueItemId;
    if (queue == null || queueItemId == null) return true;
    final item = queue.queue
        .where((entry) => entry.id == queueItemId)
        .firstOrNull;
    return item != null && !item.status.isTerminal;
  }

  bool get ownershipAccepted => _ownershipAccepted;
  FileUploadState? get attachmentOwner => _attachmentOwner;
  String? get nativeReceiptKey => _nativeReceiptKey;
  bool get providedPathOwned => _providedPathOwned;
  bool get executionSettled => _executionSettled;
  bool get cleanupInProgress => _cleanupCount > 0;

  void bindTerminal(Future<void> terminal) {
    terminalFuture = terminal;
    unawaited(
      terminal.then<void>(
        (_) => markAccepted(),
        onError: (Object error, StackTrace stackTrace) {
          if (!_acceptance.isCompleted) {
            _acceptance.complete((error: error, stackTrace: stackTrace));
          }
        },
      ),
    );
  }

  void captureAttachment(FileUploadState attachment) {
    _attachmentOwner = attachment;
  }

  void bindQueueItem(AttachmentUploadQueue queue, String id) {
    _queueOwner ??= queue;
    _queueItemId ??= id;
    if (!identical(_queueOwner, queue) || _queueItemId != id) {
      throw StateError('An upload cannot join two attachment queue rows.');
    }
  }

  void setNativeReceipt(String receiptKey) {
    _nativeReceiptKey ??= receiptKey;
    if (_nativeReceiptKey != receiptKey) {
      throw StateError('An upload cannot join two native share receipts.');
    }
  }

  void markProvidedPathUnowned() {
    _providedPathOwned = false;
  }

  void markNonJoinable() {
    _joinable = false;
  }

  void markAccepted() {
    _ownershipAccepted = true;
    if (!_acceptance.isCompleted) {
      _acceptance.complete((error: null, stackTrace: null));
    }
  }

  void markExecutionSettled() {
    _executionSettled = true;
  }

  void beginCleanup() {
    _cleanupCount++;
  }

  void endCleanup() {
    assert(_cleanupCount > 0, 'cleanup ownership must be balanced');
    if (_cleanupCount > 0) _cleanupCount--;
  }

  Future<void> waitUntilAccepted() async {
    final result = await _acceptance.future;
    final error = result.error;
    if (error != null) {
      Error.throwWithStackTrace(error, result.stackTrace ?? StackTrace.current);
    }
  }

  Future<void> installCancelHandler(Future<void> Function() handler) async {
    _onCancel = handler;
    final readiness = _cancelHandlerReadiness;
    _cancelHandlerReadiness = null;
    if (readiness != null && !readiness.isCompleted) readiness.complete();
    await _invokeCancelHandlerIfReady();
  }

  void expectCancelHandler() {
    if (_onCancel == null) {
      _cancelHandlerReadiness ??= Completer<void>();
    }
  }

  void resolveCancelHandlerUnavailable() {
    final readiness = _cancelHandlerReadiness;
    _cancelHandlerReadiness = null;
    if (readiness != null && !readiness.isCompleted) readiness.complete();
  }

  /// Stops network work in flight for this upload. Unlike the cancel
  /// handler, it owns no cleanup.
  void Function()? abortRequest;

  Future<bool> cancel() async {
    _cancelled = true;
    _joinable = false;
    abortRequest?.call();
    final readiness = _cancelHandlerReadiness;
    if (_onCancel == null && readiness != null) {
      await readiness.future;
    }
    return _invokeCancelHandlerIfReady();
  }

  Future<bool> _invokeCancelHandlerIfReady() async {
    final handler = _onCancel;
    if (!_cancelled || handler == null) return false;
    if (_cancelHandlerStarted) {
      await (_cancelHandlerFuture ?? Future<void>.value());
      return true;
    }
    _cancelHandlerStarted = true;
    await (_cancelHandlerFuture = Future<void>.sync(handler));
    return true;
  }
}

typedef _UploadStart = ({UploadAttempt inflight, bool started});
typedef _UploadAcceptance = ({Object? error, StackTrace? stackTrace});

final class MediaUploadCancelledException implements Exception {
  const MediaUploadCancelledException();
}
