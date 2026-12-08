import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A clock the test moves.
class _Clock implements SyncClock {
  int now = 1000;

  @override
  int nowEpochSeconds() => now;
}

/// Holds the first claim of an outbox op until released.
class _GateFirstOutboxClaim extends QueryInterceptor {
  final claimStarted = Completer<void>();
  final releaseClaim = Completer<void>();
  bool _gated = false;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final isClaim =
        !_gated &&
        statement.contains('outbox_ops') &&
        args.contains(OutboxStatus.inFlight);
    if (isClaim) {
      _gated = true;
      claimStarted.complete();
      await releaseClaim.future;
    }
    return executor.runUpdate(statement, args);
  }
}

// A caller that needs a chat made here under its stored id (the turn's
// notice, a branch choice) waits for its create, when another drain has
// it: the drain such a caller asks for returns at once while one runs.
void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late _Clock clock;

  setUp(() {
    server = FakeOpenWebUiServer();
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    clock = _Clock();
  });

  tearDown(() => db.close());

  SyncEngine engineOf({bool online = true}) {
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
        syncApiClientProvider.overrideWith((ref) => client),
        syncClockProvider.overrideWithValue(clock),
        isOnlineProvider.overrideWith((ref) => online),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(syncEngineProvider, (_, _) {});
    return container.read(syncEngineProvider.notifier);
  }

  /// A chat made here, with the op that creates it on the server.
  Future<void> seedLocalCreate() {
    final rows = ChatBlobMapper.blobToRows(
      chatId: 'local:c1',
      title: 'Draft',
      createdAt: 1,
      updatedAt: 1,
      blob: const <String, dynamic>{
        'title': 'Draft',
        'history': <String, dynamic>{
          'currentId': 'm1',
          'messages': <String, dynamic>{
            'm1': <String, dynamic>{
              'id': 'm1',
              'parentId': null,
              'childrenIds': <String>[],
              'role': 'user',
              'content': 'hello',
              'timestamp': 1,
            },
          },
        },
      },
    );
    return db.chatsDao.insertLocalChatWithCreateOp(
      chat: rows.chat,
      messages: rows.messages,
      blobRows: rows,
      contentHash: 'h1',
    );
  }

  Future<OutboxOp> createOp() async =>
      (await db.outboxDao.pendingForChat('local:c1')).single;

  /// Another chat, stored by the server, with a rename of it to send.
  Future<void> seedOtherChatSave() async {
    server.seedChat(
      id: 'chat-other',
      blob: const <String, dynamic>{'title': 'Title'},
      createdAt: 100,
      updatedAt: 100,
    );
    await db.chatsDao.upsertServerChat(
      rows: ChatBlobMapper.blobToRows(
        chatId: 'chat-other',
        title: 'Title',
        createdAt: 100,
        updatedAt: 100,
        blob: const <String, dynamic>{'title': 'Title'},
      ),
    );
    await db.chatsDao.updateEnvelopeWithOutbox(
      'chat-other',
      title: const Value('Renamed here'),
      enqueue: true,
    );
  }

  /// A drain held on another chat's save: the engine, the drain, and what
  /// lets that save go. A create seeded after this waits behind it.
  Future<(SyncEngine, Future<void>, Completer<void>)>
  drainHeldOnOtherChat() async {
    await seedOtherChatSave();
    final engine = engineOf();
    final otherSave = Completer<void>();
    final saving = Completer<void>();
    client
      ..updateChatGate = otherSave.future
      ..onUpdateChat = (_, _) {
        if (!saving.isCompleted) saving.complete();
      };
    final draining = engine.drainOutbox();
    await saving.future;
    return (engine, draining, otherSave);
  }

  test('returns at once when no drain runs, and the chat keeps its id', () async {
    await seedLocalCreate();

    await engineOf().untilCreateTried('local:c1');

    check(client.createChatCalls).equals(0);
    check(await db.outboxDao.pendingForChat('local:c1')).length.equals(1);
  });

  test('ends once the chat is created, while the drain is still held on '
      "another chat's save", () async {
    await seedOtherChatSave();
    await seedLocalCreate();
    final engine = engineOf();
    final otherSave = Completer<void>();
    final saving = Completer<void>();
    client
      ..updateChatGate = otherSave.future
      ..onUpdateChat = (_, _) {
        if (!saving.isCompleted) saving.complete();
      };
    final create = Completer<void>();
    final creating = Completer<void>();
    client
      ..createChatGate = create.future
      ..onCreateChat = () {
        if (!creating.isCompleted) creating.complete();
      };
    var drained = false;
    final draining = engine.drainOutbox().whenComplete(() => drained = true);
    await Future.wait([saving.future, creating.future]);

    var tried = false;
    final waiting = engine
        .untilCreateTried('local:c1')
        .whenComplete(() => tried = true);
    await pumpEventQueue();
    check(tried).isFalse();

    create.complete();
    await waiting;
    check(drained).isFalse();
    check(await db.outboxDao.pendingForChat('local:c1')).isEmpty();

    otherSave.complete();
    await draining;
  });

  test('ends when the create fails, leaving the op for later', () async {
    await seedLocalCreate();
    final engine = engineOf();
    final create = Completer<void>();
    final creating = Completer<void>();
    client
      ..failCreateChats = 1
      ..createChatGate = create.future
      ..onCreateChat = () {
        if (!creating.isCompleted) creating.complete();
      };
    final draining = engine.drainOutbox();
    await creating.future;

    final waiting = engine.untilCreateTried('local:c1');
    create.complete();
    await waiting;

    check((await createOp()).attempts).equals(1);
    await draining;
  });

  test('ends when the device is offline: the create is put off, and the '
      'drain is over', () async {
    final claims = _GateFirstOutboxClaim();
    final original = db;
    db = AppDatabase(NativeDatabase.memory().interceptWith(claims));
    addTearDown(original.close);
    await seedLocalCreate();
    final engine = engineOf(online: false);
    final draining = engine.drainOutbox();
    await claims.claimStarted.future;

    final waiting = engine.untilCreateTried('local:c1');
    claims.releaseClaim.complete();
    await waiting;

    check(client.createChatCalls).equals(0);
    check(await db.outboxDao.pendingForChat('local:c1')).length.equals(1);
    await draining;
  });

  test('waits for a create put off that comes due while the drain is still '
      "held on another chat's save", () async {
    final (engine, draining, otherSave) = await drainHeldOnOtherChat();
    await seedLocalCreate();
    await db.outboxDao.markFailedRetryable(
      (await createOp()).seq,
      error: 'unreachable',
      nextAttemptAt: clock.now + 2,
    );

    var tried = false;
    final waiting = engine
        .untilCreateTried('local:c1')
        .whenComplete(() => tried = true);
    await pumpEventQueue();
    check(tried).isFalse();

    // Due by the time the held save ends: the same drain takes it.
    clock.now += 2;
    otherSave.complete();
    await waiting;
    check(client.createChatCalls).equals(1);
    check(await db.outboxDao.pendingForChat('local:c1')).isEmpty();
    await draining;
  });

  test('goes on waiting when the connection coming back re-arms the '
      'create: it has not been tried', () async {
    final (engine, draining, otherSave) = await drainHeldOnOtherChat();
    await seedLocalCreate();

    var tried = false;
    final waiting = engine
        .untilCreateTried('local:c1')
        .whenComplete(() => tried = true);
    await pumpEventQueue();
    check(tried).isFalse();
    await db.outboxDao.resetBackoffForPending(nowEpochSeconds: clock.now);
    await pumpEventQueue();
    check(tried).isFalse();

    otherSave.complete();
    await Future.wait([waiting, draining]);
  });
}
