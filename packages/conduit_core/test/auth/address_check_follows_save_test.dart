import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/services/saved_servers_always_marker.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _lab = 'http://ai.internal.lan:3000';

final class _LibreChat extends LibreChatRegistryController {
  _LibreChat(this.registry);
  final LibreChatRegistry registry;
  @override
  Future<LibreChatRegistry> build() async => registry;
}

final class _Direct extends DirectConnectionProfilesController {
  _Direct(this.saved);
  final Future<List<DirectConnectionProfile>> saved;
  @override
  Future<List<DirectConnectionProfile>> build() => saved;
}

/// Every connection the app opens: noted, and answered by [server] whatever
/// host it names.
final class _Dials extends HttpOverrides {
  _Dials(this.server);
  final HttpServer server;
  final List<String> dialed = [];

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) {
          dialed.add('${uri.host}:${uri.port}');
          return Socket.startConnect(server.address, server.port);
        };
}

void main() {
  late Directory folder;
  late WorkerManager workers;
  late InMemorySecureKeyValueStore secure;
  late OptimizedStorageService storage;
  late _Dials dials;
  late List<String> asked;
  late Set<String?> cookies;
  Future<void> Function()? onHealth;

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('check-follows-save');
    Hive.init(folder.path);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    SavedServersAlwaysMarker.debugReset();
    workers = WorkerManager(maxConcurrentTasks: 1);
    storage = OptimizedStorageService(
      secureStorage: secure = InMemorySecureKeyValueStore(),
      boxes: HiveBoxes(
        preferences: await Hive.openBox<dynamic>(HiveBoxNames.preferences),
        caches: await Hive.openBox<dynamic>(HiveBoxNames.caches),
        attachmentQueue: await Hive.openBox<dynamic>(
          HiveBoxNames.attachmentQueue,
        ),
        metadata: await Hive.openBox<dynamic>(HiveBoxNames.metadata),
      ),
      workerManager: workers,
    );
    // A server set to Always, while Tailscale is off.
    await storage.saveServerConfigs([
      const ServerConfig(
        id: 'wren',
        name: 'Lab',
        url: _lab,
        tailscaleRouting: ServerTailscaleRouting.always,
      ),
    ]);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    asked = [];
    cookies = {};
    onHealth = null;
    server.listen((request) async {
      asked.add(request.uri.path);
      cookies.add(request.headers.value(HttpHeaders.cookieHeader));
      if (request.uri.path == '/health') await onHealth?.call();
      request.response
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode(
            request.uri.path == '/api/config'
                ? {
                    'status': true,
                    'name': 'Lab',
                    'version': '0.14.2',
                    'default_locale': 'en-US',
                    'default_models': '',
                    'features': <String, dynamic>{'auth': true},
                  }
                : {'status': true},
          ),
        )
        ..close();
    });
    dials = _Dials(server);
    TailscaleRouter.instance.updateState(
      config: const TailscaleConfig(),
      status: const TailscaleStatus(),
    );
    addTearDown(() async {
      TailscaleRouter.instance.reset();
      workers.dispose();
      await server.close(force: true);
      await Hive.close();
      PreferencesStore.debugReset();
      await folder.delete(recursive: true);
    });
  });

  Future<ProviderContainer> run({
    LibreChatRegistry? libreChat,
    Future<List<DirectConnectionProfile>>? direct,
    List<HermesConnectionProfile> hermes = const [],
  }) async {
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        libreChatRegistryProvider.overrideWith(
          () => _LibreChat(libreChat ?? const LibreChatRegistry(accounts: [])),
        ),
        directConnectionProfilesProvider.overrideWith(
          () => _Direct(direct ?? Future.value(const [])),
        ),
        hermesConnectionsProvider.overrideWithValue(hermes),
      ],
    );
    addTearDown(container.dispose);
    container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
    await container.read(serverConfigsProvider.future);
    await container.read(openWebUiSavedAddressesProvider.future);
    await container.read(libreChatRegistryProvider.future);
    if (direct == null) {
      await container.read(directConnectionProfilesProvider.future);
    }
    container.read(tailscaleServerOverridesSyncProvider);
    return container;
  }

  Future<OpenWebUiServer> lab() async =>
      (await storage.getOpenWebUiRegistryStrict()).servers.firstWhere(
        (server) => server.endpoints.first.url == _lab,
      );

  /// Checks the lab's address with [routing], typed as [url].
  Future<ServerAddressCheck> checkAs(
    ProviderContainer container,
    ServerTailscaleRouting routing, {
    String url = _lab,
  }) async {
    final server = await lab();
    return _dialing(
      dials,
      () => checkServerAddressDraft(
        container,
        serverId: server.id,
        endpointId: server.endpoints.first.id,
        draft: ServerAddressDraft(url: url, tailscaleRouting: routing),
      ),
    );
  }

  void refused(ServerAddressCheck found) {
    check(found)
        .isA<ServerAddressUnusable>()
        .has((it) => it.failure, 'failure')
        .equals(
          const ServerAddressProblemFailure(
            ServerAddressProblem.tailscaleAlwaysNotConnected,
          ),
        );
    check(dials.dialed).isEmpty();
  }

  for (final held in ['wren', 'finch']) {
    test('the check of an address goes ${held == 'wren' ? 'without' : 'with'} '
        'the cookie an account not in use keeps there, while a sign-out of '
        '$held is unfinished', () async {
      await storage.saveServerConfigs([
        const ServerConfig(
          id: 'wren',
          name: 'Lab',
          url: _lab,
          customHeaders: {'Cookie': 'proxy=wren'},
        ),
        const ServerConfig(
          id: 'finch',
          name: 'Home',
          url: 'http://home.internal.lan',
        ),
      ]);
      await storage.setActiveServerId('finch');
      final container = await run();
      await container
          .read(incompleteLogoutFenceProvider.notifier)
          .mark(accounts: {held});

      check(await checkAs(container, ServerTailscaleRouting.auto))
          .isA<ServerAddressAnswered>();

      check(cookies).deepEquals({held == 'wren' ? null : 'proxy=wren'});
    });
  }

  /// Another connection saved for the lab's host and port as Always.
  final others = <String, Future<ProviderContainer> Function()>{
    'another Open WebUI server': () async {
      await storage.saveServerConfigs([
        ...await storage.getServerConfigsStrict(),
        const ServerConfig(
          id: 'finch',
          name: 'Lab, by path',
          url: '$_lab/second',
          tailscaleRouting: ServerTailscaleRouting.always,
        ),
      ]);
      return run();
    },
    'another address of the same server, not in use': () async {
      await storage.editServerEndpoints(
        (await lab()).id,
        (saved) => [
          ...saved,
          OpenWebUiEndpoint(
            id: 'spare',
            url: '$_lab/spare',
            tailscaleRouting: ServerTailscaleRouting.always,
          ),
        ],
      );
      return run();
    },
    'a LibreChat account': () => run(
      libreChat: LibreChatRegistry(
        accounts: const [
          LibreChatAccount(
            id: 'reef',
            userId: 'u1',
            server: LibreChatServer(
              baseUrl: _lab,
              tailscaleRouting: ServerTailscaleRouting.always,
            ),
          ),
        ],
      ),
    ),
    'a LibreChat account that could only be read in part': () => run(
      libreChat: SavedServersAlwaysMarker.markReadInPart(
        LibreChatRegistry(accounts: List.of(const <LibreChatAccount>[])),
        alwaysUrls: [_lab],
      ),
    ),
    'a Direct connection': () =>
        run(
          direct: Future.value([
            DirectConnectionProfile(
              id: 'tide',
              name: 'Tide',
              adapterKey: 'openai-compatible',
              baseUrl: '$_lab/v1',
              tailscaleRouting: ServerTailscaleRouting.always,
            ),
          ]),
        ).then((container) async {
          await container.read(directConnectionProfilesProvider.future);
          container.read(tailscaleServerOverridesSyncProvider);
          return container;
        }),
    'a Hermes connection': () => run(
      hermes: [
        HermesConnectionProfile(
          id: 'shed',
          name: 'Shed',
          documentTrustPrincipalId: 'shed',
          baseUrl: _lab,
          tailscaleRouting: ServerTailscaleRouting.always,
        ),
      ],
    ),
  };
  for (final MapEntry(key: name, value: launch) in others.entries) {
    test('Always to Automatic is refused, with nothing dialled, while $name '
        'keeps the address at Always', () async {
      final container = await launch();

      refused(await checkAs(container, ServerTailscaleRouting.auto));
      // Typed without a scheme, its first probe is refused too.
      refused(
        await checkAs(
          container,
          ServerTailscaleRouting.auto,
          url: 'ai.internal.lan:3000',
        ),
      );
    });
  }

  test('Always to Automatic is refused while a list that may hold a server '
      'set to Always is unread', () async {
    await PreferencesStore.instance.setBool(
      SavedServersAlwaysMarker.keyOf(SavedServerList.direct),
      true,
    );
    final unread = Completer<List<DirectConnectionProfile>>();
    final container = await run(direct: unread.future);
    TailscaleRouter.instance.stopWaitingForServers();
    TailscaleRouter.instance.setServerOverrides(const [
      (url: _lab, routing: ServerTailscaleRouting.always),
    ], heldBack: true);

    final server = await lab();
    final route = addressCheckRoute(
      container,
      _lab,
      serverId: server.id,
      endpointId: server.endpoints.first.id,
      editedFrom: server.endpoints.first,
      routing: ServerTailscaleRouting.auto,
    );

    check(route.routerFor!().decide(Uri.parse('$_lab/health'), waited: true))
        .isA<TailscaleRefusedRoute>();
  });

  // Its save keeps the Always another editor stored meanwhile.
  test('an edit that leaves the routing alone is checked, and saved, as the '
      'address is stored now', () async {
    // The account is not the one in use: its kept session proves the address.
    await storage.saveServerConfigs([
      ...await storage.getServerConfigsStrict(),
      const ServerConfig(id: 'finch', name: 'Reef', url: 'http://reef.lan'),
    ]);
    await storage.setActiveServerId('finch');
    await SecureCredentialStorage(instance: secure)
        .saveServerToken('wren', 'kept-session-of-wren');
    await storage.bindAccountUser('wren', 'user-wren');
    final container = await run();
    final server = await lab();
    final now = server.endpoints.first;
    for (final opened in [
      ServerTailscaleRouting.auto,
      ServerTailscaleRouting.never,
    ]) {
      final from = OpenWebUiEndpoint(
        id: now.id,
        url: now.url,
        tailscaleRouting: opened,
      );
      Future<ServerAddressCheck> checkAt(String url) => _dialing(
        dials,
        () => checkServerAddressDraft(
          container,
          serverId: server.id,
          endpointId: now.id,
          draft: ServerAddressDraft.of(from)
            ..url = url
            ..headers['X-Lab'] = 'one',
        ),
      );

      refused(await checkAt(_lab));
      refused(await checkAt('ai.internal.lan:3000'));

      // The account's proof before the save, too.
      final saved = await _dialing(
        dials,
        () => saveVerifiedServerAddress(
          container,
          serverId: server.id,
          endpointId: now.id,
          addedEndpointId: 'unused',
          label: '',
          verified: ServerConfig(
            id: 'draft',
            name: 'Lab',
            url: _lab,
            customHeaders: const {'X-Lab': 'one'},
            tailscaleRouting: opened,
          ),
          editedFrom: from,
          sessionRevision: storage.sessionRevocationRevision,
          confirmSendingSession: (_) async => true,
          confirmChangingInUse: () async => true,
          stillWanted: () => true,
        ),
      );
      check(saved).isA<ServerAddressNotSaved>();
      check(dials.dialed).isEmpty();

      // Moved to another port it takes the edit's own.
      check(await checkAt('http://ai.internal.lan:4000'))
          .isA<ServerAddressAnswered>();
      dials.dialed.clear();
    }
  });

  /// Another editor saves the lab's address as [routing], at [url].
  Future<void> savedElsewhere(
    ProviderContainer container,
    ServerTailscaleRouting routing, {
    String url = _lab,
  }) async {
    final server = await lab();
    await storage.editServerEndpoints(
      server.id,
      (saved) => [
        for (final address in saved)
          OpenWebUiEndpoint(
            id: address.id,
            url: url,
            tailscaleRouting: routing,
          ),
      ],
    );
    container.invalidate(openWebUiSavedAddressesProvider);
    await container.read(openWebUiSavedAddressesProvider.future);
    container.read(tailscaleServerOverridesSyncProvider);
  }

  test('a check under way goes no further once another editor saves the '
      'address as Always', () async {
    final container = await run();
    await savedElsewhere(container, ServerTailscaleRouting.auto);
    final server = await lab();
    onHealth = () => savedElsewhere(container, ServerTailscaleRouting.always);

    final found = await _dialing(
      dials,
      () => checkServerAddressDraft(
        container,
        serverId: server.id,
        endpointId: server.endpoints.first.id,
        draft: ServerAddressDraft.of(server.endpoints.first)
          ..headers['X-Lab'] = 'one',
      ),
    );

    check(asked).deepEquals(['/health']);
    dials.dialed.clear();
    refused(found);
  });

  // What the refusal tells the user to choose, already chosen.
  test('an address saved as Direct only is checked directly while a list that '
      'may hold a server set to Always is unread, for as long as it is saved '
      'so', () async {
    await PreferencesStore.instance.setBool(
      SavedServersAlwaysMarker.keyOf(SavedServerList.direct),
      true,
    );
    final unread = Completer<List<DirectConnectionProfile>>();
    final container = await run(direct: unread.future);
    TailscaleRouter.instance.stopWaitingForServers();
    await savedElsewhere(container, ServerTailscaleRouting.never);
    check(TailscaleRouter.instance.decide(Uri.parse(_lab), waited: true))
        .isA<TailscaleRefusedRoute>();
    final server = await lab();
    Future<ServerAddressCheck> checked() => _dialing(
      dials,
      () => checkServerAddressDraft(
        container,
        serverId: server.id,
        endpointId: server.endpoints.first.id,
        draft: ServerAddressDraft.of(server.endpoints.first),
      ),
    );

    check(await checked()).isA<ServerAddressAnswered>();

    asked.clear();
    onHealth = () => savedElsewhere(container, ServerTailscaleRouting.always);
    final found = await checked();
    check(asked).deepEquals(['/health']);
    dials.dialed.clear();
    refused(found);
  });

  test('an address opened as Always is not asked directly once another editor '
      'has moved it away', () async {
    final container = await run();
    final server = await lab();
    final from = server.endpoints.first;
    await savedElsewhere(
      container,
      ServerTailscaleRouting.never,
      url: 'http://tide.internal.lan',
    );

    refused(
      await _dialing(
        dials,
        () => checkServerAddressDraft(
          container,
          serverId: server.id,
          endpointId: from.id,
          draft: ServerAddressDraft.of(from)..label = 'Lab again',
        ),
      ),
    );
  });

  test('an address not in use follows its new setting once saved', () async {
    // Another server's, and this server's second address: neither is the
    // connection in use, which must not be made anew for them.
    await storage.saveServerConfigs([
      ...await storage.getServerConfigsStrict(),
      const ServerConfig(
        id: 'finch',
        name: 'Tide',
        url: 'http://tide.internal.lan',
      ),
    ]);
    await storage.setActiveServerId('wren');
    await storage.editServerEndpoints(
      (await lab()).id,
      (saved) => [
        ...saved,
        OpenWebUiEndpoint(id: 'spare', url: 'http://spare.internal.lan'),
      ],
    );
    final container = await run();
    await container.read(activeServerProvider.future);
    var reconnected = 0;
    container.listen(activeServerProvider, (_, _) => reconnected++);
    final registry = await storage.getOpenWebUiRegistryStrict();

    for (final host in ['tide', 'spare']) {
      final uri = Uri.parse('http://$host.internal.lan/api/models');
      check(TailscaleRouter.instance.decide(uri)).isA<TailscaleDirectRoute>();
      final server = registry.servers.firstWhere(
        (server) => server.endpoints.any((e) => e.url.contains(host)),
      );
      final from = server.endpoints.firstWhere((e) => e.url.contains(host));
      await saveCheckedAddress(
        container,
        serverId: server.id,
        route: OpenWebUiEndpoint(
          id: from.id,
          url: from.url,
          tailscaleRouting: ServerTailscaleRouting.always,
        ),
        adding: false,
        editedFrom: from,
        cookieOwner: null,
        headers: const {},
        sessionRevision: storage.sessionRevocationRevision,
      );
      // Never direct from here on, though the list is still being read.
      container.read(tailscaleServerOverridesSyncProvider);
      check(TailscaleRouter.instance.decide(uri)).isA<TailscaleRefusedRoute>();
      await container.read(openWebUiSavedAddressesProvider.future);
      container.read(tailscaleServerOverridesSyncProvider);
      check(TailscaleRouter.instance.decide(uri))
          .isA<TailscaleRefusedRoute>()
          .has((it) => it.always, 'always')
          .isTrue();
    }
    check(reconnected).equals(0);
  });

  test('Always stays refused, and a check of it dials nothing', () async {
    refused(await checkAs(await run(), ServerTailscaleRouting.always));
  });

  test('Always to Automatic is checked as Automatic, and everything else '
      'still goes by Always until it is saved', () async {
    final container = await run();
    final uri = Uri.parse('$_lab/api/models');
    void stillAlways() =>
        check(TailscaleRouter.instance.decide(uri))
            .isA<TailscaleRefusedRoute>()
            .has((it) => it.always, 'always')
            .isTrue();
    final seen = <String>[];
    final watch = container.listen(serverConfigsProvider, (_, next) {
      seen.add(next.value?.single.tailscaleRouting.name ?? '');
    });

    final checking = checkAs(container, ServerTailscaleRouting.auto);
    stillAlways();
    final found = await checking;

    check(found).isA<ServerAddressAnswered>();
    check(dials.dialed.toSet()).deepEquals({'ai.internal.lan:3000'});
    // Checked and then left: no trace.
    stillAlways();
    check(seen).isEmpty();
    watch.close();

    final server = await lab();
    final answered = found as ServerAddressAnswered;
    final saved = await _dialing(
      dials,
      () => saveVerifiedServerAddress(
        container,
        serverId: server.id,
        endpointId: server.endpoints.first.id,
        addedEndpointId: 'unused',
        label: '',
        verified: answered.config,
        editedFrom: server.endpoints.first,
        sessionRevision: answered.sessionRevision,
        confirmSendingSession: (_) async => true,
        confirmChangingInUse: () async => true,
        stillWanted: () => true,
      ),
    );
    check(saved).isA<ServerAddressSaved>();
    await container.read(openWebUiSavedAddressesProvider.future);
    container.read(tailscaleServerOverridesSyncProvider);
    check(TailscaleRouter.instance.decide(uri)).isA<TailscaleDirectRoute>();
  });
}

/// Runs [body] with the app's own overrides over [dials].
Future<T> _dialing<T>(_Dials dials, Future<T> Function() body) =>
    HttpOverrides.runWithHttpOverrides(
      body,
      TailscaleHttpOverrides(previous: dials),
    );
