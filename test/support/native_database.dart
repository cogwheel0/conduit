import 'dart:async';

import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// Advance native SQLite callbacks and their widget subscribers together.
/// Awaiting a transaction in runAsync alone can strand a queued widget write
/// or the done event of a query subscription being closed.
Future<T> pumpDatabaseOperation<T>(
  WidgetTester tester,
  Future<T> Function() operation,
) async {
  final future = operation();
  var completed = false;
  unawaited(
    future.then<void>(
      (_) {
        completed = true;
      },
      onError: (Object _, StackTrace _) {
        completed = true;
      },
    ),
  );
  final elapsed = Stopwatch()..start();
  while (!completed && elapsed.elapsed < const Duration(seconds: 10)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
    await tester.pump(const Duration(milliseconds: 1));
  }
  expect(
    completed,
    isTrue,
    reason: 'Native database operation did not complete',
  );
  return future;
}

/// Lets the message box of the open chat finish with its stored draft. Each step
/// is a transaction that goes on by the test's clock: one begun as the test
/// leaves it for [WidgetTester.runAsync] holds the database for good.
Future<void> pumpComposerIdle(
  WidgetTester tester,
  ProviderContainer container,
) async {
  final store = container.read(composerDraftContextProvider).store;
  if (store == null) return;
  await pumpDatabaseOperation(tester, () async {
    Future<void> queued;
    do {
      queued = store.flush();
      await queued;
    } while (!identical(queued, store.flush()));
  });
}
