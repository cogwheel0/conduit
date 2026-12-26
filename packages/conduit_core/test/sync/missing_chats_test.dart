import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/deletion_reconcile.dart';
import 'package:conduit_core/sync/missing_chat_bodies.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../support/chat_app.dart';
import '../support/on_fake_time.dart';

final class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 1_000_000;
}

final class _Client extends ChatSyncClient {
  _Client(super.server);

  final read = <String>[];
  var pages = 0;
  var reading = 0;
  var mostAtOnce = 0;

  /// The chats the server lists and answers for as it does for one it does
  /// not have.
  final gone = <String>{};

  /// No request gets through once this many bodies were read.
  int? offlineAfter;

  /// Runs once, after the server gave the first page.
  Future<void> Function()? whileListLoads;

  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) async {
    pages++;
    final items = await super.getChatListPage(page);
    final hook = whileListLoads;
    whileListLoads = null;
    await hook?.call();
    return items;
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    final request = RequestOptions(path: '/api/v1/chats/$id');
    if (offlineAfter case final after? when read.length >= after) {
      throw DioException.connectionError(
        requestOptions: request,
        reason: 'offline',
      );
    }
    read.add(id);
    mostAtOnce = mostAtOnce > ++reading ? mostAtOnce : reading;
    await Future<void>.delayed(Duration.zero);
    reading--;
    if (gone.contains(id)) {
      throw DioException(
        requestOptions: request,
        response: Response<dynamic>(requestOptions: request, statusCode: 401),
      );
    }
    return super.getChatRaw(id);
  }

  @override
  Future<bool> probeChatExists(String id) async =>
      !gone.contains(id) && await super.probeChatExists(id);
}

Map<String, dynamic> _blob(String title) => {
  'title': title,
  'history': {
    'messages': <String, dynamic>{
      'q': {
        'id': 'q',
        'parentId': null,
        'childrenIds': <String>[],
        'role': 'user',
        'content': 'Of $title',
        'timestamp': 1,
      },
    },
    'currentId': 'q',
  },
};

