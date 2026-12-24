@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The https address offered for an http one, and what finding it sends.
void main() {
  final cases =
      (jsonDecode(
            File('test/fixtures/https_address_offer.json').readAsStringSync(),
          ) as Map<String, dynamic>)['cases']
          as List;

  late WorkerManager workers;
  late OptimizedStorageService storage;

  setUp(() async {
    final folder = await Directory.systemTemp.createTemp('https-offer');
    Hive.init(folder.path);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    workers = WorkerManager(maxConcurrentTasks: 1);
    storage = OptimizedStorageService(
      secureStorage: InMemorySecureKeyValueStore(),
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
    addTearDown(() async {
      workers.dispose();
      await Hive.close();
      PreferencesStore.debugReset();
      await folder.delete(recursive: true);
    });
  });

  /// Saves [config] with a signed-in account, and with [savedToo] beside it.
  Future<
    ({
      ProviderContainer container,
      OpenWebUiServer server,
      OpenWebUiEndpoint endpoint,
    })
  >
  signedIn(
    ServerConfig config, {
    String? savedToo,
    bool inUse = true,
    void Function()? onToken,
  }) async {
    await storage.saveServerConfigs([
      config,
      if (savedToo != null) ServerConfig(id: 'b', name: 'Other', url: savedToo),
    ]);
    await storage.setActiveServerId('a');
    await storage.bindAccountUser('a', 'user-a');
    await storage.saveAuthToken('live-a');
    final registry = await storage.getOpenWebUiRegistryStrict();
    final server = registry.server(registry.account('a')!.serverId)!;
    final endpoint = server.endpoints.single;
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        workerManagerProvider.overrideWithValue(workers),
        authTokenProvider3.overrideWith((ref) {
          onToken?.call();
          return 'live-a';
        }),
        openWebUiRouteResolverProvider.overrideWith(
          () => _InUse(server.id, inUse ? endpoint.id : 'another'),
        ),
      ],
    );
    addTearDown(container.dispose);
    return (container: container, server: server, endpoint: endpoint);
  }

  // The session goes only the way the saved address sends it already.
  for (final (what, change, storedSince) in [
    ('nothing is', (ServerConfig saved) => saved, null),
    (
      'its Tailscale routing is',
      (ServerConfig saved) =>
          saved.copyWith(tailscaleRouting: ServerTailscaleRouting.never),
      null,
    ),
    (
      'its trust in self-signed certificates is',
      (ServerConfig saved) => saved.copyWith(allowSelfSignedCertificates: true),
      null,
    ),
    (
      'its routing was, elsewhere meanwhile,',
      (ServerConfig saved) => saved,
      ServerTailscaleRouting.always,
    ),
  ]) {
    test('the address in use, $what changed: '
        '${what == 'nothing is' ? 'the session is sent' : 'no session is '
                  'sent'}, and https is offered', () async {
      const config = ServerConfig(
        id: 'a',
        name: 'Chat',
        url: 'http://chat.example',
      );
      final (:container, :server, :endpoint) = await signedIn(config);
      if (storedSince != null) {
        await storage.editServerEndpoints(
          server.id,
          (saved) => [
            OpenWebUiEndpoint(
              id: endpoint.id,
              url: endpoint.url,
              tailscaleRouting: storedSince,
            ),
          ],
        );
      }
      final network = await _Network.start({
        'location': 'https://chat.example/health',
        'secure': 'openWebUi',
        'account': 'same',
      });

      final offer = await HttpOverrides.runWithHttpOverrides(
        () => httpsAddressToOffer(
          container,
          change(config),
          serverId: server.id,
          endpointId: endpoint.id,
          savedAs: endpoint,
        ),
        network,
      );

      check(offer).equals('https://chat.example');
      check(network.asked.any((request) => request.session))
          .equals(what == 'nothing is');
    });
  }

  test('no session is sent once the address was changed elsewhere, however '
      'late', () async {
    const config = ServerConfig(
      id: 'a',
      name: 'Chat',
      url: 'http://chat.example',
    );
    late OpenWebUiServer saved;
    final (:container, :server, :endpoint) = await signedIn(
      config,
      // The session is about to be sent.
      onToken: () => unawaited(
        storage.editServerEndpoints(
          saved.id,
          (endpoints) => [
            OpenWebUiEndpoint(
              id: endpoints.single.id,
              url: endpoints.single.url,
              tailscaleRouting: ServerTailscaleRouting.always,
            ),
          ],
        ),
      ),
    );
    saved = server;
    final network = await _Network.start({
      'location': 'https://chat.example/health',
      'secure': 'openWebUi',
      'account': 'same',
    });

    final offer = await HttpOverrides.runWithHttpOverrides(
      () => httpsAddressToOffer(
        container,
        config,
        serverId: server.id,
        endpointId: endpoint.id,
        savedAs: endpoint,
      ),
      network,
    );

    check(network.asked.any((request) => request.session)).isFalse();
    check(offer).isNull();
  });

  for (final example in cases.cast<Map<String, dynamic>>()) {
    test(
      '${example['name']}: ${example['offer'] ?? 'nothing offered'}',
      () async {
        final address = example['address'] as String;
        final account = example['account'] as String?;
        final savedToo = example['savedToo'] as String?;
        final config = ServerConfig(
          id: 'a',
          name: 'Chat',
          url: address,
          customHeaders: const {'X-Gate': 'synthetic', 'Cookie': 'proxy=1'},
        );
        final (:container, :server, :endpoint) = await signedIn(
          config,
          savedToo: savedToo,
          inUse: account != null,
        );
        final network = await _Network.start(example);

        // Typed for a new server, and one saved. Only what is saved can be
        // in use, or saved twice.
        final saved = await HttpOverrides.runWithHttpOverrides(
          () => httpsAddressToOffer(
            container,
            config,
            serverId: server.id,
            endpointId: endpoint.id,
            savedAs: endpoint,
          ),
          network,
        );
        check(saved).equals(example['offer'] as String?);

        final Uri(:host, :port, :scheme) = Uri.parse(address);
        if (scheme != 'http' || port != 80 || savedToo != null) {
          check(network.asked).isEmpty();
        }
        for (final (:url, :gate, :cookie, :session) in network.asked) {
          check(because: '$url', url.host).equals(host);
          check(because: '$url', cookie).isFalse();
          if (url.isScheme('http')) check(because: '$url', gate).isFalse();
          if (account == null) check(because: '$url', session).isFalse();
        }

        if (account != null) {
          // The address in use, typed over with another host.
          network.asked.clear();
          final moved = await HttpOverrides.runWithHttpOverrides(
            () => httpsAddressToOffer(
              container,
              config.copyWith(url: 'http://moved.example'),
              serverId: server.id,
              endpointId: endpoint.id,
              savedAs: endpoint,
            ),
            network..location = 'https://moved.example/health',
          );
          check(moved).equals('https://moved.example');
          check(network.asked.where((request) => request.session)).isEmpty();
        }
        if (account == null && savedToo == null) {
          network.asked.clear();
          final typed = await HttpOverrides.runWithHttpOverrides(
            () => httpsAddressToOffer(container, config),
            network,
          );
          check(typed).equals(example['offer'] as String?);
          check(network.asked.where((request) => request.session)).isEmpty();
        }
      },
    );
  }

  ProviderContainer signedOut() {
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        workerManagerProvider.overrideWithValue(workers),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('an address whose port is no number a port can be is offered '
      'nothing', () async {
    check(
      await httpsAddressToOffer(
        signedOut(),
        const ServerConfig(
          id: 'a',
          name: 'Chat',
          url: 'http://chat.example:99999999999999999999999',
        ),
      ),
    ).isNull();
  });

  for (final connected in [true, false]) {
    test('a saved address on Automatic that needs Tailscale is asked '
        '${connected ? 'through it alone' : 'nothing while it is not '
                  'connected'}', () async {
      const url = 'http://chat.tail1234.ts.net';
      await storage.saveServerConfigs([
        const ServerConfig(id: 'a', name: 'Chat', url: url),
      ]);
      final registry = await storage.getOpenWebUiRegistryStrict();
      final server = registry.server(registry.account('a')!.serverId)!;
      final node = await _Node.start();
      final router = TailscaleRouter.instance
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: TailscaleStatus(
            state: connected
                ? TailscaleConnectionState.connected
                : TailscaleConnectionState.needsLogin,
            magicDnsSuffix: 'tail1234.ts.net',
            backendState: connected ? 'Running' : 'NeedsLogin',
            selfIp: '100.64.0.1',
            proxyPort: node.port,
            proxyUsername: 'u-session',
            proxyTailnetUsername: 'u-session-tailnet',
            proxyPassword: 'synthetic',
          ),
        );
      addTearDown(router.reset);

      // As the app and the daemon install them.
      final offer = await HttpOverrides.runWithHttpOverrides(
        () => httpsAddressToOffer(
          signedOut(),
          const ServerConfig(id: 'a', name: 'Chat', url: url),
          serverId: server.id,
          endpointId: server.endpoints.single.id,
          savedAs: server.endpoints.single,
        ),
        TailscaleHttpOverrides(previous: node),
      );

      check(node.dialed.toSet()).deepEquals({if (connected) node.port});
      check(node.asked).deepEquals([
        if (connected) ...[
          'GET http://chat.tail1234.ts.net/health',
          'CONNECT chat.tail1234.ts.net:443',
        ],
      ]);
      // The stand-in lets nothing through to https.
      check(offer).isNull();
    });
  }
}

