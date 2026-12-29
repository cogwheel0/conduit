import 'package:checks/checks.dart';
import 'package:fake_async/fake_async.dart';
import 'package:meta/meta.dart';
import 'package:test/test.dart';

/// Runs [body] on fake time, an hour of it at most, and fails unless it
/// finished.
void onFakeTime(Future<void> Function() body) {
  var done = false;
  Object? error;
  StackTrace? stackTrace;
  fakeAsync((async) {
    body().then<void>(
      (_) => done = true,
      onError: (Object e, StackTrace s) {
        error = e;
        stackTrace = s;
        done = true;
      },
    );
    async
      ..elapse(const Duration(hours: 1))
      ..flushMicrotasks();
  });
  if (error != null) Error.throwWithStackTrace(error!, stackTrace!);
  check(because: 'still running after an hour', done).isTrue();
}

/// A test whose [body] runs [onFakeTime].
@isTest
void fakeTimeTest(String description, Future<void> Function() body) =>
    test(description, () => onFakeTime(body));