/// Chats imported into Open WebUI keep their old dates, so none is newer than
/// what this device pulled last.
void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late ConversationLocks locks;

  setUp(() async {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    client = _Client(server);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    locks = ConversationLocks();
    server.seedChat(
      id: 'today',
      blob: _blob('Today'),
      createdAt: 6000,
      updatedAt: 6000,
    );
    await PullSync(client: client, db: db, locks: locks).run();
    client.read.clear();
  });

  void import(
    String id, {
    int updatedAt = 100,
    bool pinned = false,
    bool archived = false,
    String? folderId,
  }) => server.seedChat(
    id: id,
    blob: _blob(id),
    createdAt: 50,
    updatedAt: updatedAt,
    pinned: pinned,
    archived: archived,
    folderId: folderId,
    lastReadAt: 7000,
  );

  Future<ReconcileResult> reconcile([
    ReconcileReason reason = ReconcileReason.manualRefresh,
  ]) => DeletionReconcile(
    client: client,
    db: db,
    locks: locks,
    clock: _Clock(),
  ).run(reason);

  Future<void> readBodies({Set<String>? unreadable}) => readMissingChatBodies(
    client: client,
    pull: PullSync(client: client, db: db, locks: locks),
    db: db,
    goOn: () => true,
    unreadable: unreadable ?? {},
  );

  Future<List<String>> without() async => [
    for (final row in await db.select(db.chats).get())
      if (!row.bodySynced) row.id,
  ]..sort();

  for (final reason in ReconcileReason.values) {
    test('chats imported with old dates are listed by the next full pass, '
        'then read (${reason.name})', () async {
      import('plain');
      import('pinned', pinned: true);
      import('filed', folderId: 'harbour');
      import('archived', archived: true);

      check((await reconcile(reason)).stored).equals(4);
      check(client.read).isEmpty();
      check(await db.chatsDao.getChat('pinned')).isNotNull()
        ..has((it) => it.title, 'title').equals('pinned')
        ..has((it) => it.updatedAt, 'updatedAt').equals(100)
        ..has((it) => it.lastReadAt, 'lastReadAt').equals(7000)
        ..has((it) => it.pinned, 'pinned').isTrue();
      check((await db.chatsDao.getChat('archived'))!.archived).isTrue();

      await readBodies();
      check(await db.messagesDao.getForChat('plain')).length.equals(1);
      check((await db.chatsDao.getChat('pinned'))!.pinned).isTrue();
      check((await db.chatsDao.getChat('filed'))!.folderId).equals('harbour');
      // An archived one is read when it is opened, as after a first sign-in.
      check(await without()).deepEquals(['archived']);

      check((await reconcile()).stored).equals(0);
    });
  }

  test('one deleted here does not come back, whether the server heard of it '
      'or not', () async {
    import('waits');
    import('heard');
    await reconcile();
    await db.chatsDao.tombstoneWithOutbox('waits');
    // The server gave the list, and then took the delete.
    client.whileListLoads = () async {
      server.deleteChat('heard');
      await db.chatsDao.hardDelete('heard');
    };

    check((await reconcile()).stored).equals(0);
    check(await db.chatsDao.getChat('heard')).isNull();
    check((await db.chatsDao.getChat('waits'))!.deleted).isTrue();
    await readBodies();
    check(client.read).isEmpty();
  });

  test('nothing is stored from lists an account-wide change has outdated, and '
      'the pass does not count', () async {
    import('plain');
    client.whileListLoads = () => locks.runBarrier(() async {});

    check((await reconcile(ReconcileReason.background)).ran).isFalse();
    check(await db.chatsDao.getChat('plain')).isNull();
    check((await reconcile(ReconcileReason.background)).stored).equals(1);
  });

  test('a chat newer than the last pull is left to the next one', () async {
    server.seedChat(
      id: 'just made',
      blob: _blob('just made'),
      createdAt: 6500,
      updatedAt: 6500,
    );
    check((await reconcile()).stored).equals(0);
  });

  test('hundreds are stored at once and read four at a time, newest first; a '
      'stop goes on where it was', () async {
    for (var i = 0; i < 300; i++) {
      import('chat-$i', updatedAt: 100 + i);
    }
    client.pages = 0;
    check((await reconcile()).stored).equals(300);
    check(client.pages).equals(6);

    client.offlineAfter = 40;
    await readBodies();
    check(client.read.first).equals('chat-299');
    check(client.read).length.equals(40);
    check(client.mostAtOnce).equals(kPullFetchConcurrency);
    check(await without()).length.equals(260);

    // As after a restart: the pass counts as done for the day.
    check((await reconcile(ReconcileReason.background)).ran).isFalse();
    client.offlineAfter = null;
    await readBodies();
    check(await without()).isEmpty();
    check(client.read.toSet()).length.equals(300);
  });

  test('chats gone since they were listed hold up none, and are asked for '
      'once', () async {
    for (var i = 0; i < 8; i++) {
      import('gone-$i', updatedAt: 200);
      client.gone.add('gone-$i');
    }
    import('plain');
    await reconcile();
    final unreadable = <String>{};
    await readBodies(unreadable: unreadable);
    check(await db.messagesDao.getForChat('plain')).length.equals(1);

    client.read.clear();
    await readBodies(unreadable: unreadable);
    check(client.read).isEmpty();
  });

  group('the engine', () {
    setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
    tearDown(PreferencesStore.debugReset);

    test(
      'reads them after a refresh, which does not wait for it, and after '
      'the next sync where a stop left some',
      () => onFakeTime(() async {
        db = AppDatabase(NativeDatabase.memory());
        final device = AppDatabase(NativeDatabase.memory());
        final app = ChatApp(db, device, client, online: true);
        try {
          await app.engine.requestPull(reason: 'sign-in');
          for (var i = 0; i < 20; i++) {
            import('chat-$i', updatedAt: 100 + i);
          }
          client
            ..read.clear()
            ..offlineAfter = 8;

          await app.engine.reconcileNow();
          check(await db.select(db.chats).get()).length.equals(21);
          await Future<void>.delayed(const Duration(seconds: 1));
          check(client.read).length.equals(8);
          check(await without()).length.equals(12);

          client.offlineAfter = null;
          await app.engine.requestPull(reason: 'next');
          await Future<void>.delayed(const Duration(seconds: 1));
          check(await without()).isEmpty();
        } finally {
          app.container.dispose();
          await db.close();
          await device.close();
        }
      }),
    );
  });
}
