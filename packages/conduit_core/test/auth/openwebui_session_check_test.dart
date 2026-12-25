import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_session_check.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

void main() {
  test('all that need an answer while a question is out share the next', () {
    fakeAsync((time) {
      final asked = <Completer<Object?>>[];
      final session = OpenWebUiSessionCheck(() {
        asked.add(Completer<Object?>());
        return asked.last.future;
      });
      final over = <bool>[];
      void need() => session.isOver().then(over.add);

      need();
      time.flushMicrotasks();
      for (var i = 0; i < 20; i++) {
        need();
      }
      time.flushMicrotasks();
      check(asked).length.equals(1);

      asked.first.complete();
      time.flushMicrotasks();
      check(asked).length.equals(2);
      check(over).length.equals(1);

      asked.last.complete();
      time.flushMicrotasks();
      check(asked).length.equals(2);
      check(over).length.equals(21);
      session.close();
    });
  });

  test('a refusal while a question is out is asked about after it, though '
      'the answer takes longer than the pause', () {
    fakeAsync((time) {
      final asked = <Completer<Object?>>[];
      final session = OpenWebUiSessionCheck(() {
        asked.add(Completer<Object?>());
        return asked.last.future;
      })..ask();
      time.elapse(const Duration(seconds: 1));
      session.ask();
      time.elapse(const Duration(seconds: 40));
      check(asked).length.equals(1);

      asked.first.complete();
      time.flushMicrotasks();
      check(asked).length.equals(2);
      asked.last.complete();
      time.elapse(const Duration(minutes: 5));
      check(asked).length.equals(2);
      session.close();
    });
  });
}
