import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:dio/dio.dart' show Options;
import 'package:test/test.dart';

import '../support/cookie_proxy.dart';
import '../support/fake_openwebui_sessions.dart';
import '../support/sign_out_device.dart';

/// A client only ever carries the session of the account it was made for,
/// whatever happens to the account in use while it is asked.
void main() {
  const people = {'a': 'a@example.test', 'b': 'b@example.test'};
  late SignOutDevice device;
  late Map<String, CookieProxy> servers;
  late SignOutProcess process;

  final sockets = <({String account, String? token})>[];

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    sockets.clear();
  });
  tearDown(() async {
    for (final server in servers.values.toSet()) {
      await server.close();
    }
    await device.close();
    OpenWebUiServerVersions.debugReset();
    PreferencesStore.debugReset();
  });

  /// The account whose session [token] is.
  String? ownerOf(String? token) =>
      switch (token == null ? null : jwtClaims(token)?['id']) {
        'user-a' => 'a',
        'user-b' => 'b',
        _ => null,
      };

  Future<void> bothSignedIn({
    required bool oneServer,
    String version = '0.14.3',
  }) async {
    device = await SignOutDevice.open();
    FakeOpenWebUiSessions sessions() => FakeOpenWebUiSessions(version: version)
      ..users[people['a']!] = (id: 'user-a', password: 'invented-a')
      ..users[people['b']!] = (id: 'user-b', password: 'invented-b');
    final first = await CookieProxy.start(sessions());
    servers = {
      'a': first,
      'b': oneServer ? first : await CookieProxy.start(sessions()),
    };
    for (final account in people.keys) {
      servers[account]!.people['proxy_session=$account'] = people[account]!;
    }
    await device.storage.saveServerConfigs([
      for (final account in people.keys)
        ServerConfig(
          id: account,
          name: account,
          url: servers[account]!.url,
          customHeaders: {'Cookie': 'proxy_session=$account'},
        ),
    ]);
    await device.storage.setActiveServerId('a');
    process = await device.start(
      openWebUi: Loopback(),
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        socketServiceFactoryProvider.overrideWithValue(({
          required serverConfig,
          required authToken,
          required websocketOnly,
          required allowWebsocketUpgrade,
          required allowPolling,
        }) {
          sockets.add((account: serverConfig.id, token: authToken));
          return _Socket(serverConfig, authToken);
        }),
      ],
    );
    for (final account in ['a', 'b']) {
      if (account == 'b') await process.auth.switchToAccount('b');
      await process.container.read(activeServerProvider.future);
      check(
        await process.auth.login(
          people[account]!,
          'invented-$account',
          rememberCredentials: true,
        ),
      ).isTrue();
    }
    await process.auth.switchToAccount('a');
    await process.settled();
  }

  /// [account] in use, its live connection made.
  Future<void> use(String account) async {
    await process.auth.switchToAccount(account);
    await process.settled();
    await process.container.read(activeServerProvider.future);
    await process.container.read(socketServiceManagerProvider.future);
  }

  /// Has the live client, the health check and the live connection asked at
  /// every change of anything they follow while [change] runs, and once before
  /// and after.
  Future<void> askingAllAlong(Future<void> Function() change) async {
    final container = process.container;
    for (final server in servers.values) {
      server.received.clear();
    }
    sockets.clear();
    final asks = <Future<void>>[];
    void ask() {
      if (container.read(apiServiceProvider) case final api?) {
        asks.add(
          api.dio
              .get<Object?>(
                '/api/v1/meanwhile',
                options: Options(
                  headers: {CookieProxy.askedBy: api.serverConfig.id},
                ),
              )
              .then((_) {}, onError: (Object _) {}),
        );
      }
      asks.add(
        container
            .read(connectivityServiceProvider)
            .checkNow()
            .then((_) {}, onError: (Object _) {}),
      );
    }

    final watches = [
      container.listen(activeServerProvider, (_, _) => ask()),
      container.listen(authStateManagerProvider, (_, _) => ask()),
      container.listen(apiAuthTokenMirrorProvider, (_, _) => ask()),
      container.listen(authTokenProvider3, (_, _) => ask()),
      container.listen(apiServiceProvider, (_, _) => ask()),
      container.listen(socketServiceManagerProvider, (_, _) {}),
    ];
    ask();
    await change();
    ask();
    await pumpEventQueue();
    await Future.wait(asks);
    for (final watch in watches) {
      watch.close();
    }
  }

  void eachCarriedItsOwn() {
    for (final server in servers.values.toSet()) {
      for (final request in server.received) {
        final whose = ownerOf(request.token);
        if (request.token != null) {
          check(because: '$request', whose).isNotNull();
          check(
            because: '$request, of $whose',
            servers[whose]!.url,
          ).equals(server.url);
        }
        if (request.path != '/api/v1/meanwhile') continue;
        check(because: '$request', whose).equals(request.account);
        check(
          because: '$request',
          request.cookie,
        ).equals('proxy_session=${request.account}');
      }
    }
    for (final socket in sockets) {
      check(because: '$socket', ownerOf(socket.token)).equals(socket.account);
    }
  }

  for (final oneServer in [false, true]) {
    final where = oneServer ? 'on one server' : 'on two servers';
    test('a switch between accounts $where', () async {
      await bothSignedIn(oneServer: oneServer);
      await askingAllAlong(() async {
        await use('b');
        await use('a');
      });
      eachCarriedItsOwn();
      check(servers['b']!.received.where((it) => it.account == 'b'))
          .isNotEmpty();
      check(sockets.map((it) => it.account).toSet()).deepEquals({'a', 'b'});
    });

    test('a switch while the session in use is renewed, $where', () async {
      await bothSignedIn(oneServer: oneServer);
      final asked = Completer<void>();
      final held = Completer<void>();
      servers['a']!.server.expireAccessTokens();
      servers['a']!.hooks['POST /api/v1/auths/sessions/refresh'] = () {
        asked.complete();
        return held.future;
      };
      await askingAllAlong(() async {
        await asked.future;
        final switching = use('b');
        held.complete();
        await switching;
      });
      eachCarriedItsOwn();
    });

    test('a sign-out, then the other account, $where', () async {
      await bothSignedIn(oneServer: oneServer);
      await askingAllAlong(() async {
        await process.auth.logout();
        await use('b');
      });
      eachCarriedItsOwn();
    });

    test('a sign-in given up for the other account, $where', () async {
      await bothSignedIn(oneServer: oneServer);
      final asked = Completer<void>();
      final held = Completer<void>();
      servers['a']!.hooks['POST /api/v1/auths/signin'] = () {
        asked.complete();
        return held.future;
      };
      await askingAllAlong(() async {
        final signingIn = process.auth
            .login(people['a']!, 'invented-a')
            .onError((_, _) => false);
        await asked.future;
        await use('b');
        held.complete();
        check(await signingIn).isFalse();
      });
      eachCarriedItsOwn();
      // The client in use has its session still.
      check(ownerOf(process.container.read(apiServiceProvider)?.authToken))
          .equals('b');
    });

    test(
      'another service takes over, then the other account, $where',
      () async {
        await bothSignedIn(oneServer: oneServer);
        await askingAllAlong(() async {
          await process.auth.parkActiveAccount();
          await use('b');
        });
        eachCarriedItsOwn();
      },
    );
  }

  test('a cold start with a removed account still the one chosen', () async {
    device = await SignOutDevice.open();
    final sessions = FakeOpenWebUiSessions(version: '0.14.3')
      ..users[people['a']!] = (id: 'user-a', password: 'invented-a');
    servers = {'a': await CookieProxy.start(sessions)};
    servers['a']!.people['proxy_session=a'] = people['a']!;
    await device.storage.saveServerConfigs([
      ServerConfig(
        id: 'a',
        name: 'a',
        url: servers['a']!.url,
        customHeaders: const {'Cookie': 'proxy_session=a'},
      ),
    ]);
    await device.storage.setActiveServerId('a');
    process = await device.start(openWebUi: Loopback());
    await process.container.read(activeServerProvider.future);
    check(await process.auth.login(people['a']!, 'invented-a')).isTrue();
    await process.settled();

    await device.restart();
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'removed');
    process = await device.start(openWebUi: Loopback());
    await process.settled();
    await process.container.read(activeServerProvider.future);
    check(process.current.isAuthenticated).isTrue();
    check(ownerOf(process.container.read(apiServiceProvider)?.authToken))
        .equals('a');
  });
}

final class _Socket implements SocketService {
  _Socket(this.serverConfig, this.token);

  @override
  final ServerConfig serverConfig;
  final String? token;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
