import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/chat_list_failed.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

/// The chats listed, as a test says they are.
class _Listed extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];

  void add(String id) => state = AsyncData([
    ...?state.value,
    Conversation(
      id: id,
      title: id,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    ),
  ]);
}

/// Fails every statement while [broken].
class _Breaks extends QueryInterceptor {
  bool broken = false;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (broken) throw StateError('unreadable');
    return executor.runSelect(statement, args);
  }
}

void main() {
  test('a list that could not be read is known though single chats were '
      'missed too, until any pull has read it, and so is one none of whose '
      'chats ever came', () => onFakeTime(() async {
    final store = _Breaks();
    final db = AppDatabase(NativeDatabase.memory().interceptWith(store));
    final server = FakeOpenWebUiServer(nowEpochSeconds: () => 200)
      ..seedChat(
        id: 'c1',
        blob: {'title': 'Herons'},
        createdAt: 1,
        updatedAt: 99,
      );
    final client = FakeSyncApiClient(server);
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        syncApiClientProvider.overrideWith((ref) => client),
        isOnlineProvider.overrideWith((ref) => true),
        conversationsProvider.overrideWith(_Listed.new),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
      ],
    );
    container
      ..listen(syncEngineProvider, (_, _) {})
      ..listen(chatListFailedProvider, (_, _) {});
    try {
      await container.read(conversationsProvider.future);
      Future<(int?, bool)> pull(String reason) async {
        final result = await container
            .read(syncEngineProvider.notifier)
            .requestPull(reason: reason);
        await pumpEventQueue();
        return (result?.failedFetches, container.read(chatListFailedProvider));
      }

      // No pull has ended.
      check(container.read(chatListFailedProvider)).isFalse();
      store.broken = true;
      check(await pull('chats.list')).equals((null, true));
      store.broken = false;

      // The active list read, then the server gone.
      client
        ..failArchivedListPages.add(1)
        ..failChatIds.add('c1');
      check(await pull('chats.list')).equals((1, true));

      client.failArchivedListPages.clear();
      check(await pull('chats.list')).equals((1, true));
      (container.read(conversationsProvider.notifier) as _Listed).add('c2');
      check(container.read(chatListFailedProvider)).isFalse();
      check(await pull('chats.list')).equals((1, false));

      client.failChatListPages.add(1);
      check(await pull('chats.list')).equals((0, true));
      client
        ..failChatListPages.clear()
        ..failChatIds.clear();
      check(await pull('notes-refresh')).equals((0, false));
    } finally {
      container.dispose();
      await Future<void>.delayed(Duration.zero);
      await db.close();
    }
  }));
}
