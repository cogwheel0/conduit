import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_microphone.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_speech.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_mode_ports.dart';
import 'package:test/test.dart';

/// What the engine was told, and a step the test can hold.
final class _Engine implements VoiceModeSpeech {
  final told = <String>[];
  Completer<void>? gate;

  /// Whether the reply would be heard now.
  bool sounding = false;

  Future<void> _tell(String what) async {
    told.add(what);
    await gate?.future;
  }

  @override
  Future<void> feedStreamingText(String accumulatedText) =>
      _tell('feed $accumulatedText');
  @override
  Future<void> finishStreamingTts({String? finalText}) =>
      _tell('finish $finalText');

  @override
  Future<void> pause() async {
    told.add('pause');
    sounding = false;
  }

  @override
  Future<void> resume() async {
    told.add('resume');
    sounding = true;
  }

  Object? startError;

  @override
  Future<void> startStreamingTts({bool again = false, Object? speaker}) async {
    await _tell(again ? 'start again' : 'start');
    if (startError case final error?) throw error;
  }

  @override
  Future<void> stop() async {
    told.add('stop');
    sounding = false;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  late _Engine engine;
  late MicrophoneFacts facts;
  late ChatVoiceSpeech speech;
  late List<Object> lost;

  setUp(() {
    engine = _Engine();
    facts = MicrophoneFacts(() => unawaited(speech.look()));
    lost = [];
    speech = ChatVoiceSpeech(engine, facts, (error, _) => lost.add(error))
      ..open();
  });

  Future<void> speaking() async {
    await speech.say('The kettle');
    engine.sounding = true;
    await speech.begins();
    engine.told.clear();
  }

  final ways = <(String, void Function(), void Function())>[
    ('a pause', () => facts.pause(), () => facts.comeBack()),
    (
      'a hold',
      () => facts.hold(SystemHold.call),
      () => facts.giveBack(SystemHold.call),
    ),
  ];
  for (final (name, hold, release) in ways) {
    test('$name holds what comes, and the way back says it once', () async {
      await speaking();
      hold();
      await pumpEventQueue();
      check(engine.told).deepEquals(['pause']);
      await speech.say('The kettle is');
      await speech.say('The kettle is ready.', whole: true);
      check(engine.told).deepEquals(['pause']);

      release();
      await pumpEventQueue();
      check(engine.told)
          .deepEquals(['pause', 'finish The kettle is ready.', 'resume']);
    });

    test('$name during the way back keeps it quiet, however often', () async {
      await speaking();
      hold();
      await pumpEventQueue();
      await speech.say('The kettle is ready.');
      final gate = engine.gate = Completer<void>();
      release();
      await pumpEventQueue();
      check(engine.told.last).equals('feed The kettle is ready.');

      hold();
      await pumpEventQueue();
      check(engine.told.last).equals('pause');
      engine.gate = null;
      gate.complete();
      await pumpEventQueue();
      check(engine.sounding).isFalse();
      check(engine.told).not((it) => it.contains('resume'));

      release();
      await pumpEventQueue();
      check(engine.told.last).equals('resume');
      check(engine.told.where((told) => told == 'resume')).length.equals(1);
    });
  }

  for (final (name, hold, release) in ways) {
    test('$name before the first sound stops the reply, and it is said whole '
        'on the way back', () async {
      await speech.say('The kettle');
      hold();
      await pumpEventQueue();
      check(engine.told).deepEquals(['feed The kettle', 'stop']);
      // Told late, of what was stopped.
      await speech.begins();
      await speech.say('The kettle is ready.', whole: true);
      check(engine.told).deepEquals(['feed The kettle', 'stop']);

      engine.told.clear();
      release();
      await pumpEventQueue();
      check(engine.told)
          .deepEquals(['start again', 'finish The kettle is ready.']);
      await speech.begins();
      hold();
      await pumpEventQueue();
      release();
      await pumpEventQueue();
      check(engine.told.skip(2)).deepEquals(['pause', 'resume']);
    });
  }

  test('a reply begun anew is given its words only once the engine is ready, '
      'also when held again meanwhile', () async {
    await speech.say('The kettle');
    facts.pause();
    await pumpEventQueue();
    engine.told.clear();
    final gate = engine.gate = Completer<void>();
    facts.comeBack();
    await pumpEventQueue();
    await speech.say('The kettle is');
    check(engine.told).deepEquals(['start again']);
    facts.pause();
    await pumpEventQueue();
    engine.gate = null;
    gate.complete();
    await pumpEventQueue();
    check(engine.told.where((told) => told.startsWith('feed'))).isEmpty();

    engine.told.clear();
    facts.comeBack();
    await pumpEventQueue();
    check(engine.told).deepEquals(['start again', 'feed The kettle is']);
  });

  test('an engine that does not begin anew is told of', () async {
    await speech.say('The kettle');
    facts.pause();
    await pumpEventQueue();
    engine.startError = StateError('no voice');
    facts.comeBack();
    await pumpEventQueue();
    check(lost).single.isA<StateError>();
  });

  test('a reply that came whole while held, and never began, is not resumed',
      () async {
    facts.pause();
    await pumpEventQueue();
    await speech.say('Ready.', whole: true);
    engine.told.clear();
    facts.comeBack();
    await pumpEventQueue();
    check(engine.told).deepEquals(['finish Ready.']);
  });

  test('another reply during the way back takes nothing of the old one',
      () async {
    await speaking();
    facts.pause();
    await pumpEventQueue();
    await speech.say('The kettle is ready.');
    final gate = engine.gate = Completer<void>();
    facts.comeBack();
    await pumpEventQueue();
    speech.open();
    engine
      ..gate = null
      ..told.clear();
    gate.complete();
    await pumpEventQueue();
    check(engine.told).isEmpty();
  });

  for (final begun in [false, true]) {
    test('nothing is said once somebody hung up, though it had '
        '${begun ? '' : 'not '}begun', () async {
      begun ? await speaking() : await speech.say('The kettle');
      engine.told.clear();
      facts.hangUp();
      await speech.end();
      check(engine.told).deepEquals(['stop']);
      await speech.say('The kettle is ready.', whole: true);
      facts.comeBack();
      await pumpEventQueue();
      check(engine.told).deepEquals(['stop']);
    });
  }
}
