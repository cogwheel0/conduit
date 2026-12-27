import 'dart:convert';
import 'dart:math';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/daos/missing_chats.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/deletion_reconcile.dart';
import 'package:conduit_core/sync/missing_chat_bodies.dart';
import 'package:conduit_core/sync/more_chats_on_server.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart' show ChatSeemsGone;
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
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

  /// What reading a chat fails with, by its id.
  final failures = <String, Object? Function()>{};

  /// How many turns of the event queue a read takes.
  int Function() turns = () => 1;

  /// Whether the list fails as well.
  var listFails = false;

  /// The page of the list that fails.
  int? failingPage;

  /// A proxy hides what the server says of those.
  var behindProxy = false;

  /// No request gets through once this many bodies were read.
  int? offlineAfter;

  /// Listed by the server, but not to a full pass, which reads the first page
  /// a second time.
  Set<String> leftOutOfPasses = {};
  bool get _inPass => firstPages > 1;
  var firstPages = 0;

  /// Runs once, after the server gave the first page.
  Future<void> Function()? whileListLoads;

  /// Runs as each page is asked for.
  void Function(int page)? onPage;

  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) async {
    pages++;
    if (listFails || page == failingPage) throw StateError('no list');
    if (page == 1) firstPages++;
    onPage?.call(page);
    final items = [
      for (final item in await super.getChatListPage(page))
        if (!_inPass || !leftOutOfPasses.contains(item['id'])) item,
    ];
    final hook = whileListLoads;
    whileListLoads = null;
    await hook?.call();
    return items;
  }

  var noteLists = 0;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getNoteListRaw({int? page}) {
    noteLists++;
    return super.getNoteListRaw(page: page);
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
    for (var left = turns(); left > 0; left--) {
      await Future<void>.delayed(Duration.zero);
    }
    reading--;
    if (failures[id] case final failure?) {
      if (failure() case final error?) throw error;
      return null;
    }
    if (gone.contains(id)) {
      throw DioException(
        requestOptions: request,
        response: Response<dynamic>(requestOptions: request, statusCode: 401),
      );
    }
    return super.getChatRaw(id);
  }

  @override
  Future<bool> probeChatExists(String id) async {
    if (gone.contains(id)) {
      if (behindProxy) throw const ChatSeemsGone();
      return false;
    }
    return super.probeChatExists(id);
  }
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

  Future<void> readBodies({UnreadBodies? unread}) => readMissingChatBodies(
    client: client,
    pull: PullSync(client: client, db: db, locks: locks),
    db: db,
    goOn: () => true,
    unread: unread ?? UnreadBodies(),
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

  for (final behindProxy in [false, true]) {
    test(
      'chats gone since they were listed hold up none, and are asked for '
      'once more, then hourly${behindProxy ? ', behind a proxy too' : ''}',
      () async {
        client.behindProxy = behindProxy;
        for (var i = 0; i < 8; i++) {
          import('gone-$i', updatedAt: 200);
          client.gone.add('gone-$i');
        }
        import('plain');
        await reconcile();
        var now = 0;
        final unread = UnreadBodies(elapsedMs: () => now);
        Future<int> asked() async {
          client.read.clear();
          await readBodies(unread: unread);
          return client.read.length;
        }

        check(await asked()).equals(9);
        check(await db.messagesDao.getForChat('plain')).length.equals(1);
        check(await asked()).equals(8);
        check(await asked()).equals(0);
        now += UnreadBodies.again.inMilliseconds;
        check(await asked()).equals(8);
        check(await asked()).equals(0);
      },
    );
  }

  test(
    "a chat a proxy's 404 hid for a moment is read by the next pass",
    () async {
      import('plain');
      await reconcile();
      final unread = UnreadBodies();
      client.failures['plain'] = () => null;
      await readBodies(unread: unread);
      check(await without()).deepEquals(['plain']);

      client.failures.clear();
      await readBodies(unread: unread);
      check(await without()).isEmpty();
    },
  );

  DioException refused(int? status) {
    final request = RequestOptions(path: '/api/v1/chats/x');
    return DioException(
      requestOptions: request,
      response: status == null
          ? null
          : Response<dynamic>(requestOptions: request, statusCode: status),
    );
  }

  for (final (what, failure) in <(String, Object Function())>[
    ('a refusal', () => refused(403)),
    ('an error of the server', () => refused(500)),
    ('a broken body', () => const FormatException('no chat')),
  ]) {
    test('the newest chats failing with $what hold up no older one', () async {
      for (var i = 0; i < 9; i++) {
        import('bad-$i', updatedAt: 200 + i);
        client.failures['bad-$i'] = failure;
      }
      for (var i = 0; i < 9; i++) {
        import('good-$i', updatedAt: 100 + i);
      }
      await reconcile();
      final unread = UnreadBodies();
      await readBodies(unread: unread);
      check(await without()).deepEquals([for (var i = 0; i < 9; i++) 'bad-$i']);
      // Once more, and then not with every sync.
      for (final asks in [9, 0]) {
        client.read.clear();
        await readBodies(unread: unread);
        check(client.read).length.equals(asks);
      }
    });
  }

  for (final (what, status, listFails) in [
    ('a server that answers nothing else either', 500, true),
    ('a gateway', 502, false),
    ('a limit', 429, false),
    ('no answer', null, false),
  ]) {
    test('four failures in a row from $what end it, and the next pass begins '
        'with others', () async {
      for (var i = 0; i < 40; i++) {
        import('chat-$i', updatedAt: 100 + i);
        client.failures['chat-$i'] = () => refused(status);
      }
      await reconcile();
      client.listFails = listFails;
      final unread = UnreadBodies();
      await readBodies(unread: unread);
      check(client.read.length).isLessThan(2 * kPullFetchConcurrency);

      final first = client.read.toSet();
      client.read.clear();
      await readBodies(unread: unread);
      check(client.read.toSet().intersection(first)).isEmpty();

      client
        ..failures.clear()
        ..listFails = false;
      await readBodies(unread: unread);
      check(await without()).isEmpty();
    });
  }

  test('in whatever order the answers come, every chat that can be read is, '
      'and none is asked for twice', () async {
    final rows = [
      for (var i = 0; i < 40; i++)
        ('chat-$i', i % 3 == 0 ? refused(500) : null),
    ];
    for (final (id, failure) in rows) {
      import(id, updatedAt: 200);
      if (failure != null) client.failures[id] = () => failure;
    }
    await reconcile();
    for (var seed = 0; seed < 30; seed++) {
      final random = Random(seed);
      client
        ..read.clear()
        ..turns = () => 1 + random.nextInt(5);
      await db.customStatement(
        "UPDATE chats SET body_synced = 0, server_updated_at = NULL, "
        "updated_at = 100 + abs(random() % 50) WHERE id <> 'today'",
      );
      await readBodies();
      check(because: 'seed $seed', await without()).deepEquals(
        [
          for (final (id, failure) in rows)
            if (failure != null) id,
        ]..sort(),
      );
      check(client.read.toSet()).length.equals(client.read.length);
    }
  });

  for (final (what, failure, readable) in <(String, Object? Function()?, int)>[
    ('fails for each', () => refused(500), 0),
    ('has none of them', () => null, 0),
    ('answers 401 for each, having none,', null, 0),
    // As many as fail: never several failures in a row.
    ('fails for every other one', () => refused(500), 100),
    ('has every other one', () => null, 100),
    ('is overloaded for every other one', () => refused(503), 100),
  ]) {
    test('a server that lists chats and $what is not asked for all of them '
        'at once', () async {
      for (var i = 0; i < 100; i++) {
        import('chat-$i', updatedAt: 100 + 2 * i);
        failure == null
            ? client.gone.add('chat-$i')
            : client.failures['chat-$i'] = failure;
        if (i < readable) import('good-$i', updatedAt: 101 + 2 * i);
      }
      await reconcile();
      final unread = UnreadBodies();
      final asked = <String>{};
      for (var pass = 0; pass < 5; pass++) {
        client.read.clear();
        await readBodies(unread: unread);
        check(client.read.where((id) => id.startsWith('chat-')).length)
          ..isGreaterOrEqual(kMostUnreadable)
          ..isLessThan(kMostUnreadable + kPullFetchConcurrency);
        asked.addAll(client.read);
      }
      check(asked).length.equals(100 + readable);
      check(await without()).length.equals(100);
    });
  }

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

    test(
      'asks twice for a listed note the server does not have',
      () => onFakeTime(() async {
        db = AppDatabase(NativeDatabase.memory());
        final device = AppDatabase(NativeDatabase.memory());
        final app = ChatApp(db, device, client, online: true);
        try {
          void seedNote(String id, int date) => server.seedNote(
            id: id,
            title: 'Tide tables',
            data: const <String, dynamic>{},
            createdAt: 1,
            updatedAt: date,
          );
          seedNote('today', 6000 * 1000000000);
          await app.engine.requestPull(reason: 'sign-in');
          // Older than what was pulled, as one shared since can be.
          seedNote('note', 1);
          client.noteFetchStarts.clear();
          client.nullNoteIds.add('note');
          await app.engine.reconcileNow();
          for (final reason in ['next', 'after that']) {
            await app.engine.requestPull(reason: reason);
          }
          check(client.noteFetchStarts.where((id) => id == 'note')).length
              .equals(2);
        } finally {
          app.container.dispose();
          await db.close();
          await device.close();
        }
      }),
    );

    /// A signed-in device with 101 chats whose day's pass is done. [body] gets
    /// the app, and what tells how many pages of the list a sync asked for.
    void signedIn(
      Future<void> Function(ChatApp app, Future<int> Function(String) sync)
      body,
    ) => onFakeTime(() async {
      db = AppDatabase(NativeDatabase.memory());
      final device = AppDatabase(NativeDatabase.memory());
      final app = ChatApp(db, device, client, online: true);
      try {
        for (var i = 0; i < 100; i++) {
          server.seedChat(
            id: 'own-$i',
            blob: _blob('own $i'),
            createdAt: 5000 + i,
            updatedAt: 5000 + i,
          );
        }
        await app.engine.requestPull(reason: 'start');
        await body(app, (reason) async {
          client
            ..pages = 0
            ..firstPages = 0;
          await app.engine.requestPull(reason: reason);
          await Future<void>.delayed(const Duration(seconds: 1));
          return client.pages;
        });
      } finally {
        app.container.dispose();
        await db.close();
        await device.close();
      }
    });

    test(
      'one of the newest that is not here brings the full pass at once, '
      'and one the pass leaves out brings no other',
      () => signedIn((app, sync) async {
        check(await sync('periodic')).equals(1);
        import('imported', updatedAt: 5095);
        // The first page, and the whole list.
        check(await sync('periodic')).equals(3);
        check(await without()).isEmpty();
        check(await db.chatsDao.getChat('imported')).isNotNull();
        check(await sync('periodic')).equals(1);

        // Deleted here: the server lists it still as the sync begins.
        await db.chatsDao.tombstoneWithOutbox('imported');
        check(await sync('periodic')).equals(1);

        import('stubborn', updatedAt: 5096);
        client.leftOutOfPasses = {'stubborn'};
        check(await sync('periodic')).equals(3);
        check(await db.chatsDao.getChat('stubborn')).isNull();
        check(await sync('periodic')).equals(1);
      }),
    );

    test(
      'one more page as the app comes back tells of older ones, an hour '
      'apart at the least',
      () => signedIn((app, sync) async {
        Future<void> twoHoursPass() async {
          final last = jsonDecode(
            (await db.syncMetaDao.getValue(kMoreChatsKey))!,
          ) as Map<String, dynamic>;
          await db.syncMetaDao.setValue(
            kMoreChatsKey,
            jsonEncode({...last, 'at': (last['at'] as int) - 7200}),
          );
        }

        for (var i = 0; i < 30; i++) {
          import('old-$i');
        }
        // The start looked already.
        check(await sync('foreground')).equals(1);

        await twoHoursPass();
        check(await sync('periodic')).equals(1);
        // A server whose version is not known yet is looked at once it is.
        client.pagesChatsAsKnown = false;
        check(await sync('foreground')).equals(1);
        client
          ..pagesChatsAsKnown = true
          ..failingPage = 2;
        check(await sync('periodic')).equals(2);
        await twoHoursPass();
        // A pass that gets no further than the last page brings nothing, and
        // the next look, an hour later, starts another.
        client.failingPage = 3;
        check(await sync('foreground')).equals(5);
        check(await db.chatsDao.heldChatIds()).length.equals(101);
        client.failingPage = null;
        check(await sync('foreground')).equals(1);

        await twoHoursPass();
        // The first page, the look, and the whole list. A desktop's list is
        // the only trigger it has.
        check(await sync('chats.list')).equals(5);
        check(await db.chatsDao.heldChatIds()).length.equals(131);

        // Settled, it says nothing of a later import of as many.
        for (var i = 0; i < 30; i++) {
          server.deleteChat('old-$i');
          await db.chatsDao.purgeReconciledChat('old-$i');
          import('later-$i');
        }
        await twoHoursPass();
        check(await sync('foreground')).equals(5);
        check(await db.chatsDao.heldChatIds()).length.equals(131);

        await twoHoursPass();
        check(await sync('foreground')).equals(2);

        // The same difference, once a pass did not settle it.
        import('stubborn');
        client.leftOutOfPasses = {'stubborn'};
        await twoHoursPass();
        check(await sync('foreground')).equals(5);
        await twoHoursPass();
        check(await sync('foreground')).equals(2);

        // Gone since, it says nothing of the next import either.
        server.deleteChat('stubborn');
        await twoHoursPass();
        check(await sync('foreground')).equals(2);
        import('another');
        await twoHoursPass();
        check(await sync('foreground')).equals(5);
        check(await db.chatsDao.getChat('another')).isNotNull();

        await twoHoursPass();
        client.pagesChatsAsKnown = false;
        check(await sync('foreground')).equals(1);
        client.pagesChatsAsKnown = true;
        // The day's pass is due: it looks at everything anyway.
        await db.syncMetaDao.setLastFullReconcileAt(1);
        check(await sync('foreground')).equals(4);
      }),
    );

    test(
      'a full pass that was broken off, or that the session changed over, '
      'does not count, and a look it changed over starts none',
      () => signedIn((app, sync) async {
        Future<void> nextLook() => db.syncMetaDao.setValue(kMoreChatsKey, '{}');
        // Two that no pass lists: one is not here, one is.
        import('stubborn');
        client.leftOutOfPasses = {'stubborn', 'own-5'};
        Future<int> kept() async {
          final last = jsonDecode(
            (await db.syncMetaDao.getValue(kMoreChatsKey))!,
          ) as Map<String, dynamic>;
          return last.length;
        }

        // The page that tells whether the session lives, before anything is
        // removed.
        client.onPage = (page) {
          if (page == 1 && client.firstPages == 3) throw StateError('no list');
        };
        await nextLook();
        // The first page, the look, the whole list, and that page.
        check(await sync('foreground')).equals(5);
        check(await kept()).equals(1);

        // The first page and the look.
        client.onPage = (page) {
          if (page == 2) app.signInAgain();
        };
        await nextLook();
        check(await sync('foreground')).equals(2);

        client.onPage = (page) {
          if (page == 1 && client.firstPages == 2) {
            app.signInAgain();
          }
        };
        await nextLook();
        await sync('foreground');
        check(await kept()).equals(1);

        client.onPage = null;
        await nextLook();
        await sync('foreground');
        check(await kept()).equals(3);
      }),
    );

    for (final (what, attach) in <(String, void Function(ProviderContainer))>[
      (
        'a file waits',
        (container) => container
            .read(attachedFilesProvider.notifier)
            .addRemoteFile(
              FileInfo(
                id: 'f1',
                filename: 'tides.pdf',
                originalFilename: 'tides.pdf',
                size: 3,
                mimeType: 'application/pdf',
                createdAt: DateTime(2026),
                updatedAt: DateTime(2026),
              ),
            ),
      ),
      (
        'a note waits',
        (container) => container
            .read(contextAttachmentsProvider.notifier)
            .addNote(noteId: 'n1', displayName: 'Tides'),
      ),
    ]) {
      test(
        'a chat that only seems gone stays while $what in its message box',
        () => signedIn((app, sync) async {
          server.deleteChat('own-3');
          client
            ..gone.add('own-3')
            ..behindProxy = true;
          final chats = app.container.read(activeConversationProvider.notifier);
          final chat = withChatStorageProvenance(
            Conversation(
              id: 'own-3',
              title: 'own 3',
              createdAt: DateTime(2026),
              updatedAt: DateTime(2026),
            ),
            ChatStorageKind.openWebUi,
          );
          chats.set(chat);
          attach(app.container);
          chats.set(null);
          // The composer shows both.
          app.container
            ..read(attachedFilesProvider)
            ..read(contextAttachmentsProvider);

          await app.engine.reconcileNow();
          check(await db.chatsDao.getChat('own-3')).isNotNull();

          app.container
              .read(draftBoxesProvider)
              .forget(conversationScopedId(chat));
          await app.engine.reconcileNow();
          check(await db.chatsDao.getChat('own-3')).isNull();
        }),
      );
    }

    test(
      'a note deleted here as the sync begins is none that this device lacks',
      () => signedIn((app, sync) async {
        server.seedNote(id: 'own', title: 'Own', createdAt: 1, updatedAt: 9);
        await sync('periodic');
        final lists = client.noteLists;
        await sync('periodic');
        final usual = client.noteLists - lists;

        await db.notesDao.tombstoneWithOutbox('own');
        await sync('periodic');
        check(await db.notesDao.getNote('own')).isNull();
        check(client.noteLists - lists).equals(usual * 2);
      }),
    );

    test(
      'an old note shared since brings the notes\' full pass at once, and '
      'one that cannot be read brings no other',
      () => signedIn((app, sync) async {
        const day = 86400 * 1000000000;
        server.seedNote(
          id: 'own',
          title: 'Own',
          createdAt: 1,
          updatedAt: day * 9,
        );
        await sync('periodic');
        server
          ..seedNote(
            id: 'shared',
            title: 'Tides',
            createdAt: 1,
            updatedAt: day * 2,
          )
          ..seedNote(id: 'gone', title: 'Gone', createdAt: 1, updatedAt: day);
        client.nullNoteIds.add('gone');
        await sync('periodic');
        check((await db.notesDao.getNote('shared'))!.title).equals('Tides');

        int asked() =>
            client.noteFetchStarts.where((id) => id == 'gone').length;
        check(asked()).equals(1);
        // Once more alone, as after any full pass; another pass would ask again.
        await sync('periodic');
        check(asked()).equals(2);
        await sync('periodic');
        check(asked()).equals(2);
      }),
    );
  });
}
