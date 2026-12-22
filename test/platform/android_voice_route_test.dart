import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/android_voice_route.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Type numbers are Android's `AudioDeviceInfo.TYPE_*`.
const _builtInSpeaker = 2;
const _bluetoothSco = 7;
const _builtInMic = 15;

const _normal = 0;
const _inCall = 2;
const _inCommunication = 3;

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

  setUp(() {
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

  test('falls back to SCO where Android does not take the device', () async {
    takesDevice = false;

    check(await AndroidDictationRoute(isAndroid: true).take()).isTrue();
    check(changes.last).equals('startBluetoothSco');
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
    await taking;
    await releasing;

    check(mode).equals(_normal);
    check(changes).contains('clearCommunicationDevice');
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
