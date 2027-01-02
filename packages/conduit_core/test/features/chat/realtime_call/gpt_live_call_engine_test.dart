import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/gpt_live_call_engine.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_bridge_transport.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_ports.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_state.dart';
import 'package:conduit_core/voice/voice_events.dart';
import 'package:conduit_core/voice/voice_session.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'own_answer_cases.dart';

extension on GptLiveCallEngine {
  Future<void> giveBack() async {
    await openAudio();
    setHeld(false);
  }
}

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
      offerFails == null ? 'v=0\r\noffer\r\n' : throw offerFails!;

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

  var held = false;
  Completer<void>? backGate;

  int? sentBeforeHeld;

  /// What opening the microphone, and making the offer, fail with.
  Object? microphoneFails, offerFails;

  @override
  Future<void> openMicrophone() async {
    if (microphoneFails case final error?) throw error;
    held = false;
    await backGate?.future;
  }

  @override
  Future<void> releaseMicrophone() async {
    sentBeforeHeld = sent.length;
    held = true;
    await releaseGate?.future;
  }

  /// Holds the microphone's release until it completes.
  Completer<void>? releaseGate;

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
  Stream<DelegatedTurnState> get changes => Stream.multi((listener) {
    final subscription = _changes.stream.listen(listener.addSync);
    // A broadcast stream's own cancel finishes outside fake time.
    listener.onCancel = () async => unawaited(subscription.cancel());
  });

  var closed = false;

  @override
  void close() => closed = true;

  /// Whether a stop of it that finds another answer running is still owed.
  var owed = false;

  @override
  Future<DelegatedStop> cancel({bool owed = false}) async {
    cancelled = true;
    this.owed = owed;
    await cancelGate?.future;
    if (stop != DelegatedStop.notAsked) move(DelegatedTurnState.cancelled);
    return stop;
  }

  /// What comes of a stop.
  var stop = DelegatedStop.stopped;
}

final class _Host implements BridgeCallHost {
  final requests = <(String, String?)>[];
  final turns = <_Turn>[];
  Completer<void>? gate;

  @override
  List<Map<String, String>> chatSnapshot() => const [];

  /// The user's words the call has not let go of.
  final words = <String, String>{};
  var isOver = false;

  @override
  void heard(String itemId, String said) => words[itemId] = said;

  @override
  void letGo(String itemId) => words.remove(itemId);