/// The proxy of the inbuilt Tailscale: it answers an http request with the
/// server's redirect, and lets no https one through. Every connection the
/// client opens is noted, one past it too.
final class _Node extends HttpOverrides {
  _Node._(this._server);

  static Future<_Node> start() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final node = _Node._(server);
    server.listen(node._answer);
    return node;
  }

  final ServerSocket _server;
  int get port => _server.port;

  /// The proxy port of each connection opened; null for one past the proxy.
  final dialed = <int?>[];
  final asked = <String>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (url, proxyHost, proxyPort) {
          dialed.add(proxyPort);
          return Socket.startConnect(_server.address, port);
        };

  Future<void> _answer(Socket socket) async {
    var head = '';
    await for (final data in socket) {
      head += String.fromCharCodes(data);
      if (!head.contains('\r\n\r\n')) continue;
      final [method, target, ...] = head.split(' ');
      asked.add('$method $target');
      socket.write(
        method == 'CONNECT'
            ? 'HTTP/1.1 502 Bad Gateway\r\n'
                  'Content-Length: 0\r\nConnection: close\r\n\r\n'
            : 'HTTP/1.1 301 Moved Permanently\r\n'
                  'Location: https://chat.tail1234.ts.net/health\r\n'
                  'Content-Length: 0\r\nConnection: close\r\n\r\n',
      );
      await socket.close();
      return;
    }
  }
}

