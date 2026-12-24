import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_engine.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_bridge_transport.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_ports.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_prompt.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_protocol.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_state.dart';
import 'package:conduit_core/voice/voice_session.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'own_answer_cases.dart';

extension on BridgeCallEngine {
  Future<void> giveBack() async {
    await openAudio();
    setHeld(false);
  }
}

/// A bridge that holds the engine to Open WebUI's rules: every command goes
/// through the same checks the server makes, and any it would refuse is
/// recorded in [refused].
final class _Transport implements RealtimeBridgeTransport {
  final _events = StreamController<Map<String, Object?>>();
  final _closed = Completer<String?>();
  final _protocol = RealtimeCallProtocol();
  final sent = <Map<String, Object?>>[];
  final refused = <String>[];
  var opened = 0;

  void receive(Map<String, Object?> event) {
    _protocol.observe(event);
    _events.add(event);
  }

  void drop(String message) {
    if (!_closed.isCompleted) _closed.complete(message);
  }

  List<String?> get types => [for (final c in sent) c['type'] as String?];

  @override
  Future<RealtimeBridgeReady> open() async {
    opened++;
    return (model: 'gpt-realtime', voice: 'marin');
  }

  @override
  Stream<Map<String, Object?>> get events => _events.stream;

  @override
  void send(Map<String, Object?> command) {
    sent.add(command);
    if (command['type'] == 'bridge.ping') return;
    try {
      _protocol.command(command);
    } on RealtimeProtocolException catch (error) {
      refused.add('${command['type']}: $error');
    }
  }

  @override
  Future<String?> get closed => _closed.future;

  @override
  Future<void> close() async {
    if (!_closed.isCompleted) _closed.complete(null);
  }
}

final class _Audio implements RealtimePcmAudioPort {
  final frames = StreamController<Uint8List>();
  final _reports = StreamController<RealtimePlaybackReport>();
  final enqueued = <String>[];
  final ended = <String>[];
  final clears = <int>[];
  final pauses = <bool>[];
  var rendered = <RealtimeRenderedItem>[];
  bool? captureEnabled;
  var received = 0;
  Completer<void>? startGate;
  Completer<void>? stopGate;
  var stops = 0;

  /// A report after everything queued has played, as the engine reports it:
  /// tagged with the latest clear it was asked for.
  void idle() => _reports.add(
    RealtimePlaybackReport(
      clearId: clears.isEmpty ? 0 : clears.last,
      playbackActive: false,
      queuedSamples: 0,
      receivedSamples: received,
    ),
  );

  /// Whether the microphone and the speaker are open.
  var open = false;
  Object? startError;

  @override
  Future<void> start() async {
    open = true;
    received = 0;
    clears.clear();
    captureEnabled = false;
    await startGate?.future;
    if (startError case final error?) {
      open = false;
      throw error;
    }
  }

  /// How many commands the server had been sent as the audio was given up.
  int Function()? commandsSent;
  int? sentBeforeRelease;

  @override
  Future<List<RealtimeRenderedItem>> release() async {
    sentBeforeRelease = commandsSent?.call();
    open = false;
    received = 0;
    clears.clear();
    captureEnabled = false;
    return rendered;
  }

  @override
  Stream<Uint8List> get captureFrames => frames.stream;

  @override
  Stream<RealtimePlaybackReport> get reports => _reports.stream;

  final _failures = StreamController<String>();

  void fail(String message) => _failures.add(message);

  @override
  Stream<String> get failures => _failures.stream;

  @override
  void setCaptureEnabled(bool enabled) => captureEnabled = enabled;

  @override
  void enqueue({
    required String responseId,
    required String itemId,
    required int contentIndex,
    required Uint8List pcm,
  }) {
    enqueued.add(itemId);
    received += pcm.length ~/ 2;
  }

  @override
  void endResponse(String responseId) => ended.add(responseId);

  @override
  void setPlaybackPaused(bool paused) => pauses.add(paused);

  @override
  Future<List<RealtimeRenderedItem>> clear(int clearId) async {
    clears.add(clearId);
    return rendered;
  }

  @override
  Duration get outputLatency => const Duration(milliseconds: 50);

  @override
  Future<void> stop() async {
    stops++;
    await stopGate?.future;
  }
}

final class _Turn implements DelegatedTurn {
  _Turn({this.assistantMessageId = 'answer-1'});

  final _changes = StreamController<DelegatedTurnState>.broadcast();
  var cancelled = false;

  @override
  final String? assistantMessageId;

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
    move(DelegatedTurnState.cancelled);
  }
}

final class _Host implements BridgeCallHost {
  var snapshot = <Map<String, String>>[];
  final exchanges = <RealtimeVoiceExchange>[];
  final merges = <(String, Map<String, Object?>)>[];
  final delegated = <String>[];
  final notices = <ChatVoiceModeNotice>[];
  var turn = _Turn();
  Completer<void>? gate;

  @override
  List<Map<String, String>> chatSnapshot() => snapshot;

  @override
  Future<void> recordExchange(RealtimeVoiceExchange exchange) async =>
      exchanges.add(exchange);

  @override
  Future<void> mergeSpeech(
    String assistantMessageId,
    Map<String, Object?> voice,
  ) async => merges.add((assistantMessageId, voice));

  @override
  Future<DelegatedTurn> delegate(
    String text, {
    required Map<String, Object?> userVoice,
    String? spokenContext,
  }) async {
    delegated.add(text);
    await gate?.future;
    return turn;
  }

