import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/background_execution_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// What the host is asked for, in order. [refuses] is how often it does.
final class _Host implements BackgroundExecutionPort {
  final asked = <String>[];
  var refuses = 0;

  @override
  Future<void> begin(List<String> ids) async {
    asked.add('begin ${ids.join()}');
    if (refuses-- > 0) throw StateError('not from the background');
  }

  @override
  Future<void> end(List<String> ids) async => asked.add('end ${ids.join()}');
}

const _begin = 'begin ${BackgroundExecutionPort.answersHere}';
const _end = 'end ${BackgroundExecutionPort.answersHere}';

void main() {
  late _Host host;
  late FakeAppLifecycle lifecycle;
  late ProviderContainer container;

  void onHeld(void Function(FakeAsync async) body) => fakeAsync((async) {
    host = _Host();
    lifecycle = FakeAppLifecycle();
    container = ProviderContainer(
      overrides: [
        answerHoldHostProvider.overrideWithValue(host),
        appLifecycleProvider.overrideWithValue(lifecycle),
      ],
    )..listen(answerHoldProvider, (_, _) {});
    body(async);
    container.dispose();
    async.flushMicrotasks();
  });

  ChatGenerationHold answer() => ChatGenerationHold(container);

  // Whatever ends it, the hold ends too, and soon.
  for (final (how, act, within) in <(
    String,
    void Function(ChatGenerationHold),
    Duration,
  )>[
    ('it is over, stopped or refused', (a) => a.release(), kAnswerHoldTail),
    (
      'it is ended twice',
      (a) => a
        ..release()
        ..release(),
      kAnswerHoldTail,
    ),
    ('its server is gone', (a) => a.reached = false, kAnswerHoldTail),
    ('it waits for the person', (a) => a.waits = true, kAnswerHoldWait),
    (
      'its server is gone while it waits',
      (a) => a
        ..waits = true
        ..reached = false,
      kAnswerHoldTail,
    ),
    (
      'it ends while it waits',
      (a) => a
        ..waits = true
        ..release(),
      kAnswerHoldTail,
    ),
  ]) {
    test('an answer holds the app until $how', () {
      onHeld((async) {
        async.elapse(const Duration(hours: 1));
        check(host.asked).isEmpty();
        final one = answer();
        async.elapse(const Duration(hours: 2));
        check(host.asked).deepEquals([_begin]);

        act(one);
        async.elapse(within - const Duration(milliseconds: 1));
        check(host.asked).deepEquals([_begin]);
        async.elapse(const Duration(milliseconds: 1));
        check(host.asked).deepEquals([_begin, _end]);
        async.elapse(const Duration(hours: 1));
        check(host.asked).deepEquals([_begin, _end]);
      });
    });
  }

  test('several answers have one hold, until the last is over', () {
    onHeld((async) {
      final one = answer();
      final two = answer();
      one.waits = true;
      async.elapse(const Duration(minutes: 1));
      one.release();
      async.elapse(const Duration(minutes: 1));
      check(host.asked).deepEquals([_begin]);
      two.release();
      // One that starts in the tail goes on with the same hold.
      async.elapse(const Duration(seconds: 1));
      final three = answer();
      async.elapse(const Duration(minutes: 1));
      check(host.asked).deepEquals([_begin]);
      three.release();
      async.elapse(kAnswerHoldTail);
      check(host.asked).deepEquals([_begin, _end]);
    });
  });

  test('an answer holds the app again once the person has answered, or its '
      'server is back', () {
    for (final (stops, goesOn) in <(
      void Function(ChatGenerationHold),
      void Function(ChatGenerationHold),
    )>[
      ((a) => a.waits = true, (a) => a.waits = false),
      ((a) => a.reached = false, (a) => a.reached = true),
    ]) {
      onHeld((async) {
        final one = answer();
        stops(one);
        async.elapse(const Duration(hours: 1));
        goesOn(one);
        async.flushMicrotasks();
        check(host.asked).deepEquals([_begin, _end, _begin]);
        one.release();
        async.elapse(kAnswerHoldTail);
        check(host.asked).deepEquals([_begin, _end, _begin, _end]);
      });
    }
  });

  test('one that waits ends no later as another ends beside it', () {
    onHeld((async) {
      final waits = answer()..waits = true;
      final writes = answer();
      async.elapse(const Duration(minutes: 1));
      writes.release();
      async.elapse(kAnswerHoldWait);
      check(host.asked).deepEquals([_begin, _end]);
      waits.release();
      async.elapse(const Duration(minutes: 1));
      check(host.asked).deepEquals([_begin, _end]);
    });
  });

  // By then its alert is out, which goes by when the wait began. A server that
  // comes and goes meanwhile neither ends the hold earlier nor makes it stay.
  for (final (how, gone, back, ends) in const [
    ('while its alert is on its way', 5, 6, 13),
    ('again and again', 1, 2, 14),
    ('once its alert is out', 12, 14, 15),
  ]) {
    test('one that waits is held until its alert is out, though its server is '
        'gone for a moment, $how', () {
      onHeld((async) {
        final start = async.elapsed;
        void to(int second) =>
            async.elapse(start + Duration(seconds: second) - async.elapsed);
        final one = answer()..waits = true;
        to(gone);
        one.reached = false;
        to(back);
        one.reached = true;
        if (how == 'again and again') {
          for (var second = 3; second < 12; second += 2) {
            to(second);
            one.reached = false;
            to(second + 1);
            one.reached = true;
          }
        }
        async.elapse(
          start +
              Duration(seconds: ends) -
              const Duration(milliseconds: 1) -
              async.elapsed,
        );
        check(host.asked).deepEquals([_begin]);
        to(ends);
        check(host.asked).deepEquals([_begin, _end]);
        async.elapse(const Duration(hours: 1));
        check(host.asked).deepEquals([_begin, _end]);
        one.release();
      });
    });
  }

  test('one whose server is back after the hold has ended is held again until '
      'its alert is out, and not once it is', () {
    // Until when it is held again, if at all.
    for (final (back, until) in const [(6, 13), (13, null), (20, null)]) {
      onHeld((async) {
        final one = answer()..waits = true;
        async.elapse(const Duration(seconds: 1));
        one.reached = false;
        async.elapse(Duration(seconds: back - 1));
        check(host.asked).deepEquals([_begin, _end]);
        one.reached = true;
        if (until != null) {
          async.elapse(
            Duration(seconds: until - back) - const Duration(milliseconds: 1),
          );
          check(host.asked).deepEquals([_begin, _end, _begin]);
          async.elapse(const Duration(milliseconds: 1));
        }
        async.elapse(const Duration(hours: 1));
        check(host.asked).deepEquals([
          _begin,
          _end,
          if (until != null) ...[_begin, _end],
        ]);
      });
    }
  });

  test('a host that refused, or ended it, is asked again as the app is in '
      'front, while an answer is written', () {
    onHeld((async) {
      host.refuses = 1;
      final one = answer();
      async.flushMicrotasks();
      lifecycle
        ..emit(AppLifecyclePhase.paused)
        ..emit(AppLifecyclePhase.resumed);
      async.flushMicrotasks();
      check(host.asked).deepEquals([_begin, _begin]);
      one.release();
      async.elapse(kAnswerHoldTail);
      lifecycle
        ..emit(AppLifecyclePhase.paused)
        ..emit(AppLifecyclePhase.resumed);
      async.flushMicrotasks();
      check(host.asked).deepEquals([_begin, _begin, _end]);
    });
  });

  test('the hold goes with who asked for it', () {
    onHeld((async) {
      answer();
      async.flushMicrotasks();
      container.dispose();
      async.flushMicrotasks();
      check(host.asked).deepEquals([_begin, _end]);
    });
  });
}