  @override
  void over() => isOver = true;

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
    final connecting = engine.connect(
      engine.state.held ? Future.value() : engine.openAudio(),
    );
    await _settle();
    media.receive({
      'type': 'session.started',
      'session': {'id': 'sess-1'},
    });
    await connecting;
  }

  void make() {
    media = _Media();
    host = _Host();
    opened = [];
    engine = GptLiveCallEngine(
      media: media,
      host: host,
      callId: 'call',
      clock: () => clock.now(),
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
  }

  setUp(make);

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

  group('a call that does not start says why:', () {
    const noMicrophone = VoiceInputUnavailableException('no microphone');
    DioException timedOut(DioExceptionType type) =>
        DioException(requestOptions: RequestOptions(), type: type);
    for (final (name, microphone, offer, session, kind) in [
      (
        'no microphone',
        StateError('no'),
        null,
        null,
        ChatVoiceModeError.inputUnavailable,
      ),
      // The Mac's window opens it for the offer.
      (
        'no microphone for the offer',
        null,
        noMicrophone,
        null,
        ChatVoiceModeError.inputUnavailable,
      ),
      for (final type in [
        DioExceptionType.connectionTimeout,
        DioExceptionType.receiveTimeout,
      ])
        (type.name, null, null, timedOut(type), ChatVoiceModeError.timeout),
      (
        'no session',
        null,
        null,
        StateError('Hermes did not open the voice call.'),
        ChatVoiceModeError.other,
      ),
    ]) {
      test(name, () async {
        media
          ..microphoneFails = microphone
          ..offerFails = offer;
        final call = GptLiveCallEngine(
          media: media,
          host: host,
          closeTimeout: const Duration(milliseconds: 20),
          open: (_, _) async => session == null ? 'answer' : throw session,
        );
        await check(call.connect(call.openAudio()))
            .throws<RealtimeBridgeException>(
              (it) => it.has((e) => e.kind, 'kind').equals(kind),
            );
        check(call.state.errorKind).equals(kind);
      });
    }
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

  group('the host knows the user\'s words from hearing them, each once,', () {
    void live(void Function(FakeAsync time) body) => fakeAsync((time) {
      // Its futures, too, are to complete in the fake time.
      make();
      unawaited(start());
      time.elapse(const Duration(milliseconds: 1));
      body(time);
      unawaited(engine.end());
      check(host.isOver).isTrue();
      time.elapse(const Duration(seconds: 20));
    });
    const quiet = Duration(seconds: 4);
    Iterable<String> words() => host.words.values;

    test('until a request has them, and later ones beside it', () {
      live((time) {
        says('Plan my ');
        says('day');
        time.flushMicrotasks();
        check(words()).deepEquals(['Plan my day']);
        delegates('del-1');
        time.flushMicrotasks();
        check(host.words).deepEquals({'del-1': 'Plan my day'});
        says(' and the evening');
        time.flushMicrotasks();
        check(words()).deepEquals(['Plan my day', 'and the evening']);
      });
    });

    test('however quiet it is, while nothing has answered them', () {
      live((time) {
        says('Plan my day');
        time.elapse(quiet);
        check(words()).deepEquals(['Plan my day']);
        says('Please');
        time.flushMicrotasks();
        check(words()).deepEquals(['Plan my day Please']);
        // Longer than the voice's own context goes back.
        time.elapse(const Duration(minutes: 6));
        says('It is late');
        time.flushMicrotasks();
        check(words()).deepEquals(['Plan my day Please It is late']);
      });
    });

    test('also those that a request leaves out, as they were said too long '
        'before it', () {
      live((time) {
        says('Plan my day');
        time.elapse(const Duration(minutes: 6));
        says('Water the reeds');
        delegates('del-1');
        time.flushMicrotasks();
        check(host.words.values)
            .deepEquals(['Plan my day', 'Water the reeds']);
        check(host.words['del-1']).equals('Water the reeds');
        says('And the moss');
        time.flushMicrotasks();
        check(words())
            .deepEquals(['Plan my day', 'Water the reeds', 'And the moss']);
      });
    });

    test('until the voice has answered them itself', () {
      live((time) {
        says('Hello');
        voiceSays('Hello to you.');
        time.flushMicrotasks();
        check(words()).deepEquals(['Hello']);
        time.elapse(quiet);
        check(words()).isEmpty();
      });
    });

    test('until the user speaks on after that answer', () {
      live((time) {
        says('Hello');
        voiceSays('Hello to you.');
        says('Plan my day');
        time.flushMicrotasks();
        check(words()).deepEquals(['Plan my day']);
      });
    });

    test('though the voice says a result meanwhile, which answers others, and '
        'answers later ones itself', () {
      live((time) {
        says('Plan my day');
        delegates('del-1');
        time.flushMicrotasks();
        says('And the evening');
        time.flushMicrotasks();
        host.turns.single.move(DelegatedTurnState.completed, answer: 'Gym.');
        time.flushMicrotasks();
        voiceSays('Gym at seven.');
        says('Thanks');
        time.flushMicrotasks();
        check(words())
          ..contains('And the evening')
          ..contains('Thanks');
        voiceSays('You are welcome.');
        time.elapse(quiet);
        check(engine.state.ownReply).isTrue();
        check(words())
          ..contains('And the evening')
          ..not((it) => it.contains('Thanks'));
        // Said on after that answer: the same turns go.
        says('Good night');
        voiceSays('Good night.');
        says('Bye');
        time.flushMicrotasks();
        check(words())
          ..contains('And the evening')
          ..contains('Bye')
          ..not((it) => it.contains('Good night'));
      });
    });
  });

  test('every event carries its own id', () async {
    await start();
    engine
      ..setMuted(true)
      ..setMuted(false);

    final ids = media.sent.map((event) => event['event_id']).toSet();
    check(ids).length.equals(media.sent.length);
    await engine.end();
  });

  test('a turn waiting in the chat is said once for each wait', () async {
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

    // Another one, in the same answer.
    host.turns.single.move(DelegatedTurnState.working);
    await _settle();
    host.turns.single.move(DelegatedTurnState.approval);
    await _settle();
    check(media.sent.where((e) => e['type'] == 'session.commentary.append'))
        .length
        .equals(2);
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

  group('while the system has the audio', () {
    List<Object?> said() => [
      for (final event in media.sent)
        if (event['type'] == 'session.commentary.append') event['content'],
    ];

    test('the voice stops, and its answer waits until the audio is back',
        () async {
      await start();
      says('Plan my day');
      delegates('del-1');
      await _settle();

      final sent = media.sent.length;
      engine.setHeld(true);
      check(media.held).isTrue();
      check(media.sentBeforeHeld).equals(sent);
      check(engine.state.held).isTrue();
      check(media.types).contains('session.input_audio.mute');
      check(media.sent.last['content'])
          .equals('Stop speaking now and listen to the user.');
      host.turns.single.move(DelegatedTurnState.completed, answer: 'Gym at 7.');
      await _settle();
      check(said()).isEmpty();

      final gate = media.backGate = Completer<void>();
      unawaited(engine.giveBack());
      await _settle();
      check(media.held).isFalse();
      check(engine.state.held).isTrue();
      check(said()).isEmpty();
      gate.complete();
      await _settle();
      check(engine.state.held).isFalse();
      check(media.types).contains('session.input_audio.unmute');
      check(said()).deepEquals(['Gym at 7.']);
      await engine.end();
    });

    test('a mute and a pause are still there after it', () async {
      await start();
      says('Plan my day');
      delegates('del-1');
      await _settle();
      engine
        ..setHeld(true)
        ..setMuted(true)
        ..setPaused(true);
      host.turns.single.move(DelegatedTurnState.completed, answer: 'Gym at 7.');
      await _settle();
      await engine.giveBack();
      await _settle();

      check(engine.state.muted).isTrue();
      check(media.microphone).equals(false);
      check(media.types)
          .not((it) => it.contains('session.input_audio.unmute'));
      check(said()).isEmpty();

      engine
        ..setMuted(false)
        ..setPaused(false);
      check(media.types).contains('session.input_audio.unmute');
      check(said()).deepEquals(['Gym at 7.']);
      await engine.end();
    });

    test('a call it takes while it connects is quiet once it is up', () async {
      engine.setHeld(true);
      await start();
      check(engine.state.phase).equals(RealtimeCallPhase.live);
      check(media.held).isTrue();
      check(media.types).contains('session.input_audio.mute');

      await engine.giveBack();
      await _settle();
      check(media.types.last).equals('session.input_audio.unmute');
      await engine.end();
    });

  });

  for (final opening in [false, true]) {
    test('a call that ends does not get its audio back'
        '${opening ? ' from an opening under way' : ''}', () async {
      await start();
      engine.setHeld(true);
      final gate = media.backGate = Completer<void>();
      Future<void>? back;
      if (opening) back = engine.openAudio();
      // The session has yet to confirm its close.
      final ending = engine.end();
      // Released as the call ends, not once the opening is through.
      if (opening) check(media.held).isTrue();
      back ??= engine.openAudio();
      gate.complete();
      await back;
      check(media.closed).isFalse();
      check(media.held).isTrue();
      media.receive({'type': 'session.closed'});
      await ending;
    });
  }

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
    // Nothing more is heard while the session confirms, either way.
    check(media.microphone).equals(false);
    check(media.held).isTrue();
    check(media.closed).isFalse();

    media.receive({'type': 'session.closed', 'reason': 'close_requested'});
    await ending;
    check(media.closed).isTrue();
    check(engine.state.phase).equals(RealtimeCallPhase.ended);
  });

  for (final comes in [true, false]) {
    test('a call has not ended before its microphone is let go'
        '${comes ? '' : ', but is not kept by one that never is'}', () {
      fakeAsync((async) {
        media = _Media();
        engine = GptLiveCallEngine(
          media: media,
          host: _Host(),
          closeTimeout: const Duration(seconds: 15),
          open: (_, _) async => 'v=0\r\nanswer\r\n',
        );
        unawaited(engine.connect(engine.openAudio()));
        async.flushMicrotasks();
        media.receive({'type': 'session.started'});
        async.flushMicrotasks();

        final release = media.releaseGate = Completer<void>();
        var ended = false;
        unawaited(engine.end().then((_) => ended = true));
        media.receive({'type': 'session.closed'});
        async.elapse(const Duration(seconds: 14));
        check(ended).isFalse();
        if (comes) {
          release.complete();
          async.flushMicrotasks();
        } else {
          async.elapse(const Duration(seconds: 1));
        }
        check(ended).isTrue();
      });
    });
  }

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
      unawaited(timed.connect(timed.openAudio()));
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
    check(engine.state.errorKind).equals(ChatVoiceModeError.callCutOff);
  });

  test('a session that never starts fails the call', () {
    fakeAsync((async) {
      Object? failure;
      engine.connect(engine.openAudio()).catchError((Object error) => failure = error);
      async.elapse(const Duration(seconds: 16));

      check(failure).isA<RealtimeBridgeException>();
      check(engine.state.phase).equals(RealtimeCallPhase.ended);
    });
  });

  // GPT-Live can answer without opening a delegation (#2115), and says so in
  // no event of its own.
  group('an answer of the voice\'s own', () {
    const quiet = Duration(seconds: 3);
    const note = 'Create a note about the shelf';

    void live(
      void Function(FakeAsync async) body, {
      Duration closeTimeout = const Duration(milliseconds: 20),
    }) => fakeAsync((async) {
      media = _Media();
      host = _Host();
      engine = GptLiveCallEngine(
        media: media,
        host: host,
        clock: () => clock.now(),
        closeTimeout: closeTimeout,
        open: (_, _) async => 'v=0\r\nanswer\r\n',
      );
      unawaited(engine.connect(engine.openAudio()));
      async.flushMicrotasks();
      media.receive({'type': 'session.started'});
      async.flushMicrotasks();
      body(async);
      unawaited(engine.end());
      async.elapse(const Duration(seconds: 1));
      check(engine.state.answeredByVoice).isFalse();
    });

    void exchange(FakeAsync async, String asked, String reply) {
      says(asked);
      async.elapse(const Duration(seconds: 2));
      voiceSays(reply);
      async.elapse(quiet);
    }

    test('is told once both have been quiet for three seconds, until somebody '
        'speaks', () {
      live((async) {
        says(note);
        async.elapse(const Duration(seconds: 2));
        voiceSays("I've created ");
        voiceSays('the note.');
        async.elapse(quiet - const Duration(milliseconds: 1));
        check(engine.state.answeredByVoice).isFalse();
        // They stay while it is not known yet who answered.
        check(engine.state.assistantSpeaking).isFalse();
        check(engine.state.assistantCaption).equals("I've created the note.");
        async.elapse(const Duration(milliseconds: 1));
        check(engine.state.answeredByVoice).isTrue();
        check(engine.state.assistantCaption).equals("I've created the note.");
        check(host.requests).isEmpty();

        says('Where is it?');
        async.flushMicrotasks();
        check(engine.state.answeredByVoice).isFalse();
      });
    });

    for (final (what, words) in [
      ('cut off by hanging up', "I've created "),
      ('without a word', ' '),
    ]) {
      test('is not told of a reply $what', () {
        live((async) {
          says(note);
          async.elapse(const Duration(seconds: 2));
          voiceSays(words);
          if (words == ' ') {
            async.elapse(quiet);
          } else {
            // What was on its way still comes while the session closes.
            async.flushMicrotasks();
            unawaited(engine.end());
            voiceSays('the note.');
            async.elapse(quiet);
            check(engine.state.phase).equals(RealtimeCallPhase.live);
            check(engine.state.ownReply).isFalse();
          }
          check(engine.state.answeredByVoice).isFalse();
        }, closeTimeout: const Duration(seconds: 15));
      });
    }

    test('is told of a reply a space follows after a pause', () {
      live((async) {
        says(note);
        async.elapse(const Duration(seconds: 2));
        voiceSays('Done.');
        async.elapse(const Duration(milliseconds: 1200));
        voiceSays(' ');
        async.elapse(quiet);
        check(engine.state.answeredByVoice).isTrue();
        voiceSays(' ');
        says(' ');
        async.elapse(quiet);
        check(engine.state.answeredByVoice).isTrue();
        check(engine.state.assistantCaption).equals('Done.');
      });
    });

    test('is taken back when the voice passes the words on after all', () {
      live((async) {
        exchange(async, note, 'On it.');
        check(engine.state.answeredByVoice).isTrue();
        delegates('del-1');
        async.flushMicrotasks();
        check(engine.state.answeredByVoice).isFalse();
      });
    });

    void plays(FakeAsync async, List<CallStep> steps) {
      for (final (i, step) in steps.indexed) {
        if (const {CallStep.asks, CallStep.beginsAsking}.contains(step)) {
          async.elapse(const Duration(seconds: 2));
        }
        switch (step) {
          case CallStep.asks || CallStep.beginsAsking:
            says('Create note $i');
          case CallStep.answersNothing:
            voiceSays(' ');
            async.elapse(quiet);
          case CallStep.isAboutToTell:
            // GPT-Live says nothing of it.
            break;
          case CallStep.endsAsking:
            // GPT-Live transcribes as the user speaks.
            break;
          case CallStep.answers || CallStep.tells:
            voiceSays('Done.');
          case CallStep.beginsAnswer:
            voiceSays('Still ');
          case CallStep.endsAnswer:
            voiceSays('on it.');
          case CallStep.passesOn:
            delegates('del-$i');
          case CallStep.pauses:
            engine.setPaused(true);
            async.elapse(quiet);
          case CallStep.holds:
            engine.setHeld(true);
            async.elapse(quiet);
          case CallStep.finishes:
            host.turns.last.move(
              DelegatedTurnState.completed,
              answer: 'Done.',
            );
          case CallStep.fails:
            host.turns.last.move(DelegatedTurnState.failed);
          case CallStep.stopsWork:
            unawaited(engine.stopWork(engine.state.request ?? 0));
        }
        async.flushMicrotasks();
        // What the voice has finished is told once both are quiet.
        if (const {CallStep.answers, CallStep.tells}.contains(step)) {
          async.elapse(quiet);
        }
      }
      if (steps.last == CallStep.asks) async.elapse(quiet);
    }

    for (final (steps, says) in callSaysCases) {
      test('the call says ${says.name} after '
          '${steps.map((step) => step.name).join(', ')}', () {
        live((async) {
          plays(async, steps);
          check(engine.state.answeredByVoice)
              .equals(says == CallSays.answeredByVoice);
          check(engine.state.modelMissedWords)
              .equals(says == CallSays.modelMissed);
        });
      });
    }

    /// The chat's model works on [note].
    void works(FakeAsync async, [String id = 'del-1']) {
      says(note);
      delegates(id);
      async.elapse(const Duration(seconds: 2));
    }

    test('words nobody passed on while the model works are told once both have '
        'been quiet for three seconds, also when the voice said nothing', () {
      live((async) {
        works(async);
        says('No, stop');
        async.elapse(quiet - const Duration(milliseconds: 1));
        check(engine.state.modelMissedWords).isFalse();
        async.elapse(const Duration(milliseconds: 1));
        check(engine.state.modelMissedWords).isTrue();
        check(host.requests).length.equals(1);
        check(host.turns.single.cancelled).isFalse();

        says('Stop that');
        async.flushMicrotasks();
        check(engine.state.modelMissedWords).isFalse();
      });
    });

    test('and also when the voice is cut off', () {
      live((async) {
        works(async);
        says('No, stop');
        async.elapse(const Duration(seconds: 1));
        voiceSays('Okay, so ');
        async.elapse(const Duration(seconds: 1));
        engine.interrupt();
        async.elapse(quiet);
        check(engine.state.modelMissedWords).isTrue();
        check(engine.state.answeredByVoice).isFalse();
      });
    });

    test('but not when the work ends within those seconds', () {
      live((async) {
        works(async);
        says('No, stop');
        async.elapse(const Duration(seconds: 1));
        host.turns.single.move(DelegatedTurnState.completed, answer: 'Done.');
        async.elapse(quiet);
        check(engine.state.modelMissedWords).isFalse();
      });
    });

    for (final (steps, shown) in shownWordsCases) {
      test('${shown ? 'some' : 'no'} words of the voice show after '
          '${steps.map((step) => step.name).join(', ')}', () {
        live((async) {
          plays(async, steps);
          check(engine.state.assistantCaption.isNotEmpty).equals(shown);
        });
      });
    }
  });

  group('Stop Work', () {
    void working(void Function(FakeAsync async) body, {bool placed = true}) =>
        fakeAsync((async) {
          media = _Media();
          host = _Host();
          if (!placed) host.gate = Completer<void>();
          engine = GptLiveCallEngine(
            media: media,
            host: host,
            clock: () => clock.now(),
            closeTimeout: const Duration(milliseconds: 20),
            open: (_, _) async => 'v=0\r\nanswer\r\n',
          );
          unawaited(engine.connect(engine.openAudio()));
          async.flushMicrotasks();
          media.receive({'type': 'session.started'});
          says('Clean up my notes');
          delegates('del-1');
          async.flushMicrotasks();
          check(engine.state.working).isTrue();
          body(async);
          unawaited(engine.end());
          async.elapse(const Duration(seconds: 1));
        });

    int told(String words) => media.sent
        .where((event) => event['content'] == words)
        .length;
    const stopped = 'That request was stopped.';

    test('stops the request and tells the voice once; the call goes on', () {
      working((async) {
        unawaited(engine.stopWork(engine.state.request ?? 0));
        unawaited(engine.stopWork(engine.state.request ?? 0));
        async.flushMicrotasks();
        check(host.turns.single.cancelled).isTrue();
        check(engine.state.working).isFalse();
        check(engine.state.phase).equals(RealtimeCallPhase.live);
        check(told(stopped)).equals(1);
        // Nothing is left to stop.
        unawaited(engine.stopWork(engine.state.request ?? 0));
        async.flushMicrotasks();
        check(told(stopped)).equals(1);
      });
    });

    test('stops a request still being handed over as soon as it is there', () {
      working(placed: false, (async) {
        unawaited(engine.stopWork(engine.state.request ?? 0));
        async.flushMicrotasks();
        check(told(stopped)).equals(0);
        host.gate!.complete();
        async.flushMicrotasks();
        check(host.turns.single.cancelled).isTrue();
        check(told(stopped)).equals(1);
      });
    });

    test('the next request waits for that stop, which is owed', () {
      working(placed: false, (async) {
        unawaited(engine.stopWork(engine.state.request ?? 0));
        says('List them instead');
        delegates('del-2');
        async.flushMicrotasks();
        check(host.requests).length.equals(1);
        host.gate!.complete();
        async.flushMicrotasks();
        check(host.requests).length.equals(2);
        check(host.turns.first.cancelled).isTrue();
        check(host.turns.first.owed).isTrue();
        check(host.turns.last.cancelled).isFalse();
        check(engine.state.working).isTrue();
      });
    });

    test('one replaced as it could not be sent leaves the newer one alone', () {
      working(placed: false, (async) {
        final first = host.gate!;
        host.gate = null;
        says('List them instead');
        delegates('del-2');
        async.flushMicrotasks();
        first.completeError(StateError('refused'));
        async.elapse(const Duration(seconds: 2));
        check(told('That request could not be sent to the chat.')).equals(0);
        check(engine.state.working).isTrue();
        says('No, stop');
        async.elapse(const Duration(seconds: 3));
        check(engine.state.modelMissedWords).isTrue();
      });
    });

    test('words that were passed on are not missed while the request before '
        'is being stopped', () {
      working((async) {
        host.turns.single.cancelGate = Completer<void>();
        async.elapse(const Duration(seconds: 2));
        says('No, stop');
        async.elapse(const Duration(seconds: 3));
        check(engine.state.modelMissedWords).isTrue();
        delegates('del-2');
        async.elapse(const Duration(seconds: 4));
        check(engine.state.working).isTrue();
        check(engine.state.missed).isFalse();
        host.turns.single.cancelGate!.complete();
      });
    });

    test('leaves the request that comes after it alone', () {
      working((async) {
        host.turns.single.cancelGate = Completer<void>();
        unawaited(engine.stopWork(engine.state.request ?? 0));
        says('List them instead');
        delegates('del-2');
        async.flushMicrotasks();
        // It waits for the stop.
        check(host.requests).length.equals(1);
        host.turns.single.cancelGate!.complete();
        async.flushMicrotasks();
        check(host.requests).length.equals(2);
        check(host.turns.last.cancelled).isFalse();
        check(engine.state.working).isTrue();
      });
    });

    test('stops nothing for a request that is over', () {
      working((async) {
        final shown = engine.state.request!;
        host.turns.single.move(DelegatedTurnState.completed, answer: 'Done.');
        says('List them instead');
        delegates('del-2');
        async.flushMicrotasks();
        unawaited(engine.stopWork(shown));
        async.flushMicrotasks();
        check(host.turns.last.cancelled).isFalse();
        check(engine.state.working).isTrue();
      });
    });

    test('says that a stop is not confirmed, at the latest after a while', () {
      const unconfirmed =
          'That request was asked to stop, but the chat has not confirmed it. '
          'It may still be running.';
      working((async) {
        host.turns.single.stop = DelegatedStop.unconfirmed;
        unawaited(engine.stopWork(engine.state.request!));
        async.flushMicrotasks();
        check(told(unconfirmed)).equals(1);
      });
      working((async) {
        host.turns.single.cancelGate = Completer<void>();
        unawaited(engine.stopWork(engine.state.request!));
        async.elapse(stopAnswerWait - const Duration(seconds: 1));
        check(told(unconfirmed)).equals(0);
        async.elapse(const Duration(seconds: 1));
        check(told(unconfirmed)).equals(1);
        host.turns.single.cancelGate!.complete();
        async.flushMicrotasks();
        check(told(stopped)).equals(0);
      });
    });

    test('goes on working when the chat would stop another answer', () {
      working((async) {
        host.turns.single
          ..stop = DelegatedStop.notAsked
          ..cancelGate = Completer<void>();
        unawaited(engine.stopWork(engine.state.request ?? 0));
        async.flushMicrotasks();
        check(engine.state.stopping).isTrue();
        host.turns.single.cancelGate!.complete();
        async.flushMicrotasks();
        check(engine.state.working).isTrue();
        check(engine.state.stopping).isFalse();
        check(told(stopped)).equals(0);
        check(
          told(
            'That request could not be stopped just now, as the chat works on '
            'another answer too. It goes on.',
          ),
        ).equals(1);
      });
    });

    test('does nothing as the answer comes, or once the call is over', () {
      working((async) {
        host.turns.single.move(DelegatedTurnState.completed, answer: 'Done.');
        async.flushMicrotasks();
        unawaited(engine.stopWork(engine.state.request ?? 0));
        async.flushMicrotasks();
        check(host.turns.single.cancelled).isFalse();
      });
      working((async) {
        unawaited(engine.end());
        unawaited(engine.stopWork(engine.state.request ?? 0));
        async.elapse(const Duration(seconds: 1));
        // The answer goes on in the chat.
        check(host.turns.single.cancelled).isFalse();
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
