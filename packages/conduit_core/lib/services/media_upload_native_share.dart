part of 'media_upload.dart';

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
