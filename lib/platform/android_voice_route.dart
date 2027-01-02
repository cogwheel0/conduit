import 'dart:async';
import 'dart:io' show Platform;

import 'package:clock/clock.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/services.dart' show MethodChannel;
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

/// Android's numbers for the devices a voice can be routed to
/// (`AudioDeviceInfo.TYPE_*`). `audio_session` has no name for [bleHeadset].
abstract final class AndroidVoiceDevice {
  static const int builtInSpeaker = 2;
  static const int bluetoothSco = 7;

  /// A headset over Bluetooth LE Audio.
  static const int bleHeadset = 26;

  /// Where one is both, LE Audio is taken, as the recorder takes it by itself.
  static const List<int> headsets = [bleHeadset, bluetoothSco];
}

// Android can hold who chooses a device, gives it back, asks for it or sets the
// mode meanwhile, so none of it goes through `audio_session`, which is on the thread
// that draws.
const _route = MethodChannel('app.cogwheel.conduit/voice_route');

/// The types of the communication devices there are: none on Android 11 and older,
/// null when Android didn't say.
Future<List<int>?> readAndroidCommunicationDevices({required String phase}) =>
    safeAndroidRouteCall(
      () async =>
          await _route.invokeListMethod<int>('communicationDeviceTypes') ??
          const [],
      operation: 'get-communication-devices',
      phase: phase,
    );

/// The type of the communication device in use, null within for none; null
/// itself when Android didn't say.
Future<({int? type})?> readAndroidCommunicationDevice({
  required String phase,
}) => safeAndroidRouteCall(
  () async => (type: await _route.invokeMethod<int>('communicationDeviceType')),
  operation: 'get-communication-device',
  phase: phase,
);

/// Chooses a communication device of the first of [types] that the platform has and
/// takes, and gives its type, or null. Android 11 and older have no such devices.
Future<int?> chooseAndroidCommunicationDevice(
  List<int> types, {
  required String phase,
}) async {
  final chosen = await safeAndroidRouteCall(
    () async => (
      type: await _route.invokeMethod<int>('chooseCommunicationDevice', types),
    ),
    operation: 'set-communication-device',
    phase: phase,
    data: {'deviceTypes': types},
  );
  return chosen?.type;
}

/// Gives back what [chooseAndroidCommunicationDevice] chose, and reports whether the
/// platform did.
Future<bool> giveBackAndroidCommunicationDevice({
  required String phase,
  String operation = 'clear-communication-device',
}) => safeAndroidRouteAction(
  () => _route.invokeMethod<void>('giveBackCommunicationDevice'),
  operation: operation,
  phase: phase,
);

/// Whether no call has the audio mode, null when Android didn't say.
Future<bool?> readAndroidModeIsNormal({required String phase}) =>
    safeAndroidRouteCall(
      () async => await _route.invokeMethod<int>('audioMode') == 0,
      operation: 'get-mode',
      phase: phase,
    );

/// Asks for communication mode, or no longer, and reports whether the platform
/// took it.
Future<bool> setAndroidCommunicationMode(
  bool on, {
  required String phase,
}) => safeAndroidRouteAction(
  () => _route.invokeMethod<void>('setCommunicationMode', on),
  operation: on ? 'set-in-communication' : 'restore-mode',
  phase: phase,
);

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
    if (_owed) await _handBack();
    final devices = await readAndroidCommunicationDevices(phase: _phase);
    if (devices == null || !devices.any(AndroidVoiceDevice.headsets.contains)) {
      return false;
    }
    // Any other mode belongs to a call, whose route this must not move.
    if (await readAndroidModeIsNormal(phase: _phase) != true) return false;
    if (givenUp.isCompleted) return false;

    if (!await setAndroidCommunicationMode(true, phase: _phase)) return false;
    final chosen = givenUp.isCompleted
        ? null
        : await chooseAndroidCommunicationDevice(
            AndroidVoiceDevice.headsets,
            phase: _phase,
          );
    final up =
        chosen != null &&
        await Future.any([
          _deviceActive(chosen, givenUp),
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
    await _handBack();
    return false;
  }

  /// Android names a [AndroidVoiceDevice.bluetoothSco] device as the communication
  /// device only while its link is up, and one over LE Audio from the choice on.
  Future<bool> _deviceActive(int type, Completer<void> givenUp) async {
    final since = clock.now();
    while (true) {
      final active = await readAndroidCommunicationDevice(phase: _phase);
      if (active?.type == type) {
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
    if (await taking) await _handBack();
  }

  static Future<void> _handBack() async {
    final cleared = await giveBackAndroidCommunicationDevice(phase: _phase);
    final restored = await setAndroidCommunicationMode(false, phase: _phase);
    _owed = !cleared || !restored;
  }
}
