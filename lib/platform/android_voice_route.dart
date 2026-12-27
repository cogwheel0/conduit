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

/// The route of one dictation: the Bluetooth microphone when one is
/// connected, taken as a call takes it, and nothing otherwise.
///
/// Only Android 12 and newer: they name the communication device and say when
/// its link is up. Older ones have neither, and get no route from here.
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

  /// The latest route handed back, or on its way back.
  Future<void>? _released;
  var _linkFailed = false;

  /// Whether Android refused to take a route back. Of the app, not of one
  /// route: the next dictation may use another one, and finds the audio mode as
  /// this one left it.
  static var _owed = false;

  /// Whether a headset was there and its link did not come up. The recorder
  /// must not try for it once more: dictation would start that much later.
  bool get linkFailed => _linkFailed;

  /// Takes the route and reports whether dictation has it. The recorder must
  /// then record as a call does and leave the mode and Bluetooth alone.
  /// False as well when [release] is called meanwhile.
  Future<bool> take() =>
      _taking ??= _take(_givenUp = Completer<void>(), _released);

  Future<bool> _take(Completer<void> givenUp, Future<void>? released) async {
    _linkFailed = false;
    if (!_isAndroid) return false;
    await released;
    final manager = AndroidAudioManager();
    if (_owed) await _handBack(manager);
    final devices = await safeAndroidRouteCall(
      () => manager.getAvailableCommunicationDevices(),
      operation: 'get-communication-devices',
      phase: _phase,
    );
    final connected =
        devices?.any((d) => d.type == AndroidAudioDeviceType.bluetoothSco) ??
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
    final up =
        !givenUp.isCompleted &&
        await selectAndroidCommunicationDevice(
          manager,
          AndroidAudioDeviceType.bluetoothSco,
          phase: _phase,
        ) &&
        await Future.any([
          _deviceActive(manager, givenUp),
          givenUp.future.then((_) => false),
          Future.delayed(_linkLimit, () => false),
        ]);
    DebugLogger.info(
      'android-dictation-bluetooth-route',
      scope: 'voice/audio-route',
      data: {'linkUp': up},
    );
    if (up && !givenUp.isCompleted) return true;
    _linkFailed = !givenUp.isCompleted;
    await _handBack(manager);
    return false;
  }

  /// Android names a Bluetooth device as the communication device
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

  /// Hands the route back, and waits for that also when an earlier release
  /// began it. A [take] still under way gives up and does so itself.
  Future<void> release() async {
    final taking = _taking;
    _taking = null;
    if (_givenUp case final givenUp? when !givenUp.isCompleted) {
      givenUp.complete();
    }
    if (taking != null) _released = _afterTaking(taking);
    await _released;
  }

  Future<void> _afterTaking(Future<bool> taking) async {
    if (await taking) await _handBack(AndroidAudioManager());
  }

  static Future<void> _handBack(AndroidAudioManager manager) async {
    final cleared = await safeAndroidRouteAction(
      () => manager.clearCommunicationDevice(),
      operation: 'clear-communication-device',
      phase: _phase,
    );
    final restored = await safeAndroidRouteAction(
      () => manager.setMode(AndroidAudioHardwareMode.normal),
      operation: 'restore-mode',
      phase: _phase,
    );
    _owed = !cleared || !restored;
  }
}
