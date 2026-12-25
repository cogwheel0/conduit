/// Stop Work in a call of Open WebUI or a Direct connection.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_engine.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_prompt.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_state.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'bridge_call_fakes.dart';

void main() {
  late FakeBridgeTransport transport;
  late FakeCallHost host;
  late BridgeCallEngine engine;

  void asks(FakeAsync async, int n) {
    for (final event in [
      {'type': 'input_audio_buffer.speech_started', 'item_id': 'item-$n'},
      {'type': 'input_audio_buffer.speech_stopped', 'item_id': 'item-$n'},
      {
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': 'item-$n',
        'transcript': 'Request $n',
      },
    ]) {
      transport.receive(event);
    }
    async.flushMicrotasks();
    transport.receive({
      'type': 'response.created',
      'response': {
        'id': 'resp-$n',
        'metadata': {'input_item_id': 'item-$n'},
      },
    });
  }

  void replyEnds(FakeAsync async, int n, [String status = 'completed']) {
    transport.receive({
      'type': 'response.done',
      'response': {'id': 'resp-$n', 'status': status},
    });
    async.flushMicrotasks();
  }

  void handsOver(FakeAsync async, int n) {
    transport.receive({
      'type': 'response.output_item.done',
      'response_id': 'resp-$n',
      'item': {
        'type': 'function_call',
        'status': 'completed',
        'name': kDelegateFunctionName,
        'call_id': 'fn-$n',
        'arguments': '{"request":"x"}',
      },
    });
    replyEnds(async, n);
  }

  void passesOn(FakeAsync async, int n) {
    asks(async, n);
    handsOver(async, n);
  }

  List<Object?> results() => [
    for (final command in transport.sent)
      if (command['type'] == 'bridge.result')
        '${command['call_id']} ${command['status']}',
  ];

  void working(void Function(FakeAsync async) body, {bool placed = true}) =>
      fakeAsync((async) {
        transport = FakeBridgeTransport();
        host = FakeCallHost();
        if (!placed) host.gate = Completer<void>();
        engine = BridgeCallEngine(
          transport: transport,
          audio: FakeCallAudio(),
          host: host,
          callId: 'call',
        );
        unawaited(engine.connect(engine.openAudio()));
        async.flushMicrotasks();
        passesOn(async, 1);
        check(engine.state.working).isTrue();
        body(async);
        unawaited(engine.end());
        async.elapse(const Duration(seconds: 20));
        check(transport.refused).isEmpty();
      });

  test('stops the request and tells the voice once; the call goes on', () {
    working((async) {
      unawaited(engine.stopWork(engine.state.request ?? 0));
      unawaited(engine.stopWork(engine.state.request ?? 0));
      async.flushMicrotasks();
      check(host.turn.cancelled).isTrue();
      check(engine.state.working).isFalse();
      check(engine.state.phase).equals(RealtimeCallPhase.live);
      check(results()).deepEquals(['fn-1 cancelled']);
      check(transport.sent.last['type']).equals('bridge.respond');
    });
  });

  test('stops a request still being handed over as soon as it is there', () {
    working(placed: false, (async) {
      unawaited(engine.stopWork(engine.state.request ?? 0));
      async.flushMicrotasks();
      // Nothing is told before it is so.
      check(results()).isEmpty();
      check(host.turn.cancelled).isFalse();
      host.gate!.complete();
      async.flushMicrotasks();
      check(host.turn.cancelled).isTrue();
      check(engine.state.working).isFalse();
      check(results()).deepEquals(['fn-1 cancelled']);
    });
  });

  test('leaves the request that comes after it alone', () {
    working((async) {
      final first = host.turn..cancelGate = Completer<void>();
      unawaited(engine.stopWork(engine.state.request ?? 0));
      final second = host.turn = FakeDelegatedTurn(
        assistantMessageId: 'answer-2',
      );
      passesOn(async, 2);
      check(host.delegated).length.equals(1);
      first.cancelGate!.complete();
      async.flushMicrotasks();
      check(host.delegated).length.equals(2);
      check(second.cancelled).isFalse();
      check(engine.state.working).isTrue();
      check(results()).deepEquals(['fn-1 cancelled']);
    });
  });

  test('stops nothing for a request that is over', () {
    working((async) {
      final shown = engine.state.request!;
      host.turn.move(DelegatedTurnState.completed, answer: 'Done.');
      final second = host.turn = FakeDelegatedTurn(
        assistantMessageId: 'answer-2',
      );
      passesOn(async, 2);
      check(engine.state.request).isNotNull().not((it) => it.equals(shown));
      unawaited(engine.stopWork(shown));
      async.flushMicrotasks();
      check(second.cancelled).isFalse();
      check(engine.state.working).isTrue();
    });
  });

  test('says that a stop is not confirmed, at the latest after a while', () {
    String? said() =>
        transport.sent.lastWhere(
              (command) => command['type'] == 'bridge.result',
              orElse: () => const {},
            )['answer']
            as String?;
    working((async) {
      host.turn.stop = DelegatedStop.unconfirmed;
      unawaited(engine.stopWork(engine.state.request!));
      async.flushMicrotasks();
      check(said()).isNotNull().contains('has not confirmed it');
      check(engine.state.working).isFalse();
    });
    for (final placed in [true, false]) {
      working(placed: placed, (async) {
        if (placed) host.turn.cancelGate = Completer<void>();
        unawaited(engine.stopWork(engine.state.request!));
        async.elapse(stopAnswerWait - const Duration(seconds: 1));
        check(said()).isNull();
        async.elapse(const Duration(seconds: 1));
        check(said()).isNotNull().contains('has not confirmed it');
        // What comes later is not told again.
        (placed ? host.turn.cancelGate : host.gate)!.complete();
        async.flushMicrotasks();
        check(results()).deepEquals(['fn-1 cancelled']);
        check(host.turn.cancelled).isTrue();
      });
    }
  });

  test('goes on working when the chat would stop another answer', () {
    working((async) {
      host.turn
        ..stop = DelegatedStop.notAsked
        ..cancelGate = Completer<void>();
      final request = engine.state.request!;
      unawaited(engine.stopWork(request));
      async.flushMicrotasks();
      check(engine.state.stopping).isTrue();
      host.turn.cancelGate!.complete();
      async.flushMicrotasks();
      check(engine.state.working).isTrue();
      check(engine.state.request).equals(request);
      check(engine.state.stopping).isFalse();
      check(results()).isEmpty();
      // The voice says so.
      check(transport.sent.last)
          .deepEquals({'type': 'bridge.status', 'status': 'working'});
    });
  });

  test('does nothing as the answer comes, or once the call is over', () {
    working((async) {
      host.turn.move(DelegatedTurnState.completed, answer: 'Done.');
      async.flushMicrotasks();
      unawaited(engine.stopWork(engine.state.request ?? 0));
      async.flushMicrotasks();
      check(host.turn.cancelled).isFalse();
    });
    working((async) {
      unawaited(engine.end());
      unawaited(engine.stopWork(engine.state.request ?? 0));
      async.flushMicrotasks();
      check(host.turn.cancelled).isFalse();
    });
  });

  test('stops the one passed on meanwhile too, which is then never sent', () {
    working((async) {
      final first = host.turn..cancelGate = Completer<void>();
      passesOn(async, 2);
      check(first.cancelled).isTrue();
      unawaited(engine.stopWork(engine.state.request ?? 0));
      // Over at once, also while the one before it is still being stopped.
      check(engine.state.request).isNull();
      first.cancelGate!.complete();
      async.flushMicrotasks();
      check(host.delegated).length.equals(1);
      check(engine.state.working).isFalse();
      check(results()).deepEquals(['fn-2 cancelled', 'fn-1 cancelled']);
    });
  });

  test('owes the stop of a request the voice was told is over', () {
    working(placed: false, (async) {
      host.turn.stop = DelegatedStop.notAsked;
      unawaited(engine.stopWork(engine.state.request ?? 0));
      host.gate!.complete();
      async.flushMicrotasks();
      check(host.turn.owed).isTrue();
    });
    // Also when the call has ended by then.
    working(placed: false, (async) {
      unawaited(engine.stopWork(engine.state.request ?? 0));
      unawaited(engine.end());
      host.gate!.complete();
      async.flushMicrotasks();
      check(host.turn.cancelled).isTrue();
    });
  });

  for (final status in ['completed', 'failed', 'incomplete', 'cancelled']) {
    test('words are missed however the reply to them ends: $status', () {
      working((async) {
        asks(async, 2);
        check(engine.state.modelMissedWords).isFalse();
        replyEnds(async, 2, status);
        check(engine.state.modelMissedWords).isTrue();
      });
    });
  }

  // The reply was a gesture alone, and the one in words that was to follow is
  // dropped before it is asked for.
  test('words answered with a gesture alone are missed once the voice is '
      'stopped', () {
    working((async) {
      asks(async, 2);
      transport.receive({
        'type': 'response.output_item.done',
        'response_id': 'resp-2',
        'item': {
          'type': 'function_call',
          'status': 'completed',
          'name': 'play_animation',
          'call_id': 'wave',
          'arguments': '{"name":"wave"}',
        },
      });
      // A cough keeps the reply in words waiting.
      transport.receive({
        'type': 'input_audio_buffer.speech_started',
        'item_id': 'cough',
      });
      replyEnds(async, 2);
      check(engine.state.missed).isFalse();
      engine.interrupt();
      transport.receive({
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': 'cough',
        'transcript': '',
      });
      async.flushMicrotasks();
      check(engine.state.missed).isTrue();
    });
  });

  test('what comes late of earlier words changes nothing', () {
    working((async) {
      transport.receive({
        'type': 'input_audio_buffer.speech_started',
        'item_id': 'late',
      });
      asks(async, 2);
      replyEnds(async, 2);
      check(engine.state.modelMissedWords).isTrue();
      transport.receive({
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': 'late',
        'transcript': 'Said before',
      });
      async.flushMicrotasks();
      check(engine.state.missed).isTrue();
    });
    working((async) {
      asks(async, 2);
      transport.receive({
        'type': 'input_audio_buffer.speech_started',
        'item_id': 'item-3',
      });
      transport.receive({
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': 'item-3',
        'transcript': 'Request 3',
      });
      replyEnds(async, 2, 'cancelled');
      check(engine.state.missed).isFalse();
    });
  });

  test('words that were passed on are not missed while the request before is '
      'being stopped', () {
    working((async) {
      host.turn.cancelGate = Completer<void>();
      asks(async, 2);
      replyEnds(async, 2);
      check(engine.state.modelMissedWords).isTrue();
      // After all, in a reply of its own.
      transport.receive({
        'type': 'response.created',
        'response': {
          'id': 'resp-3',
          'metadata': {'input_item_id': 'item-2'},
        },
      });
      handsOver(async, 3);
      check(engine.state.working).isTrue();
      check(engine.state.missed).isFalse();
      host.turn.cancelGate!.complete();
    });
  });

  test('words the voice was cut off over are told as missed too', () {
    working((async) {
      asks(async, 2);
      engine.interrupt();
      replyEnds(async, 2, 'cancelled');
      check(engine.state.modelMissedWords).isTrue();
    });
  });
}