  @override
  void notice(ChatVoiceModeNotice notice) => notices.add(notice);
}

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late _Transport transport;
  late _Audio audio;
  late _Host host;
  late BridgeCallEngine engine;

  setUp(() async {
    transport = _Transport();
    audio = _Audio();
    host = _Host();
    engine = BridgeCallEngine(
      transport: transport,
      audio: audio,
      host: host,
      callId: 'call',
      heldAnswerWait: const Duration(milliseconds: 100),
    );
    await engine.connect(engine.openAudio());
    await _settle();
  });

  tearDown(() async {
    await engine.end();
    check(transport.refused).isEmpty();
  });

  void begins(String itemId) => transport.receive({
    'type': 'input_audio_buffer.speech_started',
    'item_id': itemId,
  });

  void ends(String itemId, String text) {
    transport.receive({
      'type': 'input_audio_buffer.speech_stopped',
      'item_id': itemId,
    });
    transport.receive({
      'type': 'conversation.item.input_audio_transcription.completed',
      'item_id': itemId,
      'transcript': text,
    });
  }

  void say(String itemId, String text) {
    begins(itemId);
    ends(itemId, text);
  }

  void replyStarts(String responseId, Map<String, Object?> metadata) =>
      transport.receive({
        'type': 'response.created',
        'response': {'id': responseId, 'metadata': metadata},
      });

  void speaks(String responseId, String itemId, String text) {
    transport.receive({
      'type': 'response.output_audio.delta',
      'response_id': responseId,
      'item_id': itemId,
      'content_index': 0,
      'delta': base64.encode(List.filled(4800, 0)),
    });
    transport.receive({
      'type': 'response.output_audio_transcript.done',
      'response_id': responseId,
      'item_id': itemId,
      'transcript': text,
    });
  }

  Future<void> replyEnds(String responseId) async {
    transport.receive({
      'type': 'response.done',
      'response': {'id': responseId, 'status': 'completed'},
    });
    await _settle();
    audio.idle();
    await _settle();
  }

  void delegates(String responseId, String callId) => transport.receive({
    'type': 'response.output_item.done',
    'response_id': responseId,
    'item': {
      'type': 'function_call',
      'status': 'completed',
      'name': kDelegateFunctionName,
      'call_id': callId,
      'arguments': '{"request":"weather in Oslo"}',
    },
  });

  test('goes live with the voice and sends the chat first', () {
    check(engine.state.phase).equals(RealtimeCallPhase.live);
    check(engine.state.voiceModel).equals('gpt-realtime');
    check(audio.captureEnabled).equals(true);
    check(transport.types).deepEquals(['bridge.context']);
  });

  test('small talk is answered and saved with the words it answers', () async {
    say('item-1', 'Hello there');
    await _settle();
    check(transport.sent.last)
        .deepEquals({'type': 'bridge.respond', 'item_id': 'item-1'});
    check(engine.state.userCaption).equals('Hello there');

    replyStarts('resp-1', {'input_item_id': 'item-1'});
    speaks('resp-1', 'speech-1', 'Hi! How can I help?');
    await replyEnds('resp-1');

    final exchange = host.exchanges.single;
    check(exchange.userText).equals('Hello there');
    check(exchange.replyText).equals('Hi! How can I help?');
    check(exchange.voiceModel).equals('gpt-realtime');
    check(exchange.userVoice).deepEquals({
      'call_id': 'call',
      'input_item_id': 'item-1',
      'model': 'gpt-realtime',
    });
    check(exchange.replyVoice['speech']).isA<List<Object?>>().deepEquals([
      {
        'item_id': 'speech-1',
        'transcript': 'Hi! How can I help?',
        'response_id': 'resp-1',
        'model': 'gpt-realtime',
        'interrupted': false,
      },
    ]);
    check(audio.ended).deepEquals(['resp-1']);
  });

  test('a reply that was not finished is no answer of the voice\'s own',
      () async {
    void replies(String n) {
      say('item-$n', 'Create a note');
      replyStarts('resp-$n', {'input_item_id': 'item-$n'});
      speaks('resp-$n', 'speech-$n', "I've created");
    }

    for (final status in ['incomplete', 'failed', 'cancelled']) {
      replies(status);
      transport.receive({
        'type': 'response.done',
        'response': {'id': 'resp-$status', 'status': status},
      });
      await _settle();
      audio.idle();
      await _settle();
      check(because: status, engine.state.answeredByVoice).isFalse();
    }

    // Every new reply starts without what the one before was.
    replies('first');
    await replyEnds('resp-first');
    check(engine.state.answeredByVoice).isTrue();
    replyStarts('resp-next', {});
    await _settle();
    check(engine.state.answeredByVoice).isFalse();
    await replyEnds('resp-next');

    // Finished, and cut off while it still plays.
    replies('played');
    transport.receive({
      'type': 'response.done',
      'response': {'id': 'resp-played', 'status': 'completed'},
    });
    await _settle();
    check(engine.state.assistantSpeaking).isTrue();
    engine.interrupt();
    await _settle();
    check(engine.state.assistantSpeaking).isFalse();
    check(engine.state.answeredByVoice).isFalse();
  });

  test('words that could not be made out are noticed, not answered', () async {
    transport.receive({
      'type': 'conversation.item.input_audio_transcription.failed',
      'item_id': 'item-1',
    });
    await _settle();

    check(host.notices).deepEquals([ChatVoiceModeNotice.transcriptionFailed]);
    check(transport.types).not((it) => it.contains('bridge.respond'));
  });

  test('asks for one reply at a time', () async {
    say('item-1', 'First');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    say('item-2', 'Second');
    await _settle();
    // The second request waits for the first reply.
    check(transport.sent.where((c) => c['type'] == 'bridge.respond')).length
        .equals(1);

    await replyEnds('resp-1');
    check(transport.sent.last)
        .deepEquals({'type': 'bridge.respond', 'item_id': 'item-2'});
  });

  test('a sentence a pause split in two is answered once, in full', () async {
    // The second half starts before the first is transcribed, so both wait.
    transport.receive({
      'type': 'input_audio_buffer.speech_started',
      'item_id': 'item-1',
    });
    transport.receive({
      'type': 'input_audio_buffer.speech_stopped',
      'item_id': 'item-1',
    });
    transport.receive({
      'type': 'input_audio_buffer.speech_started',
      'item_id': 'item-2',
    });
    transport.receive({
      'type': 'conversation.item.input_audio_transcription.completed',
      'item_id': 'item-1',
      'transcript': 'What is the weather',
    });
    transport.receive({
      'type': 'input_audio_buffer.speech_stopped',
      'item_id': 'item-2',
    });
    transport.receive({
      'type': 'conversation.item.input_audio_transcription.completed',
      'item_id': 'item-2',
      'transcript': 'in Oslo today?',
    });
    await _settle();

    replyStarts('resp-1', {'input_item_id': 'item-2'});
    speaks('resp-1', 'speech-1', 'Sunny and mild.');
    await replyEnds('resp-1');

    check(transport.sent.where((c) => c['type'] == 'bridge.respond')).single
        .deepEquals({'type': 'bridge.respond', 'item_id': 'item-2'});
    final exchange = host.exchanges.single;
    check(exchange.userText).equals('What is the weather in Oslo today?');
    check(exchange.replyText).equals('Sunny and mild.');
  });

  test('words transcribed out of order are saved as they were said', () async {
    say('item-1', 'Tell me a story');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    // Three more segments are heard during the reply, and the third is
    // transcribed before the second.
    for (final itemId in ['item-2', 'item-3', 'item-4']) {
      transport.receive({
        'type': 'input_audio_buffer.speech_started',
        'item_id': itemId,
      });
      transport.receive({
        'type': 'input_audio_buffer.speech_stopped',
        'item_id': itemId,
      });
    }
    for (final (itemId, transcript) in [
      ('item-2', 'A short one'),
      ('item-4', 'and a knight.'),
      ('item-3', 'about a dragon'),
    ]) {
      transport.receive({
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': itemId,
        'transcript': transcript,
      });
    }
    await replyEnds('resp-1');

    check(transport.sent.last)
        .deepEquals({'type': 'bridge.respond', 'item_id': 'item-3'});
    replyStarts('resp-2', {'input_item_id': 'item-3'});
    speaks('resp-2', 'speech-2', 'Once upon a time.');
    await replyEnds('resp-2');

    check(host.exchanges.single.userText)
        .equals('A short one about a dragon and a knight.');
  });

  test(
    'a delegated request runs in the chat and its answer is spoken',
    () async {
      say('item-1', 'What is the weather in Oslo?');
      await _settle();
      replyStarts('resp-1', {'input_item_id': 'item-1'});
      speaks('resp-1', 'speech-1', 'Let me check.');
      delegates('resp-1', 'fn-1');
      await replyEnds('resp-1');

      check(host.delegated).deepEquals(['What is the weather in Oslo?']);
      check(host.exchanges).isEmpty();
      check(engine.state.working).isTrue();

      host.turn.move(DelegatedTurnState.completed, answer: 'Sunny, 21 °C.');
      await _settle();
      check(transport.sent.firstWhere((c) => c['type'] == 'bridge.result'))
          .deepEquals({
            'type': 'bridge.result',
            'call_id': 'fn-1',
            'status': 'completed',
            'answer': 'Sunny, 21 °C.',
          });
      check(transport.sent.last)
          .deepEquals({'type': 'bridge.respond', 'call_id': 'fn-1'});
      check(engine.state.working).isFalse();

      replyStarts('resp-2', {'call_id': 'fn-1'});
      speaks('resp-2', 'speech-2', "It's sunny in Oslo.");
      await replyEnds('resp-2');

      final (assistantId, voice) = host.merges.last;
      check(assistantId).equals('answer-1');
      check(voice['function_call_id']).equals('fn-1');
      check(
        (voice['speech'] as List).map((entry) => (entry as Map)['transcript']),
      ).deepEquals(['Let me check.', "It's sunny in Oslo."]);
    },
  );

  test('a turn waiting for approval is announced once', () async {
    say('item-1', 'Delete my files');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    delegates('resp-1', 'fn-1');
    await replyEnds('resp-1');

    host.turn.move(DelegatedTurnState.approval);
    host.turn.move(DelegatedTurnState.approval);
    await _settle();

    check(engine.state.approval).isTrue();
    check(transport.sent.where((c) => c['type'] == 'bridge.status')).single
        .deepEquals({'type': 'bridge.status', 'status': 'approval'});
  });

  test('small talk during a running answer is saved after it', () async {
    say('item-1', 'Plan my week');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    delegates('resp-1', 'fn-1');
    await replyEnds('resp-1');

    say('item-2', 'Thanks');
    await _settle();
    replyStarts('resp-2', {'input_item_id': 'item-2'});
    speaks('resp-2', 'speech-2', 'You are welcome.');
    await replyEnds('resp-2');
    check(host.exchanges).isEmpty();

    host.turn.move(DelegatedTurnState.completed, answer: 'Done.');
    await _settle();
    check(host.exchanges.single.userText).equals('Thanks');
  });

  Future<void> plays(List<CallStep> steps) async {
    var item = 0;
    var begun = 0;
    for (final (i, step) in steps.indexed) {
      switch (step) {
        case CallStep.asks:
          say('item-$i', 'Create note $i');
          if (i > 0 && steps[i - 1] == CallStep.isAboutToTell) {
            transport.receive({
              'type': 'response.done',
              'response': {'id': 'tells-${i - 1}', 'status': 'cancelled'},
            });
          }
          // The voice was already asked for a reply to the words before.
          if (i > 0 && steps[i - 1] == CallStep.asks) {
            replyStarts('resp-$item', {'input_item_id': 'item-$item'});
            transport.receive({
              'type': 'response.done',
              'response': {'id': 'resp-$item', 'status': 'cancelled'},
            });
          }
          item = i;
        case CallStep.beginsAsking:
          begins('item-${begun = i}');
        case CallStep.endsAsking:
          ends('item-${item = begun}', 'Create note $item');
        case CallStep.answers || CallStep.beginsAnswer:
          replyStarts('resp-$item', {'input_item_id': 'item-$item'});
          speaks(
            'resp-$item',
            'speech-$item',
            step == CallStep.answers ? 'Done.' : 'Still on it.',
          );
          if (step == CallStep.answers) await replyEnds('resp-$item');
        case CallStep.answersNothing:
          replyStarts('resp-$item', {'input_item_id': 'item-$item'});
          speaks('resp-$item', 'speech-$item', ' ');
          await replyEnds('resp-$item');
        case CallStep.endsAnswer:
          await replyEnds('resp-$item');
        case CallStep.passesOn:
          host.turn = _Turn();
          replyStarts('resp-$item', {'input_item_id': 'item-$item'});
          delegates('resp-$item', 'fn-$item');
          await replyEnds('resp-$item');
        case CallStep.pauses:
          engine.setPaused(true);
        case CallStep.holds:
          engine.setHeld(true);
        case CallStep.finishes:
          host.turn.move(DelegatedTurnState.completed, answer: 'Done.');
        case CallStep.tells || CallStep.isAboutToTell:
          final result = transport.sent.lastWhere(
            (command) => command['type'] == 'bridge.result',
          );
          replyStarts('tells-$i', {'call_id': result['call_id']});
          if (step == CallStep.tells) {
            speaks('tells-$i', 'speech-$i', 'Done.');
            await replyEnds('tells-$i');
          }
      }
      await _settle();
    }
  }

  for (final (steps, own) in ownAnswerCases) {
    test('an answer of its own is ${own ? 'told' : 'not told'} after '
        '${steps.map((step) => step.name).join(', ')}', () async {
      await plays(steps);
      check(engine.state.answeredByVoice).equals(own);
    });
  }

  for (final (steps, shown) in shownWordsCases) {
    test('${shown ? 'some' : 'no'} words of the voice show after '
        '${steps.map((step) => step.name).join(', ')}', () async {
      await plays(steps);
      check(engine.state.assistantCaption.isNotEmpty).equals(shown);
    });
  }

  for (final (ending, stays) in [
    ('speech that could not be made out', false),
    ('speech cut off by muting', false),
    ('muting with nobody speaking', true),
  ]) {
    test('an answer of its own ${stays ? 'outlasts' : 'goes with'} $ending',
        () async {
      await plays([CallStep.asks, CallStep.answers]);
      if (!stays) begins('unheard');
      await _settle();
      if (ending == 'speech that could not be made out') {
        transport.receive({
          'type': 'conversation.item.input_audio_transcription.failed',
          'item_id': 'unheard',
        });
      } else {
        engine.setMuted(true);
      }
      await _settle();
      check(engine.state.answeredByVoice).equals(stays);
      check(engine.state.assistantCaption).equals(stays ? 'Done.' : '');
    });
  }

  test('a second part without words leaves those of the reply', () async {
    say('item-1', 'Create a note');
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    speaks('resp-1', 'speech-1', 'Done.');
    speaks('resp-1', 'speech-2', ' ');
    await replyEnds('resp-1');
    check(engine.state.answeredByVoice).isTrue();
    check(engine.state.assistantCaption).equals('Done.');
  });

  test('words answered together count as said while the chat owed an answer '
      'when some were', () async {
    await plays([CallStep.asks, CallStep.passesOn, CallStep.finishes]);
    final result = transport.sent.lastWhere(
      (command) => command['type'] == 'bridge.result',
    );
    replyStarts('tells', {'call_id': result['call_id']});
    begins('before');
    // Heard now, so that nothing is owed any more.
    speaks('tells', 'speech-tells', 'Done.');
    begins('after');
    ends('before', 'And the shelf');
    // Still under way, whatever became of the one before.
    begins('after');
    ends('after', 'on the balcony');
    transport.receive({
      'type': 'response.done',
      'response': {'id': 'tells', 'status': 'cancelled'},
    });
    await _settle();
    replyStarts('resp-after', {'input_item_id': 'after'});
    speaks('resp-after', 'speech-after', 'Sure.');
    await replyEnds('resp-after');
    check(engine.state.answeredByVoice).isFalse();
  });

  test('words of the voice hide behind a cough, and never show over the next '
      'reply', () async {
    await plays([CallStep.asks, CallStep.answers]);
    begins('cough');
    transport.receive({
      'type': 'input_audio_buffer.speech_stopped',
      'item_id': 'cough',
    });
    await _settle();
    check(engine.state.userSpeaking).isFalse();
    check(engine.state.assistantCaption).isEmpty();
    check(engine.state.answeredByVoice).isFalse();
    transport.receive({
      'type': 'conversation.item.input_audio_transcription.completed',
      'item_id': 'cough',
      'transcript': '',
    });
    await _settle();
    check(engine.state.assistantCaption).equals('Done.');
    check(engine.state.answeredByVoice).isTrue();

    // Heard before its words are known.
    replyStarts('resp-next', {});
    transport.receive({
      'type': 'response.output_audio.delta',
      'response_id': 'resp-next',
      'item_id': 'speech-next',
      'content_index': 0,
      'delta': base64.encode(Uint8List(480)),
    });
    await _settle();
    check(engine.state.assistantSpeaking).isTrue();
    check(engine.state.assistantCaption).isEmpty();
  });

  test('small talk held behind an answer is saved after it at the end',
      () async {
    say('item-1', 'Plan my week');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    delegates('resp-1', 'fn-1');
    await replyEnds('resp-1');
    say('item-2', 'Thanks');
    await _settle();
    replyStarts('resp-2', {'input_item_id': 'item-2'});
    speaks('resp-2', 'speech-2', 'You are welcome.');
    await replyEnds('resp-2');

    final ending = engine.end();
    await _settle();
    // The answer is still the chat's last message while it runs.
    check(host.exchanges).isEmpty();

    host.turn.move(DelegatedTurnState.completed, answer: 'Done.');
    await ending;
    check(host.exchanges.single.userText).equals('Thanks');
  });

  test('a reply cut off at the end waits behind a running answer', () async {
    say('item-1', 'Plan my week');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    delegates('resp-1', 'fn-1');
    await replyEnds('resp-1');
    say('item-2', 'Thanks');
    await _settle();
    replyStarts('resp-2', {'input_item_id': 'item-2'});
    speaks('resp-2', 'speech-2', 'You are');
    await _settle();

    final ending = engine.end();
    await _settle();
    check(host.exchanges).isEmpty();

    host.turn.move(DelegatedTurnState.completed, answer: 'Done.');
    await ending;
    check(host.exchanges.single.replyText).equals('You are');
  });

  test('small talk behind an answer still running at the end stays unsaved',
      () async {
    say('item-1', 'Plan my week');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    delegates('resp-1', 'fn-1');
    await replyEnds('resp-1');
    say('item-2', 'Thanks');
    await _settle();
    replyStarts('resp-2', {'input_item_id': 'item-2'});
    speaks('resp-2', 'speech-2', 'You are welcome.');
    await replyEnds('resp-2');

    await engine.end();

    check(host.exchanges).isEmpty();
  });

  test('a request handed over as the call ends goes on in the chat', () async {
    final handing = host.gate = Completer<void>();
    say('item-1', 'Plan my week');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    delegates('resp-1', 'fn-1');
    await replyEnds('resp-1');

    final ending = engine.end();
    handing.complete();
    await ending;
    await _settle();

    check(host.turn.cancelled).isFalse();
    check(host.turn.closed).isTrue();
  });

  test('a request the chat cannot take now is reported back', () async {
    host.turn = _Turn(assistantMessageId: null)
      ..state = DelegatedTurnState.deferred;
    say('item-1', 'Summarize this');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    delegates('resp-1', 'fn-1');
    await replyEnds('resp-1');

    check(
      transport.sent.firstWhere((c) => c['type'] == 'bridge.result')['status'],
    ).equals('deferred');
  });

  test('speaking over the voice stops it where the user cut in', () async {
    say('item-1', 'Tell me a story');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    speaks('resp-1', 'speech-1', 'Once upon a time');
    transport.receive({
      'type': 'response.output_audio.delta',
      'response_id': 'resp-1',
      'item_id': 'speech-2',
      'content_index': 0,
      'delta': base64.encode([0, 0]),
    });
    await _settle();
    // All 2400 samples (100 ms) played; 50 ms had not reached the speaker.
    audio.rendered = [
      (
        responseId: 'resp-1',
        itemId: 'speech-1',
        contentIndex: 0,
        samples: 2400,
      ),
    ];

    transport.receive({
      'type': 'input_audio_buffer.speech_started',
      'item_id': 'item-2',
    });
    await _settle();

    // Speech that may be noise only holds the voice.
    check(audio.pauses.last).isTrue();
    check(transport.types).not((it) => it.contains('response.cancel'));
    check(audio.clears).deepEquals([1]);

    transport.receive({
      'type': 'conversation.item.input_audio_transcription.completed',
      'item_id': 'item-2',
      'transcript': 'Wait, a different one',
    });
    await _settle();

    check(transport.sent.where((c) => c['type'] == 'response.cancel')).single
        .deepEquals({'type': 'response.cancel', 'response_id': 'resp-1'});
    // Every transcribed request clears playback; this one cut the voice off.
    check(audio.clears).deepEquals([1, 2]);
    check(audio.pauses.last).isFalse();
    final truncations = transport.sent
        .where((c) => c['type'] == 'conversation.item.truncate')
        .toList();
    check(truncations).deepEquals([
      {
        'type': 'conversation.item.truncate',
        'item_id': 'speech-1',
        'content_index': 0,
        'audio_end_ms': 50,
      },
      {
        'type': 'conversation.item.truncate',
        'item_id': 'speech-2',
        'content_index': 0,
        'audio_end_ms': 0,
      },
    ]);
    check(engine.state.assistantSpeaking).isFalse();
  });

  for (final heard in ['  ', 'Um, uh.']) {
    test('noise heard over the voice as "$heard" resumes it', () async {
      say('item-1', 'Tell me a story');
      await _settle();
      replyStarts('resp-1', {'input_item_id': 'item-1'});
      speaks('resp-1', 'speech-1', 'Once upon a time');
      await _settle();
      final clears = List.of(audio.clears);

      transport.receive({
        'type': 'input_audio_buffer.speech_started',
        'item_id': 'noise-1',
      });
      await _settle();
      check(audio.pauses.last).isTrue();

      transport.receive({
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': 'noise-1',
        'transcript': heard,
      });
      await _settle();

      check(audio.pauses.last).isFalse();
      check(audio.clears).deepEquals(clears);
      check(transport.types)
        ..not((it) => it.contains('response.cancel'))
        ..not((it) => it.contains('conversation.item.truncate'));
      check(engine.state.assistantSpeaking).isTrue();
      check(engine.state.userCaption).equals('Tell me a story');
    });
  }

  test('a voice that cancels itself when speech starts stays stopped', () async {
    // Open WebUI 0.12.0 has the voice cancel its reply on any speech.
    say('item-1', 'Tell me a story');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    speaks('resp-1', 'speech-1', 'Once upon a time');
    await _settle();
    audio.rendered = [
      (
        responseId: 'resp-1',
        itemId: 'speech-1',
        contentIndex: 0,
        samples: 2400,
      ),
    ];

    transport.receive({
      'type': 'input_audio_buffer.speech_started',
      'item_id': 'noise-1',
    });
    transport.receive({
      'type': 'response.done',
      'response': {'id': 'resp-1', 'status': 'cancelled'},
    });
    await _settle();
    transport.receive({
      'type': 'conversation.item.input_audio_transcription.completed',
      'item_id': 'noise-1',
      'transcript': '',
    });
    await _settle();

    check(audio.clears).deepEquals([1, 2]);
    check(transport.sent.where((c) => c['type'] == 'conversation.item.truncate'))
        .single
        .deepEquals({
          'type': 'conversation.item.truncate',
          'item_id': 'speech-1',
          'content_index': 0,
          'audio_end_ms': 50,
        });
    check(engine.state.assistantSpeaking).isFalse();
  });

  test('muting while speech is heard resumes the held voice', () async {
    transport.receive({
      'type': 'input_audio_buffer.speech_started',
      'item_id': 'item-1',
    });
    await _settle();
    check(audio.pauses).deepEquals([true]);

    engine.setMuted(true);
    transport.receive({
      'type': 'input_audio_buffer.speech_started',
      'item_id': 'item-2',
    });
    await _settle();

    // Speech detected while muted holds nothing.
    check(audio.pauses).deepEquals([true, false]);
    check(engine.state.userSpeaking).isFalse();
  });

  test('muting stops sending the microphone and drops what it heard', () async {
    audio.frames.add(Uint8List(4));
    await _settle();
    check(transport.types).contains('input_audio_buffer.append');

    engine.setMuted(true);
    final before = transport.sent.length;
    audio.frames.add(Uint8List(4));
    await _settle();

    check(audio.captureEnabled).equals(false);
    check(transport.sent.sublist(before - 1)).deepEquals([
      {'type': 'input_audio_buffer.clear'},
    ]);
  });

  test('a paused call holds an answer until it resumes', () async {
    say('item-1', 'Plan my week');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    delegates('resp-1', 'fn-1');
    await replyEnds('resp-1');

    engine.setPaused(true);
    await _settle();
    audio.idle();
    await _settle();
    host.turn.move(DelegatedTurnState.completed, answer: 'Done.');
    await _settle();
    check(transport.sent.where((c) => c['type'] == 'bridge.respond'))
        .every((c) => c.not((it) => it.containsKey('call_id')));

    engine.setPaused(false);
    await _settle();
    check(transport.sent.last)
        .deepEquals({'type': 'bridge.respond', 'call_id': 'fn-1'});
  });

  group('while the system has the audio', () {
    List<Map<String, Object?>> asked() => transport.sent
        .where((command) => command['type'] == 'bridge.respond')
        .toList();

    test('the voice is cut off, and the call talks on after it', () async {
      say('item-1', 'Tell me a story');
      await _settle();
      replyStarts('resp-1', {'input_item_id': 'item-1'});
      speaks('resp-1', 'speech-1', 'Once upon a time');
      await _settle();
      audio.rendered = [
        (
          responseId: 'resp-1',
          itemId: 'speech-1',
          contentIndex: 0,
          samples: 2400,
        ),
      ];

      audio.commandsSent = () => transport.sent.length;
      final sent = transport.sent.length;
      engine.setHeld(true);
      // Before anything that a server or a socket could keep waiting.
      check(audio.sentBeforeRelease).equals(sent);
      await _settle();
      check(audio.open).isFalse();
      check(engine.state.held).isTrue();
      check(engine.state.assistantSpeaking).isFalse();
      check(transport.types).contains('response.cancel');
      check(
        transport.sent.where((c) => c['type'] == 'conversation.item.truncate'),
      ).single.deepEquals({
        'type': 'conversation.item.truncate',
        'item_id': 'speech-1',
        'content_index': 0,
        'audio_end_ms': 50,
      });
      transport.receive({
        'type': 'response.done',
        'response': {'id': 'resp-1', 'status': 'cancelled'},
      });
      await _settle();
      check(engine.state.phase).equals(RealtimeCallPhase.live);

      audio.rendered = [];
      await engine.giveBack();
      await _settle();
      check(audio.open).isTrue();
      check(audio.captureEnabled).equals(true);
      check(engine.state.held).isFalse();
      // The new audio counts from nothing; its reports count.
      audio.idle();
      await _settle();
      say('item-2', 'Go on');
      await _settle();
      check(asked().last)
          .deepEquals({'type': 'bridge.respond', 'item_id': 'item-2'});
    });

    test('sound captured before it and delivered after is not sent', () async {
      engine.setHeld(true);
      final sent = transport.sent.length;
      audio.frames.add(Uint8List(4));
      await _settle();
      check(transport.sent).length.equals(sent);
    });

    test('an answer waits until the call has its audio back', () async {
      say('item-1', 'Plan my week');
      await _settle();
      replyStarts('resp-1', {'input_item_id': 'item-1'});
      delegates('resp-1', 'fn-1');
      await replyEnds('resp-1');

      engine.setHeld(true);
      host.turn.move(DelegatedTurnState.completed, answer: 'Done.');
      await _settle();
      check(engine.state.working).isFalse();
      check(asked()).length.equals(1);

      final gate = audio.startGate = Completer<void>();
      unawaited(engine.giveBack());
      await _settle();
      check(asked()).length.equals(1);
      check(engine.state.held).isTrue();
      gate.complete();
      await _settle();
      check(asked().last)
          .deepEquals({'type': 'bridge.respond', 'call_id': 'fn-1'});
    });

    test('a request that began to wait for approval says so after it',
        () async {
      say('item-1', 'Delete the old files');
      await _settle();
      replyStarts('resp-1', {'input_item_id': 'item-1'});
      delegates('resp-1', 'fn-1');
      await replyEnds('resp-1');
      engine.setHeld(true);
      host.turn.move(DelegatedTurnState.approval);
      await _settle();
      check(transport.types).not((it) => it.contains('bridge.status'));

      await engine.giveBack();
      await _settle();
      check(transport.sent.last)
          .deepEquals({'type': 'bridge.status', 'status': 'approval'});
    });

    test('speech cut off by it is dropped, and speech before it answered',
        () async {
      for (final itemId in ['item-1', 'item-2']) {
        transport.receive({
          'type': 'input_audio_buffer.speech_started',
          'item_id': itemId,
        });
      }
      transport.receive({
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': 'item-1',
        'transcript': 'What time is it',
      });
      await _settle();
      engine.setHeld(true);
      // Heard just before the microphone closed, and told only now.
      transport.receive({
        'type': 'input_audio_buffer.speech_started',
        'item_id': 'item-3',
      });
      await _settle();
      check(transport.types).contains('input_audio_buffer.clear');
      check(engine.state.userSpeaking).isFalse();
      check(asked()).isEmpty();

      await engine.giveBack();
      await _settle();
      check(asked()).single
          .deepEquals({'type': 'bridge.respond', 'item_id': 'item-1'});
    });

    for (final during in [false, true]) {
      test(
          'a mute and a pause ${during ? 'during' : 'before'} it are still '
          'there after it', () async {
        if (during) engine.setHeld(true);
        engine
          ..setMuted(true)
          ..setPaused(true);
        if (!during) engine.setHeld(true);
        await _settle();
        await engine.giveBack();
        await _settle();
        check(audio.open).isTrue();
        check(audio.captureEnabled).equals(false);
        check(engine.state.muted).isTrue();

        say('item-1', 'Hello');
        await _settle();
        check(asked()).isEmpty();
        engine
          ..setMuted(false)
          ..setPaused(false);
        await _settle();
        check(audio.captureEnabled).equals(true);
        check(asked()).length.equals(1);
      });
    }

    test('unmuting a held call opens no microphone', () async {
      engine
        ..setMuted(true)
        ..setHeld(true)
        ..setMuted(false);
      await _settle();
      check(audio.open).isFalse();
      check(audio.captureEnabled).equals(false);
    });

    test('one that connects without its audio opens it afterwards', () async {
      final audio = _Audio();
      final early = BridgeCallEngine(
        transport: _Transport(),
        audio: audio,
        host: _Host(),
      )..setHeld(true);
      addTearDown(early.end);
      await early.connect(Future.value());
      await _settle();
      check(early.state.phase).equals(RealtimeCallPhase.live);
      check(audio.open).isFalse();
      check(audio.captureEnabled).not((it) => it.equals(true));

      await early.giveBack();
      check(audio.open).isTrue();
      check(audio.captureEnabled).equals(true);
    });

    test('audio that fails while it is given up does not end the call',
        () async {
      engine.setHeld(true);
      audio.fail('The call audio stopped after an audio route change.');
      await _settle();
      check(engine.state.phase).equals(RealtimeCallPhase.live);

      await engine.giveBack();
      audio.fail('The call audio stopped after an audio route change.');
      await _settle();
      check(engine.state.phase).equals(RealtimeCallPhase.ended);
    });

    for (final approved in [false, true]) {
      test('a notice that waited as it began is '
          '${approved ? 'dropped once approved' : 'said after it'}', () async {
        say('item-1', 'Delete the old files');
        await _settle();
        replyStarts('resp-1', {'input_item_id': 'item-1'});
        delegates('resp-1', 'fn-1');
        await replyEnds('resp-1');
        // Speech under way keeps the notice waiting.
        transport.receive({
          'type': 'input_audio_buffer.speech_started',
          'item_id': 'item-2',
        });
        await _settle();
        host.turn.move(DelegatedTurnState.approval);
        await _settle();
        engine.setHeld(true);
        await _settle();
        if (approved) host.turn.move(DelegatedTurnState.working);
        await _settle();
        check(transport.types).not((it) => it.contains('bridge.status'));

        await engine.giveBack();
        await _settle();
        check(transport.types.where((type) => type == 'bridge.status'))
            .length
            .equals(approved ? 0 : 1);
      });
    }

    test('the connection is kept through a hold of minutes', () {
      fakeAsync((async) {
        final transport = _Transport();
        final held = BridgeCallEngine(
          transport: transport,
          audio: _Audio(),
          host: _Host(),
        );
        unawaited(held.connect(held.openAudio()));
        async.flushMicrotasks();
        held.setHeld(true);
        for (var ping = 0; ping < 60; ping++) {
          async.elapse(const Duration(seconds: 10));
          check(transport.types.last).equals('bridge.ping');
          transport.receive({'type': 'bridge.pong'});
        }
        check(held.state.phase).equals(RealtimeCallPhase.live);
        check(held.state.held).isTrue();
        unawaited(held.end());
        async.elapse(const Duration(seconds: 1));
      });
    });
  });

  test('muting mid-speech lets a finished answer be said', () async {
    say('item-1', 'Plan my week');
    await _settle();
    replyStarts('resp-1', {'input_item_id': 'item-1'});
    delegates('resp-1', 'fn-1');
    await replyEnds('resp-1');

    // The user starts to speak, then mutes; the cleared words bring no
    // transcript.
    transport.receive({
      'type': 'input_audio_buffer.speech_started',
      'item_id': 'item-2',
    });
    await _settle();
    audio.idle();
    await _settle();
    engine.setMuted(true);
    host.turn.move(DelegatedTurnState.completed, answer: 'Done.');
    await _settle();

    check(transport.sent.last)
        .deepEquals({'type': 'bridge.respond', 'call_id': 'fn-1'});
  });

  test(
    'a reply cut off by the end of the call is saved as far as it got',
    () async {
      say('item-1', 'Tell me a joke');
      await _settle();
      replyStarts('resp-1', {'input_item_id': 'item-1'});
      speaks('resp-1', 'speech-1', 'Why did the');
      await _settle();

      await engine.end();

      final exchange = host.exchanges.single;
      check(exchange.replyText).equals('Why did the');
      check(
        ((exchange.replyVoice['speech'] as List).single as Map)['interrupted'],
      ).equals(true);
      check(engine.state.phase).equals(RealtimeCallPhase.ended);
    },
  );

  test('words nothing answered stay in the captions', () async {
    say('item-1', 'Hold on');
    await _settle();

    await engine.end();

    check(host.exchanges).isEmpty();
    check(engine.state.userCaption).equals('Hold on');
  });

  test('a dropped bridge ends the call with its reason', () async {
    transport.drop('Call session expired. Start a new call.');
    await _settle();

    check(engine.state.phase).equals(RealtimeCallPhase.ended);
    check(engine.state.error).equals('Call session expired. Start a new call.');
  });

  test('every end waits for the one ending', () async {
    final stopping = audio.stopGate = Completer<void>();
    final first = engine.end();
    var secondDone = false;
    unawaited(engine.end().then((_) => secondDone = true));
    await _settle();
    check(secondDone).isFalse();

    stopping.complete();
    await first;
    await _settle();
    check(secondDone).isTrue();
    check(audio.stops).equals(1);
  });

  test('a call ended while its audio starts opens no connection', () async {
    final gate = Completer<void>();
    final quiet = _Transport();
    final slow = _Audio()..startGate = gate;
    final early = BridgeCallEngine(
      transport: quiet,
      audio: slow,
      host: _Host(),
    );

    final connecting = early.connect(early.openAudio());
    await early.end();
    gate.complete();
    await connecting;

    check(quiet.opened).equals(0);
    // Stopped again once it had started.
    check(slow.stops).equals(2);
  });

  test('a transcript that never comes does not keep the voice held, nor '
      'brings back what it answered before', () {
    fakeAsync((async) {
      final transport = _Transport();
      final audio = _Audio();
      final engine = BridgeCallEngine(
        transport: transport,
        audio: audio,
        host: _Host(),
      );
      unawaited(engine.connect(engine.openAudio()));
      async.flushMicrotasks();

      for (final event in [
        {
          'type': 'conversation.item.input_audio_transcription.completed',
          'item_id': 'item-0',
          'transcript': 'Create a note',
        },
        {
          'type': 'response.created',
          'response': {
            'id': 'resp-0',
            'metadata': {'input_item_id': 'item-0'},
          },
        },
        {
          'type': 'response.output_audio_transcript.done',
          'response_id': 'resp-0',
          'item_id': 'speech-0',
          'transcript': 'Done.',
        },
        {
          'type': 'response.done',
          'response': {'id': 'resp-0', 'status': 'completed'},
        },
      ]) {
        transport.receive(event);
        async.flushMicrotasks();
      }
      check(engine.state.answeredByVoice).isTrue();
      audio.pauses.clear();

      transport
        ..receive({
          'type': 'input_audio_buffer.speech_started',
          'item_id': 'item-1',
        })
        ..receive({
          'type': 'input_audio_buffer.speech_stopped',
          'item_id': 'item-1',
        });
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 9));
      check(audio.pauses).deepEquals([true]);

      async.elapse(const Duration(seconds: 1));
      check(audio.pauses).deepEquals([true, false]);
      check(engine.state.answeredByVoice).isFalse();
      check(engine.state.assistantCaption).isEmpty();
      check(engine.state.phase).equals(RealtimeCallPhase.live);
    });
  });

  test('a bridge that stops answering pings ends the call', () {
    fakeAsync((async) {
      final silent = BridgeCallEngine(
        transport: _Transport(),
        audio: _Audio(),
        host: _Host(),
      );
      unawaited(silent.connect(silent.openAudio()));
      async.flushMicrotasks();

      async.elapse(const Duration(seconds: 40));
      check(silent.state.phase).equals(RealtimeCallPhase.live);
      async.elapse(const Duration(seconds: 10));
      async.flushMicrotasks();
      check(silent.state.phase).equals(RealtimeCallPhase.ended);
      check(silent.state.error).isNotNull();
    });
  });
}
