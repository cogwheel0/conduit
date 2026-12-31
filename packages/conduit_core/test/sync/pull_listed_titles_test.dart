import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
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

final class _Open extends ActiveConversationNotifier {
  @override
  Conversation? build() => Conversation(
    id: 'c1',
    title: 'When is low tide at the',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  );
}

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
      () => onFakeTime(() async {
        final db = AppDatabase(NativeDatabase.memory());
        final server = FakeOpenWebUiServer(nowEpochSeconds: () => 2000);
        void seed(String id, String title, int at) => server.seedChat(
          id: id,
          blob: {'title': title},
          createdAt: at,
          updatedAt: at,
        );
        seed('c1', 'When is low tide at the', 100);
        // Newer, so that the pull has long been past the first one's date.
        seed('c2', 'Herons', 1000);
        final client = _Client(server);
        final container = ProviderContainer(
          overrides: [
            ...openWebUiStorageOpenOverrides(database: db),
            isAuthenticatedProvider2.overrideWithValue(true),
            reviewerModeProvider.overrideWithValue(false),
            socketServiceProvider.overrideWithValue(null),
            syncApiClientProvider.overrideWithValue(client),
            isOnlineProvider.overrideWith((ref) => true),
            activeConversationProvider.overrideWith(_Open.new),
            legacyConversationCachePurgerProvider.overrideWith(
              (ref) => () async {},
            ),
          ],
        );
        container
          ..listen(syncEngineProvider, (_, _) {})
          ..listen(conversationsProvider, (_, _) {});
        try {
          final sync = container.read(syncEngineProvider.notifier);
          final locks = container.read(chatLocksProvider);
          await sync.requestPull(reason: 'test');
          check((await db.chatsDao.getChat('c1'))!.title)
              .equals('When is low tide at the');
          await before?.call(db, locks);
          seed('c1', listed, 100);
          if (meanwhile != null) {
            client.whileListed = () => meanwhile(db, locks);
          }
          await sync.requestPull(reason: 'test');
          await Future<void>.delayed(Duration.zero);

          final row = (await db.chatsDao.getChat('c1'))!;
          check(row.title).equals(name);
          check(row.updatedAt).equals(100);
          final taken = name == listed;
          check(container.read(activeConversationProvider)!.title)
              .equals(taken ? name : 'When is low tide at the');
        } finally {
          container.dispose();
          await Future<void>.delayed(Duration.zero);
          await db.close();
        }
      }),
    );
  }
}
