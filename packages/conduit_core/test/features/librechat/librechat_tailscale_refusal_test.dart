/// A LibreChat change refused because inbuilt Tailscale could not carry it
/// (#1860) waits in the outbox like Open WebUI's: no try counted, and sent
/// the moment the refusal lifts, with LibreChat owning the Chats tab.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_sync_engine.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  late bool warnedBefore;
  setUpAll(() {
    warnedBefore = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warnedBefore,
  );

  const server = LibreChatServer(baseUrl: 'https://chat.example.com');
  late FakeLibreChatServer fake;
  late AppDatabase db;
  late LibreChatSyncEngine engine;
  late TailscaleRouter router;

  setUp(() async {
    final now = DateTime.now().toUtc();
    fake = FakeLibreChatServer(clock: () => now)..addUser();
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final auth = LibreChatAuthService(server, adapter: fake);
    addTearDown(auth.close);
    final signedIn = await auth.signIn(
      email: 'dev@example.com',
      password: 'devpassword',
    ) as LibreChatSignedIn;
    router = TailscaleRouter();
    final client = LibreChatHttpClient(
      server: server,
      adapter: _ThroughRouter(router, fake),
      session: LibreChatSessionHandle(
        session: signedIn.session,
        store: InMemoryLibreChatSessionStore(),
        renew: auth.renew,
      ),
    );
    addTearDown(client.close);
    engine = LibreChatSyncEngine(
      db: db,
      api: LibreChatApiService(client),
      backoff: Backoff(jitter: () => 0),
    );
    // Runs before the database closes (teardowns run last first): the
    // release's pull and drain end before their database goes.
    addTearDown(engine.close);
    fake.addConversation('c1', title: 'Old', updatedAt: now);
    await engine.pull();
  });

  /// The app's sync triggers, held as the hosts hold them, with LibreChat
  /// owning the Chats tab.
  ProviderContainer triggers(List<Override> overrides) {
    final container = ProviderContainer(
      overrides: [
        appLifecycleProvider.overrideWithValue(FakeAppLifecycle()),
        isAuthenticatedProvider2.overrideWithValue(false),
        isOnlineProvider.overrideWithValue(true),
        appDatabaseProvider.overrideWithValue(null),
        syncApiClientProvider.overrideWithValue(null),
        libreChatSyncEngineProvider.overrideWithValue(engine),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.libreChat,
        ),
        tailscaleRouterProvider.overrideWithValue(router),
        ...overrides,
      ],
    );
    addTearDown(container.dispose);
    container.listen(syncTriggersProvider, (_, _) {});
    return container;
  }

  /// Renames chat c1 here, and runs the outbox while the route is refused.
  Future<void> renameRefused() async {
    await db.chatsDao.updateEnvelopeWithOutbox(
      'c1',
      title: const Value('Tide tables'),
      enqueue: true,
    );
    await engine.drain();
    final held = (await db.outboxDao.pendingForChat('c1')).single;
    check(held.attempts).equals(0);
    check(fake.conversations['c1']!['title']).equals('Old');
  }

  /// Completes once chat c1's change has left the outbox: sent, and done.
  Future<void> sent() => db
      .select(db.outboxOps)
      .watch()
      .firstWhere((rows) => rows.every((row) => row.chatId != 'c1'));

  test('a rename refused until the node connects counts no try, and goes '
      'the moment it is ready', () async {
    router
      ..setServerOverrides(const [
        (
          url: 'https://chat.example.com',
          routing: ServerTailscaleRouting.always,
        ),
      ])
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
    final ready = NotifierProvider<_Flag, bool>(_Flag.new);
    final container = triggers([
      tailscaleReadyProvider.overrideWith((ref) => ref.watch(ready)),
    ]);
    await renameRefused();

    router.updateState(
      config: const TailscaleConfig(enabled: true),
      status: _connected,
    );
    container.read(ready.notifier).value = true;
    await sent();

    check(fake.conversations['c1']!['title']).equals('Tide tables');
    check(await db.outboxDao.pendingForChat('c1')).isEmpty();
  });

  test('a rename refused while the saved servers were unread goes once they '
      'are read', () async {
    final saved = Completer<List<ServerConfig>>();
    final container = triggers([
      tailscaleReadyProvider.overrideWithValue(false),
      serverConfigsProvider.overrideWith((ref) => saved.future),
      libreChatRegistryProvider.overrideWith(_Registry.new),
      directConnectionProfilesProvider.overrideWith(_Profiles.new),
      hermesConnectionsProvider.overrideWithValue(const []),
    ]);
    container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
    await container.read(libreChatRegistryProvider.future);
    await container.read(directConnectionProfilesProvider.future);
    await renameRefused();

    saved.complete(const []);
    await sent();

    check(fake.conversations['c1']!['title']).equals('Tide tables');
    check(await db.outboxDao.pendingForChat('c1')).isEmpty();
  });
}

const _connected = TailscaleStatus(
  state: TailscaleConnectionState.connected,
  backendState: 'Running',
  proxyPort: 54321,
  proxyUsername: 'u-session',
  proxyPassword: 'p-secret',
);

/// Asks [router] for each request's route first, as dart:io does before it
/// connects: a refusal fails the request there, wrapped as Dio wraps it.
final class _ThroughRouter implements HttpClientAdapter {
  _ThroughRouter(this.router, this.inner);

  final TailscaleRouter router;
  final HttpClientAdapter inner;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    router.findProxyForUri(options.uri);
    return inner.fetch(options, requestStream, cancelFuture);
  }

  @override
  void close({bool force = false}) {}
}

final class _Flag extends Notifier<bool> {
  @override
  bool build() => false;

  set value(bool next) => state = next;
}

final class _Registry extends LibreChatRegistryController {
  @override
  Future<LibreChatRegistry> build() async =>
      const LibreChatRegistry(accounts: <LibreChatAccount>[]);
}

final class _Profiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}
