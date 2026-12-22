import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/request_completion_runner_provider.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

class _TestClock implements SyncClock {
  @override
  int nowEpochSeconds() => clock.now().millisecondsSinceEpoch ~/ 1000;
}

class _Later implements TimedOutboxDeferral {
  @override
  Duration get retryAfter => const Duration(seconds: 15);
}

/// Puts its op off, 15 seconds each time, until it has run [times] times.
class _Runner implements RequestCompletionRunner {
  _Runner(this.times);

  final int times;
  final List<DateTime> ran = [];

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    ran.add(clock.now());
    if (ran.length < times) throw _Later();
  }
}

/// Answers the first question of when an op put off is due three seconds late.
class _LateFirstAnswer extends QueryInterceptor {
  bool _asked = false;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (!_asked && statement.contains('MIN(')) {
      _asked = true;
      await Future<void>.delayed(const Duration(seconds: 3));
    }
    return rows;
  }
}

// Nothing else in the outbox comes back to an op as it comes due.
void main() {
  void engineTest(
    String name,
    Future<void> Function(
      AppDatabase db,
      (ProviderContainer, SyncEngine) Function(_Runner runner) open,
    )
    body, {
    QueryInterceptor? interceptor,
  }) => test(
    name,
    () => onFakeTime(() async {
      final memory = NativeDatabase.memory();
      final db = AppDatabase(
        interceptor == null ? memory : memory.interceptWith(interceptor),
      );
      final opened = <ProviderContainer>[];
      try {
        await db.outboxDao.enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'chat-heron',
          payload: const RequestCompletionPayload(
            assistantMessageId: 'a1',
            model: 'model-0',
          ).toJson(),
        );
        await body(db, (runner) {
          final container = ProviderContainer(
            overrides: [
              ...openWebUiStorageOpenOverrides(database: db),
              isAuthenticatedProvider2.overrideWithValue(true),
              reviewerModeProvider.overrideWithValue(false),
              currentUserProvider2.overrideWithValue(
                const User(
                  id: FakeOpenWebUiServer.userId,
                  username: 'ada',
                  email: 'ada@example.com',
                  role: 'user',
                ),
              ),
              socketServiceProvider.overrideWithValue(null),
              syncApiClientProvider.overrideWith(
                (ref) => FakeSyncApiClient(FakeOpenWebUiServer()),
              ),
              syncClockProvider.overrideWithValue(_TestClock()),
              isOnlineProvider.overrideWith((ref) => true),
              requestCompletionRunnerProvider.overrideWithValue(runner),
              legacyConversationCachePurgerProvider.overrideWith(
                (ref) => () async {},
              ),
            ],
          );
          opened.add(container);
          container.listen(syncEngineProvider, (_, _) {});
          return (container, container.read(syncEngineProvider.notifier));
        });
      } finally {
        for (final container in opened) {
          container.dispose();
        }
        await Future<void>.delayed(Duration.zero);
        await db.close();
      }
    }),
  );

  engineTest(
    'the late word of a drainer no longer in use leaves the wait alone',
    interceptor: _LateFirstAnswer(),
    (db, open) async {
      final op = (await db.select(db.outboxOps).get()).single;
      await db.delete(db.outboxOps).go();
      final runner = _Runner(4);
      final (container, engine) = open(runner);
      unawaited(engine.drainOutbox());
      await Future<void>.delayed(const Duration(seconds: 1));
      container.invalidate(syncApiClientProvider);
      await db.into(db.outboxOps).insert(op);
      await container.read(syncEngineProvider.notifier).drainOutbox();
      await Future<void>.delayed(const Duration(seconds: 60));
      check(runner.ran.length).equals(4);
    },
  );

  Future<void> seconds(int n) => Future<void>.delayed(Duration(seconds: n));

  engineTest('an op put off for a time runs again as it comes due', (
    db,
    open,
  ) async {
    final runner = _Runner(4);
    await open(runner).$2.drainOutbox();
    await seconds(60);
    check(runner.ran.length).equals(4);
    check(await db.select(db.outboxOps).get()).isEmpty();
  });

  engineTest('one put off before a restart runs as it comes due, though the '
      'first drain after it is too early', (db, open) async {
    final (container, engine) = open(_Runner(2));
    await engine.drainOutbox();
    container.dispose();
    await seconds(5);
    final runner = _Runner(1);
    await open(runner).$2.drainOutbox();
    check(runner.ran).isEmpty();
    await seconds(12);
    check(runner.ran.length).equals(1);
  });

  engineTest('a closed engine does not come back to it', (db, open) async {
    final runner = _Runner(4);
    final engine = open(runner).$2;
    await engine.drainOutbox();
    await engine.close();
    await seconds(60);
    check(runner.ran.length).equals(1);
  });
}
