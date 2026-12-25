@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_core/auth/server_address_problem.dart';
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

  // The client certificate the server is saved with: a real one, as an
  // invalid one would be shown to nobody anyway.
  late String certificate;
  late String privateKey;

  setUpAll(() async {
    final folder = await Directory.systemTemp.createTemp('https-offer-tls');
    addTearDown(() => folder.delete(recursive: true));
    final made = await Process.run('openssl', [
      ...['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1'],
      ...['-subj', '/CN=ada', '-keyout', '${folder.path}/key.pem'],
      ...['-out', '${folder.path}/certificate.pem'],
    ]);
    check(because: '${made.stderr}', made.exitCode).equals(0);
    certificate = await File('${folder.path}/certificate.pem').readAsString();
    privateKey = await File('${folder.path}/key.pem').readAsString();
  });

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
  Future<(ProviderContainer, OpenWebUiServer)> signedIn(
    ServerConfig config, {
    String? savedToo,
  }) async {
    await storage.saveServerConfigs([
      config,
      if (savedToo != null) ServerConfig(id: 'b', name: 'Other', url: savedToo),
    ]);
    await storage.setActiveServerId('a');
    await storage.bindAccountUser('a', 'user-a');
    await storage.saveAuthToken('live-a');
    final registry = await storage.getOpenWebUiRegistryStrict();
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        workerManagerProvider.overrideWithValue(workers),
        authTokenProvider3.overrideWithValue('live-a'),
      ],
    );
    addTearDown(container.dispose);
    return (container, registry.server(registry.account('a')!.serverId)!);
  }

  for (final example in cases.cast<Map<String, dynamic>>()) {
    test(
      '${example['name']}: ${example['offer'] ?? 'nothing offered'}',
      () async {
        final address = example['address'] as String;
        final savedToo = example['savedToo'] as String?;
        final config = ServerConfig(
          id: 'a',
          name: 'Chat',
          url: address,
          customHeaders: const {'X-Gate': 'synthetic', 'Cookie': 'proxy=1'},
          mtlsCertificateChainPem: certificate,
          mtlsPrivateKeyPem: privateKey,
        );
        final (container, server) = await signedIn(
          config.copyWith(url: example['savedAs'] as String? ?? address),
          savedToo: savedToo,
        );
        final network = await _Network.start(example);

        final saved = await HttpOverrides.runWithHttpOverrides(
          () => httpsAddressToOffer(
            container,
            config,
            serverId: server.id,
            endpointId: server.endpoints.single.id,
          ),
          network,
        );
        check(saved).equals(example['offer'] as String?);
        final Uri(:host, :port, :scheme) = Uri.parse(address);
        if (scheme != 'http' ||
            port != 80 ||
            savedToo != null && saved == null) {
          check(network.asked).isEmpty();
        }

        // Connected to, for another account: whatever is saved.
        final typed = await HttpOverrides.runWithHttpOverrides(
          () => httpsAddressToOffer(container, config),
          network,
        );
        check(typed)
            .equals((example['connect'] ?? example['offer']) as String?);

        // Whatever is found, nothing of the user's went out for it.
        for (final (:url, :gate, :cookie, :session) in network.asked) {
          check(because: '$url', url.host).equals(host);
          check(because: '$url', gate || cookie || session).isFalse();
        }
        check(network.certificates).equals(0);
        // Nor is anything read that says no more about it.
        check(network.asked.map((request) => request.url.path).toSet()).every(
          (path) => path.anyOf([
            (it) => it.endsWith('/health'),
            (it) => it.endsWith('/api/config'),
          ]),
        );
      },
    );
  }

  test('a password goes to https wherever http leads there, but not to the '
      "page of a proxy the server's headers pass", () async {
    for (final (headers, secure, address) in [
      (false, 'openWebUi', 'https://chat.example'),
      (false, 'signInPage', 'https://chat.example'),
      (true, 'openWebUi', 'https://chat.example'),
      (true, 'signInPage', null),
    ]) {
      final (container, _) = await signedIn(
        const ServerConfig(id: 'a', name: 'Chat', url: 'http://chat.example'),
      );
      final found = await HttpOverrides.runWithHttpOverrides(
        () => container.read(
          httpsSignInAddressProvider((
            url: 'http://chat.example',
            routing: ServerTailscaleRouting.auto,
            selfSigned: false,
            headers: headers,
          )).future,
        ),
        await _Network.start({
          'location': 'https://chat.example/gate',
          'secure': secure,
        }),
      );
      check(because: '$headers $secure', found).equals(address);
    }
  });

  /// Moves http://chat.example to https, which says that the kept session is
  /// [user]'s, or refuses it.
  Future<(ServerAddressFailure?, List<String>, int)> moved(
    ProviderContainer container, {
    String? user,
    String secure = 'openWebUi',
    bool agrees = true,
    bool joining = false,
  }) async {
    var asked = 0;
    final failure = await HttpOverrides.runWithHttpOverrides(
      () => moveSavedAddressToHttps(
        container,
        from: 'http://chat.example/',
        to: 'https://chat.example',
        joining: joining,
        confirmSendingSession: (address) async {
          asked++;
          return agrees;
        },
        confirmChangingInUse: () async => true,
        stillWanted: () => true,
      ),
      await _Network.start({
        'location': 'https://chat.example/health',
        'secure': secure,
        'user': user,
      }),
    );
    final registry = await storage.getOpenWebUiRegistryStrict();
    return (
      failure,
      [
        for (final server in registry.servers)
          for (final endpoint in server.endpoints) endpoint.url,
      ],
      asked,
    );
  }

  const http = ServerConfig(id: 'a', name: 'Chat', url: 'http://chat.example');
  const https = 'https://chat.example';

  test('a saved http address moves to https once its account is known '
      'there', () async {
    final (container, _) = await signedIn(http);
    final (failure, urls, asked) = await moved(container, user: 'user-a');
    check(failure).isNull();
    check(urls).deepEquals([https]);
    check(asked).equals(1);
  });

  test('it moves too when the account has no session that counts any '
      'more', () async {
    // Refused at https; the password can't be sent before the move.
    final (container, _) = await signedIn(http);
    final (failure, urls, _) = await moved(container);
    check(failure).isNull();
    check(urls).deepEquals([https]);
  });

  test("another account's https, and one that isn't Open WebUI, are not "
      'taken', () async {
    final (container, _) = await signedIn(http);
    for (final (user, secure, problem) in [
      ('user-b', 'openWebUi', ServerAddressProblem.differentServer),
      ('user-a', 'anotherApp', ServerAddressProblem.notOpenWebUi),
    ]) {
      final (failure, urls, _) = await moved(
        container,
        user: user,
        secure: secure,
      );
      check(failure).equals(ServerAddressProblemFailure(problem));
      check(urls).deepEquals([http.url]);
    }
  });

  test('a no keeps it, and says nothing went wrong', () async {
    final (container, _) = await signedIn(http);
    await check(moved(container, user: 'user-a', agrees: false))
        .throws<HttpsMoveDeclined>();
    check(
      (await storage.getOpenWebUiRegistryStrict())
          .servers.single.endpoints.single.url,
    ).equals(http.url);
  });

  test('where another server has https, only an account being added goes '
      'on there', () async {
    final (container, _) = await signedIn(http, savedToo: '$https/');
    for (final joining in [true, false]) {
      final (failure, urls, asked) = await moved(container, joining: joining);
      check(failure).equals(
        joining
            ? null
            : const ServerAddressProblemFailure(
                ServerAddressProblem.differentServer,
              ),
      );
      check(urls).unorderedEquals([http.url, '$https/']);
      check(asked).equals(0);
    }
  });

  test('a server that has both is asked at https first', () async {
    final (container, server) = await signedIn(http);
    await storage.editServerEndpoints(
      server.id,
      (endpoints) => [
        ...endpoints,
        OpenWebUiEndpoint(id: 'away', url: https),
      ],
    );
    final (failure, urls, _) = await moved(container);
    check(failure).isNull();
    check(urls).deepEquals([https, http.url]);
  });

  test('an address whose port is no number a port can be is offered '
      'nothing', () async {
    check(
      await httpsAddressToOffer(
        (await signedIn(
          const ServerConfig(id: 'a', name: 'Chat', url: 'http://chat.example'),
        )).$1,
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
      const config = ServerConfig(
        id: 'a',
        name: 'Chat',
        url: 'http://chat.tail1234.ts.net',
      );
      final (container, server) = await signedIn(config);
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
          container,
          config,
          serverId: server.id,
          endpointId: server.endpoints.single.id,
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
  final _origins = <int, Uri>{};
  final asked = <_Asked>[];

  /// The connections made with a client certificate to show.
  int certificates = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (url, _, _) async {
          if (context != null) certificates++;
          if (url.isScheme('https') &&
              (_case['secure'] == 'badCertificate' ||
                  _case['needsCertificate'] == true && context == null)) {
            throw const HandshakeException('synthetic');
          }
          final socket = await Socket.connect(_server.address, _server.port);
          _origins[socket.port] = Uri.parse(url.origin);
          return ConnectionTask.fromSocket(Future.value(socket), () {});
        };

  Future<void> _answer(HttpRequest request) async {
    final origin = _origins[request.connectionInfo!.remotePort]!;
    final headers = request.headers;
    final gate = headers.value('X-Gate') != null;
    asked.add((
      url: origin.resolveUri(request.uri),
      gate: gate,
      cookie: headers.value('cookie') != null,
      session: headers.value('authorization') != null,
    ));
    final response = request.response;
    if (_case['location'] case final String location
        when origin.isScheme('http')) {
      response
        ..statusCode = HttpStatus.movedPermanently
        ..headers.set(HttpHeaders.locationHeader, location);
    } else if (request.uri.path.contains('/auths')) {
      final user = _case['user'] as String?;
      response
        ..statusCode = user == null ? HttpStatus.unauthorized : HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode(
            user == null
                ? {'detail': '401 Unauthorized'}
                : {
                    'id': user,
                    'email': 'ada@example.test',
                    'name': 'Ada',
                    'role': 'user',
                  },
          ),
        );
    } else if (_case['secure'] == 'signInPage') {
      response
        ..headers.contentType = ContentType.html
        ..write('<html></html>');
    } else if (_case['needsHeader'] == true && !gate) {
      response.statusCode = HttpStatus.forbidden;
    } else {
      response
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'status': true,
            if (_case['secure'] == 'openWebUi') ...{
              'version': '0.14.2',
              'features': {'auth': true},
            },
          }),
        );
    }
    await response.close();
  }
}
