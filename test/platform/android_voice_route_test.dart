import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/android_voice_route.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Type numbers are Android's `AudioDeviceInfo.TYPE_*`.
const _builtInSpeaker = 2;
const _bluetoothSco = 7;
const _bleHeadset = 26;

const _normal = 0;
const _inCall = 2;
const _inCommunication = 3;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.ryanheise.android_audio_manager');
  const route = MethodChannel('app.cogwheel.conduit/voice_route');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late int mode;

  /// Whether Android refuses to leave communication mode.
  late bool refusesNormal;
  late List<int> devices;

  /// Android 11 and older have no communication devices.
  late bool android12;
  late List<String> changes;
  Completer<void>? modeGate;

  /// Android takes its time for what is chosen, or given back.
  Completer<void>? chooseGate;
  Completer<void>? giveBackGate;

  /// What reads back as the communication device, and how often it was asked.
  late int? active;
  late int reads;

  setUp(() {
    active = _bluetoothSco;
    reads = 0;
    mode = _normal;
    refusesNormal = false;
    devices = [_builtInSpeaker, _bluetoothSco];
    android12 = true;
    changes = [];
    modeGate = chooseGate = giveBackGate = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as List<dynamic>? ?? const [];
      switch (call.method) {
        case 'getMode':
          return mode;
        case 'setMode':
          await modeGate?.future;
          if (refusesNormal && args.single == _normal) {
            throw PlatformException(code: 'refused');
          }
          mode = args.single as int;
          changes.add('mode $mode');
        case 'startBluetoothSco' || 'stopBluetoothSco':
          changes.add(call.method);
      }
      return null;
    });
  });
  setUp(() {
    messenger.setMockMethodCallHandler(route, (call) async {
      switch (call.method) {
        case 'communicationDeviceTypes':
          return android12 ? devices : const <int>[];
        case 'communicationDeviceType':
          reads++;
          return active;
        case 'chooseCommunicationDevice':
          await chooseGate?.future;
          final wanted = (call.arguments as List<dynamic>).cast<int>();
          final chosen = wanted.where(devices.contains).firstOrNull;
          if (chosen != null) changes.add('device $chosen');
          return chosen;
        case 'giveBackCommunicationDevice':
          await giveBackGate?.future;
          changes.add('given back');
      }
      return null;
    });
  });
  tearDown(() {
    messenger
      ..setMockMethodCallHandler(channel, null)
      ..setMockMethodCallHandler(route, null);
  });

  test(
    'dictation takes a connected Bluetooth microphone and gives it back',
    () async {
      final route = AndroidDictationRoute(isAndroid: true);

      check(await route.take()).isTrue();
      check(changes)
          .deepEquals(['mode $_inCommunication', 'device $_bluetoothSco']);

      changes.clear();
      await route.release();
      check(changes).deepEquals([
        'given back',
        'mode $_normal',
      ]);

      changes.clear();
      await route.release();
      check(changes).isEmpty();
    },
  );

  test('dictation takes a headset over LE Audio, also where it is both', () async {
    for (final there in [
      [_builtInSpeaker, _bleHeadset],
      [_bluetoothSco, _bleHeadset],
    ]) {
      devices = there;
      active = _bleHeadset;
      changes.clear();
      final route = AndroidDictationRoute(isAndroid: true);
      check(await route.take()).isTrue();
      check(changes).contains('device $_bleHeadset');
      await route.release();
    }
  });

  test('a stop while Android still chooses gives back after it, and the next '
      'dictation waits for that', () async {
    final choosing = chooseGate = Completer<void>();
    final route = AndroidDictationRoute(isAndroid: true);
    final taking = route.take();
    await pumpEventQueue();
    final givingBack = giveBackGate = Completer<void>();
    final releasing = route.release();
    final next = route.take();
    await pumpEventQueue();
    check(changes).deepEquals(['mode $_inCommunication']);

    choosing.complete();
    await pumpEventQueue();
    // The mode isn't set before the device is back.
    check(changes)
        .deepEquals(['mode $_inCommunication', 'device $_bluetoothSco']);

    givingBack.complete();
    check(await taking).isFalse();
    await releasing;
    check(await next).isTrue();
    check(changes.skip(2)).deepEquals([
      'given back',
      'mode $_normal',
      'mode $_inCommunication',
      'device $_bluetoothSco',
    ]);
  });

  /// Begins to take the route, and gives what became of it.
  bool? Function() taking(FakeAsync async, AndroidDictationRoute route) {
    bool? taken;
    unawaited(route.take().then((value) => taken = value));
    async.elapse(const Duration(milliseconds: 500));
    return () {
      async.elapse(Duration.zero);
      return taken;
    };
  }

  test('waits until Android names the headset', () {
    fakeAsync((async) {
      active = _builtInSpeaker;
      final taken = taking(async, AndroidDictationRoute(isAndroid: true));
      check(taken()).isNull();

      active = _bluetoothSco;
      async.elapse(const Duration(milliseconds: 100));
      check(taken()).equals(true);
    });
  });

  test('gives everything back when the headset never answers', () {
    fakeAsync((async) {
      active = _builtInSpeaker;
      final route = AndroidDictationRoute(isAndroid: true);
      final taken = taking(async, route);
      check(taken()).isNull();
      async.elapse(const Duration(seconds: 2));

      check(taken()).equals(false);
      check(route.linkFailed).isTrue();
      check(changes.sublist(changes.length - 2))
          .deepEquals(['given back', 'mode $_normal']);
      changes.clear();
      unawaited(route.release());
      async.elapse(const Duration(seconds: 5));
      check(changes).isEmpty();
    });
  });

  test('a stop while the link comes up ends the wait at once', () {
    fakeAsync((async) {
      active = _builtInSpeaker;
      final route = AndroidDictationRoute(isAndroid: true);
      final taken = taking(async, route);
      var released = false;
      unawaited(route.release().then((_) => released = true));

      check(taken()).equals(false);
      check(released).isTrue();
      check(route.linkFailed).isFalse();
      check(mode).equals(_normal);
      final asked = reads;
      async.elapse(const Duration(seconds: 5));
      check(reads).isLessOrEqual(asked + 1);
      check(mode).equals(_normal);
    });
  });

  for (final (name, arrange) in <(String, void Function())>[
    ('no headset', () => devices = [_builtInSpeaker]),
    ('Android 11 and older', () => android12 = false),
    ('a call in progress', () => mode = _inCall),
  ]) {
    test('changes nothing with $name', () async {
      arrange();
      final route = AndroidDictationRoute(isAndroid: true);

      check(await route.take()).isFalse();
      check(route.linkFailed).isFalse();
      await route.release();
      check(changes).isEmpty();
    });
  }

  test('a second release, and the next take, wait until the route is back', () async {
    final route = AndroidDictationRoute(isAndroid: true);
    await route.take();
    changes.clear();
    final gate = modeGate = Completer<void>();

    final first = route.release();
    var released = false;
    final second = route.release().then((_) => released = true);
    final next = route.take();
    await pumpEventQueue();
    check(released).isFalse();
    check(changes).deepEquals(['given back']);

    gate.complete();
    await first;
    await second;
    check(await next).isTrue();
    check(changes).deepEquals([
      'given back',
      'mode $_normal',
      'mode $_inCommunication',
      'device $_bluetoothSco',
    ]);
  });

  test('a route Android did not take back is given back at the next start, '
      'by any dictation', () async {
    final first = AndroidDictationRoute(isAndroid: true);
    await first.take();
    refusesNormal = true;
    await first.release();
    check(mode).equals(_inCommunication);
    refusesNormal = false;

    final next = AndroidDictationRoute(isAndroid: true);
    check(await next.take()).isTrue();
    await next.release();
    check(mode).equals(_normal);

    // Made up for once: a call's mode is left alone again.
    mode = _inCommunication;
    changes.clear();
    check(await next.take()).isFalse();
    check(changes).isEmpty();
  });

  test('a stop while the route is being taken still gives it back', () async {
    final gate = modeGate = Completer<void>();
    final route = AndroidDictationRoute(isAndroid: true);

    final taking = route.take();
    await pumpEventQueue();
    final releasing = route.release();
    gate.complete();
    check(await taking).isFalse();
    await releasing;

    check(mode).equals(_normal);
    // The headset is not asked for any more.
    check(changes).not((it) => it.contains('device $_bluetoothSco'));
  });
}