typedef _Asked = ({Uri url, bool gate, bool cookie, bool session});

/// Connects every request, whatever host it is for, to a stand-in for the
/// network of [_case].
final class _Network extends HttpOverrides {
  _Network._(this._server, this._case);

  static Future<_Network> start(Map<String, dynamic> example) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final network = _Network._(server, example);
    server.listen(network._answer);
    return network;
  }

  final HttpServer _server;
  final Map<String, dynamic> _case;
  late String? location = _case['location'] as String?;
  final _origins = <int, Uri>{};
  final asked = <_Asked>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (url, _, _) async {
          if (url.isScheme('https') && _case['secure'] == 'badCertificate') {
            throw const HandshakeException('CERTIFICATE_VERIFY_FAILED');
          }
          final socket = await Socket.connect(_server.address, _server.port);
          _origins[socket.port] = Uri.parse(url.origin);
          return ConnectionTask.fromSocket(Future.value(socket), () {});
        };

  Future<void> _answer(HttpRequest request) async {
    final origin = _origins[request.connectionInfo!.remotePort]!;
    final headers = request.headers;
    final session = headers.value('authorization') != null;
    asked.add((
      url: origin.resolveUri(request.uri),
      gate: headers.value('X-Gate') != null,
      cookie: headers.value('cookie') != null,
      session: session,
    ));
    final response = request.response;
    if (location case final location? when origin.isScheme('http')) {
      response
        ..statusCode = HttpStatus.movedPermanently
        ..headers.set(HttpHeaders.locationHeader, location);
    } else if (_case['secure'] == 'signInPage') {
      response
        ..headers.contentType = ContentType.html
        ..write('<html></html>');
    } else {
      final refused = session && _case['account'] == 'refused';
      response
        ..statusCode = refused ? HttpStatus.unauthorized : HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'status': true,
            if (_case['secure'] == 'openWebUi') ...{
              'version': '0.14.2',
              'features': {'auth': true},
            },
            if (session) ...{
              'id': _case['account'] == 'same' ? 'user-a' : 'user-b',
              'email': 'ada@example.com',
              'name': 'Ada',
              'role': 'user',
            },
          }),
        );
    }
    await response.close();
  }
}

/// A resolver whose route is [endpointId] of [serverId], in use.
final class _InUse extends OpenWebUiRouteResolver {
  _InUse(this.serverId, this.endpointId);

  final String serverId;
  final String endpointId;

  @override
  OpenWebUiRouteStatus build() =>
      OpenWebUiRouteStatus(serverId: serverId, endpointId: endpointId);
}
