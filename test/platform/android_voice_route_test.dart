import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:checks/checks.dart';
import 'package:conduit/platform/android_voice_route.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Type numbers are Android's `AudioDeviceInfo.TYPE_*`.
const _builtInSpeaker = 2;
const _bluetoothSco = 7;
const _builtInMic = 15;

const _normal = 0;
const _inCall = 2;
const _inCommunication = 3;

/// `AudioManager.SCO_AUDIO_STATE_*`.
const _linkError = -1;
const _linkDown = 0;
const _linkUp = 1;
const _linkConnecting = 2;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.ryanheise.android_audio_manager');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late int mode;
  late List<int> inputs;
  late bool takesDevice;
  late List<String> changes;
  Completer<void>? modeGate;

  /// What reads back as the communication device, and how often it was asked.
  late int? active;
  late int reads;

  /// Android's own word on the hands-free link.
  void link(int state) => unawaited(
    messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(
        MethodCall('onScoAudioStateUpdated', [state, _linkDown]),
      ),
      (_) {},
    ),
  );

  setUp(() {
    active = _bluetoothSco;
    reads = 0;
    mode = _normal;
    inputs = [_builtInMic, _bluetoothSco];
    takesDevice = true;
    changes = [];
    modeGate = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as List<dynamic>? ?? const [];
      switch (call.method) {
        case 'getDevices':
          return [for (final type in inputs) _device(type)];
        case 'getAvailableCommunicationDevices':
          return [_device(_builtInSpeaker), _device(_bluetoothSco)];
        case 'getMode':
          return mode;
        case 'setMode':
          await modeGate?.future;
          mode = args.single as int;
          changes.add('mode $mode');
        case 'setCommunicationDevice':
          changes.add('device ${args.single}');
          return takesDevice;
        case 'getCommunicationDevice':
          reads++;
          return active == null ? null : _device(active!);
        case 'startBluetoothSco' ||
            'stopBluetoothSco' ||
            'clearCommunicationDevice':
          changes.add(call.method);
      }
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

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
        'clearCommunicationDevice',
        'stopBluetoothSco',
        'mode $_normal',
      ]);

      changes.clear();
      await route.release();
      check(changes).isEmpty();
    },
  );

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

  test('waits until Android 12 and later name the headset', () {
    fakeAsync((async) {
      active = _builtInSpeaker;
      final taken = taking(async, AndroidDictationRoute(isAndroid: true));
      check(taken()).isNull();

      active = _bluetoothSco;
      async.elapse(const Duration(milliseconds: 100));
      check(taken()).equals(true);
    });
  });

  test('waits for the link where Android 11 and older only have SCO', () {
    fakeAsync((async) {
      takesDevice = false;
      // Left from an earlier link.
      AndroidAudioManager();
      link(_linkError);
      async.flushMicrotasks();
      final taken = taking(async, AndroidDictationRoute(isAndroid: true));
      check(changes.last).equals('startBluetoothSco');
      check(taken()).isNull();
      link(_linkConnecting);
      check(taken()).isNull();

      link(_linkUp);
      check(taken()).equals(true);
      check(reads).equals(0);
    });
  });

  for (final (name, device, end) in [
    ('the device never becomes active', true, null),
    ('the link never comes up', false, null),
    ('the link fails', false, _linkError),
  ]) {
    test('gives everything back when $name', () {
      fakeAsync((async) {
        takesDevice = device;
        active = _builtInSpeaker;
        final route = AndroidDictationRoute(isAndroid: true);
        link(_linkDown);
        async.flushMicrotasks();
        final taken = taking(async, route);
        check(taken()).isNull();
        end == null ? async.elapse(const Duration(seconds: 2)) : link(end);

        check(taken()).equals(false);
        check(route.linkFailed).isTrue();
        check(mode).equals(_normal);
        check(changes.sublist(changes.length - 3)).deepEquals([
          'clearCommunicationDevice',
          'stopBluetoothSco',
          'mode $_normal',
        ]);
        changes.clear();
        unawaited(route.release());
        async.elapse(const Duration(seconds: 5));
        check(changes).isEmpty();
      });
    });
  }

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
    ('no Bluetooth microphone', () => inputs = [_builtInMic]),
    ('a call in progress', () => mode = _inCall),
  ]) {
    test('changes nothing with $name', () async {
      arrange();
      final route = AndroidDictationRoute(isAndroid: true);

      check(await route.take()).isFalse();
      await route.release();
      check(changes).isEmpty();
    });
  }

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
  });
}

Map<String, Object?> _device(int type) => {
  'id': type,
  'productName': 'device-$type',
  'address': null,
  'isSource': true,
  'isSink': true,
  'sampleRates': <int>[],
  'channelMasks': <int>[],
  'channelIndexMasks': <int>[],
  'channelCounts': <int>[],
  'encodings': <int>[],
  'type': type,
};
