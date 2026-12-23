import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/gpt_live_call_engine.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_bridge_transport.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_ports.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_state.dart';
import 'package:conduit_core/voice/voice_session.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

final class _Media implements RealtimeWebRtcMediaPort {
  final _messages = StreamController<String>.broadcast();
  final _states = StreamController<RealtimeMediaState>.broadcast();
  final _levels = StreamController<RealtimeMediaLevels>.broadcast();
  final sent = <Map<String, Object?>>[];
  String? answer;
  bool? microphone;
  var closed = false;

  void receive(Map<String, Object?> event) => _messages.add(jsonEncode(event));

  void hears({required double input, required double output}) =>
      _levels.add((input: input, output: output));

  List<String> get types => [
    for (final event in sent) event['type']! as String,
  ];

  @override
  Future<String> createOffer({String dataChannel = 'oai-events'}) async =>
      'v=0\r\noffer\r\n';

  @override
  Future<void> acceptAnswer(String sdp) async => answer = sdp;

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Stream<RealtimeMediaState> get states => _states.stream;

  @override
  Stream<RealtimeMediaLevels> get levels => _levels.stream;

  @override
  void send(String message) =>
      sent.add(jsonDecode(message) as Map<String, Object?>);

  @override
  void setMicrophoneEnabled(bool enabled) => microphone = enabled;

  @override
  Future<void> close() async => closed = true;
}

final class _Turn implements DelegatedTurn {
  final _changes = StreamController<DelegatedTurnState>.broadcast();
  var cancelled = false;
  Completer<void>? cancelGate;

  @override
  String? get assistantMessageId => 'answer-1';

  @override
  var state = DelegatedTurnState.working;

  @override
  var answer = '';

  void move(DelegatedTurnState next, {String answer = ''}) {
    state = next;
    this.answer = answer;
    _changes.add(next);
  }

  @override
  Stream<DelegatedTurnState> get changes => _changes.stream;

  var closed = false;

  @override
  void close() => closed = true;

  @override
  Future<void> cancel() async {
    cancelled = true;
    await cancelGate?.future;
    move(DelegatedTurnState.cancelled);
  }
}

final class _Host implements BridgeCallHost {
  final requests = <(String, String?)>[];
  final turns = <_Turn>[];
  Completer<void>? gate;

  @override
  List<Map<String, String>> chatSnapshot() => const [];

  @override
  Future<void> recordExchange(RealtimeVoiceExchange exchange) async {}

  @override
  Future<void> mergeSpeech(String id, Map<String, Object?> voice) async {}

  @override
  Future<DelegatedTurn> delegate(
    String text, {
    required Map<String, Object?> userVoice,
    String? spokenContext,
  }) async {
    requests.add((text, spokenContext));
    await gate?.future;
    final turn = _Turn();
    turns.add(turn);
    return turn;
  }

