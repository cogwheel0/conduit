import 'package:riverpod/riverpod.dart';

enum RecorderUse { dictation, composer, call, note }

/// One microphone per host, across chat scopes. A call retains it between
/// turns, including when its input is detached or discarding samples.
final recorderOwnershipProvider = Provider((_) => RecorderOwnership());

final class RecorderOwnership {
  Object? _owner;
  RecorderUse? _use;
  RecorderUse? get use => _use;

  bool owns(Object owner) => identical(_owner, owner);

  bool acquire(RecorderUse use, Object owner) {
    if (_owner != null) return owns(owner) && _use == use;
    _owner = owner;
    _use = use;
    return true;
  }

  void release(Object owner) {
    if (!owns(owner)) return;
    _use = null;
    _owner = null;
  }
}

final class RecorderBusy implements Exception {
  const RecorderBusy();
}

enum ResponseCapture { heldServer, detachedNative, detachNative, stop }

ResponseCapture responseCapture({
  required bool serverHeld,
  required bool nativeDetached,
  required bool nativeActive,
  required bool supportsHandoff,
}) {
  if (serverHeld) return ResponseCapture.heldServer;
  if (nativeDetached) return ResponseCapture.detachedNative;
  if (nativeActive && supportsHandoff) return ResponseCapture.detachNative;
  return ResponseCapture.stop;
}

bool transcribeCapture({
  required bool cancelled,
  required bool hasSamples,
  required bool hasTextConsumer,
  required bool hasTranscriptEventConsumer,
}) =>
    !cancelled && hasSamples && (hasTextConsumer || hasTranscriptEventConsumer);
