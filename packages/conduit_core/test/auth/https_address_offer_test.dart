@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show HttpsOnlyOrigins;
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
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
  late _Keychain keychain;
  late HiveBoxes boxes;

  /// The storage as the app opens it at a start.
  OptimizedStorageService opened() => OptimizedStorageService(
    secureStorage: keychain,
    boxes: boxes,
    workerManager: workers,
  );

  setUp(() async {
    final folder = await Directory.systemTemp.createTemp('https-offer');
    Hive.init(folder.path);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    workers = WorkerManager(maxConcurrentTasks: 1);
    keychain = _Keychain();
    boxes = HiveBoxes(
      preferences: await Hive.openBox<dynamic>(HiveBoxNames.preferences),
      caches: await Hive.openBox<dynamic>(HiveBoxNames.caches),
      attachmentQueue: await Hive.openBox<dynamic>(
        HiveBoxNames.attachmentQueue,
      ),
      metadata: await Hive.openBox<dynamic>(HiveBoxNames.metadata),
    );
    storage = opened();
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
    Map<String, String> headersToo = const {},
    OpenWebUiRouteStatus? route,
  }) async {
    await storage.saveServerConfigs([
      config,
      if (savedToo != null)
        ServerConfig(
          id: 'b',
          name: 'Other',
          url: savedToo,
          customHeaders: headersToo,
        ),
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
        if (route != null)
          openWebUiRouteResolverProvider.overrideWith(() => _InUse(route)),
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
            port == 80 && savedToo != null && saved == null) {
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
    const page = 'https://chat.example/gate';
    const same = 'https://chat.example/api/v1/auths/signin';
    for (final (headers, location, secure, address) in [
      (false, page, 'openWebUi', 'https://chat.example'),
      (false, page, 'signInPage', 'https://chat.example'),
      (true, page, 'openWebUi', 'https://chat.example'),
      (true, page, 'signInPage', null),
      // Only the headers would tell what is there, and they stay here.
      (true, same, 'signInPage', 'https://chat.example'),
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
            ldap: false,
          )).future,
        ),
        await _Network.start({'location': location, 'secure': secure}),
      );
      check(because: '$headers $location $secure', found).equals(address);
    }
  });

  // The Addresses page, too: http there is judged by what answers at https.
  for (final (name, secure, location, answers) in [
    ('Open WebUI', 'openWebUi', 'https://chat.example/health', true),
    ("a proxy's page", 'signInPage', 'https://chat.example/health', false),
    ('a proxy that redirects', 'elsewhere', 'https://chat.example/health', false),
    ('a page of its own', 'openWebUi', 'https://chat.example/gate', false),
    ('another host', 'openWebUi', 'https://gate.example/health', false),
  ]) {
    test('http kept for an address that leads to https: $name', () async {
      final (container, server) = await signedIn(
        const ServerConfig(id: 'a', name: 'Chat', url: 'http://chat.example'),
      );
      final found = await HttpOverrides.runWithHttpOverrides(
        () => checkServerAddressDraft(
          container,
          serverId: server.id,
          endpointId: server.endpoints.single.id,
          draft: ServerAddressDraft.of(server.endpoints.single),
        ),
        await _Network.start({'location': location, 'secure': secure}),
      );
      answers
          ? check(found)
                .isA<ServerAddressAnswered>()
                .has((it) => it.config.url, 'url')
                .equals('http://chat.example')
          : check(found).isA<ServerAddressBehindProxy>();
    });
  }

  test('http kept for an address that leads to https on another port is no '
      'address of Open WebUI, and nothing of it goes there', () async {
    final (container, server) = await signedIn(
      const ServerConfig(
        id: 'a',
        name: 'Chat',
        url: 'http://chat.example',
        customHeaders: {'X-Gate': 'synthetic'},
      ),
    );
    final network = await _Network.start({
      'location': 'https://chat.example:8443/health',
      'secure': 'openWebUi',
    });
    final found = await HttpOverrides.runWithHttpOverrides(
      () => checkServerAddressDraft(
        container,
        serverId: server.id,
        endpointId: server.endpoints.single.id,
        draft: ServerAddressDraft.of(server.endpoints.single),
      ),
      network,
    );
    check(found)
        .isA<ServerAddressUnusable>()
        .has((it) => it.failure, 'failure')
        .equals(
          const ServerAddressProblemFailure(ServerAddressProblem.notOpenWebUi),
        );
    check(network.asked.map((request) => request.url.port)).deepEquals([80]);
  });

  test('typed without a scheme, an address goes on by itself only to the '
      'default port, and any other is offered', () async {
    for (final (typed, location, resolved, offered) in [
      (
        'chat.example',
        'https://chat.example/health',
        'https://chat.example',
        null,
      ),
      (
        'chat.example',
        'https://chat.example:8443/health',
        'http://chat.example',
        'https://chat.example:8443',
      ),
      (
        'chat.example:8080',
        'https://chat.example/health',
        'http://chat.example:8080',
        'https://chat.example',
      ),
    ]) {
      final (container, server) = await signedIn(
        const ServerConfig(id: 'a', name: 'Chat', url: 'http://home.example'),
      );
      final network = await _Network.start({
        'location': location,
        'secure': 'openWebUi',
      });
      await HttpOverrides.runWithHttpOverrides(() async {
        check(
          because: '$typed $location',
          await resolveServerAddressInput(
            typed,
            routeAt: (_) =>
                (routing: ServerTailscaleRouting.auto, routerFor: null),
          ),
        ).equals(resolved);
        check(
          because: '$typed $location',
          await httpsAddressToOffer(
            container,
            ServerConfig(
              id: 'a',
              name: 'Chat',
              url: formatServerAddressInput(typed),
            ),
            serverId: server.id,
            typedScheme: false,
          ),
        ).equals(offered);
      }, network);
    }
  });

  test('the address a message was sent on to is found, though the server is '
      'not asked there', () async {
    HttpsOnlyOrigins.debugReset();
    addTearDown(HttpsOnlyOrigins.debugReset);
    const saved = ServerConfig(
      id: 'a',
      name: 'Chat',
      url: 'http://chat.example:8080/owui',
    );
    final (container, _) = await signedIn(saved);
    Future<String?> found() async => HttpOverrides.runWithHttpOverrides(
      () async => httpsAddressInItsPlace(
        container,
        await beginHttpsMove(container, server: saved, joining: false),
      ),
      await _Network.start({'secure': 'openWebUi'}),
    );
    check(await found()).isNull();

    void sentOn(String server, int port) => HttpsOnlyOrigins.note(
      Response<void>(
        requestOptions: RequestOptions(
          method: 'POST',
          baseUrl: server,
          path: '/api/chat/completions',
        ),
        statusCode: HttpStatus.permanentRedirect,
        headers: Headers.fromMap({
          'location': [
            Uri.parse('$server/api/chat/completions')
                .replace(scheme: 'https', port: port)
                .toString(),
          ],
        }),
      ),
    );
    sentOn(saved.url, 8443);
    check(await found()).equals('https://chat.example:8443/owui');

    // Another server at the origin has a path, and perhaps a port, of its own:
    // one below this server's path, or at the root above it, too.
    const root = 'http://chat.example:8080';
    for (final other in [root, '$root/', '$root/other', '${saved.url}/b']) {
      check(because: other, HttpsOnlyOrigins.httpsOf(other)).isNull();
    }
    sentOn(root, 9443);
    sentOn('${saved.url}/b', 7443);
    check(HttpsOnlyOrigins.httpsOf(root)).equals('https://chat.example:9443');
    check(await found()).equals('https://chat.example:8443/owui');
  });

  test('the address only a sign-in is sent on to is found, with nothing seen in '
      'this run', () async {
    HttpsOnlyOrigins.debugReset();
    addTearDown(HttpsOnlyOrigins.debugReset);
    const saved = ServerConfig(
      id: 'a',
      name: 'Chat',
      url: 'http://chat.example:8080/owui',
      customHeaders: {'X-Gate': 'synthetic'},
    );
    final (container, _) = await signedIn(saved);
    for (final path in ['/auths/signin', '/auths/ldap']) {
      final network = await _Network.start({
        'location': 'https://chat.example:8443/owui/api/v1$path',
        'sendsOn': path,
        'secure': 'openWebUi',
      });
      check(
        because: path,
        await HttpOverrides.runWithHttpOverrides(
          () async => httpsAddressInItsPlace(
            container,
            await beginHttpsMove(container, server: saved, joining: false),
          ),
          network,
        ),
      ).equals('https://chat.example:8443/owui');
      check(network.asked).every(
        (it) => it
          ..has((asked) => asked.gate, 'gate').isFalse()
          ..has((asked) => asked.session, 'session').isFalse(),
      );
      HttpsOnlyOrigins.debugReset();
    }
  });

  /// Moves http://chat.example to https, which says that the kept session is
  /// [user]'s, or refuses it.
  Future<(ServerAddressFailure?, List<String>, int)> moved(
    ProviderContainer container, {
    String? user,
    String secure = 'openWebUi',
    bool needsCookie = false,
    bool agrees = true,
    bool joining = false,
    ServerConfig? chosen,
    String? identity,
    Future<bool> Function()? stopReply,
    bool Function()? replyArrives,
    bool Function()? stillWanted,
    Future<void> Function()? whileChecked,
    String to = 'https://chat.example',
    void Function(_Network network, Uri address)? whenAsked,
  }) async {
    var asked = 0;
    final network =
        await _Network.start({
            'location': '$to/health',
            'secure': secure,
            'needsCookie': needsCookie,
            'user': user,
            'identity': identity,
          })
          ..whileChecked = whileChecked;
    final failure = await HttpOverrides.runWithHttpOverrides(
      () async => moveSavedAddressToHttps(
        container,
        await beginHttpsMove(
          container,
          server:
              chosen ??
              const ServerConfig(
                id: 'a',
                name: 'Chat',
                url: 'http://chat.example/',
              ),
          joining: joining,
        ),
        to: to,
        confirmSendingSession: (address) async {
          asked++;
          whenAsked?.call(network, address);
          return agrees;
        },
        confirmChangingInUse: stopReply ?? () async => true,
        replyArrives: replyArrives ?? () => false,
        stillWanted: stillWanted ?? () => true,
      ),
      network,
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

  for (final from in ['http://chat.example', 'http://chat.example:8080']) {
    const other = 'https://chat.example:8443';
    test('nothing of the address goes from $from to another port before a '
        'yes', () async {
      final plain = ServerConfig(id: 'a', name: 'Chat', url: from);
      for (final (what, saved, sends) in [
        (
          'headers',
          plain.copyWith(
            customHeaders: const {'X-Gate': 'synthetic', 'Cookie': 'proxy=1'},
          ),
          (gates: true, certificates: false),
        ),
        (
          'a certificate',
          plain.copyWith(
            mtlsCertificateChainPem: certificate,
            mtlsPrivateKeyPem: privateKey,
          ),
          (gates: false, certificates: true),
        ),
      ]) {
        final (container, _) = await signedIn(saved);
        late _Network network;
        void askedFirst(_Network at, Uri address) {
          network = at;
          check(because: what, '$address').equals(other);
          check(because: what, at.asked).isEmpty();
          check(because: what, at.certificates).equals(0);
        }

        await check(
          moved(
            container,
            to: other,
            chosen: saved,
            user: 'user-a',
            agrees: false,
            whenAsked: askedFirst,
          ),
        ).throws<HttpsMoveDeclined>();
        check(because: what, network.asked).isEmpty();
        check(because: what, network.certificates).equals(0);

        // A yes to what is no Open WebUI is told as that.
        final (refused, kept, _) = await moved(
          container,
          to: other,
          chosen: saved,
          secure: 'anotherApp',
          whenAsked: askedFirst,
        );
        check(because: what, refused).equals(
          const ServerAddressProblemFailure(ServerAddressProblem.notOpenWebUi),
        );
        check(because: what, kept).deepEquals([from]);

        final (failure, urls, asked) = await moved(
          container,
          to: other,
          chosen: saved,
          user: 'user-a',
          whenAsked: askedFirst,
        );
        check(because: what, failure).isNull();
        check(because: what, urls).deepEquals([other]);
        check(because: what, asked).equals(1);
        check(
          because: what,
          network.asked.any((request) => request.gate),
        ).equals(sends.gates);
        check(
          because: what,
          network.asked.any((request) => request.cookie),
        ).isFalse();
        check(
          because: what,
          network.certificates > 0,
        ).equals(sends.certificates);
      }
    });
  }

  test('an address with nothing to send is looked at before the question '
      'about its session', () async {
    final (container, _) = await signedIn(http);
    final (failure, _, asked) = await moved(
      container,
      to: 'https://chat.example:8443',
      secure: 'anotherApp',
    );
    check(failure).equals(
      const ServerAddressProblemFailure(ServerAddressProblem.notOpenWebUi),
    );
    check(asked).equals(0);
  });

  test('a server that gave no answer about its account is not taken for one '
      'whose sessions have ended', () async {
    final (container, _) = await signedIn(http);
    for (final identity in ['fails', 'closes', 'unreadable']) {
      final (failure, urls, asked) = await moved(container, identity: identity);
      check(because: identity, failure).equals(
        const ServerAddressProblemFailure(
          ServerAddressProblem.serverUnavailable,
        ),
      );
      check(because: identity, urls).deepEquals([http.url]);
      check(asked).equals(1);
    }
    // Tried again, it answers.
    final (failure, urls, _) = await moved(container, user: 'user-a');
    check(failure).isNull();
    check(urls).deepEquals([https]);
  });

  for (final (what, chosen, joining, urls) in [
    (
      'the account the page is for',
      const ServerConfig(
        id: 'b',
        name: 'Other',
        url: 'http://chat.example',
        customHeaders: {'X-Team': 'blue'},
      ),
      false,
      ['http://chat.example', https],
    ),
    (
      'the headers of one being added',
      const ServerConfig(
        id: 'new',
        name: 'New',
        url: 'http://chat.example/',
        customHeaders: {'X-Team': 'blue', 'Cookie': 'proxy=1'},
      ),
      true,
      ['http://chat.example', https],
    ),
    (
      'no saved one, reached with other headers',
      const ServerConfig(
        id: 'new',
        name: 'New',
        url: 'http://chat.example',
        customHeaders: {'X-Team': 'green'},
      ),
      true,
      ['http://chat.example', 'http://chat.example'],
    ),
  ]) {
    test('of two servers at one address, the one that moves is named by '
        '$what', () async {
      final (container, _) = await signedIn(
        http,
        savedToo: http.url,
        headersToo: const {'X-Team': 'blue'},
      );
      final (failure, saved, _) = await moved(
        container,
        chosen: chosen,
        joining: joining,
      );
      check(failure).isNull();
      check(saved).deepEquals(urls);
    });
  }

  for (final both in [true, false]) {
    final way = both ? 'put first' : 'saved';
    /// A server in use at http, with https beside it when [both].
    Future<(ProviderContainer, List<String> Function())> inUse() async {
      await storage.saveServerConfigs([http]);
      final saved = await storage.getOpenWebUiRegistryStrict();
      final server = saved.servers.single;
      final (container, _) = await signedIn(
        http,
        route: OpenWebUiRouteStatus(
          serverId: server.id,
          endpointId: server.endpoints.single.id,
        ),
      );
      if (both) {
        await storage.editServerEndpoints(
          server.id,
          (endpoints) => [
            ...endpoints,
            OpenWebUiEndpoint(id: 'away', url: https),
          ],
        );
      }
      return (container, () => [http.url, if (both) https]);
    }

    test('a reply that arrives through http is asked about before https is '
        '$way, also when it began just before the write', () async {
      final (container, before) = await inUse();
      Future<List<String>> urls() async => [
        for (final endpoint
            in (await storage.getOpenWebUiRegistryStrict())
                .servers.single.endpoints)
          endpoint.url,
      ];

      await check(
        moved(
          container,
          user: 'user-a',
          stopReply: () async => false,
          replyArrives: () => true,
        ),
      ).throws<HttpsMoveDeclined>();
      check(await urls()).deepEquals(before());

      // None yet at the first question; one has begun by the write.
      var asked = 0;
      var replying = false;
      final (failure, after, sessions) = await moved(
        container,
        user: 'user-a',
        stopReply: () async {
          replying = ++asked == 1;
          return true;
        },
        replyArrives: () => replying,
      );
      check(failure).isNull();
      check(asked).equals(2);
      check(after.first).equals(https);
      check(sessions).equals(both ? 0 : 1);
    });

    for (final (what, change) in <(String, OpenWebUiEndpoint? Function())>[
      if (both) ('removed', () => null),
      if (both)
        (
          'given other headers',
          () => OpenWebUiEndpoint(
            id: 'away',
            url: https,
            customHeaders: const {'X-Team': 'blue'},
          ),
        ),
    ]) {
      test('an https address $what while it is asked about is not told as '
          'used', () async {
        final (container, _) = await inUse();
        final server =
            (await storage.getOpenWebUiRegistryStrict()).servers.single.id;
        final (failure, _, _) = await moved(
          container,
          user: 'user-a',
          stopReply: () async {
            await storage.editServerEndpoints(
              server,
              (endpoints) => [endpoints.first, ?change()],
            );
            return true;
          },
        );
        check(failure).equals(
          const ServerAddressProblemFailure(ServerAddressProblem.serverMissing),
        );
        check((await storage.getServerConfigsStrict()).single.url)
            .equals(http.url);
      });
    }

    test('left before the write, https is not '
        '$way', () async {
      final (container, before) = await inUse();
      // At once, and once the first look at the page has passed.
      for (final looks in [0, 1]) {
        var looked = 0;
        await check(
          moved(
            container,
            user: 'user-a',
            stillWanted: () => looked++ < looks,
          ),
        ).throws<HttpsMoveDeclined>();
      }
      check([
        for (final endpoint
            in (await storage.getOpenWebUiRegistryStrict())
                .servers.single.endpoints)
          endpoint.url,
      ]).deepEquals(before());
    });
  }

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
                ServerAddressProblem.savedOnAnotherServer,
                savedAs: 'Other',
              ),
      );
      check(urls).unorderedEquals([http.url, '$https/']);
      check(asked).equals(0);
    }
  });

  group('a server used at http that has https too', () {
    var looks = 0;
    setUp(() => looks = 0);

    Future<ProviderContainer> withHttps({
      Map<String, String> headers = const {},
      bool twice = false,
    }) async {
      final (container, server) = await signedIn(http);
      await storage.editServerEndpoints(
        server.id,
        (endpoints) => [
          ...endpoints,
          OpenWebUiEndpoint(id: 'away', url: https, customHeaders: headers),
          if (twice) OpenWebUiEndpoint(id: 'again', url: https),
        ],
      );
      return container;
    }

    /// Where the account is reached now.
    Future<String> inUse() async =>
        (await storage.getServerConfigsStrict()).single.url;

    test('is used at https from then on, though nobody is signed in', () async {
      final container = await withHttps();
      check(await inUse()).equals(http.url);
      final (failure, urls, _) = await moved(container);
      check(failure).isNull();
      check(urls).deepEquals([https, http.url]);
      check(await inUse()).equals(https);
    });

    test('is used at the first of two https addresses that are the '
        'same', () async {
      final container = await withHttps(twice: true);
      final (failure, urls, _) = await moved(container);
      check(failure).isNull();
      check(urls).deepEquals([https, http.url, https]);
      check(await inUse()).equals(https);
    });

    for (final (used, urls) in [
      ('first', [https, http.url]),
      ('second', [http.url, https]),
    ]) {
      test('with its http address saved twice, the $used one moves when it is '
          'the one in use', () async {
        final (container, server) = await signedIn(http);
        await storage.editServerEndpoints(
          server.id,
          (endpoints) => [
            ...endpoints,
            OpenWebUiEndpoint(id: 'again', url: http.url),
          ],
        );
        if (used == 'second') {
          await storage.selectEndpoint(server.id, 'again');
        }
        final (failure, saved, _) = await moved(container, user: 'user-a');
        check(failure).isNull();
        check(saved).deepEquals(urls);
        check(await inUse()).equals(https);
      });
    }

    test('with its http address saved twice, stays as it was when the other '
        'one is chosen meanwhile', () async {
      final (container, server) = await signedIn(http);
      await storage.editServerEndpoints(
        server.id,
        (endpoints) => [
          ...endpoints,
          OpenWebUiEndpoint(id: 'again', url: http.url),
        ],
      );
      final (failure, saved, _) = await moved(
        container,
        user: 'user-a',
        whileChecked: () => storage.selectEndpoint(server.id, 'again'),
      );
      check(saved).deepEquals([http.url, http.url]);
      check(await inUse()).equals(http.url);
      check(failure).equals(
        const ServerAddressProblemFailure(ServerAddressProblem.serverMissing),
      );
    });

    for (final both in [false, true]) {
      test('stays as it was, ${both ? 'with' : 'without'} https saved too, '
          'when the account it is moved for goes meanwhile', () async {
        final container = both
            ? await withHttps()
            : (await signedIn(http)).$1;
        // Another account on the server, reached the same.
        await storage.saveServerConfigs([
          ...await storage.getServerConfigsStrict(),
          http.copyWith(id: 'c'),
        ]);
        Future<List<String>> urls() async => [
          for (final endpoint
              in (await storage.getOpenWebUiRegistryStrict())
                  .servers.single.endpoints)
            endpoint.url,
        ];
        final before = await urls();
        const gone = ServerAddressProblemFailure(
          ServerAddressProblem.serverMissing,
        );
        final (failure, after, _) = await moved(
          container,
          user: 'user-a',
          whileChecked: () => storage.removeAccount('a', thenActivate: 'c'),
        );
        check(failure).equals(gone);
        check(after).deepEquals(before);
        check((await storage.getServerConfigsStrict()).single.url)
            .equals(http.url);

        // Or before anything was read.
        final (late, still, _) = await moved(container, user: 'user-a');
        check(late).equals(gone);
        check(still).deepEquals(before);
      });
    }

    test('stays at another address that is chosen meanwhile', () async {
      final container = await withHttps();
      final server =
          (await storage.getOpenWebUiRegistryStrict()).servers.single.id;
      await storage.editServerEndpoints(
        server,
        (endpoints) => [
          ...endpoints,
          OpenWebUiEndpoint(id: 'home', url: 'http://home.example'),
        ],
      );
      final (failure, urls, _) = await moved(
        container,
        whileChecked: () => storage.selectEndpoint(server, 'home'),
      );
      check(await inUse()).equals('http://home.example');
      check(urls).deepEquals([http.url, https, 'http://home.example']);
      check(failure).equals(
        const ServerAddressProblemFailure(ServerAddressProblem.serverMissing),
      );
    });

    test('has https in use and first in one write', () async {
      final container = await withHttps();
      final server =
          (await storage.getOpenWebUiRegistryStrict()).servers.single.id;
      // Waits for the storage from within the write, and takes https away: the
      // very next one to get there.
      List<String>? found;
      String? used;
      Future<void>? removal;
      final (failure, _, _) = await moved(
        container,
        stillWanted: () {
          if (looks++ == 1) {
            removal = storage.editServerEndpoints(server, (endpoints) {
              found = [for (final endpoint in endpoints) endpoint.url];
              used = storage.endpointSelection[server];
              return [
                for (final endpoint in endpoints)
                  if (endpoint.url != https) endpoint,
              ];
            });
          }
          return true;
        },
      );
      await removal;
      check(failure).isNull();
      check(found).isNotNull().deepEquals([https, http.url]);
      check(used).equals('away');
    });

    // The writes of the address in use to the preferences, counted from 1.
    for (final (which, lost) in <(String, bool Function(int))>[
      ('no', (_) => false),
      ('the first', (write) => write == 1),
      ('any but the first', (write) => write > 1),
      ('any', (_) => true),
    ]) {
      for (final locked in [false, true]) {
        test('is where it was said to be after a restart too, with $which '
            'write of the address in use lost'
            '${locked ? ', and its addresses not saved' : ''}', () async {
          final container = await withHttps();
          final server =
              (await storage.getOpenWebUiRegistryStrict()).servers.single;
          // Kept as chosen, not only as the first.
          await storage.selectEndpoint(server.id, 'away');
          await storage.selectEndpoint(server.id, server.endpoints.first.id);
          final kept = PreferencesStore.instance;
          var writes = 0;
          PreferencesStore.debugOverride(
            kept,
            writeInterceptor: (_, key, _) async =>
                key == PreferenceKeys.openWebUiEndpointHint && lost(++writes)
                ? false
                : null,
          );
          var said = https;
          try {
            final (failure, _, _) = await moved(
              container,
              whileChecked: () async => keychain.locked = locked,
            );
            check(failure).isNull();
          } on StateError {
            said = http.url;
          }
          check(locked && said == https).isFalse();
          check(writes).isGreaterThan(0);
          keychain.locked = false;
          PreferencesStore.debugOverride(kept);
          check(await inUse()).equals(said);
          storage = opened();
          check(await inUse()).equals(said);
        });
      }
    }

    test('stays as it was when it cannot be saved', () async {
      final container = await withHttps();
      await check(
        moved(container, whileChecked: () async => keychain.locked = true),
      ).throws<Object>();
      keychain.locked = false;
      check(await inUse()).equals(http.url);
      check([
        for (final endpoint
            in (await storage.getOpenWebUiRegistryStrict())
                .servers.single.endpoints)
          endpoint.url,
      ]).deepEquals([http.url, https]);
    });

    test('keeps what another window changed of its address meanwhile', () async {
      final trusting = http.copyWith(allowSelfSignedCertificates: true);
      final (container, server) = await signedIn(trusting);
      final (failure, urls, _) = await moved(
        container,
        user: 'user-a',
        chosen: trusting,
        whileChecked: () => storage.editServerEndpoints(
          server.id,
          (endpoints) => [
            OpenWebUiEndpoint(id: endpoints.single.id, url: http.url),
          ],
        ),
      );
      final kept = (await storage.getServerConfigsStrict()).single;
      check(kept.allowSelfSignedCertificates).isFalse();
      check(urls).deepEquals([http.url]);
      check(failure).equals(
        const ServerAddressProblemFailure(ServerAddressProblem.serverMissing),
      );
    });

    test('is not used at https as an edit there comes in just before', () async {
      final container = await withHttps();
      final server =
          (await storage.getOpenWebUiRegistryStrict()).servers.single.id;
      final (failure, urls, _) = await moved(
        container,
        whileChecked: () => storage.editServerEndpoints(
          server,
          (endpoints) => [
            for (final endpoint in endpoints)
              endpoint.id == 'away'
                  ? OpenWebUiEndpoint(
                      id: 'away',
                      url: https,
                      customHeaders: const {'X-Team': 'blue'},
                    )
                  : endpoint,
          ],
        ),
      );
      check(urls).deepEquals([http.url, https]);
      check(failure).equals(
        const ServerAddressProblemFailure(ServerAddressProblem.serverMissing),
      );
      check(await inUse()).equals(http.url);
    });

    test("is not used at https where only another account passes the "
        'proxy', () async {
      final container = await withHttps();
      await storage.saveServerConfigs([
        ...await storage.getServerConfigsStrict(),
        const ServerConfig(id: 'b', name: 'Chat', url: 'http://chat.example'),
      ]);
      final kept = await storage.saveCapturedSessionHeaders(
        const ServerConfig(
          id: 'a',
          name: 'Chat',
          url: https,
          customHeaders: {'Cookie': 'proxy=1'},
        ),
        canCommit: () => true,
      );
      check(kept).isTrue();
      for (final (account, problem) in [
        ('b', ServerAddressProblem.needsSignIn),
        ('a', null),
      ]) {
        final (failure, _, _) = await moved(
          container,
          secure: 'openWebUi',
          needsCookie: true,
          chosen: ServerConfig(
            id: account,
            name: 'Chat',
            url: 'http://chat.example',
          ),
        );
        check(because: account, failure).equals(
          problem == null ? null : ServerAddressProblemFailure(problem),
        );
      }
    });

    test('stays at http while https cannot be used, and says why', () async {
      final container = await withHttps();
      final (failure, urls, _) = await moved(
        container,
        secure: 'badCertificate',
      );
      check(failure).isNotNull();
      check(urls).deepEquals([http.url, https]);
      check(await inUse()).equals(http.url);
    });

    test('with other headers keeps that address, and moves the chosen '
        'one', () async {
      const other = {'X-Team': 'blue'};
      final container = await withHttps(headers: other);
      final (failure, urls, _) = await moved(container, user: 'user-a');
      check(failure).isNull();
      check(urls).deepEquals([https, https]);
      final saved = (await storage.getOpenWebUiRegistryStrict())
          .servers.single.endpoints;
      check([for (final endpoint in saved) endpoint.customHeaders])
          .deepEquals([const {}, other]);
      check(await inUse()).equals(https);
    });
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

final class _InUse extends OpenWebUiRouteResolver {
  _InUse(this.status);

  final OpenWebUiRouteStatus status;

  @override
  OpenWebUiRouteStatus build() => status;
}

typedef _Asked = ({Uri url, bool gate, bool cookie, bool session});

/// Connects every request, whatever host it is for, to a stand-in for the
/// network of [_case].
/// Secure storage that takes nothing while it is [locked].
final class _Keychain extends InMemorySecureKeyValueStore {
  bool locked = false;

  @override
  Future<void> write({required String key, required String? value}) async {
    if (locked) throw StateError('the keychain is locked');
    return super.write(key: key, value: value);
  }
}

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

  /// Done before the first answer at https.
  Future<void> Function()? whileChecked;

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
    if (origin.isScheme('https')) {
      final first = whileChecked;
      whileChecked = null;
      await first?.call();
    }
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
        when origin.isScheme('http') &&
            request.uri.path.endsWith(_case['sendsOn'] as String? ?? '')) {
      response
        ..statusCode = HttpStatus.movedPermanently
        ..headers.set(HttpHeaders.locationHeader, location);
    } else if (_case['secure'] == 'elsewhere') {
      response
        ..statusCode = HttpStatus.found
        ..headers.set(HttpHeaders.locationHeader, 'https://gate.example/login');
    } else if (request.uri.path.contains('/auths') &&
        _case['identity'] != null) {
      switch (_case['identity']) {
        case 'fails':
          response.statusCode = HttpStatus.serviceUnavailable;
        case 'closes':
          (await response.detachSocket(writeHeaders: false)).destroy();
          return;
        default:
          response
            ..headers.contentType = ContentType.html
            ..write('<html></html>');
      }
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
    } else if (_case['secure'] == 'signInPage' ||
        _case['needsCookie'] == true && headers.value('cookie') == null) {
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
