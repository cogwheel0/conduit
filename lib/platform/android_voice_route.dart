import 'dart:io' show Platform;

import 'package:audio_session/audio_session.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:meta/meta.dart';

/// Android's audio route calls that a voice call and dictation share, so both
/// reach a Bluetooth headset's or a car's microphone the same way.

/// Runs one route call. A failure is logged and answers null: the route is a
/// preference, and the microphone still works without it.
Future<T?> safeAndroidRouteCall<T>(
  Future<T> Function() action, {
  required String operation,
  required String phase,
  Map<String, Object?> data = const <String, Object?>{},
}) async {
  try {
    return await action();
  } catch (error, stackTrace) {
    DebugLogger.error(
      'android-audio-route-$operation-failed',
      scope: 'chat/voice_audio',
      error: error,
      stackTrace: stackTrace,
      data: {'phase': phase, ...data},
    );
    return null;
  }
}

/// [safeAndroidRouteCall] for calls that answer with nothing, where a null
/// result cannot tell a completed call from a failed one.
Future<bool> safeAndroidRouteAction(
  Future<void> Function() action, {
  required String operation,
  required String phase,
}) async {
  final completed = await safeAndroidRouteCall<bool>(
    () async {
      await action();
      return true;
    },
    operation: operation,
    phase: phase,
  );
  return completed ?? false;
}

/// Selects the first communication device of [type], and reports whether the
/// platform took it. Android 11 and older have no such devices.
Future<bool> selectAndroidCommunicationDevice(
  AndroidAudioManager manager,
  AndroidAudioDeviceType type, {
  required String phase,
}) async {
  final devices = await safeAndroidRouteCall(
    () => manager.getAvailableCommunicationDevices(),
    operation: 'get-communication-devices',
    phase: phase,
  );
  if (devices == null) {
    return false;
  }

  for (final device in devices) {
    if (device.type != type) {
      continue;
    }

    final selected = await safeAndroidRouteCall(
      () => manager.setCommunicationDevice(device),
      operation: 'set-communication-device',
      phase: phase,
      data: {'deviceId': device.id, 'deviceType': device.type.toString()},
    );
    if (selected == true) {
      return true;
    }
  }
  return false;
}

/// Asks for the Bluetooth hands-free link, as a communication device or, where
/// Android does not take that, as SCO. Reports whether it took the device.
Future<bool> selectAndroidBluetoothRoute(
  AndroidAudioManager manager, {
  required String phase,
}) async {
  final selected = await selectAndroidCommunicationDevice(
    manager,
    AndroidAudioDeviceType.bluetoothSco,
    phase: phase,
  );
  if (!selected) {
    await safeAndroidRouteCall(
      () async {
        await manager.startBluetoothSco();
        await manager.setBluetoothScoOn(true);
      },
      operation: 'start-bluetooth-sco',
      phase: phase,
    );
  }
  return selected;
}

/// Lets go of what [selectAndroidBluetoothRoute] or
/// [selectAndroidCommunicationDevice] asked for.
Future<void> clearAndroidVoiceRoute(
  AndroidAudioManager manager, {
  required String phase,
}) async {
  await safeAndroidRouteCall(
    () => manager.clearCommunicationDevice(),
    operation: 'clear-communication-device',
    phase: phase,
  );
  await safeAndroidRouteCall(
    () async {
      await manager.setBluetoothScoOn(false);
      await manager.stopBluetoothSco();
    },
    operation: 'stop-bluetooth-sco',
    phase: phase,
  );
}

/// The route of one dictation: the Bluetooth microphone when one is
/// connected, taken as a call takes it, and nothing otherwise.
///
/// Communication mode is part of it. Outside that mode Android ignores the
/// request while another app has the audio mode.
class AndroidDictationRoute {
  AndroidDictationRoute({@visibleForTesting bool? isAndroid})
    : _isAndroid = isAndroid ?? Platform.isAndroid;

  static const String _phase = 'dictation';

  final bool _isAndroid;
  Future<bool>? _taking;

  /// Takes the route and reports whether dictation has it. The recorder must
  /// then record as a call does and leave the mode and Bluetooth alone.
  Future<bool> take() => _taking ??= _take();

  Future<bool> _take() async {
    if (!_isAndroid) return false;
    final manager = AndroidAudioManager();
    final inputs = await safeAndroidRouteCall(
      () => manager.getDevices(AndroidGetAudioDevicesFlags.inputs),
      operation: 'get-inputs',
      phase: _phase,
    );
    final connected =
        inputs?.any((d) => d.type == AndroidAudioDeviceType.bluetoothSco) ??
        false;
    if (!connected) return false;
    // Any other mode belongs to a call, whose route this must not move.
    final mode = await safeAndroidRouteCall(
      () => manager.getMode(),
      operation: 'get-mode',
      phase: _phase,
    );
    if (mode != AndroidAudioHardwareMode.normal) return false;

    final modeSet = await safeAndroidRouteAction(
      () => manager.setMode(AndroidAudioHardwareMode.inCommunication),
      operation: 'set-in-communication',
      phase: _phase,
    );
    if (!modeSet) return false;
    final selected = await selectAndroidBluetoothRoute(manager, phase: _phase);
    DebugLogger.info(
      'android-dictation-bluetooth-route',
      scope: 'voice/audio-route',
      data: {'communicationDevice': selected},
    );
    return true;
  }

  /// Hands the route back, once a [take] still under way has finished.
  Future<void> release() async {
    final taking = _taking;
    _taking = null;
    if (taking == null || !await taking) return;
    final manager = AndroidAudioManager();
    await clearAndroidVoiceRoute(manager, phase: _phase);
    await safeAndroidRouteAction(
      () => manager.setMode(AndroidAudioHardwareMode.normal),
      operation: 'restore-mode',
      phase: _phase,
    );
  }
}
