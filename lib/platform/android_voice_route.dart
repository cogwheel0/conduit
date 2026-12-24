import 'dart:async';
import 'dart:io' show Platform;

import 'package:audio_session/audio_session.dart';
import 'package:clock/clock.dart';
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
///
/// The headset's link takes a moment to come up, and until then Android
/// records silence or the phone's own microphone. So [take] waits for it.
class AndroidDictationRoute {
  AndroidDictationRoute({@visibleForTesting bool? isAndroid})
    : _isAndroid = isAndroid ?? Platform.isAndroid;

  static const String _phase = 'dictation';

  /// How long the link may take, as long as the `record` plugin allows it.
  static const Duration _linkLimit = Duration(milliseconds: 2500);
  static const Duration _linkCheck = Duration(milliseconds: 100);

  final bool _isAndroid;
  Future<bool>? _taking;
  Completer<void>? _givenUp;
  var _linkFailed = false;

  /// Whether a headset was there and its link did not come up. The recorder
  /// must not try for it once more: dictation would start that much later.
  bool get linkFailed => _linkFailed;

  /// Takes the route and reports whether dictation has it. The recorder must
  /// then record as a call does and leave the mode and Bluetooth alone.
  /// False as well when [release] is called meanwhile.
  Future<bool> take() => _taking ??= _take(_givenUp = Completer<void>());

  Future<bool> _take(Completer<void> givenUp) async {
    _linkFailed = false;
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
    if (givenUp.isCompleted) return false;

    final modeSet = await safeAndroidRouteAction(
      () => manager.setMode(AndroidAudioHardwareMode.inCommunication),
      operation: 'set-in-communication',
      phase: _phase,
    );
    if (!modeSet) return false;
    // Listened to from before the link is asked for: it can be up at once.
    final link = StreamIterator(manager.scoAudioEventStream);
    final bool selected;
    final bool up;
    try {
      selected = await selectAndroidBluetoothRoute(manager, phase: _phase);
      up = await Future.any([
        selected ? _deviceActive(manager, givenUp) : _scoConnected(link),
        givenUp.future.then((_) => false),
        Future.delayed(_linkLimit, () => false),
      ]);
    } finally {
      unawaited(link.cancel());
    }
    DebugLogger.info(
      'android-dictation-bluetooth-route',
      scope: 'voice/audio-route',
      data: {'communicationDevice': selected, 'linkUp': up},
    );
    if (up && !givenUp.isCompleted) return true;
    _linkFailed = !givenUp.isCompleted;
    await _handBack(manager);
    return false;
  }

  /// Android 12 and later name a Bluetooth device as the communication device
  /// only while its link is up.
  Future<bool> _deviceActive(
    AndroidAudioManager manager,
    Completer<void> givenUp,
  ) async {
    final since = clock.now();
    while (true) {
      final active = await safeAndroidRouteCall(
        () async => (device: await manager.getCommunicationDevice()),
        operation: 'get-communication-device',
        phase: _phase,
      );
      if (active?.device?.type == AndroidAudioDeviceType.bluetoothSco) {
        return true;
      }
      if (active == null ||
          givenUp.isCompleted ||
          clock.now().difference(since) >= _linkLimit) {
        return false;
      }
      await Future<void>.delayed(_linkCheck);
    }
  }

  /// The older way says so in an event. The first may be about an earlier
  /// link, so only one that is up counts there.
  Future<bool> _scoConnected(StreamIterator<AndroidScoAudioEvent> link) async {
    for (var first = true; await link.moveNext(); first = false) {
      final state = link.current.currentState;
      if (state == AndroidScoAudioState.connected) return true;
      if (state == AndroidScoAudioState.error && !first) return false;
    }
    return false;
  }

  /// Hands the route back. A [take] still under way gives up and does so
  /// itself.
  Future<void> release() async {
    final taking = _taking;
    final givenUp = _givenUp;
    _taking = null;
    if (givenUp != null && !givenUp.isCompleted) givenUp.complete();
    if (taking == null || !await taking) return;
    await _handBack(AndroidAudioManager());
  }

  Future<void> _handBack(AndroidAudioManager manager) async {
    await clearAndroidVoiceRoute(manager, phase: _phase);
    await safeAndroidRouteAction(
      () => manager.setMode(AndroidAudioHardwareMode.normal),
      operation: 'restore-mode',
      phase: _phase,
    );
  }
}
