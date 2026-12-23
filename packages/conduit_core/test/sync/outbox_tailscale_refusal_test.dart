/// A request refused because its server must go through inbuilt Tailscale
/// and the node is not ready (#1860) never left the device: the outbox keeps
/// it, without counting a failed try, until Tailscale connects.
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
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

  // Only what certainly never went out is free of a try: a request that was
  // sent may have arrived, and must not be sent again without end.
  for (final (what, error, attempts) in <(String, Object, int)>[
    ('before it was sent', _NotSent(), 0),
    (
      'while its answer is waited for',
      DioException.receiveTimeout(
        timeout: const Duration(minutes: 10),
        requestOptions: RequestOptions(),
      ),
      1,
    ),
    (
      // Dio's type for a refused connection too.
      'as its answer was to begin',
      DioException.connectionError(
        requestOptions: RequestOptions(),
        reason: 'Connection closed before full header was received',
      ),
      1,
    ),
  ]) {
    test(
      'a completion whose connection goes $what counts $attempts tries',
      () async {
        await db.chatsDao.upsertServerChat(
          rows: ChatBlobMapper.blobToRows(
            chatId: 'c1',
            title: 'Tide tables',
            createdAt: 1,
            updatedAt: 1,
            blob: const <String, dynamic>{'title': 'Tide tables'},
          ),
        );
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
        var online = true;
        await OutboxDrainer(
          db: db,
          clock: clock,
          backoff: Backoff(jitter: () => 0.0),
          isOnline: () => online,
          completion: _LostConnection(() => online = false, error),
          adapters: const [],
        ).drain();

        check(online).isFalse();
        final op = (await db.outboxDao.pendingForChat('c1')).single;
        check(op.attempts).equals(attempts);
        // Shown as waiting for the connection, sent or not.
        check(queuedCompletionDisplayOf(op, isOnline: online))
            .isNotNull()
            .has((it) => it.isOffline, 'isOffline')
            .isTrue();
      },
    );
  }

  test('Tailscale becoming ready sends what its refusal held, and leaves a '
      'send that failed otherwise to wait out its delay', () async {
    final completion = _PerChatCompletion();
    for (final chatId in ['held', 'failed']) {
      await db.chatsDao.upsertServerChat(
        rows: ChatBlobMapper.blobToRows(
          chatId: chatId,
          title: 'Moon phases',
          createdAt: 1,
          updatedAt: 1,
          blob: const <String, dynamic>{
            'title': 'Moon phases',
            'history': <String, dynamic>{
              'currentId': null,
              'messages': <String, dynamic>{},
            },
          },
        ),
      );
      await db.transaction(
        () => db.outboxDao.enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: chatId,
          payload: const {
            'assistantMessageId': 'a1',
            'model': 'm',
            'toolIds': <String>[],
          },
        ),
      );
    }
    final drainer = OutboxDrainer(
      db: db,
      clock: clock,
      // The other failure waits most of its first window, 2 s.
      backoff: Backoff(jitter: () => 0.9),
      isOnline: () => true,
      completion: completion,
      adapters: const [],
    );

    await drainer.drain();
    check(completion.runs).deepEquals(['held', 'failed']);

    clock.now += 1;
    await drainer.onTailscaleReady();

    check(completion.runs).deepEquals(['held', 'failed', 'held']);
    check(await db.outboxDao.pendingForChat('held')).isEmpty();
    check(await db.outboxDao.pendingForChat('failed')).length.equals(1);
  });

  // #1864: Tailscale became ready while another account's database was
  // bound, so this one's drainer heard nothing; it is bound again later.
  test('what a refusal held goes on the first drain of a database bound '
      'again', () async {
    await db.chatsDao.upsertServerChat(
      rows: ChatBlobMapper.blobToRows(
        chatId: 'held',
        title: 'Moon phases',
        createdAt: 1,
        updatedAt: 1,
        blob: const <String, dynamic>{
          'title': 'Moon phases',
          'history': <String, dynamic>{
            'currentId': null,
            'messages': <String, dynamic>{},
          },
        },
      ),
    );
    await db.transaction(
      () => db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'held',
        payload: const {
          'assistantMessageId': 'a1',
          'model': 'm',
          'toolIds': <String>[],
        },
      ),
    );
    final completion = _RefusedCompletion(refusals: 1);
    OutboxDrainer drainer() => OutboxDrainer(
      db: db,
      clock: clock,
      backoff: Backoff(jitter: () => 0.0),
      isOnline: () => true,
      completion: completion,
      adapters: const [],
    );

    await drainer().drain();
    check(completion.runs).equals(1);

    clock.now += 1;
    await drainer().drain();

    check(completion.runs).equals(2);
    check(await db.outboxDao.pendingForChat('held')).isEmpty();
  });

  // CodeRabbit on #1862: a send under way as Tailscale becomes ready, whose
  // refusal is recorded after the release passed it by.
  test('a send refused while Tailscale became ready goes at once', () async {
    await db.chatsDao.upsertServerChat(
      rows: ChatBlobMapper.blobToRows(
        chatId: 'c1',
        title: 'Moon phases',
        createdAt: 1,
        updatedAt: 1,
        blob: const <String, dynamic>{
          'title': 'Moon phases',
          'history': <String, dynamic>{
            'currentId': null,
            'messages': <String, dynamic>{},
          },
        },
      ),
    );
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
    final completion = _HeldCompletion();
    final drainer = OutboxDrainer(
      db: db,
      clock: clock,
      backoff: Backoff(jitter: () => 0.0),
      isOnline: () => true,
      completion: completion,
      adapters: const [],
    );

    final draining = drainer.drain();
    await completion.started.future;
    final ready = drainer.onTailscaleReady();
    completion.gate.complete();
    await Future.wait([draining, ready]);

    check(completion.runs).equals(2);
    check(await db.outboxDao.pendingForChat('c1')).isEmpty();
  });
}

/// Holds its first run until [gate], then refuses it as Tailscale would;
/// the next run goes through.
final class _HeldCompletion implements RequestCompletionRunner {
  final started = Completer<void>();
  final gate = Completer<void>();
  int runs = 0;

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    runs++;
    if (runs > 1) return;
    started.complete();
    await gate.future;
    throw DioException(
      requestOptions: RequestOptions(path: '/api/chat/completions'),
      error: const TailscaleRouteRefused(TailscaleRefusalReason.needsLogin),
    );
  }
}

/// Refuses the first run for chat `held` as Tailscale would, and fails the
/// first for chat `failed` as an unreachable server would.
final class _NotSent implements OfflineOutboxDeferral {}

final class _LostConnection implements RequestCompletionRunner {
  _LostConnection(this.lost, this.error);

  final void Function() lost;
  final Object error;

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    lost();
    throw error;
  }
}

final class _PerChatCompletion implements RequestCompletionRunner {
  final List<String> runs = [];

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    final first = !runs.contains(chatId);
    runs.add(chatId);
    if (!first) return;
    throw DioException(
      requestOptions: RequestOptions(path: '/api/chat/completions'),
      type: chatId == 'held'
          ? DioExceptionType.unknown
          : DioExceptionType.connectionError,
      error: chatId == 'held'
          ? const TailscaleRouteRefused(TailscaleRefusalReason.needsLogin)
          : const SocketException('no route to the server'),
    );
  }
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
