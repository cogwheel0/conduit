import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_sync_engine.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/chat_list_known.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

/// The list as a test says it is.
class _List extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];
}

final _database = NotifierProvider<_Set<AppDatabase?>, AppDatabase?>(
  () => _Set(null),
);
final _session =
    NotifierProvider<_Set<AuthNavigationState>, AuthNavigationState>(
      () => _Set(AuthNavigationState.loading),
    );

class _Set<T> extends Notifier<T> {
  _Set(this.first);

  final T first;

  @override
  T build() => first;

  void to(T value) => state = value;
}

void main() {
  test(
    'a new account with no chats is empty once its first pull has ended, '
    'and not where that failed',
    () => onFakeTime(() async {
      final db = AppDatabase(NativeDatabase.memory());
      final client = FakeSyncApiClient(
        FakeOpenWebUiServer(nowEpochSeconds: () => 200),
      )..failChatListPages.add(1);
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          primaryAuthNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          currentUserProvider2.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          syncApiClientProvider.overrideWith((ref) => client),
          isOnlineProvider.overrideWith((ref) => true),
          conversationsProvider.overrideWith(_List.new),
          legacyConversationCachePurgerProvider.overrideWith(
            (ref) => () async {},
          ),
        ],
      );
      container
        ..listen(syncEngineProvider, (_, _) {})
        ..listen(emptyChatListIsKnownProvider, (_, _) {});
      try {
        Future<bool> pulled() async {
          await container
              .read(syncEngineProvider.notifier)
              .requestPull(reason: 'chats.list');
          await pumpEventQueue();
          return container.read(emptyChatListIsKnownProvider);
        }

        await pumpEventQueue();
        check(container.read(emptyChatListIsKnownProvider)).isFalse();
        check(await pulled()).isFalse();
        client.failChatListPages.clear();
        check(await pulled()).isTrue();
      } finally {
        container.dispose();
        await Future<void>.delayed(Duration.zero);
        await db.close();
      }
    }),
  );

  for (final kind in PrimaryAccountKind.values) {
    test('through a switch to ${kind.name}, an empty list says nothing until '
        'the next account\'s is there', () async {
      final db = AppDatabase(NativeDatabase.memory());
      final unread = AppDatabase(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [
          primaryAccountKindProvider.overrideWithValue(kind),
          primaryAuthNavigationStateProvider.overrideWith(
            (ref) => ref.watch(_session),
          ),
          appDatabaseProvider.overrideWith(
            (ref) => kind == PrimaryAccountKind.openWebUi
                ? ref.watch(_database)
                : null,
          ),
          libreChatDatabaseProvider.overrideWith(
            (ref) => kind == PrimaryAccountKind.libreChat
                ? ref.watch(_database)
                : null,
          ),
          conversationsProvider.overrideWith(_List.new),
        ],
      )..listen(emptyChatListIsKnownProvider, (_, _) {});
      addTearDown(() async {
        container.dispose();
        await db.close();
        await unread.close();
      });
      final lists = switch (kind) {
        PrimaryAccountKind.openWebUi => ['pull_watermark'],
        PrimaryAccountKind.libreChat => [
          LibreChatSyncEngine.watermarkKey,
          LibreChatSyncEngine.archivedWatermarkKey,
        ],
      };

      /// Once the rows are there, and what is kept in [looked] was looked up.
      Future<bool> known({AppDatabase? looked}) async {
        container.read(emptyChatListIsKnownProvider);
        await container.read(conversationsProvider.future);
        await looked?.syncMetaDao.watchHasAll({...lists}).first;
        return container.read(emptyChatListIsKnownProvider);
      }

      Future<void> becomesKnown() {
        final done = Completer<void>();
        container.listen(emptyChatListIsKnownProvider, (_, known) {
          if (known && !done.isCompleted) done.complete();
        }, fireImmediately: true);
        return done.future;
      }

      check(because: 'its session is read', await known()).isFalse();
      container.read(_session.notifier).to(AuthNavigationState.authenticated);
      check(because: 'its database is not open', await known()).isFalse();
      // Of LibreChat's two, the archive was never read.
      for (final list in lists.take(lists.length - 1)) {
        await db.syncMetaDao.setValue(list, '0');
      }
      container.read(_database.notifier).to(db);
      check(
        because: 'its whole list was never read',
        await known(looked: db),
      ).isFalse();
      await db.syncMetaDao.setValue(lists.last, '0');
      await becomesKnown();

      container.read(_database.notifier).to(unread);
      check(
        because: 'another account, straight from this one',
        container.read(accountChatListReadProvider),
      ).isFalse();
      check(await known(looked: unread)).isFalse();
      container.read(_database.notifier).to(db);
      await becomesKnown();

      // The rows of the last account while the next one's are read.
      container.invalidate(conversationsProvider);
      check(container.read(emptyChatListIsKnownProvider)).isFalse();
      check(await known()).isTrue();

      container.read(_database.notifier).to(null);
      check(because: 'the account is left', await known()).isFalse();
      final access = container.read(openWebUiDatabaseAccessProvider.notifier)
        ..beginPurge();
      container.read(_session.notifier).to(AuthNavigationState.needsLogin);
      check(because: 'its chats are deleted', await known()).isFalse();
      access.close();
      check(because: 'nobody is signed in', await known()).isTrue();
    });
  }
}
