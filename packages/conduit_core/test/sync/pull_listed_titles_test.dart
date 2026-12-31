import 'dart:io' show Directory;

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show QueryExecutor, Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

/// Runs [whileListed] once the chat list has been read on the server, before it
/// arrives.
final class _Client extends FakeSyncApiClient {
  _Client(super.server);

  Future<void> Function()? whileListed;

  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) async {
    final items = await super.getChatListPage(page);
    final meanwhile = whileListed;
    whileListed = null;
    await meanwhile?.call();
    return items;
  }
}

final class _InMemory implements DatabaseOpenerPort {
  @override
  QueryExecutor open(String serverId) => NativeDatabase.memory();

  @override
  Future<Directory> databaseDirectory() async => Directory.systemTemp;
}

/// Chat `c1` as its page opened it.
final _open = withChatStorageProvenance(
  Conversation(
    id: 'c1',
    title: 'When is low tide at the',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  ChatStorageKind.openWebUi,
);

typedef _Rig = ({
  ProviderContainer app,
  AppDatabase db,
  _Client client,
  SyncEngine sync,
  void Function(String id, String title, int at) seed,
});

/// Runs [body] with `c1` stored, listed and open, and one chat newer than it, so
/// that the pull has long been past the first one's date.
void _withOpenChat(Future<void> Function(_Rig rig) body) =>
    onFakeTime(() async {
      final db = AppDatabase(NativeDatabase.memory());
      final server = FakeOpenWebUiServer(nowEpochSeconds: () => 2000);
      void seed(String id, String title, int at) => server.seedChat(
        id: id,
        blob: {'title': title},
        createdAt: 100,
        updatedAt: at,
      );
      seed('c1', _open.title, 100);
      seed('c2', 'Herons', 1000);
      final client = _Client(server);
      final app = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          socketServiceProvider.overrideWithValue(null),
          syncApiClientProvider.overrideWithValue(client),
          databaseOpenerProvider.overrideWithValue(_InMemory()),
          isOnlineProvider.overrideWith((ref) => true),
          legacyConversationCachePurgerProvider.overrideWith(
            (ref) => () async {},
          ),
        ],
      );
      app
        ..listen(syncEngineProvider, (_, _) {})
        ..listen(conversationsProvider, (_, _) {})
        ..listen(chatMessagesProvider, (_, _) {});
      try {
        final sync = app.read(syncEngineProvider.notifier);
        await sync.requestPull(reason: 'test');
        app.read(activeConversationProvider.notifier).set(_open);
        await Future<void>.delayed(Duration.zero);
        check((await db.chatsDao.getChat('c1'))!.title).equals(_open.title);
        await body((app: app, db: db, client: client, sync: sync, seed: seed));
      } finally {
        app.dispose();
        await Future<void>.delayed(Duration.zero);
        await db.close();
      }
    });

/// The server names a chat without moving its date. Where the event that says so
/// was lost, the next list has the name.
void main() {
  Future<void> rename(AppDatabase db, ConversationLocks locks) =>
      locks.runExclusive(
        'c1',
        () => db.chatsDao.updateEnvelopeWithOutbox(
          'c1',
          title: const Value('My tides'),
          updatedAt: const Value(100),
          enqueue: true,
        ),
      );

  for (final (what, listed, before, meanwhile, name)
      in <
        (
          String,
          String,
          Future<void> Function(AppDatabase, ConversationLocks)?,
          Future<void> Function(AppDatabase, ConversationLocks)?,
          String,
        )
      >[
        ('has the name listed', 'Tides', null, null, 'Tides'),
        (
          'keeps its name while the server has given it none',
          'New Chat',
          null,
          null,
          'When is low tide at the',
        ),
        ('keeps a name given here', 'Tides', rename, null, 'My tides'),
        (
          'keeps a name given here while the list was read',
          'Tides',
          null,
          rename,
          'My tides',
        ),
        (
          'keeps a name the server took from here while the list was read',
          'Tides',
          null,
          (db, locks) => locks.runExclusive('c1', () async {
            await db.chatsDao.updateServerGeneratedTitle(
              'c1',
              'My tides',
              renamedHere: true,
            );
            db.chatsDao.noteTitleWritten('c1', 'My tides');
          }),
          'My tides',
        ),
        (
          'keeps its name where that was confirmed here while the list was '
              'read',
          'Tides',
          null,
          (db, locks) => locks.runExclusive('c1', () async {
            await db.chatsDao.updateServerGeneratedTitle(
              'c1',
              'When is low tide at the',
              renamedHere: true,
            );
            db.chatsDao.noteTitleWritten('c1', 'When is low tide at the');
          }),
          'When is low tide at the',
        ),
        (
          'keeps the name an event told while an older list was read',
          'Tid',
          null,
          (db, locks) => locks.runExclusive(
            'c1',
            () => db.chatsDao.updateServerGeneratedTitle('c1', 'Tides'),
          ),
          'Tides',
        ),
      ]) {
    test(
      'a chat listed under another title with the same date $what, on its page '
      'too',
      () => _withOpenChat((rig) async {
        final (:app, :db, :client, :sync, :seed) = rig;
        final locks = app.read(chatLocksProvider);
        await before?.call(db, locks);
        seed('c1', listed, 100);
        if (meanwhile != null) client.whileListed = () => meanwhile(db, locks);
        await sync.requestPull(reason: 'test');
        await Future<void>.delayed(Duration.zero);

        final row = (await db.chatsDao.getChat('c1'))!;
        check(row.title).equals(name);
        check(row.updatedAt).equals(100);
        check(app.read(activeConversationProvider)!.title).equals(name);
      }),
    );
  }

  // The page has the chat's name whoever stored it.
  for (final (who, at, store) in <(String, int, Future<void> Function(_Rig))>[
    ('the chat\'s own copy, before the list', 100, (rig) async {
      await rig.sync.pullChatNow('c1');
    }),
    ('the list', 100, (_) async {}),
    ('a rename on another device', 1500, (_) async {}),
    ('the full comparison with the server', 100, (rig) async {
      await rig.sync.reconcileNow();
    }),
  ]) {
    test('the open chat has the name that $who brought, and nothing else of '
        'it changes', () => _withOpenChat((rig) async {
      final page = rig.app.read(activeConversationProvider)!;
      rig.seed('c1', 'Tides', at);
      await store(rig);
      await rig.sync.requestPull(reason: 'test');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      check(rig.app.read(activeConversationProvider))
          .equals(page.copyWith(title: 'Tides'));
      check(
        rig.app
            .read(conversationsProvider)
            .requireValue
            .firstWhere((chat) => chat.id == 'c1')
            .title,
      ).equals('Tides');
    }));
  }
}
