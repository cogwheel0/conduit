import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show Provider;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:synchronized/synchronized.dart';
import 'package:uuid/uuid.dart';

import '../../features/chat/services/file_attachment_service.dart';

import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_service.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';

import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/model.dart';

import 'package:conduit_core/providers/app_providers.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/services/api_service.dart';

import 'package:conduit_core/services/attachment_upload_queue.dart';

import 'image_attachment_cache_service.dart';

import 'package:conduit_core/services/share_staging_cleanup.dart';

part 'media_upload_controller.g.dart';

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
  });

  final String payloadId;
  final int itemOrdinal;
}

String _nativeShareReceiptKey(NativeShareUploadIdentity identity) {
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

/// Local Direct/Hermes composer state is not a crash-durable native owner.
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

typedef _UploadFileIdentity = ({int fileSize, String checksum});

Future<_UploadFileIdentity> _streamUploadFileIdentity(File file) async {
  final initialType = await FileSystemEntity.type(
    file.path,
    followLinks: false,
  );
  if (initialType != FileSystemEntityType.file) {
    throw FileSystemException('Upload source is not a regular file', file.path);
  }
  final before = await file.stat();
  final checksum = (await sha256.bind(file.openRead()).first).toString();
  final finalType = await FileSystemEntity.type(file.path, followLinks: false);
  final after = await file.stat();
  if (finalType != FileSystemEntityType.file ||
      before.type != after.type ||
      before.size != after.size ||
      before.mode != after.mode ||
      before.modified != after.modified ||
      before.changed != after.changed) {
    throw FileSystemException(
      'Upload source changed while its durable identity was captured',
      file.path,
    );
  }
  return (fileSize: after.size, checksum: checksum);
}

/// Atomically replaces an app-owned staging file with its converted upload
/// bytes while preserving the original durable cleanup path.
///
/// Conversion normally produces a separate system-temp file. Persisting that
/// path would make a restored terminal queue row unable to clean the original
/// native-paste/App-Intent/App-Group source. A sibling copy keeps the final
/// rename on the staging volume, then removes the now-empty conversion temp
/// directory. Non-owned sources are left untouched and use the normal temp
/// path flow.
Future<OwnedStagingConversionReplacementResult>
replaceOwnedStagingFileWithConvertedUpload({
  required String originalPath,
  required String convertedPath,
  StagingFileCopy? copyFile,
  bool Function()? canReplace,
}) async {
  final ownership = await classifyShareStagingPath(originalPath);
  if (canReplace?.call() == false) {
    return OwnedStagingConversionReplacementResult.failed;
  }
  switch (ownership) {
    case ShareStagingPathOwnership.notOwned:
      return OwnedStagingConversionReplacementResult.notOwned;
    case ShareStagingPathOwnership.indeterminate:
      return OwnedStagingConversionReplacementResult.failed;
    case ShareStagingPathOwnership.owned:
      break;
  }

  final converted = await resolveConvertedUploadFile(convertedPath);
  if (canReplace?.call() == false) {
    return OwnedStagingConversionReplacementResult.failed;
  }
  if (converted == null) {
    DebugLogger.warning(
      'owned-staging-conversion-path-rejected',
      scope: 'media/upload',
      data: {'fileName': path.basename(convertedPath)},
    );
    return OwnedStagingConversionReplacementResult.failed;
  }

  final original = File(originalPath);
  final replacement = File('$originalPath.${const Uuid().v4()}.replacement');
  try {
    if (copyFile != null) {
      await copyFile(converted, replacement.path);
    } else {
      await converted.copy(replacement.path);
    }
    if (canReplace?.call() == false) {
      if (await replacement.exists()) await replacement.delete();
      return OwnedStagingConversionReplacementResult.failed;
    }
    // The final operation-identity admission and pathname replacement must be
    // one synchronous turn. Awaiting an async rename here lets a newer upload
    // re-stage [originalPath] after admission and then be overwritten by this
    // retired conversion.
    replacement.renameSync(original.path);
  } catch (error, stackTrace) {
    try {
      if (await replacement.exists()) await replacement.delete();
    } catch (_) {}
    DebugLogger.error(
      'owned-staging-conversion-replacement-failed',
      scope: 'media/upload',
      error: error,
      stackTrace: stackTrace,
      data: {'fileName': original.uri.pathSegments.last},
    );
    return OwnedStagingConversionReplacementResult.failed;
  }

  // [converted] was validated above as the exact regular conversion artifact.
  // Delete only that file and then its now-empty parent; never recursively
  // remove a caller-derived directory.
  try {
    await converted.delete();
    await converted.parent.delete();
  } catch (error) {
    DebugLogger.warning(
      'owned-staging-conversion-temp-cleanup-deferred',
      scope: 'media/upload',
      data: {
        'fileName': original.uri.pathSegments.last,
        'error': error.toString(),
      },
    );
  }
  return OwnedStagingConversionReplacementResult.replaced;
}

/// Encoding seam used to prove oversized files are rejected before base64
/// allocation. Production keeps the existing compatibility conversion path.
final directImageDataUrlEncoderProvider = Provider<DirectImageDataUrlEncoder>(
  (ref) => convertImageFileToDataUrl,
);

final imageUploadConverterProvider = Provider<ImageUploadConverter>(
  (ref) => convertImageForUpload,
);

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
    maxDecodedBytes: maxDecodedImageBytes - otherImageBytes,
  );
  if (otherImageBytes + decodedBytes > maxDecodedImageBytes) {
    throw DirectChatInputException(
      maxDecodedImageBytes == kDirectMaxDecodedImageBytes
          ? 'Direct chat images must be 20 MB or less in total.'
          : 'Direct chat images exceed the decoded byte limit.',
    );
  }
  return decodedBytes;
}

/// Shared media-upload controller (CDT-RFC-001 §7.2, Group 2 of the task_queue
/// retirement).
///
/// Media uploads are a FOLD-OUT, NOT an outbox op — the outbox never carries
/// `uploadMedia` (matches the migrator `droppedUpload` drop + design §7.2). This
/// controller owns the upload pipeline that used to live in
/// `task_worker._performUploadMediaInner` (+ `_shouldConvertImage` /
/// `_convertImageForUpload` + the `attachedFilesProvider` progress wiring),
/// driving an [AttachmentUploadQueue] and mutating [attachedFilesProvider] in
/// place exactly as before.
///
/// Cancellation: the legacy queue tracked a per-file `OutboundTask` it could
/// flip to cancelled and clean up share-staging for. Here the controller tracks
/// the in-flight upload per source [filePath] so [cancelUploadsForFile] can stop
/// it and perform the same `deleteShareStagingFile` cleanup the legacy queue did.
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
  _InflightUpload? inflight,
  int? pathGeneration,
});

