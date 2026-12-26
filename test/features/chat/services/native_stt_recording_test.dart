import 'dart:async';

import 'package:conduit/features/chat/services/native_stt_service.dart';
import 'package:conduit/platform/android_voice_route.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.cogwheel.conduit/native_stt');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const events = EventChannel('app.cogwheel.conduit/native_stt/events');
  setUp(
    () => messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(onListen: (_, _) {}),
    ),
  );
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockStreamHandler(events, null);
  });

  test(
    'cancellation belongs to one saved recording, not another owner',
    () async {
      final pending = <String, Completer<String>>{};
      final cancelled = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        final id = args['requestId'] as String;
        if (call.method == 'cancelRecordingTranscription') {
          cancelled.add(id);
          return null;
        }
        expect(args['pcm'], [1, 0, 2, 0]);
        expect(args['localeId'], 'en-US');
        return (pending[id] = Completer<String>()).future;
      });
      final first = NativeSttService();
      final second = NativeSttService();
      final bytes = Uint8List.fromList([1, 0, 2, 0]);
      final a = first.transcribeRecording(bytes, localeId: 'en-US');
      final b = second.transcribeRecording(bytes, localeId: 'en-US');
      await Future<void>.delayed(Duration.zero);
      final ids = pending.keys.toList();
      expect(ids, hasLength(2));
      await first.cancelRecordingTranscription();
      expect(cancelled, [ids.first]);
      pending[ids.first]!.complete('old result');
      pending[ids.last]!.complete('  amber tiles  ');
      expect(await a, 'old result');
      expect(await b, 'amber tiles');
      await second.cancelRecordingTranscription();
      expect(cancelled, [ids.first]);
    },
  );

  test('a refused start carries the code the device gave it', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'start'
          ? {
              'available': false,
              'reason': 'Refused',
              'code': 'IOS_SPEECH_UNAVAILABLE',
            }
          : null,
    );
    await expectLater(
      _PhoneSttService().startListening(),
      throwsA(
        isA<NativeSttException>().having(
          (error) => error.code,
          'code',
          'IOS_SPEECH_UNAVAILABLE',
        ),
      ),
    );
  });

  group('the dictation route', () {
    late List<Map<Object?, Object?>> starts;
    late _Route route;
    late NativeSttService service;
    setUp(() {
      starts = [];
      route = _Route();
      service = _PhoneSttService(route);
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'start') return null;
        starts.add(call.arguments as Map<Object?, Object?>);
        return {'available': true};
      });
    });

    test('is taken for dictation only, and told to the recognizer', () async {
      for (final call in [false, true]) {
        route.uses.clear();
        await service.startListening(preserveAudioSession: call);
        expect(route.uses.where((use) => use == 'take'), hasLength(call ? 0 : 1));
        expect(starts.last['bluetoothRoute'], call ? isNull : isTrue);
        await service.stopListening();
        expect(route.uses.last, 'release');
      }
    });

    test('starts no recognizer when it is stopped while it waits', () async {
      final taken = Completer<bool>();
      route.taken = taken.future;
      final refused = expectLater(
        service.startListening(),
        throwsA(isA<NativeSttException>()),
      );
      await pumpEventQueue();
      expect(route.uses.last, 'take');
      await service.stopListening();
      taken.complete(true);
      await refused;
      expect(starts, isEmpty);
      expect(route.uses.last, 'release');
    });

    test('and the recognizer of the next dictation stay when the one stopped '
        'before it ends', () async {
      final first = Completer<bool>();
      route.taken = first.future;
      final refused = expectLater(
        service.startListening(),
        throwsA(isA<NativeSttException>()),
      );
      await pumpEventQueue();
      await service.stopListening();
      route.taken = Future.value(true);
      var ended = false;
      final heard = await service.startListening();
      heard.listen((_) {}, onDone: () => ended = true);
      route.uses.clear();

      first.complete(false);
      await refused;
      await pumpEventQueue();
      expect(starts, hasLength(1));
      expect(route.uses, isEmpty);
      expect(ended, isFalse);
    });

    test('starts no recognizer when it is stopped while the last one still '
        'stops', () async {
      final stopped = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'stop') await stopped.future;
        if (call.method != 'start') return null;
        starts.add(call.arguments as Map<Object?, Object?>);
        return {'available': true};
      });
      final refused = expectLater(
        service.startListening(),
        throwsA(isA<NativeSttException>()),
      );
      final stopping = service.stopListening();
      stopped.complete();
      await stopping;
      await refused;
      expect(starts, isEmpty);
      expect(route.uses, isNot(contains('take')));
    });
  });

  test('empty transcription reports a retryable failure', () async {
    var attempts = 0;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => ++attempts == 1 ? ' ' : 'four tiles',
    );
    final service = NativeSttService();
    final bytes = Uint8List.fromList([1, 0]);
    await expectLater(
      service.transcribeRecording(bytes),
      throwsA(isA<NativeSttException>()),
    );
    expect(await service.transcribeRecording(bytes), 'four tiles');
  });

  test(
    'an old completion cannot clear a newer request after cancellation',
    () async {
      final pending = <Completer<String>>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancelRecordingTranscription') return null;
        final result = Completer<String>();
        pending.add(result);
        return result.future;
      });
      final service = NativeSttService();
      final bytes = Uint8List.fromList([1, 0]);
      final first = service.transcribeRecording(bytes);
      await Future<void>.delayed(Duration.zero);
      await service.cancelRecordingTranscription();
      final second = service.transcribeRecording(bytes);
      await Future<void>.delayed(Duration.zero);
      pending.first.complete('old');
      await first;
      await expectLater(
        service.transcribeRecording(bytes),
        throwsA(isA<NativeSttException>()),
      );
      pending.last.complete('new');
      expect(await second, 'new');
    },
  );
}

class _PhoneSttService extends NativeSttService {
  _PhoneSttService([AndroidDictationRoute? route])
    : super(dictationRoute: route);

  @override
  bool get isSupportedPlatform => true;
}

class _Route extends Fake implements AndroidDictationRoute {
  final uses = <String>[];
  Future<bool> taken = Future.value(true);

  @override
  Future<bool> take() {
    uses.add('take');
    return taken;
  }

  @override
  Future<void> release() async => uses.add('release');
}
