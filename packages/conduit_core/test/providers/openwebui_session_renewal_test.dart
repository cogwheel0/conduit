import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:conduit_core/features/channels/providers/channel_members_providers.dart';
import 'package:conduit_core/features/chat/providers/personal_valves_providers.dart';
import 'package:riverpod/misc.dart' show Override, ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';

typedef _Signed = ({String? token, String? userId});

final _signedProvider = NotifierProvider<_SignedIn, _Signed>(_SignedIn.new);

final class _SignedIn extends Notifier<_Signed> {
  @override
  _Signed build() => (token: null, userId: null);

  void set(_Signed next) => state = next;
}

const _server = ServerConfig(
  id: 'server',
  name: 'Server',
  url: 'https://owui.example',
);

ProviderContainer _container({List<Override> overrides = const []}) {
  final workerManager = WorkerManager(worker: const InlineWorkerPort());
  addTearDown(workerManager.dispose);
  final container = ProviderContainer(
    overrides: [
      reviewerModeProvider.overrideWithValue(false),
      workerManagerProvider.overrideWithValue(workerManager),
      activeServerProvider.overrideWith((ref) async => _server),
      isAuthenticatedProvider2.overrideWith(
        (ref) => ref.watch(_signedProvider).token != null,
      ),
      authTokenProvider3.overrideWith(
        (ref) => ref.watch(_signedProvider).token,
      ),
      currentUserProvider2.overrideWith((ref) {
        final id = ref.watch(_signedProvider).userId;
        return id == null
            ? null
            : User(
                id: id,
                username: id,
                email: '$id@example.com',
                role: 'user',
              );
      }),
      ...overrides,
    ],
  );
  addTearDown(container.dispose);
  return container;
}

/// What the auth state manager publishes for a session: the bearer the live
/// client is built with, then the token and user.
void _publish(ProviderContainer container, String token, String userId) {
  container
      .read(apiAuthTokenMirrorProvider.notifier)
      .set(token, account: _server.id);
  container.read(_signedProvider.notifier).set((token: token, userId: userId));
}