  @override
  void notice(ChatVoiceModeNotice notice) {}
}

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late _Media media;
  late _Host host;
  late GptLiveCallEngine engine;
  late List<(String, List<Map<String, Object?>>)> opened;

  Future<void> start() async {
    final connecting = engine.connect();
    await _settle();
    media.receive({
      'type': 'session.started',
      'session': {'id': 'sess-1'},
    });
    await connecting;
  }

  setUp(() async {
    media = _Media();
    host = _Host();
    opened = [];
    engine = GptLiveCallEngine(
      media: media,
      host: host,
      callId: 'call',
      // These tests end calls without the session confirming it.
      closeTimeout: const Duration(milliseconds: 20),
      history: const [
        {
          'type': 'message',
          'role': 'user',
          'content': [
            {'type': 'input_text', 'text': 'Earlier'},
          ],
        },
      ],
      open: (offer, history) async {
        opened.add((offer, history));
        return 'v=0\r\nanswer\r\n';
      },
    );
  });

  void says(String text) =>
      media.receive({'type': 'session.input_transcript.delta', 'delta': text});

  void voiceSays(String text) =>
      media.receive({'type': 'session.output_transcript.delta', 'delta': text});

  void delegates(String id) => media.receive({
    'type': 'session.delegation.created',
    'delegation': {'id': id, 'type': 'delegation', 'target': 'client'},
  });

  test('opens through Hermes with the offer as it is, and goes live', () async {
    await start();

    check(opened.single.$1).equals('v=0\r\noffer\r\n');
    check(opened.single.$2).length.equals(1);
    check(media.answer).equals('v=0\r\nanswer\r\n');
    check(engine.state.phase).equals(RealtimeCallPhase.live);
    await engine.end();
  });

  test(
    'a delegated request is the latest words, with the conversation',
    () async {
      await start();
      says('Plan my ');
      says('day');
      voiceSays('Sure, which day?');
      says('Tomorrow, please.');
      delegates('del-1');
      await _settle();

      final (request, context) = host.requests.single;
      check(request).equals('Tomorrow, please.');
      check(context).equals(
        'User: Plan my day\nVoice assistant: Sure, which day?\n'
        'User: Tomorrow, please.',
      );
      final thinking = media.sent.singleWhere(
        (event) => event['type'] == 'session.thinking.append',
      );
      check(thinking['delegation_id']).equals('del-1');
      check(engine.state.working).isTrue();

      host.turns.single.move(
        DelegatedTurnState.completed,
        answer: 'Gym at 7. Lunch at noon.',
      );
      await _settle();
      final commentary = media.sent.where(
        (event) => event['type'] == 'session.commentary.append',
      );
      check(commentary.single).deepEquals({
        'type': 'session.commentary.append',
        'event_id': commentary.single['event_id'],
        'delegation_id': 'del-1',
        'content': 'Gym at 7. Lunch at noon.',
      });
      check(engine.state.working).isFalse();
      await engine.end();
    },
  );

  test('every event carries its own id', () async {
    await start();
    engine
      ..setMuted(true)
      ..setMuted(false);

    final ids = media.sent.map((event) => event['event_id']).toSet();
    check(ids).length.equals(media.sent.length);
    await engine.end();
  });

  test('a turn waiting in the chat is said once', () async {
    await start();
    says('Delete the old files');
    delegates('del-1');
    await _settle();

    host.turns.single.move(DelegatedTurnState.approval);
    host.turns.single.move(DelegatedTurnState.approval);
    await _settle();

    check(media.sent.where((e) => e['type'] == 'session.commentary.append'))
        .length
        .equals(1);
    check(engine.state.approval).isTrue();
    await engine.end();
  });

  test('a newer request stops the one still running', () async {
    await start();
    says('First thing');
    delegates('del-1');
    await _settle();
    says(' and then another');
    delegates('del-2');
    await _settle();

    check(host.turns.first.cancelled).isTrue();
    check(host.requests).length.equals(2);
    await engine.end();
  });

  test('a request replaced while the one before it stops is never sent',
      () async {
    await start();
    says('First thing');
    delegates('del-1');
    await _settle();
    final stopping = host.turns.single.cancelGate = Completer<void>();

    says(' and then another');
    delegates('del-2');
    await _settle();
    says(' no, this');
    delegates('del-3');
    await _settle();
    // The chat takes the newest only once the first answer has stopped.
    check(host.requests).length.equals(1);
    stopping.complete();
    await _settle();

    // del-2 was replaced while del-1 was still stopping.
    check(host.requests).length.equals(2);
    await engine.end();
  });

  test('a paused call holds what the voice would say until it resumes',
      () async {
    await start();
    says('Plan my day');
    delegates('del-1');
    await _settle();
    engine.setPaused(true);

    host.turns.single.move(DelegatedTurnState.completed, answer: 'Gym at 7.');
    await _settle();
    check(media.types).not((it) => it.contains('session.commentary.append'));

    engine.setPaused(false);
    check(media.sent.last['content']).equals('Gym at 7.');
    await engine.end();
  });

  test('resuming does not say a finished request still waits for approval',
      () async {
    await start();
    says('Delete the old files');
    delegates('del-1');
    await _settle();
    engine.setPaused(true);

    host.turns.single.move(DelegatedTurnState.approval);
    await _settle();
    host.turns.single.move(DelegatedTurnState.completed, answer: 'Deleted.');
    await _settle();
    engine.setPaused(false);

    final said = media.sent
        .where((event) => event['type'] == 'session.commentary.append')
        .map((event) => event['content'])
        .toList();
    check(said).deepEquals(['Deleted.']);
    await engine.end();
  });

  test('a request that comes while the call closes stops nothing', () async {
    await start();
    says('Plan my day');
    delegates('del-1');
    await _settle();

    final ending = engine.end();
    await _settle();
    says(' and then another');
    delegates('del-2');
    await _settle();

    check(host.turns.single.cancelled).isFalse();
    check(host.requests).length.equals(1);
    media.receive({'type': 'session.closed', 'reason': 'close_requested'});
    await ending;
  });

  test('a request replaced while paused is not said to wait for approval',
      () async {
    await start();
    says('Delete the old files');
    delegates('del-1');
    await _settle();
    engine.setPaused(true);
    host.turns.single.move(DelegatedTurnState.approval);
    await _settle();

    says(' no, keep them');
    delegates('del-2');
    await _settle();
    engine.setPaused(false);

    check(
      media.sent.where(
        (event) =>
            event['type'] == 'session.commentary.append' &&
            event['delegation_id'] == 'del-1',
      ),
    ).isEmpty();
    await engine.end();
  });

  test(
    'muting tells the voice, closes the microphone and quiets its meter',
    () async {
      await start();

      final heard = engine.states.firstWhere((state) => state.outputLevel > 0);
      media.hears(input: 0.2, output: 0.05);
      await heard;
      check(engine.state.inputLevel).equals(0.2);
      check(engine.state.outputLevel).equals(0.05);

      engine.setMuted(true);

      check(media.microphone).equals(false);
      check(media.types.last).equals('session.input_audio.mute');
      check(engine.state.muted).isTrue();
      // Quiet at once, not at the next sample.
      check(engine.state.inputLevel).equals(0);
      final heardMuted = engine.states.firstWhere(
        (state) => state.outputLevel == 0.1,
      );
      media.hears(input: 0.3, output: 0.1);
      await heardMuted;
      check(engine.state.inputLevel).equals(0);
      check(engine.state.outputLevel).equals(0.1);
      await engine.end();
    },
  );

  test('ending closes the session before the connection', () async {
    await start();
    final ending = engine.end();
    await _settle();
    check(media.types.last).equals('session.close');
    // Nothing more is heard while the session confirms.
    check(media.microphone).equals(false);
    check(media.closed).isFalse();

    media.receive({'type': 'session.closed', 'reason': 'close_requested'});
    await ending;
    check(media.closed).isTrue();
    check(engine.state.phase).equals(RealtimeCallPhase.ended);
  });

  test('an answer handed over as the call ends goes on in the chat', () async {
    await start();
    final gate = host.gate = Completer<void>();
    says('Plan my day');
    delegates('del-1');
    await _settle();

    final ending = engine.end();
    gate.complete();
    await ending;
    await _settle();
    host.turns.single.move(DelegatedTurnState.approval);
    await _settle();

    check(host.turns.single.cancelled).isFalse();
    check(host.turns.single.closed).isTrue();
    check(engine.state.approval).isFalse();
  });

  test('a request still being handed over stops before the next one goes',
      () async {
    await start();
    final handing = host.gate = Completer<void>();
    says('First thing');
    delegates('del-1');
    await _settle();
    says(' no, this');
    delegates('del-2');
    await _settle();
    // The chat has not answered the first hand-over yet.
    check(host.requests).length.equals(1);

    handing.complete();
    await _settle();
    check(host.turns.first.cancelled).isTrue();
    check(host.requests).length.equals(2);
    await engine.end();
  });

  test('words from minutes ago are not part of a new request', () {
    fakeAsync((async) {
      var now = DateTime.utc(2026, 1, 1, 12);
      final timed = GptLiveCallEngine(
        media: media,
        host: host,
        callId: 'call',
        clock: () => now,
        open: (offer, history) async => 'v=0\r\nanswer\r\n',
      );
      unawaited(timed.connect());
      async.flushMicrotasks();
      media.receive({
        'type': 'session.started',
        'session': {'id': 'sess-1'},
      });
      async.flushMicrotasks();

      says('Remind me later');
      async.elapse(const Duration(seconds: 2));
      now = now.add(const Duration(minutes: 6));
      says('What is the weather?');
      delegates('del-1');
      async.flushMicrotasks();

      final (request, context) = host.requests.single;
      check(request).equals('What is the weather?');
      check(context).equals('User: What is the weather?');
    });
  });

  test('a session that runs out of time ends the call and says so', () async {
    await start();

    media.receive({'type': 'session.closed', 'reason': 'expired'});
    await _settle();

    check(engine.state.phase).equals(RealtimeCallPhase.ended);
    check(engine.state.error).isNotNull().contains('time limit');
  });

  test('a session that never starts fails the call', () {
    fakeAsync((async) {
      Object? failure;
      engine.connect().catchError((Object error) => failure = error);
      async.elapse(const Duration(seconds: 16));

      check(failure).isA<RealtimeBridgeException>();
      check(engine.state.phase).equals(RealtimeCallPhase.ended);
    });
  });

  // GPT-Live can say its hand-off line and never open the delegation
  // (#2115): the call then hands the words over itself.
  group('a promise with no delegation', () {
    void live(void Function(FakeAsync async) body) => fakeAsync((async) {
      media = _Media();
      host = _Host();
      engine = GptLiveCallEngine(
        media: media,
        host: host,
        callId: 'call',
        clock: () => clock.now(),
        closeTimeout: const Duration(milliseconds: 20),
        open: (_, _) async => 'v=0\r\nanswer\r\n',
      );
      unawaited(engine.connect());
      async.flushMicrotasks();
      media.receive({'type': 'session.started'});
      async.flushMicrotasks();
      media.sent.clear();
      body(async);
      unawaited(engine.end());
      async.elapse(const Duration(seconds: 1));
    });

    /// The user asks, and the voice promises and goes quiet.
    void promised(FakeAsync async) {
      says('Create a note ');
      says('about the shelf');
      async.elapse(const Duration(seconds: 2));
      voiceSays('On it.');
      async.flushMicrotasks();
    }

    const quiet = Duration(seconds: 3);
    const words = 'Create a note about the shelf';

    test('is handed over after three quiet seconds, as any request is', () {
      live((async) {
        promised(async);
        async.elapse(quiet - const Duration(milliseconds: 1));
        check(host.requests).isEmpty();
        async.elapse(const Duration(milliseconds: 1));

        check(host.requests).deepEquals([
          (words, 'User: $words\nVoice assistant: On it.'),
        ]);
        check(engine.state.working).isTrue();

        host.turns.single.move(DelegatedTurnState.completed, answer: 'Done.');
        async.flushMicrotasks();
        check(media.sent.last['content']).equals('Done.');
        // The voice opened no delegation to answer under.
        check(media.sent.last).containsKey('delegation_id');
        check(media.sent.last['delegation_id']).isNull();
        async.elapse(const Duration(minutes: 1));
        check(host.requests).length.equals(1);
      });
    });

    test('is one only when the reply says so', () {
      for (final (reply, promises) in [
        ("Sure, I'll check that. One moment.", true),
        ("I'll send it, but I need permission first.", false),
        ('Let me check. Seven times eight is fifty-six.', false),
      ]) {
        live((async) {
          says('Create a note about the shelf');
          async.elapse(const Duration(seconds: 2));
          voiceSays(reply);
          async.elapse(const Duration(minutes: 1));
          check(because: reply, host.requests).length.equals(promises ? 1 : 0);
        });
      }
    });

    test('waits until the voice and the user are both quiet', () {
      live((async) {
        promised(async);
        async.elapse(const Duration(seconds: 2));
        voiceSays(' One moment.');
        async.elapse(const Duration(seconds: 2));
        check(host.requests).isEmpty();
        async.elapse(const Duration(seconds: 1));
        check(host.requests).length.equals(1);
      });
    });

    test('gives way to the delegation the voice opens meanwhile', () {
      live((async) {
        promised(async);
        async.elapse(const Duration(seconds: 2));
        delegates('del-1');
        async.elapse(const Duration(minutes: 1));

        check(host.requests).length.equals(1);
        check(media.sent.first['delegation_id']).equals('del-1');
      });
    });

    test('is not run again for a delegation that comes late', () {
      live((async) {
        promised(async);
        async.elapse(quiet);
        async.elapse(const Duration(seconds: 1));
        delegates('del-late');
        async.flushMicrotasks();

        check(host.requests).length.equals(1);
        check(host.turns.single.cancelled).isFalse();
        host.turns.single.move(DelegatedTurnState.completed, answer: 'Done.');
        async.flushMicrotasks();
        // It says so under the late one, and the answer goes its own way.
        final late = media.sent.singleWhere(
          (event) => event['delegation_id'] == 'del-late',
        );
        check(late['type']).equals('session.thinking.append');
        check(late['content']).isA<String>().contains('already working');
        check(media.sent.last['content']).equals('Done.');
        check(media.sent.last['delegation_id']).isNull();
      });
    });

    test('is not run again when its answer came before the late one', () {
      live((async) {
        promised(async);
        async.elapse(quiet);
        host.turns.single.move(DelegatedTurnState.completed, answer: 'Done.');
        async.elapse(const Duration(minutes: 2));
        delegates('del-late');
        async.flushMicrotasks();

        check(host.requests).length.equals(1);
        // Quietly: the voice has said the answer already.
        check(media.sent.last['type']).equals('session.thinking.append');
        check(media.sent.last['delegation_id']).equals('del-late');
      });
    });

    // The voice owed a delegation for the running request, so its first one is
    // that, in any language: the request the user waits for is not replaced.
    for (final more in ['Thanks', 'No, stop']) {
      test('goes on when "$more" comes with the delegation it was owed; the '
          'next one is a new request', () async {
        late final FakeAsync fake;
        live((async) {
          fake = async;
          promised(async);
          async.elapse(quiet);
          says(more);
          async.elapse(const Duration(seconds: 2));
          delegates('del-late');
          async.flushMicrotasks();
          check(host.turns.single.cancelled).isFalse();
          check(host.requests).length.equals(1);
          check(media.sent.last['delegation_id']).equals('del-late');
          check(media.sent.last['content'])
              .isA<String>()
              .contains('was not passed on');

          says(more);
          delegates('del-2');
          async.flushMicrotasks();
        });
        // A cancelled subscription completes outside the fake time.
        await _settle();
        fake.flushMicrotasks();
        check(host.turns.first.cancelled).isTrue();
      });
    }

    test('words said while a request runs are never handed over by the call, '
        'also once it is over', () {
      for (final (recovered, voiceAnswers) in [
        for (final recovered in [true, false])
          for (final voiceAnswers in [true, false]) (recovered, voiceAnswers),
      ]) {
        live((async) {
          if (recovered) {
            promised(async);
            async.elapse(quiet);
          } else {
            says('Plan my day');
            delegates('del-1');
            async.flushMicrotasks();
          }
          says('Use the blue folder');
          async.elapse(const Duration(milliseconds: 500));
          host.turns.single.move(DelegatedTurnState.completed, answer: 'Done.');
          async.elapse(const Duration(seconds: 1));
          if (voiceAnswers) voiceSays('On it.');
          async.elapse(const Duration(minutes: 1));
          check(because: 'recovered: $recovered', host.requests)
              .length
              .equals(1);

          // What comes after it is a request like any other.
          says('Create a note about the table');
          async.elapse(const Duration(seconds: 2));
          voiceSays('On it.');
          async.elapse(quiet);
          check(because: 'recovered: $recovered', host.requests.last.$1)
              .equals('Create a note about the table');
        });
      }
    });

    test('is not run again for a late delegation, however it ended', () {
      for (final (end, note) in [
        (DelegatedTurnState.completed, 'already dealt with'),
        (DelegatedTurnState.failed, 'ended without an answer'),
        (DelegatedTurnState.cancelled, 'ended without an answer'),
        (DelegatedTurnState.deferred, 'ended without an answer'),
        // Its hand-over to the chat failed.
        (null, 'ended without an answer'),
      ]) {
        live((async) {
          final gate = end == null ? host.gate = Completer<void>() : null;
          promised(async);
          async.elapse(quiet);
          if (end == null) {
            gate!.completeError(StateError('offline'));
          } else {
            host.turns.single.move(end, answer: 'Done.');
          }
          async.elapse(const Duration(seconds: 1));
          delegates('del-late');
          delegates('del-again');
          async.flushMicrotasks();
          check(because: '$end', host.requests).length.equals(1);
          for (final told in media.sent.reversed.take(2)) {
            check(told['content']).isA<String>().contains(note);
          }

          says('Then try the blue one');
          delegates('del-new');
          async.flushMicrotasks();
          check(because: '$end', host.requests.last.$1)
              .equals('Then try the blue one');
        });
      }
    });

    test('is kept for words heard only after a delegation without any', () {
      live((async) {
        delegates('del-1');
        async.flushMicrotasks();
        check(host.requests).isEmpty();
        promised(async);
        async.elapse(quiet);
        check(host.requests.single.$1).equals(words);
      });
    });

    test('three seconds count from the last word on either side', () {
      live((async) {
        says('Create a note about the shelf');
        async.elapse(const Duration(milliseconds: 200));
        voiceSays('On it.');
        async.elapse(quiet - const Duration(milliseconds: 1));
        check(host.requests).isEmpty();
        async.elapse(const Duration(milliseconds: 1));
        check(host.requests).length.equals(1);
      });
    });

    test('a quick answer to the voice belongs to the request, and only what is '
        'said to it promises', () {
      live((async) {
        says('Create a note');
        async.elapse(const Duration(milliseconds: 200));
        voiceSays('Where?');
        async.elapse(const Duration(milliseconds: 500));
        says('In Obsidian.');
        async.elapse(const Duration(milliseconds: 500));
        voiceSays("I'll add it.");
        async.elapse(quiet);
        check(host.requests.single.$1).equals('Create a note In Obsidian.');
      });
    });

    test('a promise talked over is not kept', () {
      live((async) {
        says('Send the draft');
        async.elapse(const Duration(milliseconds: 200));
        voiceSays('On it.');
        async.elapse(const Duration(milliseconds: 500));
        says("Wait, don't send it");
        async.elapse(const Duration(milliseconds: 500));
        voiceSays('Okay.');
        async.elapse(const Duration(minutes: 1));
        check(host.requests).isEmpty();
      });
    });

    test('is dropped when a pause outlasts what a request reaches back to', () {
      live((async) {
        promised(async);
        engine.setPaused(true);
        async.elapse(const Duration(minutes: 6));
        engine.setPaused(false);
        async.elapse(const Duration(minutes: 1));
        check(host.requests).isEmpty();
      });
    });

    test('is kept though the last answer had the same words', () {
      live((async) {
        says('Is the shelf done?');
        delegates('del-1');
        async.flushMicrotasks();
        host.turns.single.move(
          DelegatedTurnState.completed,
          answer: 'On it. The first board is up.',
        );
        async.flushMicrotasks();
        voiceSays('On it. The first board is up.');
        async.elapse(const Duration(seconds: 2));
        promised(async);
        async.elapse(quiet);
        check(host.requests).length.equals(2);
        check(host.requests.last.$1).equals(words);
      });
    });

    test('new words after its answer are a request of their own', () {
      live((async) {
        promised(async);
        async.elapse(quiet);
        host.turns.single.move(DelegatedTurnState.completed, answer: 'Done.');
        says('And what is the weather?');
        delegates('del-1');
        async.flushMicrotasks();

        check(host.requests.last.$1).equals('And what is the weather?');
      });
    });

    test('takes no words from minutes ago', () {
      live((async) {
        says('Never mind');
        async.elapse(const Duration(minutes: 6));
        promised(async);
        async.elapse(quiet);
        check(host.requests.single.$1).equals(words);
      });
    });

    test('new words in the quiet start it over', () {
      live((async) {
        promised(async);
        async.elapse(const Duration(seconds: 2));
        says('Thanks');
        async.elapse(const Duration(minutes: 1));
        check(host.requests).isEmpty();
      });
    });

    test('is dropped when the call ends', () {
      live((async) {
        promised(async);
        unawaited(engine.end());
        async.elapse(const Duration(minutes: 1));
        check(host.requests).isEmpty();
      });
    });

    test('goes over with the microphone muted meanwhile', () {
      live((async) {
        promised(async);
        engine.setMuted(true);
        async.elapse(quiet);
        check(host.requests).length.equals(1);
      });
    });

    test('waits for a paused call to resume', () {
      live((async) {
        promised(async);
        engine.setPaused(true);
        voiceSays(' One moment.');
        async.elapse(const Duration(minutes: 1));
        check(host.requests).isEmpty();

        engine.setPaused(false);
        async.elapse(quiet);
        check(host.requests.single.$1).equals(words);
      });
    });

    test('is the running request\'s while one runs', () {
      live((async) {
        says('Plan my day');
        delegates('del-1');
        async.elapse(const Duration(seconds: 2));
        says('How is it going?');
        async.elapse(const Duration(seconds: 2));
        voiceSays('One moment.');
        host.turns.single.move(DelegatedTurnState.completed, answer: 'Gym.');
        async.elapse(const Duration(minutes: 1));
        check(host.requests).length.equals(1);
      });
    });

    test('is not read out of an answer written with markup', () {
      live((async) {
        says('Plan my day');
        delegates('del-1');
        async.flushMicrotasks();
        host.turns.single.move(
          DelegatedTurnState.completed,
          answer: '## Today\n\n- Gym at 7.\n- I’ll check **the weather**.',
        );
        async.flushMicrotasks();
        voiceSays('Gym at 7.');
        says('Okay');
        async.elapse(const Duration(seconds: 2));
        voiceSays("I'll check the weather.");
        async.elapse(const Duration(minutes: 1));
        check(host.requests).length.equals(1);
      });
    });

    test('is not read out of an answer the voice was handed', () {
      live((async) {
        says('Plan my day');
        delegates('del-1');
        async.flushMicrotasks();
        host.turns.single.move(
          DelegatedTurnState.completed,
          answer: "Gym at 7. Lunch at noon. I'll check the weather tomorrow.",
        );
        async.flushMicrotasks();
        voiceSays('Gym at 7.');
        // Talked over twice.
        says('Okay');
        async.elapse(const Duration(seconds: 2));
        voiceSays('Lunch at noon.');
        says('Great');
        async.elapse(const Duration(seconds: 2));
        voiceSays("Sure. I'll check the weather tomorrow.");
        async.elapse(const Duration(minutes: 1));
        check(host.requests).length.equals(1);
      });
    });
  });

  group('chunkForCommentary', () {
    test('keeps short text whole', () {
      check(chunkForCommentary('It is sunny.')).deepEquals(['It is sunny.']);
    });

    test('cuts after sentences, within the limit', () {
      check(chunkForCommentary('One two. Three four. Five six.', limit: 18))
          .deepEquals(['One two.', 'Three four.', 'Five six.']);
    });

    test('takes only a positive limit', () {
      check(() => chunkForCommentary('text', limit: 0))
          .throws<ArgumentError>();
    });

    test('cuts a sentence longer than the limit at the limit', () {
      check(chunkForCommentary('abcdefghij', limit: 4))
          .deepEquals(['abcd', 'efgh', 'ij']);
    });
  });
}
