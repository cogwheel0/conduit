/// A request refused because its server must go through inbuilt Tailscale
/// and the node is not ready (#1860) never left the device: the outbox keeps
/// it, without counting a failed try, until Tailscale connects.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
  late AppDatabase db;
  late _Clock clock;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    clock = _Clock(1000);
  });
  tearDown(() => db.close());

  test('a refused completion stays queued, is not counted as a failed try, '
      'is not retried at once, and goes out once the node connects', () async {
    await db.chatsDao.upsertServerChat(
      rows: ChatBlobMapper.blobToRows(
        chatId: 'c1',
        title: 'Tide tables',
        createdAt: 1,
        updatedAt: 1,
        blob: const <String, dynamic>{
          'title': 'Tide tables',
          'history': <String, dynamic>{
            'currentId': null,
            'messages': <String, dynamic>{},
          },
        },
      ),
    );
    final completion = _RefusedCompletion(refusals: 7);
    await db.transaction(
      () => db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: const {
          'assistantMessageId': 'a1',
          'model': 'm',
          'toolIds': <String>[],
        },
      ),
    );
    final drainer = OutboxDrainer(
      db: db,
      clock: clock,
      backoff: Backoff(jitter: () => 0.0),
      isOnline: () => true,
      completion: completion,
      adapters: const [],
    );

    for (var i = 0; i < 7; i++) {
      await drainer.drain();
      clock.now += 100;
    }
    check(completion.runs).equals(7);
    final op = (await db.outboxDao.pendingForChat('c1')).single;
    check(op.status).equals('pending');
    check(op.attempts).equals(0);
    check(await db.outboxDao.watchParkedForChat('c1').first).isEmpty();

    // Refused once more: a drain at the same moment does not try again.
    completion.refusals = 1;
    await drainer.drain();
    await drainer.drain();
    check(completion.runs).equals(8);

    // The node connects: the regained-connection drain sends it.
    await drainer.onConnectivityRegained();
    check(completion.runs).equals(9);
    check(await db.outboxDao.pendingForChat('c1')).isEmpty();
  });
}

/// Refuses its first [refusals] runs as a request to a server that must go
/// through Tailscale, wrapped as Dio wraps it; then succeeds.
final class _RefusedCompletion implements RequestCompletionRunner {
  _RefusedCompletion({required this.refusals});

  int refusals;
  int runs = 0;

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    runs++;
    if (refusals > 0) {
      refusals--;
      throw DioException(
        requestOptions: RequestOptions(path: '/api/chat/completions'),
        error: const TailscaleRouteRefused(TailscaleRefusalReason.starting),
      );
    }
  }
}

final class _Clock implements SyncClock {
  _Clock(this.now);

  int now;

  @override
  int nowEpochSeconds() => now;
}