void main() {
  setUp(() async {
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
  });
  tearDown(PreferencesStore.debugReset);

  test('a renewed token is the same session: the epoch, the live client and '
      'the sync client stay, and the client sends the new token', () async {
    final container = _container();
    await container.read(activeServerProvider.future);
    _publish(
      container,
      sessionToken(user: 'user-1', session: 'session-a', exp: 1),
      'user-1',
    );
    final epoch = container.read(openWebUiAuthSessionEpochProvider);
    final api = container.read(apiServiceProvider)!;
    final sync = container.read(syncApiClientProvider);

    final renewed = sessionToken(user: 'user-1', session: 'session-a', exp: 2);
    _publish(container, renewed, 'user-1');

    check(container.read(openWebUiAuthSessionEpochProvider)).identicalTo(epoch);
    check(container.read(apiServiceProvider)).identicalTo(api);
    check(container.read(syncApiClientProvider)).identicalTo(sync);
    check(api.authToken).equals(renewed);
  });

  test('a client built while the session in use is another account\'s has '
      'none', () async {
    final container = _container();
    await container.read(activeServerProvider.future);
    final token = sessionToken(user: 'user-2', session: 'session-b');
    final session = container.read(apiAuthTokenMirrorProvider.notifier);
    session.set(token, account: 'other');
    check(container.read(apiServiceProvider)!.authToken).isNull();
    session.set(token, account: _server.id);
    container.invalidate(apiServiceProvider);
    check(container.read(apiServiceProvider)!.authToken).equals(token);
  });

  test('another session, another user, or tokens naming no session start '
      'a new session as before', () async {
    final container = _container();
    await container.read(activeServerProvider.future);
    final steps = <(String, String)>[
      (sessionToken(user: 'user-1', session: 'session-a'), 'user-1'),
      (sessionToken(user: 'user-1', session: 'session-b'), 'user-1'),
      (sessionToken(user: 'user-2', session: 'session-b'), 'user-2'),
      (legacyToken(user: 'user-2', exp: 1), 'user-2'),
      (legacyToken(user: 'user-2', exp: 2), 'user-2'),
    ];
    _publish(container, steps.first.$1, steps.first.$2);
    for (final (token, userId) in steps.skip(1)) {
      final epoch = container.read(openWebUiAuthSessionEpochProvider);
      final api = container.read(apiServiceProvider);
      final sync = container.read(syncApiClientProvider);
      _publish(container, token, userId);
      check(
        container.read(openWebUiAuthSessionEpochProvider),
      ).not((it) => it.identicalTo(epoch));
      check(
        container.read(apiServiceProvider),
      ).not((it) => it.identicalTo(api));
      check(
        container.read(syncApiClientProvider),
      ).not((it) => it.identicalTo(sync));
    }
  });

  test('owners captured before and after a renewal are one key; another '
      'session\'s is another', () async {
    final container = _container();
    await container.read(activeServerProvider.future);
    T read<T>(ProviderListenable<T> provider) => container.read(provider);
    (Object?, Object?) owners() => (
      PersonalValvesOwner.capture(read),
      ChannelMembersOwner.capture(read, 'channel-1'),
    );
    _publish(
      container,
      sessionToken(user: 'user-1', session: 'session-a', exp: 1),
      'user-1',
    );
    final before = owners();

    _publish(
      container,
      sessionToken(user: 'user-1', session: 'session-a', exp: 2),
      'user-1',
    );
    final renewed = owners();
    check(before.$1).isNotNull();
    check(before.$2).isNotNull();
    check(renewed.$1 == before.$1).isTrue();
    check(renewed.$1.hashCode).equals(before.$1.hashCode);
    check(renewed.$2 == before.$2).isTrue();
    check(renewed.$2.hashCode).equals(before.$2.hashCode);

    _publish(
      container,
      sessionToken(user: 'user-1', session: 'session-b'),
      'user-1',
    );
    final another = owners();
    check(another.$1 == before.$1).isFalse();
    check(another.$2 == before.$2).isFalse();
  });

  test('an outbox drain held across a renewal sends its change, and the '
      'engine drains again after', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final server = FakeOpenWebUiServer();
    final clients = <FakeSyncApiClient>[];
    final reachedGate = Completer<void>();
    final gate = Completer<void>();
    final container = _container(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        socketServiceProvider.overrideWithValue(null),
        isOnlineProvider.overrideWith((ref) => true),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
        // A client per live API, as the real one is: the engine rebinds
        // whenever it changes.
        syncApiClientProvider.overrideWith((ref) {
          if (ref.watch(apiServiceProvider) == null) return null;
          final client = FakeSyncApiClient(server);
          clients.add(client);
          return client;
        }),
        outboxDrainGateProvider.overrideWithValue(() {
          if (!reachedGate.isCompleted) reachedGate.complete();
          return gate.future;
        }),
      ],
    );
    await container.read(activeServerProvider.future);
    _publish(
      container,
      sessionToken(user: FakeOpenWebUiServer.userId, session: 'session-a'),
      FakeOpenWebUiServer.userId,
    );
    final rows = ChatBlobMapper.blobToRows(
      chatId: 'local:c1',
      title: 'Draft',
      createdAt: 1,
      updatedAt: 1,
      blob: const <String, dynamic>{'title': 'Draft'},
    );
    await db.chatsDao.insertLocalChatWithCreateOp(
      chat: rows.chat,
      messages: rows.messages,
      blobRows: rows,
      contentHash: 'h1',
    );
    container.listen(syncEngineProvider, (_, _) {});
    final engine = container.read(syncEngineProvider.notifier);
    final draining = engine.drainOutbox();
    await reachedGate.future;

    _publish(
      container,
      sessionToken(
        user: FakeOpenWebUiServer.userId,
        session: 'session-a',
        exp: 2,
      ),
      FakeOpenWebUiServer.userId,
    );
    await pumpEventQueue();
    gate.complete();
    await draining;

    check(clients).length.equals(1);
    check(clients.single.createChatCalls).equals(1);
    check(await db.outboxDao.pendingForChat('local:c1')).isEmpty();
    await engine.drainOutbox();
  });

  test("a note's 404 for one account does not count for another, signed in "
      'throughout', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final server = FakeOpenWebUiServer();
    void seed(String id, int date) => server.seedNote(
      id: id,
      title: 'Tide tables',
      data: const <String, dynamic>{},
      createdAt: 1,
      updatedAt: date,
    );
    seed('today', 6000 * 1000000000);
    var answer = 500;
    final asks = <String>[];
    final container = _container(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        socketServiceProvider.overrideWithValue(null),
        isOnlineProvider.overrideWith((ref) => true),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
        syncApiClientProvider.overrideWith((ref) {
          if (ref.watch(apiServiceProvider) == null) return null;
          final client = _NoteReads(server, asks);
          (answer == 500 ? client.failNoteIds : client.nullNoteIds).add('n');
          return client;
        }),
      ],
    );
    await container.read(activeServerProvider.future);
    void signIn(String userId) => _publish(
      container,
      sessionToken(user: userId, session: 'session-$userId'),
      userId,
    );
    signIn('user-1');
    container.listen(syncEngineProvider, (_, _) {});
    final engine = container.read(syncEngineProvider.notifier);
    await engine.requestPull(reason: 'start');
    seed('n', 1);
    // Queued for the first account, unread for another reason.
    await engine.reconcileNow();
    // The first 404 is the second account's.
    answer = 404;
    signIn('user-2');
    await engine.reconcileNow();

    signIn('user-1');
    asks.clear();
    for (var i = 0; i < 3; i++) {
      await engine.requestPull(reason: 'next $i');
    }
    check(asks.where((id) => id == 'n')).length.equals(2);
  });
}

final class _NoteReads extends FakeSyncApiClient {
  _NoteReads(super.server, this.asks);

  final List<String> asks;

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) {
    asks.add(id);
    return super.getNoteRaw(id);
  }
}