class MediaUploadController {
  MediaUploadController(this._ref) {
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
  final Map<String, _InflightUpload> _inflight = <String, _InflightUpload>{};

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
            (item.status == QueuedAttachmentStatus.completed ||
                item.status == QueuedAttachmentStatus.failed ||
                item.status == QueuedAttachmentStatus.cancelled))
          item.durableKey!,
    };
    if (candidates.isEmpty) return 0;
    if (!await confirmNoPendingNativePayloads()) return 0;
    await releaseNativeShareReceipts(candidates);
    return candidates.length;
  }

  Future<_InflightUpload> _enqueueUploadOwned({
    required String filePath,
    required String fileName,
    required int? fileSize,
    required String? mimeType,
    required String? checksum,
    required LocalAttachment? publishAttachment,
    NativeShareUploadIdentity? nativeShareIdentity,
  }) {
    var attachmentPublished = false;

    void publishAttachmentOnce(_InflightUpload inflight) {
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
    void Function(_InflightUpload)? onLocalOwnershipAcquired,
    void Function(_InflightUpload)? onQueueOwnershipAcquired,
    FileUploadState? attachment,
  }) {
    final existing = _inflight[filePath];
    if (existing != null && existing.isJoinable) {
      _failJoinedAttachmentWhenSettled(filePath, existing);
      return (inflight: existing, started: false);
    }

    final generation = ++_nextGeneration;
    _pathGenerations[filePath] = generation;
    final inflight = _InflightUpload(generation: generation);
    _inflight[filePath] = inflight;
    if (attachment != null) {
      inflight.captureAttachment(attachment);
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
    void Function(_InflightUpload)? onLocalOwnershipAcquired,
    void Function(_InflightUpload)? onQueueOwnershipAcquired,
    required _InflightUpload inflight,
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
      inflight = _InflightUpload(generation: ++_nextGeneration)
        ..markExecutionSettled();
      _pathGenerations[filePath] = inflight.generation;
    }
    var queueOwnedCleanup = false;
    queueOwnedCleanup = await inflight.cancel();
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
    required _InflightUpload inflight,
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
          return _pathGenerations[ownershipPath] == inflight.generation &&
              (_inflight[ownershipPath] == null ||
                  identical(_inflight[ownershipPath], inflight));
        },
      );
    } finally {
      inflight.endCleanup();
      _tryPrunePathGeneration(ownershipPath, inflight);
    }
  }

  void _tryPrunePathGeneration(String filePath, _InflightUpload inflight) {
    if (!inflight.executionSettled ||
        inflight.cleanupInProgress ||
        _inflight.containsKey(filePath) ||
        _pathGenerations[filePath] != inflight.generation) {
      return;
    }
    _pathGenerations.remove(filePath);
  }

  bool _isLatestGeneration(String filePath, _InflightUpload inflight) =>
      _pathGenerations[filePath] == inflight.generation;

  bool _isOperationActive(String filePath, _InflightUpload inflight) =>
      !inflight.isCancelled &&
      _isLatestGeneration(filePath, inflight) &&
      identical(_inflight[filePath], inflight);

  void _throwIfOperationNotActive(String filePath, _InflightUpload inflight) {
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
        cancelUploadsForFile(path).catchError((
          Object error,
          StackTrace stackTrace,
        ) {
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
  void _captureCurrentAttachment(String filePath, _InflightUpload inflight) {
    // Once the captured file left the tray for a draft, a tray file at the same
    // pathname is another holder's and must not take over the upload.
    final owner = inflight.attachmentOwner;
    if (owner != null && _heldByQueuedDraft(owner)) return;
    final attachment = _trayAttachment(filePath);
    if (attachment != null) inflight.captureAttachment(attachment);
  }

  /// A file that joins an upload another holder captured shares its execution
  /// but not its result: progress and the server file id belong to the state
  /// that upload captured. When that upload settles, a joined file that is
  /// still unfinished fails instead of waiting forever, so it can be retried as
  /// an upload of its own once the pathname is free.
  void _failJoinedAttachmentWhenSettled(
    String filePath,
    _InflightUpload inflight,
  ) {
    final joined = _trayAttachment(filePath);
    final owner = inflight.attachmentOwner;
    if (joined == null ||
        owner == null ||
        identical(joined, owner) ||
        joined.isRemote ||
        (joined.status != FileUploadStatus.pending &&
            joined.status != FileUploadStatus.uploading)) {
      return;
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
        );
        if (_heldByQueuedDraft(joined)) {
          _ref
              .read(queuedDraftAttachmentsProvider.notifier)
              .replaceUpload(joined, failed);
        } else if (_ref
            .read(attachedFilesProvider)
            .any((entry) => identical(entry, joined))) {
          _ref
              .read(attachedFilesProvider.notifier)
              .updateFileState(filePath, failed);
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

    unawaited(
      inflight.terminalFuture.then<void>(
        (_) => fail(),
        onError: (Object _) => fail(),
      ),
    );
  }

  /// Retries the failed upload of a file held by a queued draft as an upload of
  /// its own, reporting into that draft's file. Does nothing while another
  /// upload still runs at the same pathname; the file stays failed and can be
  /// retried once that upload settles.
  Future<void> retryQueuedAttachment({
    required String queueId,
    required String id,
  }) {
    final held = _ref
        .read(queuedDraftAttachmentsProvider)
        .where((entry) => entry.queueId == queueId && entry.id == id)
        .firstOrNull;
    final failed = held?.upload;
    if (failed == null ||
        failed.status != FileUploadStatus.failed ||
        failed.isRemote ||
        failed.file.path.startsWith('remote://')) {
      return Future<void>.value();
    }
    final filePath = failed.file.path;
    final running = _inflight[filePath];
    if (running != null && running.isJoinable) return Future<void>.value();

    final restarted = FileUploadState(
      file: failed.file,
      fileName: failed.fileName,
      fileSize: failed.fileSize,
      progress: 0.0,
      status: FileUploadStatus.pending,
      isImage: failed.isImage,
      base64DataUrl: failed.base64DataUrl,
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

  FileUploadState? _ownedAttachment(String filePath, _InflightUpload inflight) {
    if (!_isOperationActive(filePath, inflight)) return null;
    final expected = inflight.attachmentOwner;
    if (expected != null && _heldByQueuedDraft(expected)) return expected;
    final current = _trayAttachment(filePath);
    if (current == null ||
        (expected != null && !identical(current, expected))) {
      return null;
    }
    if (expected == null) inflight.captureAttachment(current);
    return current;
  }

  bool _updateAttachmentIfOwned(
    String filePath,
    _InflightUpload inflight,
    FileUploadState newState,
  ) {
    final owned = _ownedAttachment(filePath, inflight);
    if (owned == null) return false;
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
          .updateFileState(filePath, newState);
    }
    inflight.captureAttachment(newState);
    return true;
  }

  void _removeAttachmentIfOwned(String filePath, _InflightUpload inflight) {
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
    final current = _trayAttachment(filePath);
    if (current == null || !identical(current, expected)) return;
    _ref.read(attachedFilesProvider.notifier).removeFile(filePath);
  }

  Future<void> _uploadInner({
    required String filePath,
    required String fileName,
    required int? fileSize,
    required String? mimeType,
    required String? checksum,
    required NativeShareUploadIdentity? nativeShareIdentity,
    void Function(_InflightUpload)? onLocalOwnershipAcquired,
    void Function(_InflightUpload)? onQueueOwnershipAcquired,
    required _InflightUpload inflight,
  }) async {
    _throwIfOperationNotActive(filePath, inflight);
    final lowerName = fileName.toLowerCase();
    final bool isImage = allSupportedImageFormats.any(lowerName.endsWith);

    final selectedModel = _ref.read(selectedModelProvider);
    if (nativeShareIdentity != null &&
        selectedModel != null &&
        (isHermesModel(selectedModel) ||
            isLibreChatModel(selectedModel) ||
            hasReservedDirectIdentity(selectedModel))) {
      // Direct/Hermes attachment data currently lives only in composer memory.
      // A native exact-ID acknowledgement would therefore lose the recovery
      // oracle on process death. Fail before publication and leave the native
      // payload/source retryable until a server-backed model is selected.
      throw const NativeShareDurableOwnershipUnavailable();
    }
    if (selectedModel != null && isHermesModel(selectedModel)) {
      // An Open WebUI (or any other server's) chat is pushed with its
      // messages' files: refused before anything of the file is read.
      _throwIfHermesFilesRefusedHere();
      await _localAttachmentPreparationLock.synchronized(() async {
        _throwIfOperationNotActive(filePath, inflight);
        _throwIfHermesFilesRefusedHere();
        // A local attachment must never fall through to a different backend
        // after a model switch: it may contain private bytes intended only for
        // the selected Hermes connection.
        final currentModel = _ref.read(selectedModelProvider);
        if (currentModel == null || !isHermesModel(currentModel)) {
          throw const HermesChatInputException(
            'The selected backend changed while preparing this attachment.',
          );
        }
        onLocalOwnershipAcquired?.call(inflight);
        _captureCurrentAttachment(filePath, inflight);
        _throwIfOperationNotActive(filePath, inflight);
        await _prepareHermesAttachment(
          filePath: filePath,
          fileName: fileName,
          isImage: isImage,
          inflight: inflight,
        );
        _throwIfOperationNotActive(filePath, inflight);
        inflight.markAccepted();
      });
      _throwIfOperationNotActive(filePath, inflight);
      return;
    }
    if (selectedModel != null && isLibreChatModel(selectedModel)) {
      // The LibreChat account the file was attached under: it goes to that
      // account's server or nowhere.
      final accountId = _ref.read(activeLibreChatAccountProvider)?.id;
      await _localAttachmentPreparationLock.synchronized(() async {
        _throwIfOperationNotActive(filePath, inflight);
        // The file goes to the LibreChat server the selected model belongs
        // to; a model or account switch while it waited must not send it
        // elsewhere.
        final currentModel = _ref.read(selectedModelProvider);
        if (currentModel == null || !isLibreChatModel(currentModel)) {
          throw const LibreChatApiException(
            message: 'The selected model changed while preparing this file.',
          );
        }
        _throwIfLibreChatAccountChanged(accountId);
        onLocalOwnershipAcquired?.call(inflight);
        _captureCurrentAttachment(filePath, inflight);
        _throwIfOperationNotActive(filePath, inflight);
        await _uploadLibreChatAttachment(
          filePath: filePath,
          fileName: fileName,
          mimeType: mimeType,
          isImage: isImage,
          model: currentModel,
          accountId: accountId,
          inflight: inflight,
        );
        _throwIfOperationNotActive(filePath, inflight);
        inflight.markAccepted();
      });
      _throwIfOperationNotActive(filePath, inflight);
      return;
    }
    if (selectedModel != null && hasReservedDirectIdentity(selectedModel)) {
      final preparedDirect = await _localAttachmentPreparationLock.synchronized(
        () async {
          _throwIfOperationNotActive(filePath, inflight);
          // Waiting for an earlier image can outlive a model switch. Resolve
          // the route only after this upload owns the preparation lock so a
          // queued item cannot write a direct data URL into an OpenWebUI send.
          final currentModel = _ref.read(selectedModelProvider);
          if (currentModel == null ||
              !hasReservedDirectIdentity(currentModel)) {
            return false;
          }
          final directBinding = _ref
              .read(directModelRegistryProvider)
              .resolve(currentModel);
          if (directBinding == null) {
            throw const DirectChatInputException(
              'The selected direct model is no longer available.',
            );
          }
          onLocalOwnershipAcquired?.call(inflight);
          _captureCurrentAttachment(filePath, inflight);
          _throwIfOperationNotActive(filePath, inflight);
          await _prepareDirectAttachment(
            filePath: filePath,
            fileName: fileName,
            isImage: isImage,
            selectedModelSupportsImages: currentModel.isMultimodal == true,
            selectedModelSupportsOpenRouterPdf:
                currentModel.capabilities?['pdf_input'] == true,
            maxImages: effectiveDirectMaxImagesPerRequest(
              adapterKey: directBinding.adapterKey,
              configured: _ref.read(directMaxImagesPerRequestProvider),
            ),
            inflight: inflight,
          );
          _throwIfOperationNotActive(filePath, inflight);
          inflight.markAccepted();
          return true;
        },
      );
      _throwIfOperationNotActive(filePath, inflight);
      if (preparedDirect) return;
    }

    // Upload all files (including images) to the server — mirrors OpenWebUI:
    // images go to /api/v1/files/ and the server resolves them when sending to
    // the LLM. The queue is owned by attachmentUploadQueueProvider (one
    // fully-initialized instance per active server); awaiting `.future` avoids
    // the enqueue-before-load race and gives a queue already wired to the
    // active server's API + Drift table.
    final uploader = _ref.read(attachmentUploadQueueProvider);
    if (uploader == null) {
      throw Exception('API not available');
    }
    // Capture the OpenWebUI owner when this upload commits to the server path,
    // not when it later reaches a terminal queue snapshot. An account switch
    // during upload must never place the old response bytes in the new owner's
    // image cache. Local/direct routes intentionally do not initialize the API.
    final uploadApi = _ref.read(apiServiceProvider);
    final imageCacheScope = ImageAttachmentCacheScope(
      api: uploadApi,
      authSessionEpoch: _ref.read(openWebUiAuthSessionEpochProvider),
    );
    final fileCacheOwnership = uploadApi == null
        ? null
        : captureOpenWebUiCacheOwnership(
            _ref,
            api: uploadApi,
            requireAuthenticated: false,
          );
    // Wait for the queue's initial Drift load before enqueueing. `ready` is
    // owned by the queue instance, so awaiting it cannot hang if the owning
    // provider rebuilds on a server switch (unlike a FutureProvider.future).
    await uploader.ready;
    _throwIfOperationNotActive(filePath, inflight);

    // For images: convert unsupported formats to JPEG for compatibility.
    String uploadPath = filePath;
    String uploadFileName = fileName;
    String? uploadMimeType = mimeType;
    String? convertedTempPath;
    final pickedConversion = isImage && await _isPickedConversion(filePath);
    _throwIfOperationNotActive(filePath, inflight);
    if (isImage && !pickedConversion) {
      if (convertsImageForUpload(lowerName, fileSize ?? 0)) {
        var convertedPath = await _ref.read(imageUploadConverterProvider)(
          filePath,
        );
        if (!_isOperationActive(filePath, inflight)) {
          if (convertedPath != null) {
            await cleanupTerminalAttachmentFile(convertedPath);
          }
          throw const MediaUploadCancelledException();
        }
        if (convertedPath != null &&
            !await _keepsConversion(fileName, filePath, convertedPath)) {
          await cleanupTerminalAttachmentFile(convertedPath);
          _throwIfOperationNotActive(filePath, inflight);
          convertedPath = null;
        }
        if (convertedPath != null) {
          final replacementResult =
              await _ref.read(ownedStagingConversionReplacerProvider)(
                originalPath: filePath,
                convertedPath: convertedPath,
                canReplace: () => _isOperationActive(filePath, inflight),
              );
          if (!_isOperationActive(filePath, inflight)) {
            await cleanupTerminalAttachmentFile(convertedPath);
            throw const MediaUploadCancelledException();
          }
          switch (replacementResult) {
            case OwnedStagingConversionReplacementResult.replaced:
              // The durable queue row keeps pointing at the app-owned path, so
              // restored cleanup can release it after a process death.
              uploadPath = filePath;
              break;
            case OwnedStagingConversionReplacementResult.notOwned:
              uploadPath = convertedPath;
              convertedTempPath = convertedPath;
              break;
            case OwnedStagingConversionReplacementResult.failed:
              // Never trade a durable owned path for a conversion temp path
              // when replacement was attempted but failed. Uploading the
              // original preserves restart cleanup and retry ownership.
              uploadPath = filePath;
              final convertedCleaned = await cleanupTerminalAttachmentFile(
                convertedPath,
              );
              _throwIfOperationNotActive(filePath, inflight);
              if (!convertedCleaned) {
                DebugLogger.warning(
                  'failed-conversion-temp-cleanup-deferred',
                  scope: 'media/upload',
                  data: {'fileName': fileName},
                );
              }
              break;
          }
          if (replacementResult !=
              OwnedStagingConversionReplacementResult.failed) {
            final baseName = fileName.contains('.')
                ? fileName.substring(0, fileName.lastIndexOf('.'))
                : fileName;
            uploadFileName = '$baseName.jpg';
            uploadMimeType = 'image/jpeg';
          }
        }
      }
    }

    // Capture the exact bytes the durable row will upload. The SHA-256 stream
    // is memory-bounded for large iOS photos/documents and lets restore-time
    // cleanup reject a pathname that was replaced while the app was dead.
    final int queuedFileSize;
    final String queuedChecksum;
    final String id;
    final bool insertedQueueRow;
    var durableOwnershipEstablished = false;
    var durableOwnershipReleased = false;
    try {
      final identity = await _streamUploadFileIdentity(File(uploadPath));
      queuedFileSize = identity.fileSize;
      queuedChecksum = identity.checksum;
      _throwIfOperationNotActive(filePath, inflight);
      if (checksum != null && checksum != queuedChecksum) {
        DebugLogger.warning(
          'upload-source-checksum-refreshed',
          scope: 'media/upload',
          data: {'fileName': uploadFileName},
        );
      }

      // Once durable acquisition begins, cancellation must wait for a handler
      // that can retire/tombstone the held row before any owned path is
      // unlinked. The owner hold itself is memory-only and cannot close this
      // crash window.
      inflight.expectCancelHandler();
      final durableKey = nativeShareIdentity == null
          ? null
          : _nativeShareReceiptKey(nativeShareIdentity);
      final enqueueResult = await uploader.enqueueOrJoin(
        filePath: uploadPath,
        fileName: uploadFileName,
        fileSize: queuedFileSize,
        mimeType: uploadMimeType,
        checksum: queuedChecksum,
        holdForOwner: true,
        durableKey: durableKey,
        receiptHeld: durableKey != null,
      );
      id = enqueueResult.item.id;
      insertedQueueRow = enqueueResult.inserted;
      // Joinability must consult the queue's synchronous snapshot. Another
      // queue listener can observe a terminal publication and immediately
      // request a retry before this controller's stream listener runs.
      inflight.bindQueueItem(uploader, id);
      if (durableKey != null) {
        inflight.setNativeReceipt(durableKey);
      }
      durableOwnershipEstablished = true;
      await inflight.installCancelHandler(() async {
        var cancellationPersisted = false;
        try {
          cancellationPersisted = await uploader.cancel(id);
        } catch (error, stackTrace) {
          DebugLogger.error(
            'cancelled-held-upload-tombstone-failed',
            scope: 'media/upload',
            error: error,
            stackTrace: stackTrace,
            data: {'id': id, 'fileName': uploadFileName},
          );
        }
        if (!cancellationPersisted) return;

        final sourceCleaned = await _cleanupAttachmentForGeneration(
          targetPath: filePath,
          ownershipPath: filePath,
          inflight: inflight,
          fencePathIdentity: true,
        );
        if (!sourceCleaned) return;
        if (convertedTempPath != null) {
          final tempCleaned = await _cleanupAttachmentForGeneration(
            targetPath: convertedTempPath,
            ownershipPath: filePath,
            inflight: inflight,
            fencePathIdentity: false,
          );
          if (!tempCleaned) return;
        }
        try {
          await uploader.acknowledgeTerminal(id);
          durableOwnershipReleased = true;
        } catch (error, stackTrace) {
          // The cancelled row remains the durable cleanup owner. Restore will
          // observe the now-absent source and retry only the acknowledgement.
          DebugLogger.error(
            'cancelled-held-upload-acknowledgement-failed',
            scope: 'media/upload',
            error: error,
            stackTrace: stackTrace,
            data: {'id': id, 'fileName': uploadFileName},
          );
        }
      });
      if (!_isOperationActive(filePath, inflight)) {
        await inflight.cancel();
        throw const MediaUploadCancelledException();
      }
    } catch (_) {
      if (!durableOwnershipEstablished) {
        inflight.resolveCancelHandlerUnavailable();
      }
      if (convertedTempPath != null &&
          (!durableOwnershipEstablished || durableOwnershipReleased)) {
        try {
          await cleanupTerminalAttachmentFile(convertedTempPath);
        } catch (_) {}
      }
      rethrow;
    }

    final completer = Completer<void>();
    final displayFileName = uploadFileName;
    final tempFilePath = uploadPath != filePath ? uploadPath : null;

    QueuedAttachment? terminalEntryForFinalization;
    Future<void>? terminalFinalization;
    Future<void> finalizeTerminalOwnership({QueuedAttachment? terminalEntry}) {
      terminalEntryForFinalization ??= terminalEntry;
      return terminalFinalization ??= () async {
        final entry = terminalEntryForFinalization;
        if (isImage &&
            _isLatestGeneration(filePath, inflight) &&
            entry?.status == QueuedAttachmentStatus.completed &&
            entry?.fileId != null) {
          try {
            final bytes = await _ref.read(uploadImagePrecacheReaderProvider)(
              uploadPath,
              kUploadImagePrecacheMaxBytes,
            );
            if (bytes != null && _isLatestGeneration(filePath, inflight)) {
              preCacheImageBytes(entry!.fileId!, bytes, scope: imageCacheScope);
            }
          } catch (error, stackTrace) {
            DebugLogger.error(
              'terminal-image-precache-failed',
              scope: 'media/upload',
              error: error,
              stackTrace: stackTrace,
              data: {'fileName': displayFileName},
            );
          }
        }

        // A photo compressed as it was picked is the tray's own copy, which
        // its preview, and a send that took it, read until the attachment is
        // sent or removed and that send is done; those delete it. The row
        // stays to clean it up after a restart.
        if (pickedConversion &&
            entry?.status == QueuedAttachmentStatus.completed &&
            (_currentAttachment(filePath) != null || _sentHolds(filePath))) {
          _trayHeldRows[filePath] = (queue: uploader, id: id);
          return;
        }

        // Keep the durable terminal row until every app-owned source/temp path
        // is confirmed absent. A failed cleanup is retried when this server's
        // queue is restored on a later launch.
        final sourceCleaned = await _cleanupAttachmentForGeneration(
          targetPath: filePath,
          ownershipPath: filePath,
          inflight: inflight,
          fencePathIdentity: true,
        );
        if (!sourceCleaned) {
          DebugLogger.warning(
            'terminal-upload-cleanup-deferred',
            scope: 'media/upload',
            data: {'id': id, 'fileName': displayFileName},
          );
          return;
        }

        if (tempFilePath != null) {
          final tempCleaned = await _cleanupAttachmentForGeneration(
            targetPath: tempFilePath,
            ownershipPath: filePath,
            inflight: inflight,
            fencePathIdentity: false,
          );
          if (!tempCleaned) {
            DebugLogger.warning(
              'terminal-upload-cleanup-deferred',
              scope: 'media/upload',
              data: {'id': id, 'fileName': displayFileName},
            );
            return;
          }
        }

        await uploader.acknowledgeTerminal(id);
      }();
    }

    void finalizeTerminalOwnershipDetached(QueuedAttachment terminalEntry) {
      unawaited(() async {
        try {
          await finalizeTerminalOwnership(terminalEntry: terminalEntry);
        } catch (error, stackTrace) {
          DebugLogger.error(
            'terminal-upload-cleanup-failed',
            scope: 'media/upload',
            error: error,
            stackTrace: stackTrace,
            data: {'id': id, 'fileName': displayFileName},
          );
        } finally {
          if (!completer.isCompleted) completer.complete();
        }
      }());
    }

    late final StreamSubscription<List<QueuedAttachment>> sub;

    void reflectQueueSnapshot(List<QueuedAttachment> items) {
      final entry = items.where((e) => e.id == id).firstOrNull;
      if (entry == null) return;

      if (entry.status == QueuedAttachmentStatus.completed ||
          entry.status == QueuedAttachmentStatus.failed ||
          entry.status == QueuedAttachmentStatus.cancelled) {
        // Close the retry/join window before terminal composer publication.
        inflight.markNonJoinable();
      }

      try {
        final existing = _ownedAttachment(filePath, inflight);
        if (existing != null) {
          final status = switch (entry.status) {
            QueuedAttachmentStatus.pending ||
            QueuedAttachmentStatus.uploading => FileUploadStatus.uploading,
            QueuedAttachmentStatus.completed => FileUploadStatus.completed,
            QueuedAttachmentStatus.failed => FileUploadStatus.failed,
            QueuedAttachmentStatus.cancelled => FileUploadStatus.failed,
          };

          if (status == FileUploadStatus.completed && entry.fileId != null) {
            unawaited(
              _syncUploadedFile(
                entry.fileId!,
                api: uploadApi,
                ownership: fileCacheOwnership,
              ),
            );
          }

          final newState = FileUploadState(
            file: File(filePath),
            fileName: displayFileName,
            fileSize: queuedFileSize,
            progress: status == FileUploadStatus.completed
                ? 1.0
                : existing.progress,
            status: status,
            fileId: entry.fileId ?? existing.fileId,
            error: entry.lastError,
            isImage: isImage,
          );
          _updateAttachmentIfOwned(filePath, inflight, newState);
        }
      } catch (error, stackTrace) {
        DebugLogger.error(
          'file-upload-state-update-failed',
          scope: 'media/upload',
          error: error,
          stackTrace: stackTrace,
          data: {'id': id},
        );
      }

      switch (entry.status) {
        case QueuedAttachmentStatus.completed:
        case QueuedAttachmentStatus.cancelled:
          unawaited(sub.cancel());
          finalizeTerminalOwnershipDetached(entry);
          break;
        case QueuedAttachmentStatus.failed:
          // Failed rows are explicitly retryable. Keep their source and Drift
          // row intact; only settle this execution/listener so a later retry
          // can start a fresh controller generation.
          unawaited(sub.cancel());
          if (!completer.isCompleted) completer.complete();
          break;
        default:
          break;
      }
    }

    sub = uploader.queueStream.listen(
      reflectQueueSnapshot,
      onDone: () {
        // The queue was disposed (server switch / logout) before this upload
        // reached a terminal status. Resolve the awaiting caller so it does not
        // hang; the item stays in the previous server's Drift table and resumes
        // when that server is next active. Do not clean converted temp files
        // here: the kept row still points at the file, which must survive for
        // the resume to succeed. (An interrupted-and-never-resumed upload leaks
        // the temp dir until OS cleanup — preferable to losing the attachment.)
        if (!completer.isCompleted) completer.complete();
      },
    );

    // Wire the cancel path before publishing the attachment so every visible
    // queued item already has terminal and explicit-cancel ownership.
    await inflight.installCancelHandler(() async {
      try {
        final cancellationPersisted = await uploader.cancel(id);
        await sub.cancel();
        if (!cancellationPersisted) {
          DebugLogger.warning(
            'cancelled-upload-persistence-deferred',
            scope: 'media/upload',
            data: {'id': id, 'fileName': displayFileName},
          );
          return;
        }
        final cancelledEntry = uploader.queue
            .where((entry) => entry.id == id)
            .firstOrNull;
        await finalizeTerminalOwnership(terminalEntry: cancelledEntry);
      } finally {
        // Cancellation/finalization errors still propagate to the explicit
        // caller, but the upload execution must settle so its generation and
        // controller resources cannot remain retained forever.
        if (!completer.isCompleted) completer.complete();
      }
    });
    if (!_isOperationActive(filePath, inflight)) {
      try {
        await inflight.cancel();
      } finally {
        // A cancellation already handled by the acquisition-phase handler has
        // no queue-stream terminal event to settle this later completer.
        if (!completer.isCompleted) completer.complete();
      }
      throw const MediaUploadCancelledException();
    }

    // Publishing here transfers UI/staging ownership only after the durable
    // row exists and its terminal listener is installed. Local direct/Hermes
    // routes publish earlier through [onLocalOwnershipAcquired] because their
    // preparation updates the attachment in place.
    try {
      _throwIfOperationNotActive(filePath, inflight);
      onQueueOwnershipAcquired?.call(inflight);
      _captureCurrentAttachment(filePath, inflight);
      _throwIfOperationNotActive(filePath, inflight);
    } catch (error, stackTrace) {
      // The durable row and its lifecycle listener already own the source.
      // A provider teardown or synchronous publication failure must not make
      // the caller reclaim/delete a file that the queue will still consume.
      DebugLogger.error(
        'queued-upload-publication-failed',
        scope: 'media/upload',
        error: error,
        stackTrace: stackTrace,
        data: {'id': id, 'fileName': displayFileName},
      );
    }

    // The queue stream is broadcast and does not replay. A fast upload can
    // become terminal between enqueue() and listener registration, so reflect
    // the queue's retained snapshot once after the subscription is installed.
    reflectQueueSnapshot(uploader.queue);

    // enqueue() has persisted the queue row and this controller has installed
    // its terminal/cancellation ownership before the caller is acknowledged.
    try {
      _throwIfOperationNotActive(filePath, inflight);
      inflight.markAccepted();
    } finally {
      if (insertedQueueRow) uploader.releaseOwnerHold(id);
    }
    await completer.future;
  }

  Future<void> _prepareDirectAttachment({
    required String filePath,
    required String fileName,
    required bool isImage,
    required bool selectedModelSupportsImages,
    required bool selectedModelSupportsOpenRouterPdf,
    required int maxImages,
    required _InflightUpload inflight,
  }) async {
    if (!isImage) {
      final isOpenRouterPdf =
          selectedModelSupportsOpenRouterPdf &&
          isDirectOpenRouterPdfFileNameSupported(fileName);
      if (!isOpenRouterPdf &&
          !isDirectLocalDocumentFileNameSupported(fileName)) {
        throw const DirectChatInputException(
          'Direct chats support local UTF-8 text and DOCX documents.',
        );
      }
      final attachments = _ref.read(attachedFilesProvider);
      final documentPaths = <String>{
        for (final attachment in attachments)
          if (attachment.isImage != true &&
              attachment.status != FileUploadStatus.failed)
            attachment.file.path,
        filePath,
      };
      if (documentPaths.length > kDirectMaxLocalDocuments) {
        throw const DirectChatInputException(
          'Direct chats support up to 4 local documents per message.',
        );
      }
      final file = File(filePath);
      final stat = await file.stat();
      _throwIfOperationNotActive(filePath, inflight);
      if (stat.size > kDirectMaxLocalDocumentBytes) {
        throw const DirectChatInputException(
          'This document exceeds the Direct local-document size limit.',
        );
      }
      if (isOpenRouterPdf) {
        final pdfBytesByPath = <String, int>{
          for (final attachment in attachments)
            if (attachment.isImage != true &&
                attachment.status != FileUploadStatus.failed &&
                isDirectOpenRouterPdfFileNameSupported(attachment.fileName))
              attachment.file.path: attachment.fileSize,
          filePath: stat.size,
        };
        var aggregatePdfBytes = 0;
        for (final bytes in pdfBytesByPath.values) {
          aggregatePdfBytes += bytes;
          _throwIfOperationNotActive(filePath, inflight);
          if (aggregatePdfBytes > _kDirectMaxAggregatePdfBytes) {
            throw const DirectChatInputException(
              'The attached PDFs exceed the Direct attachment size limit.',
            );
          }
        }
      }
      final opaqueId = _localDocumentOpaqueId(file, stat);
      _updatePreparedDirectState(
        filePath: filePath,
        fileName: fileName,
        fileSize: stat.size,
        fileId:
            '${isOpenRouterPdf ? kDirectOpenRouterPdfAttachmentPrefix : kDirectLocalDocumentAttachmentPrefix}$opaqueId',
        isImage: false,
        inflight: inflight,
      );
      return;
    }

    if (!selectedModelSupportsImages) {
      throw const DirectChatInputException(
        'This direct model does not support image attachments.',
      );
    }

    final attachments = _ref.read(attachedFilesProvider);
    final imagesByPath = <String, FileUploadState>{
      for (final attachment in attachments)
        if (attachment.isImage == true &&
            attachment.status != FileUploadStatus.failed)
          attachment.file.path: attachment,
    };
    final imagePaths = <String>{...imagesByPath.keys, filePath};
    if (imagePaths.length > maxImages) {
      throw DirectChatInputException(
        'Direct chats support up to $maxImages '
        '${maxImages == 1 ? 'image' : 'images'} per message.',
      );
    }

    var settledImageBytes = 0;
    final shrinkable = <({String path, int bytes})>[];
    for (final path in imagePaths) {
      if (path == filePath) continue;
      final attachment = imagesByPath[path];
      final preparedDataUrl =
          attachment?.base64DataUrl ??
          ((attachment?.fileId?.startsWith('data:image/') ?? false)
              ? attachment!.fileId
              : null);
      final bytes = preparedDataUrl != null
          ? decodedImageByteLength(
              preparedDataUrl,
              maxDecodedBytes: kDirectMaxDecodedImageBytes - settledImageBytes,
            )
          : await File(path).length();
      _throwIfOperationNotActive(filePath, inflight);
      if (preparedDataUrl == null &&
          attachment != null &&
          convertsImageToFit(attachment.fileName)) {
        shrinkable.add((path: path, bytes: bytes));
        continue;
      }
      settledImageBytes += bytes;
      if (settledImageBytes > kDirectMaxDecodedImageBytes) {
        throw const DirectChatInputException(
          'Direct chat images must be 20 MB or less in total.',
        );
      }
    }
    final inline = await _inlineImageSource(
      filePath,
      fileName: fileName,
      limit: kDirectMaxDecodedImageBytes,
      settledBytes: settledImageBytes,
      shrinkable: shrinkable,
      inflight: inflight,
    );
    if (inline == null) {
      throw const DirectChatInputException(
        'Direct chat images must be 20 MB or less in total.',
      );
    }
    final (path: source, otherBytes: otherImageBytes) = inline;

    final String? dataUrl;
    try {
      dataUrl = await _ref.read(directImageDataUrlEncoderProvider)(
        File(source),
      );
    } finally {
      if (source != filePath) await cleanupTerminalAttachmentFile(source);
    }
    _throwIfOperationNotActive(filePath, inflight);
    if (dataUrl == null) {
      throw const DirectChatInputException(
        'The selected image could not be prepared for this direct model.',
      );
    }
    final decodedBytes = validatePreparedDirectImageDataUrl(
      dataUrl,
      otherImageBytes: otherImageBytes,
    );

    final existing = _ownedAttachment(filePath, inflight);
    if (existing != null) {
      _updatePreparedDirectState(
        filePath: filePath,
        fileName: existing.fileName,
        fileSize: decodedBytes,
        fileId: dataUrl,
        isImage: true,
        base64DataUrl: dataUrl,
        inflight: inflight,
      );
    }
    // Keep the local staging file composer-owned until removal/clear. Eager
    // deletion from this async continuation cannot be made atomic with a user
    // cancelling and re-staging different bytes at the exact same pathname.
  }

  void _updatePreparedDirectState({
    required String filePath,
    required String fileName,
    required int fileSize,
    required String fileId,
    required bool isImage,
    required _InflightUpload inflight,
    String? base64DataUrl,
  }) {
    final existing = _ownedAttachment(filePath, inflight);
    if (existing == null) return;
    _updateAttachmentIfOwned(
      filePath,
      inflight,
      FileUploadState(
        file: existing.file,
        fileName: fileName,
        fileSize: fileSize,
        progress: 1,
        status: FileUploadStatus.completed,
        fileId: fileId,
        isImage: isImage,
        base64DataUrl: base64DataUrl,
      ),
    );
  }

  /// The largest file the LibreChat server takes: its `serverFileSizeLimit`
  /// setting, in megabytes, else LibreChat's own 512 MB.
  Future<int> _libreChatServerFileSizeLimit(LibreChatApiService api) async {
    const megabyte = 1024 * 1024;
    try {
      final limit = (await api.fileConfig())['serverFileSizeLimit'];
      if (limit is num && limit >= 0) return (limit * megabyte).floor();
    } catch (_) {
      // A server that cannot say keeps LibreChat's default.
    }
    return 512 * megabyte;
  }

  void _throwIfLibreChatAccountChanged(String? accountId) {
    if (_ref.read(activeLibreChatAccountProvider)?.id != accountId) {
      throw const LibreChatApiException(
        message: 'The LibreChat account changed while preparing this file.',
      );
    }
  }

  /// Uploads an attachment to the LibreChat server of [model], which keeps
  /// it for the turn that names it. Images go up with their size, converted
  /// to JPEG first when LibreChat could not read their format.
  Future<void> _uploadLibreChatAttachment({
    required String filePath,
    required String fileName,
    required String? mimeType,
    required bool isImage,
    required Model model,
    required String? accountId,
    required _InflightUpload inflight,
  }) async {
    final api = _ref.read(libreChatApiServiceProvider);
    final target = libreChatTargetOf(model);
    if (api == null || target == null) {
      throw const LibreChatApiException(
        message: 'LibreChat is not signed in.',
      );
    }
    var uploadPath = filePath;
    var uploadName = fileName;
    var uploadMime = mimeType ?? _libreChatMimeType(fileName);
    String? convertedPath;
    if (isImage &&
        !await _isPickedConversion(filePath) &&
        convertsImageForUpload(fileName, await File(filePath).length())) {
      convertedPath = await _ref.read(imageUploadConverterProvider)(filePath);
      if (convertedPath != null &&
          !await _keepsConversion(fileName, filePath, convertedPath)) {
        await cleanupTerminalAttachmentFile(convertedPath);
        convertedPath = null;
      }
      if (convertedPath != null) {
        uploadPath = convertedPath;
        final dot = fileName.lastIndexOf('.');
        uploadName = '${dot > 0 ? fileName.substring(0, dot) : fileName}.jpg';
        uploadMime = 'image/jpeg';
      }
    }
    try {
      // A file larger than the server takes is refused before it is read
      // into memory to go up.
      final length = await File(uploadPath).length();
      if (length > await _libreChatServerFileSizeLimit(api)) {
        throw const LibreChatApiException(
          message: 'This file is larger than the LibreChat server accepts.',
        );
      }
      final bytes = await File(uploadPath).readAsBytes();
      _throwIfOperationNotActive(filePath, inflight);
      final size = isImage ? await _libreChatImageSize(bytes) : null;
      final owned = _ownedAttachment(filePath, inflight);
      void progress(double value) {
        if (owned == null) return;
        _updateAttachmentIfOwned(
          filePath,
          inflight,
          FileUploadState(
            file: owned.file,
            // The source's name: the attachment still points at the source,
            // so a retry converts it again.
            fileName: fileName,
            fileSize: bytes.length,
            progress: value,
            status: FileUploadStatus.uploading,
            isImage: isImage,
          ),
        );
      }

      progress(0);
      final fileId = const Uuid().v4();
      // Removing the attachment stops its request, so the next file is not
      // held behind it.
      final cancelToken = CancelToken();
      inflight.abortRequest = () {
        if (!cancelToken.isCancelled) cancelToken.cancel('removed');
      };
      if (inflight.isCancelled) inflight.abortRequest!();
      final record = await api.uploadFile(
        bytes: bytes,
        filename: uploadName,
        fileId: fileId,
        endpoint: target.endpoint,
        endpointType: target.endpointType,
        mimeType: uploadMime,
        imageSize: size,
        agentId: target.agentId,
        onProgress: (sent, total) {
          if (total > 0 && _isOperationActive(filePath, inflight)) {
            progress((sent / total).clamp(0, 0.99).toDouble());
          }
        },
        cancelToken: cancelToken,
      );
      _throwIfOperationNotActive(filePath, inflight);
      // The record is the uploading account's; another account in use
      // never gets it.
      _throwIfLibreChatAccountChanged(accountId);
      final serverId = record['file_id'] is String
          ? record['file_id'] as String
          : fileId;
      _ref.read(libreChatUploadedFilesProvider.notifier).record({
        ...record,
        'file_id': serverId,
      });
      _updatePreparedState(
        filePath: filePath,
        fileName: uploadName,
        fileSize: bytes.length,
        fileId: serverId,
        isImage: isImage,
        inflight: inflight,
        forHermes: false,
      );
    } finally {
      if (convertedPath != null) {
        await cleanupTerminalAttachmentFile(convertedPath);
      }
    }
  }

  Future<void> _prepareHermesAttachment({
    required String filePath,
    required String fileName,
    required bool isImage,
    required _InflightUpload inflight,
  }) async {
    final attachments = _ref.read(attachedFilesProvider);
    final activeAttachments = attachments
        .where((attachment) => attachment.status != FileUploadStatus.failed)
        .toList(growable: false);

    if (!isImage) {
      final desktop =
          _ref.read(hermesConfigProvider).mode ==
          HermesBackendMode.desktopGateway;
      final responsesPdf =
          !desktop &&
          hermesCapabilitiesNow(_ref).inputFiles &&
          isHermesResponsesPdfFileNameSupported(fileName);
      if (!desktop &&
          !responsesPdf &&
          !isHermesLocalDocumentFileNameSupported(fileName)) {
        throw HermesChatInputException(
          isHermesResponsesPdfFileNameSupported(fileName)
              ? "Hermes can't read PDF attachments over this connection. "
                    'Attach text or DOCX files instead.'
              : 'Hermes supports local UTF-8 text and DOCX documents.',
        );
      }
      final documentPaths = <String>{
        for (final attachment in activeAttachments)
          if (attachment.isImage != true) attachment.file.path,
        filePath,
      };
      if (documentPaths.length >
          (desktop ? kHermesMaxLocalDocuments : kHermesApiServerMaxDocuments)) {
        throw HermesChatInputException(
          desktop
              ? kHermesTooManyFilesMessage
              : kHermesApiServerTooManyFilesMessage,
        );
      }
      final file = File(filePath);
      final stat = await file.stat();
      _throwIfOperationNotActive(filePath, inflight);
      if (stat.size >
          (desktop
              ? kHermesMaxLocalDocumentBytes
              : kHermesApiServerMaxDocumentBytes)) {
        throw HermesChatInputException(
          desktop
              ? kHermesFilesTooLargeMessage
              : 'This document exceeds the Hermes local-document size limit.',
        );
      }
      final opaqueId = _localDocumentOpaqueId(file, stat);
      _updatePreparedState(
        filePath: filePath,
        fileName: fileName,
        fileSize: stat.size,
        fileId: '$kHermesLocalDocumentIdPrefix$opaqueId',
        isImage: false,
        inflight: inflight,
        forHermes: true,
      );
      return;
    }

    final capabilities = hermesCapabilitiesNow(_ref);
    if (!capabilities.inputImages) {
      throw const HermesChatInputException(
        'This Hermes server does not advertise image input support.',
      );
    }

    // A Desktop Gateway takes Hermes Desktop's limits, each image on its
    // own; the API server a budget its request body can carry.
    final desktop =
        _ref.read(hermesConfigProvider).mode ==
        HermesBackendMode.desktopGateway;
    final maxImages = desktop
        ? kHermesMaxInlineImages
        : kHermesApiServerMaxImages;
    final maxTotal = desktop
        ? kHermesMaxDecodedImageBytes
        : kHermesApiServerMaxImageBytes;
    final maxEach = desktop ? kHermesMaxAttachmentBytes : maxTotal;
    final tooManyImages = desktop
        ? kHermesTooManyImagesMessage
        : kHermesApiServerTooManyImagesMessage;
    final tooLarge = desktop
        ? kHermesImageTooLargeMessage
        : kHermesApiServerImagesTooLargeMessage;

    final imagesByPath = <String, FileUploadState>{
      for (final attachment in activeAttachments)
        if (attachment.isImage == true) attachment.file.path: attachment,
    };
    final imagePaths = <String>{...imagesByPath.keys, filePath};
    if (imagePaths.length > maxImages) {
      throw HermesChatInputException(tooManyImages);
    }

    var settledImageBytes = 0;
    final shrinkable = <({String path, int bytes})>[];
    for (final path in imagePaths) {
      if (path == filePath) continue;
      final attachment = imagesByPath[path];
      final preparedDataUrl =
          attachment?.base64DataUrl ??
          ((attachment?.fileId?.startsWith('data:image/') ?? false)
              ? attachment!.fileId
              : null);
      final int bytes;
      try {
        bytes = preparedDataUrl != null
            ? decodedImageByteLength(
                preparedDataUrl,
                maxDecodedBytes: maxTotal - settledImageBytes,
              )
            : await File(path).length();
      } on DirectChatInputException catch (error) {
        throw HermesChatInputException(error.message);
      }
      _throwIfOperationNotActive(filePath, inflight);
      if (preparedDataUrl == null &&
          attachment != null &&
          convertsImageToFit(attachment.fileName)) {
        shrinkable.add((path: path, bytes: bytes));
        continue;
      }
      settledImageBytes += bytes;
      if (settledImageBytes > maxTotal) {
        throw HermesChatInputException(tooLarge);
      }
    }
    final inline = await _inlineImageSource(
      filePath,
      fileName: fileName,
      limit: maxTotal,
      perImage: maxEach,
      settledBytes: settledImageBytes,
      shrinkable: shrinkable,
      inflight: inflight,
    );
    if (inline == null) {
      throw HermesChatInputException(tooLarge);
    }
    final (path: source, otherBytes: otherImageBytes) = inline;

    final String? dataUrl;
    try {
      dataUrl = await _ref.read(directImageDataUrlEncoderProvider)(
        File(source),
      );
    } finally {
      if (source != filePath) await cleanupTerminalAttachmentFile(source);
    }
    _throwIfOperationNotActive(filePath, inflight);
    if (dataUrl == null) {
      throw const HermesChatInputException(
        'The selected image could not be prepared for Hermes.',
      );
    }
    final int decodedBytes;
    try {
      decodedBytes = decodedImageByteLength(
        dataUrl,
        maxDecodedBytes: math.min(maxEach, maxTotal - otherImageBytes),
        tooLargeMessage: tooLarge,
      );
    } on DirectChatInputException catch (error) {
      throw HermesChatInputException(error.message);
    }
    if (otherImageBytes + decodedBytes > maxTotal) {
      throw HermesChatInputException(tooLarge);
    }
    _updatePreparedState(
      filePath: filePath,
      fileName: fileName,
      fileSize: decodedBytes,
      fileId: dataUrl,
      isImage: true,
      base64DataUrl: dataUrl,
      inflight: inflight,
      forHermes: true,
    );
    // Composer removal owns cleanup; a cancelled encoder must never delete a
    // newly re-staged image that happens to reuse the same pathname.
  }

  void _throwIfHermesFilesRefusedHere() {
    if (!hermesFilesAllowedInChat(_ref.read(activeConversationProvider)?.id)) {
      throw const HermesFilesRefusedException(HermesFilesRefusal.notItsOwnChat);
    }
  }

  /// A Hermes or LibreChat file made ready for the next message. Only one
  /// prepared [forHermes] is marked as Hermes's: it goes to Hermes or
  /// nowhere.
  void _updatePreparedState({
    required String filePath,
    required String fileName,
    required int fileSize,
    required String fileId,
    required bool isImage,
    required _InflightUpload inflight,
    required bool forHermes,
    String? base64DataUrl,
  }) {
    final existing = _ownedAttachment(filePath, inflight);
    if (existing == null) return;
    final prepared = FileUploadState(
      file: existing.file,
      fileName: fileName,
      fileSize: fileSize,
      progress: 1,
      status: FileUploadStatus.completed,
      fileId: fileId,
      isImage: isImage,
      base64DataUrl: base64DataUrl,
    );
    _updateAttachmentIfOwned(
      filePath,
      inflight,
      forHermes ? markHermesFile(prepared) : prepared,
    );
  }

  Future<void> _syncUploadedFile(
    String fileId, {
    required ApiService? api,
    required OpenWebUiCacheOwnershipSnapshot? ownership,
  }) async {
    if (api == null || ownership == null) return;
    try {
      final raw = await api.getFileInfo(fileId);
      if (!openWebUiCacheOwnershipIsCurrent(_ref, ownership)) return;
      final file = FileInfo.fromJson(raw);
      if (!openWebUiCacheOwnershipIsCurrent(_ref, ownership)) return;
      _ref.read(userFilesProvider.notifier).upsert(file);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'upload-sync-failed',
        scope: 'files',
        error: error,
        stackTrace: stackTrace,
        data: {'fileId': fileId},
      );
    }
  }

  /// The file the image at [filePath], named [fileName], goes inline from,
  /// and what the message's other images count beside it; null when it does
  /// not fit in [limit]. Hermes and Direct measure an image before encoding
  /// it, and a PNG is kept as picked, so a large screenshot meets their limit
  /// here.
  ///
  /// The others count [settledBytes], and each of [shrinkable], not
  /// prepared yet, its file. The image goes as it is when it fits beside
  /// them, else as a JPEG of it when [convertsImageToFit] allows one and that
  /// fits. When neither fits, each of [shrinkable] counts as the smaller of
  /// its file and a JPEG of it, which its own preparation will choose in
  /// turn, and this image goes as the smaller of its own two if that fits.
  /// The caller removes a JPEG made here once it is encoded.
  Future<({String path, int otherBytes})?> _inlineImageSource(
    String filePath, {
    required String fileName,
    required int limit,
    required int settledBytes,
    required List<({String path, int bytes})> shrinkable,
    required _InflightUpload inflight,
    int? perImage,
  }) async {
    int room(int otherBytes) => math.min(limit - otherBytes, perImage ?? limit);
    final sourceBytes = await File(filePath).length();
    _throwIfOperationNotActive(filePath, inflight);
    var otherBytes = settledBytes;
    for (final other in shrinkable) {
      otherBytes += other.bytes;
    }
    if (sourceBytes <= room(otherBytes)) {
      return (path: filePath, otherBytes: otherBytes);
    }
    String? converted;
    int? convertedBytes;
    if (convertsImageToFit(fileName)) {
      converted = await _ref.read(imageUploadConverterProvider)(filePath);
      if (converted == filePath) converted = null;
      if (converted != null) convertedBytes = await _fileBytes(converted);
    }
    if (shrinkable.isNotEmpty &&
        (convertedBytes == null || convertedBytes > room(otherBytes)) &&
        _isOperationActive(filePath, inflight)) {
      otherBytes = settledBytes;
      for (final other in shrinkable) {
        otherBytes += await _smallestImageBytes(other.path, other.bytes);
      }
    }
    final useConversion =
        convertedBytes != null && convertedBytes < sourceBytes;
    final bytes = useConversion ? convertedBytes : sourceBytes;
    if (bytes > room(otherBytes) || !_isOperationActive(filePath, inflight)) {
      if (converted != null) await cleanupTerminalAttachmentFile(converted);
      _throwIfOperationNotActive(filePath, inflight);
      return null;
    }
    if (!useConversion && converted != null) {
      await cleanupTerminalAttachmentFile(converted);
    }
    return (
      path: useConversion ? converted! : filePath,
      otherBytes: otherBytes,
    );
  }

  /// The smaller of [bytes], the size of the image at [filePath], and a JPEG
  /// of it, which is removed once measured.
  Future<int> _smallestImageBytes(String filePath, int bytes) async {
    final String? converted;
    try {
      converted = await _ref.read(imageUploadConverterProvider)(filePath);
    } catch (_) {
      return bytes;
    }
    if (converted == null || converted == filePath) return bytes;
    try {
      final convertedBytes = await _fileBytes(converted);
      return convertedBytes != null && convertedBytes < bytes
          ? convertedBytes
          : bytes;
    } finally {
      await cleanupTerminalAttachmentFile(converted);
    }
  }

  Future<int?> _fileBytes(String filePath) async {
    try {
      return await File(filePath).length();
    } on FileSystemException {
      return null;
    }
  }

  /// Whether [filePath] is the JPEG `compressPickedImage` made of a photo as
  /// it was picked. It went through [convertsImageForUpload] then, and is not
  /// encoded again.
  Future<bool> _isPickedConversion(String filePath) async =>
      await resolveConvertedUploadFile(filePath) != null;

  /// Whether the JPEG at [convertedPath] goes up in place of [filePath], an
  /// image named [fileName]. The name decides: a staged path need not keep
  /// the picked file's extension. A size that cannot be read keeps the JPEG.
  Future<bool> _keepsConversion(
    String fileName,
    String filePath,
    String convertedPath,
  ) async {
    try {
      return keepsConvertedImage(
        fileName,
        originalBytes: await File(filePath).length(),
        convertedBytes: await File(convertedPath).length(),
      );
    } on FileSystemException {
      return true;
    }
  }
}

/// Converts [filePath] to JPEG for upload (carried verbatim from
/// `task_worker._convertImageForUpload`).
Future<String?> convertImageForUpload(String filePath) async {
  Directory? createdTempDirectory;
  String? completedPath;
  try {
    final file = File(filePath);
    final result = await FlutterImageCompress.compressWithFile(
      file.absolute.path,
      format: CompressFormat.jpeg,
      quality: 90,
    );

    if (result != null && result.isNotEmpty) {
      final tempDir = await Directory.systemTemp.createTemp('conduit_img_');
      createdTempDirectory = tempDir;
      final tempFile = File('${tempDir.path}/converted.jpg');
      await tempFile.writeAsBytes(result);

      DebugLogger.log(
        'Converted image for upload',
        scope: 'media/upload',
        data: {
          'originalFileName': path.basename(filePath),
          'convertedFileName': path.basename(tempFile.path),
          'originalSize': await file.length(),
          'convertedSize': result.length,
        },
      );

      completedPath = tempFile.path;
      return completedPath;
    }
  } catch (e) {
    DebugLogger.error(
      'image-conversion-failed',
      scope: 'media/upload',
      error: e,
    );
  } finally {
    final tempDirectory = createdTempDirectory;
    if (completedPath == null && tempDirectory != null) {
      try {
        if (await tempDirectory.exists()) {
          await tempDirectory.delete(recursive: true);
        }
      } catch (error) {
        DebugLogger.warning(
          'failed-image-conversion-temp-cleanup-deferred',
          scope: 'media/upload',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    }
  }
  return null;
}

/// Tracks an in-flight upload so [MediaUploadController.cancelUploadsForFile]
/// can stop it.
class _InflightUpload {
  _InflightUpload({required this.generation});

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
  AttachmentUploadQueue? _queueOwner;
  String? _queueItemId;
  String? _nativeReceiptKey;
  bool _providedPathOwned = true;
  bool _ownershipAccepted = false;
  bool _executionSettled = false;
  int _cleanupCount = 0;

  bool get isCancelled => _cancelled;
  bool get isJoinable {
    if (_cancelled || !_joinable) return false;
    final queue = _queueOwner;
    final queueItemId = _queueItemId;
    if (queue == null || queueItemId == null) return true;
    final item = queue.queue
        .where((entry) => entry.id == queueItemId)
        .firstOrNull;
    return item != null &&
        item.status != QueuedAttachmentStatus.completed &&
        item.status != QueuedAttachmentStatus.failed &&
        item.status != QueuedAttachmentStatus.cancelled;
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

typedef _UploadStart = ({_InflightUpload inflight, bool started});
typedef _UploadAcceptance = ({Object? error, StackTrace? stackTrace});

final class MediaUploadCancelledException implements Exception {
  const MediaUploadCancelledException();
}

/// The app's `composerTrayCaptureProvider`: retiring what it captured takes
/// those files from the composer's tray, then stops their uploads and
/// removes their staged copies.
void Function() captureComposerTray(Ref ref) {
  final controller = ref.read(mediaUploadControllerProvider);
  final captured = controller.captureAttachmentOwnership();
  return () => unawaited(
    controller.retireAttachmentOwnership(captured).catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      DebugLogger.error(
        'attachment-boundary-cleanup-failed',
        scope: 'media/upload',
        error: error,
        stackTrace: stackTrace,
      );
    }),
  );
}

/// The app's `composerTraySendProvider`: the files the composer's own send
/// takes ([MediaUploadController.captureSentAttachments]), retired and
/// released as it retires and releases them.
ComposerTraySend captureSentComposerTray(Ref ref) {
  final controller = ref.read(mediaUploadControllerProvider);
  final sent = controller.captureSentAttachments();
  return (
    files: sent.attachments,
    retire: () => unawaited(
      controller.retireAttachmentOwnership(sent).catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        DebugLogger.error(
          'sent-attachment-cleanup-failed',
          scope: 'media/upload',
          error: error,
          stackTrace: stackTrace,
        );
      }),
    ),
    release: () => unawaited(controller.releaseSentAttachments(sent)),
  );
}

/// `keepAlive` so the controller's in-flight tracking + `ref` survive across
/// rebuilds (an upload can outlive the widget that started it). Every former
/// `enqueueUploadMedia` call site reads this instead.
@Riverpod(keepAlive: true)
MediaUploadController mediaUploadController(Ref ref) =>
    MediaUploadController(ref);

/// An image's pixel size, read from its header; null when it cannot be
/// read, in which case LibreChat takes it as a file.
Future<({int width, int height})?> _libreChatImageSize(Uint8List bytes) async {
  try {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        return (width: descriptor.width, height: descriptor.height);
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  } catch (_) {
    return null;
  }
}

/// The type LibreChat checks a file against, from its name.
String? _libreChatMimeType(String fileName) {
  final dot = fileName.lastIndexOf('.');
  if (dot < 0) return null;
  return switch (fileName.substring(dot + 1).toLowerCase()) {
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'pdf' => 'application/pdf',
    'txt' => 'text/plain',
    'md' => 'text/markdown',
    'csv' => 'text/csv',
    'json' => 'application/json',
    'html' || 'htm' => 'text/html',
    'docx' =>
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xlsx' => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'pptx' =>
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    _ => null,
  };
}
