import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_account_security.dart';
import 'package:conduit_core/auth/openwebui_native_session.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_account_client.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/openwebui_session_tokens.dart';
import '../support/sign_out_device.dart';

/// An Open WebUI 0.14.2 session this app renews, from the sign-in that
/// opens it to the sign-out that ends it, against a fake of the server's
/// session routes, over the real storage and the production clients.
void main() {
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
  const email = 'a@example.test';
  const password = 'invented-password-a';

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
    server = FakeOpenWebUiSessions()
      ..users[email] = (id: 'user-a', password: password);
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
    OpenWebUiServerVersions.debugReset();
  });

  Future<SignOutProcess> started() async {
    await device.storage.saveServerConfigs([account]);
    await device.storage.setActiveServerId(account.id);
    return device.start(openWebUi: server);
  }

  Future<SignOutProcess> signedIn() async {
    final process = await started();
    check(
      await process.auth.login(email, password, rememberCredentials: true),
    ).isTrue();
    return process;
  }

  Future<Map<String, String>> stored() => device.secure.readAll();

  Future<Map<String, dynamic>> savedSignIn() async =>
      jsonDecode((await stored())['user_credentials_v2']!)
          as Map<String, dynamic>;

  String? sessionOf(String? token) =>
      token == null ? null : jwtClaims(token)?['sid'] as String?;

  /// The token in use, wherever it is kept: one value, or the places that
  /// disagree.
  Future<String> tokenEverywhere(SignOutProcess process) async {
    final places = {
      'state': process.current.token,
      'mirror': process.container.read(apiAuthTokenMirrorProvider),
      'client': process.container.read(apiServiceProvider)?.authToken,
      'storage': (await stored())['auth_token_v2'],
    };
    check(because: '$places', places.values.toSet()).length.equals(1);
    return places.values.first!;
  }

  group('signing in', () {
    for (final version in ['0.14.2', '0.14.3']) {
      test('a password sign-in on $version keeps a session this app renews, '
          'listed under the kind of device; the password is kept nowhere; '
          '${version == '0.14.2' ? 'the session the sign-in opened is ended' : 'the session the sign-in opened is left to end with its token'}',
          () async {
        server.version = version;
        final process = await signedIn();

        final token = await tokenEverywhere(process);
        check(sessionOf(token)).isNotNull();
        final deviceName = openWebUiSessionNameFor(Platform.operatingSystem);
        final ended = server.requests.where((r) => r.startsWith('DELETE '));
        if (version == '0.14.2') {
          check(server.liveSessionNames('user-a')).deepEquals([deviceName]);
          check(ended).length.equals(1);
        } else {
          // Ending it would drop every live connection of the user's.
          check(ended).isEmpty();
          check(server.liveSessionNames('user-a')).contains(deviceName);
        }
        final saved = await savedSignIn();
        check(saved['authType']).equals(AuthTypes.openWebUiSession);
        check(
          OpenWebUiNativeSession.tryDecode(saved['password'] as String?),
        ).isNotNull().has((s) => s.sessionId, 'session').equals(sessionOf(token)!);
        check(
          (await stored()).values.any((value) => value.contains(password)),
        ).isFalse();
      });
    }

    test('an LDAP sign-in on 0.14.2 keeps a session this app renews too',
        () async {
      final process = await started();

      check(
        await process.auth.ldapLogin(email, password, rememberCredentials: true),
      ).isTrue();

      check(sessionOf(await tokenEverywhere(process))).isNotNull();
      check((await savedSignIn())['authType'])
          .equals(AuthTypes.openWebUiSession);
      check(
        server.requests.where((r) => r == 'POST /api/v1/auths/sessions'),
      ).length.equals(1);
    });

    test('a sign-in asked to remember nothing opens no session to renew, '
        'and keeps none', () async {
      final process = await started();

      check(await process.auth.login(email, password)).isTrue();

      check(sessionOf(await tokenEverywhere(process))).equals('session-1');
      check(
        server.requests.where((r) => r == 'POST /api/v1/auths/sessions'),
      ).isEmpty();
      check((await stored())['user_credentials_v2']).isNull();
    });

    test('on 0.14.1 a sign-in keeps the password as before, and asks for '
        'no session', () async {
      server.version = '0.14.1';
      final process = await signedIn();

      check(sessionOf(await tokenEverywhere(process))).isNull();
      final saved = await savedSignIn();
      check(saved['authType']).equals(AuthTypes.credentials);
      check(saved['password']).equals(password);
      check(server.requests.where((r) => r.contains('/sessions'))).isEmpty();
    });

    final refusals = {
      'lets no app keep a session': (
        (FakeOpenWebUiSessions s) => s.bearerSessions = false,
        SignInFailure.openWebUiAppSessionsDisabled,
      ),
      // An administrator set a window shorter than the sign-in took.
      'counts the sign-in as too old for a session': (
        (FakeOpenWebUiSessions s) => s.signInTooOld = true,
        SignInFailure.openWebUiSignInTooOld,
      ),
    };
    for (final MapEntry(key: name, value: (setUp, failure))
        in refusals.entries) {
      test('a server that $name says so', () async {
        setUp(server);
        final process = await started();

        await check(
          process.auth.login(email, password, rememberCredentials: true),
        ).throws<Exception>();

        check(
          classifySignInFailure(process.current.error ?? ''),
        ).equals(failure);
      });
    }
  });

  /// The auth state once [done] holds for it, awaited as it is published.
  Future<AuthState> until(
    SignOutProcess process,
    bool Function(AuthState state) done,
  ) async {
    final reached = Completer<AuthState>();
    final subscription = process.container.listen<AsyncValue<AuthState>>(
      authStateManagerProvider,
      (_, next) {
        final state = next.value;
        if (state != null && done(state) && !reached.isCompleted) {
          reached.complete(state);
        }
      },
      fireImmediately: true,
    );
    try {
      return await reached.future;
    } finally {
      subscription.close();
    }
  }

  test('on a server from before 0.14.2, the saved password signs in at '
      'start with a sign-in proxy\'s own cookie as configured, though named '
      '"token", from the server\'s kept config', () async {
    server.version = '0.14.1';
    const proxied = ServerConfig(
      id: 'a',
      name: 'A',
      url: 'https://a.example',
      customHeaders: {'Cookie': 'token=proxy-own; theme=dark'},
    );
    await device.storage.saveServerConfigs([proxied]);
    await device.storage.setActiveServerId(proxied.id);
    await device.storage.saveCredentials(
      serverId: proxied.id,
      username: email,
      password: password,
    );
    await device.storage.saveLocalBackendConfig(
      const BackendConfig(version: '0.14.1', serverId: 'a'),
    );

    final process = await device.start(openWebUi: server);

    check(process.current.status).equals(AuthStatus.authenticated);
    check(server.signInCookies).deepEquals(['token=proxy-own; theme=dark']);
  });

  group('a server that changes under a signed-in account', () {
    test('upgraded to 0.14.2: the saved password signs in this once more, '
        'and the session it opens replaces the password', () async {
      server.version = '0.14.1';
      final process = await signedIn();
      server.version = '0.14.2';

      await check(
        process.container.read(apiServiceProvider)!.getCurrentUser(),
      ).throws<Object>();
      final after = await until(process, (s) => sessionOf(s.token) != null);

      check(after.status).equals(AuthStatus.authenticated);
      check(await tokenEverywhere(process)).equals(after.token!);
      check((await savedSignIn())['authType'])
          .equals(AuthTypes.openWebUiSession);
      check(
        (await stored()).values.any((value) => value.contains(password)),
      ).isFalse();
      check(server.requests.where((r) => r.endsWith('/signin'))).length.equals(2);
    });

    test('upgraded behind a sign-in proxy, its kept config still saying '
        '0.14.1: the saved password signs in as the server now answers, '
        'Open WebUI\'s own cookie names left out', () async {
      server.version = '0.14.1';
      const proxied = ServerConfig(
        id: 'a',
        name: 'A',
        url: 'https://a.example',
        customHeaders: {'Cookie': 'token=proxy-own; theme=dark'},
      );
      await device.storage.saveServerConfigs([proxied]);
      await device.storage.setActiveServerId(proxied.id);
      final process = await device.start(openWebUi: server);
      check(
        await process.auth.login(email, password, rememberCredentials: true),
      ).isTrue();
      await device.storage.saveLocalBackendConfig(
        const BackendConfig(version: '0.14.1', serverId: 'a'),
      );
      server.version = '0.14.3';

      await check(
        process.container.read(apiServiceProvider)!.getCurrentUser(),
      ).throws<Object>();
      final after = await until(process, (s) => sessionOf(s.token) != null);

      check(after.status).equals(AuthStatus.authenticated);
      check(server.signInCookies.last).equals('theme=dark');
    });

    // What the build before sessions left on a 0.14.2 server: the password
    // saved, and its 15-minute token, long expired by this start.
    Future<void> savedByTheBuildBefore() async {
      await device.storage.saveServerConfigs([account]);
      await device.storage.setActiveServerId(account.id);
      await device.storage.saveAuthToken(
        sessionToken(user: 'user-a', session: 'session-before', exp: 1),
      );
      await device.storage.saveCredentials(
        serverId: account.id,
        username: email,
        password: password,
      );
    }

    test('a start after the build before sessions, its token expired, the '
        'server answering: the saved password signs in once, and the session '
        'it opens replaces it', () async {
      await savedByTheBuildBefore();

      final process = await device.start(openWebUi: server);
      // As each host does once at launch.
      check(await process.auth.silentLogin()).isTrue();
      final after = process.current;

      check(after.status).equals(AuthStatus.authenticated);
      check(sessionOf(after.token)).isNotNull();
      check(await tokenEverywhere(process)).equals(after.token!);
      check((await savedSignIn())['authType'])
          .equals(AuthTypes.openWebUiSession);
      check(
        (await stored()).values.any((value) => value.contains(password)),
      ).isFalse();
    });

    test('a start after the build before sessions, its token expired, the '
        'server out of reach: the password is kept for when it answers, as '
        'before, and nothing waits on the network', () async {
      await savedByTheBuildBefore();
      server.offline = true;

      final process = await device.start(openWebUi: server);
      // As each host does once at launch.
      check(await process.auth.silentLogin()).isFalse();
      final after = await process.settled();

      check(after.status).not((it) => it.equals(AuthStatus.authenticated));
      check(after.status).not((it) => it.equals(AuthStatus.credentialError));
      final saved = await savedSignIn();
      check(saved['authType']).equals(AuthTypes.credentials);
      check(saved['password']).equals(password);

      server.offline = false;
      check(await process.auth.silentLogin()).isTrue();
      check((await savedSignIn())['authType'])
          .equals(AuthTypes.openWebUiSession);
    });

    test('still 0.14.1, refusing the token the saved password gets too: the '
        'sign-in page after that one sign-in', () async {
      server.version = '0.14.1';
      final process = await signedIn();
      server.refuseTokens = true;

      await check(
        process.container.read(apiServiceProvider)!.getCurrentUser(),
      ).throws<Object>();
      final after = await until(
        process,
        (s) => s.status == AuthStatus.credentialError,
      );

      check(after.hasValidToken).isFalse();
      check(server.requests.where((r) => r.endsWith('/signin'))).length.equals(2);
    });
  });

  group('renewing', () {
    test('a refused token is renewed once for every request it refused, '
        'each request is sent again, and the renewal is the token everywhere',
        () async {
      final process = await signedIn();
      final before = await tokenEverywhere(process);
      server.expireAccessTokens();

      final api = process.container.read(apiServiceProvider)!;
      final users = await Future.wait([
        api.getCurrentUser(),
        api.getCurrentUser(),
      ]);

      check(users.map((u) => u.id)).deepEquals(['user-a', 'user-a']);
      check(server.refreshes).length.equals(1);
      final after = await tokenEverywhere(process);
      check(after).not((it) => it.equals(before));
      check(sameOpenWebUiSession(after, before)).isTrue();
      // The rotated refresh token was saved: the next renewal spends it.
      final session = OpenWebUiNativeSession.tryDecode(
        (await savedSignIn())['password'] as String?,
      )!;
      server.expireAccessTokens();
      await api.getCurrentUser();
      check(server.refreshes.last.refreshToken).equals(session.refreshToken);
      check(server.sessionLive(sessionOf(after)!)).isTrue();
    });

    test('a renewal whose answer never came is sent again with the same '
        'request, in the next process too, and gets the same rotation back',
        () async {
      var process = await signedIn();
      final sid = sessionOf(await tokenEverywhere(process))!;
      server
        ..expireAccessTokens()
        ..dropNextRefreshAnswer = true;
      await check(
        process.container.read(apiServiceProvider)!.getCurrentUser(),
      ).throws<Object>();

      await device.restart();
      process = await device.start(openWebUi: server);
      await process.container.read(apiServiceProvider)!.getCurrentUser();

      check(server.refreshes).length.equals(2);
      check(server.refreshes[1].refreshToken)
          .equals(server.refreshes[0].refreshToken);
      check(server.refreshes[1].requestId)
          .isNotNull()
          .equals(server.refreshes[0].requestId!);
      check(server.sessionLive(sid)).isTrue();
      check(sessionOf(await tokenEverywhere(process))).equals(sid);
    });

    test('a silent sign-in with a saved token read before a renewal keeps '
        'the renewal, in the saved sign-in too', () async {
      final process = await signedIn();
      final began = await tokenEverywhere(process);
      final renewed = await process.auth.renewOpenWebUiSession(began);
      check(renewed).isNotNull().not((it) => it.equals(began));
      // A pasted-token sign-in saved the earlier token.
      await device.secure.write(
        key: 'user_credentials_v2',
        value: jsonEncode({
          'serverId': account.id,
          'username': 'jwt_user',
          'password': began,
          'authType': 'token',
        }),
      );

      check(await process.auth.silentLogin()).isTrue();

      check(await tokenEverywhere(process)).equals(renewed!);
      check((await savedSignIn())['password']).equals(renewed);
    });

    for (final expired in [false, true]) {
      test('a renewal running when the sign-out begins is waited for and never '
          'commits; the session ends at the server and nothing of it is kept'
          '${expired ? ', the token it renews run out' : ''}', () async {
        final process = await signedIn();
        final began = await tokenEverywhere(process);
        // Only the rotation the sign-out would not save is still accepted.
        if (expired) server.expireAccessTokens();
        server.holdRefresh = Completer<void>();
        final renewing = process.auth.renewOpenWebUiSession(began);
        await server.refreshAsked.future;

        final signingOut = process.auth.logout();
        server.holdRefresh!.complete();
        await renewing;
        await signingOut;

        check(server.sessionLive(sessionOf(began)!)).isFalse();
        final kept = await stored();
        check(kept['auth_token_v2']).isNull();
        check(kept['user_credentials_v2']).isNull();
        final after = await process.settled();
        check(after.token).isNull();
        check(after.status).equals(AuthStatus.unauthenticated);
      });
    }

    test('a sign-out that cannot finish, with an earlier one that names nobody, '
        'clears every saved sign-in, and asks each other account\'s server to end the session it deleted, with '
        'what that account\'s requests carry', () async {
      const other = ServerConfig(
        id: 'b',
        name: 'B',
        url: 'https://b.example',
        customHeaders: {'Cookie': 'proxy=b-own'},
      );
      server.users['b@example.test'] = (id: 'user-b', password: 'invented-b');
      final process = await signedIn();
      final sessionA = sessionOf(await tokenEverywhere(process))!;
      check(await process.auth.selectUnauthenticatedServerConfig(other)).isTrue();
      await process.container.read(activeServerProvider.future);
      check(
        await process.auth.login(
          'b@example.test',
          'invented-b',
          rememberCredentials: true,
        ),
      ).isTrue();
      final sessionB = sessionOf(process.current.token)!;
      check(await process.auth.switchToAccount(account.id)).isTrue();
      await process.settled();

      device.webView.purgeSucceeds = false;
      await device.markUnfinishedForAll();
        await process.auth.logout();
      await pumpEventQueue();

      check(process.current.error).isNotNull();
      check(device.markerSet).isTrue();
      final kept = await stored();
      check(kept['auth_token_server_v1:b']).isNull();
      check(kept['user_credentials_server_v1:b']).isNull();
      check(server.sessionLive(sessionA)).isFalse();
      check(server.sessionLive(sessionB)).isFalse();
      check(
        server.signOuts
            .where((it) => it.session == sessionB)
            .map((it) => (it.host, it.cookie)),
      ).deepEquals([('b.example', 'proxy=b-own')]);
    });

    test('a sign-out that cannot finish sends each other account\'s token '
        'only to that account\'s own server, two servers naming the same '
        'user and session included', () async {
      const b = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
      const c = ServerConfig(id: 'c', name: 'C', url: 'https://c.example');
      await device.storage.saveServerConfigs([account, b, c]);
      await device.storage.setActiveServerId(account.id);
      final process = await device.start(openWebUi: server);
      check(
        await process.auth.login(email, password, rememberCredentials: true),
      ).isTrue();
      final tokenB = sessionToken(user: 'user-x', session: 'shared');
      final tokenC = sessionToken(
        user: 'user-x',
        session: 'shared',
        exp: 4102444801,
      );
      await device.secure.write(key: 'auth_token_server_v1:b', value: tokenB);
      await device.secure.write(key: 'auth_token_server_v1:c', value: tokenC);

      device.webView.purgeSucceeds = false;
      await device.markUnfinishedForAll();
        await process.auth.logout();
      await pumpEventQueue();

      check(
        server.signOuts
            .where((it) => it.host != 'a.example')
            .map((it) => (it.host, it.bearer))
            .toSet(),
      ).deepEquals({('b.example', tokenB), ('c.example', tokenC)});
    });

    group('a session a sign-out that cannot finish is ending for another '
        'account', () {
      const b = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
      late SignOutProcess process;
      late String tokenB;

      // A in use, B signed in beside it, B's server also reached at a second
      // saved address.
      setUp(() async {
        server.users['b@example.test'] = (id: 'user-b', password: 'invented-b');
        process = await signedIn();
        check(await process.auth.selectUnauthenticatedServerConfig(b))
            .isTrue();
        await process.container.read(activeServerProvider.future);
        check(
          await process.auth.login(
            'b@example.test',
            'invented-b',
            rememberCredentials: true,
          ),
        ).isTrue();
        tokenB = process.current.token!;
        final registry = await device.storage.getOpenWebUiRegistryStrict();
        final serverOfB = registry.server(registry.account('b')!.serverId)!;
        await device.storage.saveServer(
          OpenWebUiServer(
            id: serverOfB.id,
            name: serverOfB.name,
            endpoints: [
              ...serverOfB.endpoints,
              OpenWebUiEndpoint(id: 'lan', url: 'https://b-lan.example'),
            ],
          ),
        );
        check(await process.auth.switchToAccount(account.id)).isTrue();
        await process.settled();
        device.webView.purgeSucceeds = false;
      });

      Future<bool> tokenSignIn(ServerConfig to, String token) async {
        check(await process.auth.selectUnauthenticatedServerConfig(to))
            .isTrue();
        await process.container.read(activeServerProvider.future);
        try {
          return await process.auth.loginWithApiKey(token);
        } catch (_) {
          return false;
        }
      }

      test('is refused to a token sign-in on its server, through any of its '
          'saved addresses, while its server has not answered; the same ids '
          'on another server sign in', () async {
        server
          ..holdSignOuts = Completer<void>()
          ..holdSignOutsTo = 'b.example';
        await device.markUnfinishedForAll();
        await process.auth.logout();
        await pumpEventQueue();
        device.webView.purgeSucceeds = true;

        check(await tokenSignIn(b, tokenB)).isFalse();
        const lan = ServerConfig(
          id: 'b-lan',
          name: 'B',
          url: 'https://b-lan.example',
        );
        check(await tokenSignIn(lan, tokenB)).isFalse();
        const c = ServerConfig(id: 'c', name: 'C', url: 'https://c.example');
        final twin = sessionToken(user: 'user-b', session: sessionOf(tokenB)!);
        check(await tokenSignIn(c, twin)).isTrue();

        server.holdSignOuts!.complete();
      });

      test('is refused already while the sign-out waits on its own server, '
          'before it asks the other servers', () async {
        server
          ..holdSignOuts = Completer<void>()
          ..holdSignOutsTo = 'a.example';
        await device.markUnfinishedForAll();
        final signingOut = process.auth.logout();
        await server.signOutAsked.future;
        device.webView.purgeSucceeds = true;

        check(await tokenSignIn(b, tokenB)).isFalse();

        server.holdSignOuts!.complete();
        await signingOut;
      });

      test('is no longer refused once its server failed to end it', () async {
        server.failSignOutsTo = 'b.example';
        await device.markUnfinishedForAll();
        await process.auth.logout();
        await pumpEventQueue();
        device.webView.purgeSucceeds = true;

        check(device.storage.isOpenWebUiSessionBeingEnded(b, tokenB))
            .isFalse();
        check(await tokenSignIn(b, tokenB)).isTrue();
      });

      test('stays ended once its server answered', () async {
        await device.markUnfinishedForAll();
        await process.auth.logout();
        await pumpEventQueue();

        check(server.sessionLive(sessionOf(tokenB)!)).isFalse();
        check(device.storage.isOpenWebUiSessionBeingEnded(b, tokenB))
            .isTrue();
      });
    });

    test('a sign-out that cannot finish while another account\'s renewal '
        'is under way ends that account\'s session as renewed', () async {
      const other = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
      server.users['b@example.test'] = (id: 'user-b', password: 'invented-b');
      final process = await signedIn();
      check(await process.auth.selectUnauthenticatedServerConfig(other)).isTrue();
      await process.container.read(activeServerProvider.future);
      check(
        await process.auth.login(
          'b@example.test',
          'invented-b',
          rememberCredentials: true,
        ),
      ).isTrue();
      final sessionB = sessionOf(process.current.token)!;
      check(await process.auth.switchToAccount(account.id)).isTrue();
      await process.settled();
      final ref = process.container.read(Provider<Ref>((ref) => ref));
      server.expireAccessTokens();
      final vaulted = (await stored())['auth_token_server_v1:b']!;

      // B's renewal: its rotation held at the server.
      server.holdRefresh = Completer<void>();
      final renewing = renewVaultedOpenWebUiSession(
        ref,
        'b',
        config: other,
        staleToken: vaulted,
      );
      await server.refreshAsked.future;

      // A's sign-out cannot finish. Where it reads B's token, the read
      // waits until B's rotation has been answered.
      final reading = device.secure.gate('auth_token_server_v1:b');
      device.webView.purgeSucceeds = false;
      await device.markUnfinishedForAll();
        final signingOut = process.auth.logout();
      await Future.any([reading.reached.future, pumpEventQueue(times: 100)]);
      server.holdRefresh!.complete();
      await pumpEventQueue(times: 100);
      unawaited(reading.reached.future.then((_) => reading.release.complete()));
      await signingOut;
      await renewing;
      await pumpEventQueue();

      check(server.sessionLive(sessionB)).isFalse();
    });

    test('an account not in use renews its own session when its client is '
        'asked for, and the account in use renews its own', () async {
      const other = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
      server.users['b@example.test'] = (id: 'user-b', password: 'invented-b');
      final process = await signedIn();
      final sessionA = sessionOf(await tokenEverywhere(process))!;
      // A token of another of A's sessions.
      final began = sessionToken(user: 'user-a', session: 'gone', exp: 1);
      // B is added as an account is: chosen signed out, A kept in its vault.
      check(await process.auth.selectUnauthenticatedServerConfig(other)).isTrue();
      await process.container.read(activeServerProvider.future);
      check(
        await process.auth.login(
          'b@example.test',
          'invented-b',
          rememberCredentials: true,
        ),
      ).isTrue();
      final sessionB = sessionOf(await tokenEverywhere(process))!;
      final ref = process.container.read(Provider<Ref>((ref) => ref));

      // A quarter of an hour on: every access token has run out. Two
      // clients of A asked for at once share one renewal.
      final later = clock.now().add(const Duration(minutes: 20));
      final clientsA = await withClock(
        Clock.fixed(later),
        () => Future.wait([
          openWebUiClientForAccount(ref, account.id),
          openWebUiClientForAccount(ref, account.id),
        ]),
      );
      server.expireAccessTokens();
      await process.container.read(apiServiceProvider)!.getCurrentUser();

      final clientA = clientsA.first;
      check(clientA).isNotNull();
      check(clientsA.last?.authToken).equals(clientA!.authToken);
      check(sessionOf(clientA.authToken)).equals(sessionA);
      check((await stored())['auth_token_server_v1:${account.id}'])
          .equals(clientA.authToken);
      for (final client in clientsA) {
        client?.dispose();
      }
      check(sessionOf(await tokenEverywhere(process))).equals(sessionB);
      check(server.refreshes).length.equals(2);
      check(server.sessionLive(sessionA)).isTrue();
      check(server.sessionLive(sessionB)).isTrue();

      // Refused by the server while the device's clock still counts it
      // valid: A's own client renews it and asks once more.
      final clientNow = await openWebUiClientForAccount(ref, account.id);
      server.expireAccessTokens();
      check((await clientNow!.getCurrentUser()).id).equals('user-a');
      check(sessionOf(clientNow.authToken)).equals(sessionA);
      check((await stored())['auth_token_server_v1:${account.id}'])
          .equals(clientNow.authToken);
      clientNow.dispose();
      check(server.refreshes).length.equals(3);

      // A token of another session than the one A's vault keeps: its
      // refresh token is never sent for it.
      check(
        await renewVaultedOpenWebUiSession(
          ref,
          account.id,
          config: account,
          staleToken: began,
        ),
      ).isNull();
      check(server.refreshes).length.equals(3);
    });

    test('removing an account not in use withdraws a renewal of its session '
        'queued behind the removal: its refresh token is never sent', () async {
      const other = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
      server.users['b@example.test'] = (id: 'user-b', password: 'invented-b');
      final process = await signedIn();
      check(await process.auth.selectUnauthenticatedServerConfig(other)).isTrue();
      await process.container.read(activeServerProvider.future);
      check(
        await process.auth.login(
          'b@example.test',
          'invented-b',
          rememberCredentials: true,
        ),
      ).isTrue();
      final ref = process.container.read(Provider<Ref>((ref) => ref));
      final vaulted = (await stored())['auth_token_server_v1:${account.id}']!;
      final renewer = process.container.read(openWebUiSessionRenewerProvider);

      // A renewal of A's vaulted session asked for while a hold is taken,
      final release = await renewer.holdRenewalsOf([account.id]);
      final renewing = renewVaultedOpenWebUiSession(
        ref,
        account.id,
        config: account,
        staleToken: vaulted,
      ).catchError((Object _) => null);
      // a client of A's own too, its token past its time by now,
      final opening = withClock(
        Clock.fixed(clock.now().add(const Duration(minutes: 20))),
        () => openWebUiClientForAccount(ref, account.id),
      );
      await pumpEventQueue();
      // and A's removal, which holds renewals in turn once that one goes.
      final removalHold = device.holdNextRenewalHold();
      final removing = process.auth.signOutAccount(account.id);
      await removalHold.reached.future;
      removalHold.release.complete();
      await pumpEventQueue();
      release();

      check(await removing).isTrue();
      check(await renewing).isNull();
      check(await opening, because: "a removed account's token").isNull();
      check(server.refreshes).isEmpty();
    });

    test('a hold taken while a renewal asks whether its session is still '
        'its own is waited out too: the refresh is never sent under it',
        () async {
      final process = await signedIn();
      final renewer = process.container.read(openWebUiSessionRenewerProvider);
      final session = OpenWebUiNativeSession.tryDecode(
        (await savedSignIn())['password'] as String,
      )!;
      final api = process.container.read(apiServiceProvider)!;
      final first = await renewer.holdRenewalsOf([account.id]);
      Future<void Function()>? second;
      final renewing = renewer.renew(
        accountId: account.id,
        api: api,
        session: session,
        // Asked once the first hold goes; a second is taken while it asks.
        stillOwned: () async {
          if (second == null) {
            second = renewer.holdRenewalsOf([account.id]);
            await second;
          }
          return true;
        },
      );
      first();
      await pumpEventQueue();

      check(server.refreshes).isEmpty();
      (await second!)();
      await renewing;
      renewer.release(session.refreshToken);
      check(server.refreshes).length.equals(1);
    });

    test('a request refused while its token is renewed ahead of time waits '
        'for that renewal and is answered with its token; one refresh',
        () async {
      final process = await signedIn();
      final began = await tokenEverywhere(process);
      server.holdRefresh = Completer<void>();
      final ahead = withClock(
        Clock.fixed(clock.now().add(const Duration(minutes: 14))),
        process.auth.renewBrowserSessionIfExpiring,
      );
      await server.refreshAsked.future;

      final refused = process.auth.renewOpenWebUiSession(began);
      server.holdRefresh!.complete();
      final renewed = await refused;
      await ahead;

      check(renewed).isNotNull().not((it) => it.equals(began));
      check(await tokenEverywhere(process)).equals(renewed!);
      check(server.refreshes).length.equals(1);
    });

    test('back in the app offline, with the device clock past the token\'s '
        'time: nothing changes, since the device clock is no refusal',
        () async {
      final process = await signedIn();
      final began = await tokenEverywhere(process);
      server.refreshOffline = true;

      await withClock(
        Clock.fixed(clock.now().add(const Duration(minutes: 20))),
        process.auth.renewBrowserSessionIfExpiring,
      );
      await process.settled();

      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).equals(began);
    });

    for (final atRefresh in [false, true]) {
      test('a renewal whose ${atRefresh ? 'refresh' : 'token check'} meets a '
          'sign-in proxy\'s page keeps the session and its refresh token, '
          'shows the proxy\'s need, and renews once the proxy lets it '
          'through', () async {
        final process = await signedIn();
        final began = await tokenEverywhere(process);
        final saved = await savedSignIn();
        server.expireAccessTokens();
        if (atRefresh) {
          server.proxyPageOnRefresh = true;
        } else {
          server.proxyPageOnUserChecks = true;
        }

        await check(
          process.container.read(apiServiceProvider)!.dio.get<dynamic>(
            '/api/v1/chats/',
          ),
        ).throws<Object>();
        await process.settled();

        check(process.current.status).equals(AuthStatus.error);
        check(process.current.token).equals(began);
        check(await savedSignIn()).deepEquals(saved);
        check((await stored())['auth_token_v2']).equals(began);

        server
          ..proxyPageOnUserChecks = false
          ..proxyPageOnRefresh = false;
        final renewed = await process.auth.renewOpenWebUiSession(began);
        check(renewed).isNotNull();
        check(
          sessionOf(await tokenEverywhere(process)),
        ).equals(sessionOf(began));
        check(server.sessionLive(sessionOf(began)!)).isTrue();
      });
    }

    test('a rotation whose token check failed offline is asked for again '
        'with the same request once the network is back, its access token '
        'run out meanwhile, and signs nobody out', () async {
      final process = await signedIn();
      final began = await tokenEverywhere(process);
      final sid = sessionOf(began)!;
      server
        ..expireAccessTokens()
        ..userChecksOffline = true;
      check(await process.auth.renewOpenWebUiSession(began)).isNull();

      server
        ..userChecksOffline = false
        ..expireAccessTokens();
      final renewed = await process.auth.renewOpenWebUiSession(began);

      check(renewed).isNotNull();
      check(sessionOf(await tokenEverywhere(process))).equals(sid);
      check(process.current.status).equals(AuthStatus.authenticated);
      check(server.refreshes).length.equals(2);
      check(server.refreshes[1].refreshToken)
          .equals(server.refreshes[0].refreshToken);
      check(server.refreshes[1].requestId)
          .isNotNull()
          .equals(server.refreshes[0].requestId!);
      check(server.sessionLive(sid)).isTrue();
    });

    for (final (step, atRefresh) in [
      ('refresh', true),
      ('token check', false),
    ]) {
      test('a renewal of A whose $step meets a sign-in proxy\'s page after the '
          'user switched to B leaves B as it is', () async {
        const other = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
        server.users['b@example.test'] = (id: 'user-b', password: 'invented-b');
        final process = await signedIn();
        check(await process.auth.selectUnauthenticatedServerConfig(other)).isTrue();
        await process.container.read(activeServerProvider.future);
        check(
          await process.auth.login(
            'b@example.test',
            'invented-b',
            rememberCredentials: true,
          ),
        ).isTrue();
        check(await process.auth.switchToAccount(account.id)).isTrue();
        await process.settled();
        server.holdRefresh = Completer<void>();
        final renewingA = withClock(
          Clock.fixed(clock.now().add(const Duration(minutes: 14))),
          process.auth.renewBrowserSessionIfExpiring,
        );
        await server.refreshAsked.future;

        check(await process.auth.switchToAccount(other.id)).isTrue();
        final onB = await process.settled();
        final seen = <AuthStatus>[];
        final watching = process.container.listen<AsyncValue<AuthState>>(
          authStateManagerProvider,
          (_, next) {
            if (next.value case final state?) seen.add(state.status);
          },
        );
        addTearDown(watching.close);
        if (atRefresh) {
          server.proxyPageOnRefresh = true;
        } else {
          server.proxyPageOnUserChecks = true;
        }
        server.holdRefresh!.complete();
        await renewingA;
        await pumpEventQueue();

        check(seen).not((it) => it.contains(AuthStatus.error));
        check(process.current.status).equals(onB.status);
        check(process.current.token).equals(onB.token);
        check(sessionOf(onB.token)).isNotNull();
      });
    }

    test('a sign-in begun while coming back to the app reads the saved '
        'sign-in is never superseded by the renewal that read was for',
        () async {
      final process = await signedIn();
      final later = clock.now().add(const Duration(minutes: 14));
      final first = device.secure.gate('user_credentials_v2');
      final renewing = withClock(
        Clock.fixed(later),
        process.auth.renewBrowserSessionIfExpiring,
      );
      await first.reached.future;
      final second = device.secure.gate('user_credentials_v2');
      first.release.complete();
      await second.reached.future;

      final signingIn = process.auth.login(
        email,
        password,
        rememberCredentials: true,
      );
      await pumpEventQueue();
      second.release.complete();
      await renewing;

      check(await signingIn).isTrue();
      final after = await process.settled();
      check(after.status).equals(AuthStatus.authenticated);
      check(server.refreshes).isEmpty();
    });

    test('a sign-in begun while the old token is kept is never superseded '
        'by a renewal of that token the server refused meanwhile', () async {
      final process = await signedIn();
      final kept = process.current.token!;

      final signingIn = process.auth.login(
        email,
        password,
        rememberCredentials: true,
      );
      final renewing = process.auth.renewOpenWebUiSession(kept);

      check(await signingIn).isTrue();
      await renewing;
      final after = await process.settled();
      check(after.status).equals(AuthStatus.authenticated);
      check(server.refreshes).isEmpty();
    });

    test('coming back to the app with the token run out by the device\'s '
        'clock, while the saved sign-in cannot be read a second time, '
        'changes nothing and shows nothing', () async {
      final process = await signedIn();
      final token = process.current.token!;
      final saved = await savedSignIn();
      final first = device.secure.gate('user_credentials_v2');
      final renewing = withClock(
        Clock.fixed(clock.now().add(const Duration(minutes: 16))),
        process.auth.renewBrowserSessionIfExpiring,
      );
      await first.reached.future;
      device.secure.unreadableKey = 'user_credentials_v2';
      first.release.complete();
      await renewing;
      device.secure.unreadableKey = null;

      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).equals(token);
      check(await savedSignIn()).deepEquals(saved);
      check(server.refreshes).isEmpty();
    });

    test('a refusal while the saved sign-in cannot be read shows nothing and '
        'keeps everything, and the next one, once it can, renews', () async {
      final process = await signedIn();
      final token = process.current.token!;
      final saved = await savedSignIn();
      final seen = <AuthStatus>[];
      final watching = process.container.listen<AsyncValue<AuthState>>(
        authStateManagerProvider,
        (_, next) {
          if (next.value case final state?) seen.add(state.status);
        },
      );
      addTearDown(watching.close);
      final api = process.container.read(apiServiceProvider)!;
      server.expireAccessTokens();
      device.secure.unreadableKey = 'user_credentials_v2';

      await check(api.getCurrentUser()).throws<Object>();
      await pumpEventQueue();
      device.secure.unreadableKey = null;
      check(seen).not((it) => it.contains(AuthStatus.error));
      check(process.current.token).equals(token);
      check(await savedSignIn()).deepEquals(saved);
      check(server.refreshes).isEmpty();

      check((await api.getCurrentUser()).id).equals('user-a');
      check(process.current.token).not((it) => it.equals(token));
      check(sameOpenWebUiSession(process.current.token!, token)).isTrue();
    });

    for (final browser in [false, true]) {
      test('a wrong code for a two-step change, '
          '${browser ? 'signed in through the browser' : 'with an app session'}'
          ', is sent once and renews nothing', () async {
        final process = await signedIn();
        final token = process.current.token!;
        if (browser) {
          await device.storage.saveCredentials(
            serverId: account.id,
            username: 'jwt_user',
            password: token,
            authType: AuthTypes.ssoBrowser,
          );
        }
        final saved = await savedSignIn();
        final seen = <AuthStatus>[];
        final watching = process.container.listen<AsyncValue<AuthState>>(
          authStateManagerProvider,
          (_, next) {
            if (next.value case final state?) seen.add(state.status);
          },
        );
        addTearDown(watching.close);
        final api = process.container.read(apiServiceProvider)!;

        await check(api.startTwoStepReplacement('000000'))
            .throws<OpenWebUiTwoStepChangeException>(
              (it) => it
                  .has((e) => e.failure, 'failure')
                  .equals(OpenWebUiTwoStepChangeFailure.invalidCode),
            );
        await pumpEventQueue();

        check(server.twoStepCodes).deepEquals(['000000']);
        check(server.refreshes).isEmpty();
        check(process.current.token).equals(token);
        check(seen).not((it) => it.contains(AuthStatus.error));
        check(await savedSignIn()).deepEquals(saved);
      });
    }

    test('a token run out, refused as Open WebUI refuses it ("401 '
        'Unauthorized"), is renewed at the first refusal and the request '
        'answered', () async {
      final process = await signedIn();
      final token = process.current.token!;
      final api = process.container.read(apiServiceProvider)!;
      server.expireAccessTokens();

      check((await api.getCurrentUser()).id).equals('user-a');
      check(server.refreshes).length.equals(1);
      check(process.current.token).not((it) => it.equals(token));
      check(sameOpenWebUiSession(process.current.token!, token)).isTrue();
    });

    test('a two-step change sent with a token that ran out is renewed and '
        'sent once more', () async {
      final process = await signedIn();
      final token = process.current.token!;
      final api = process.container.read(apiServiceProvider)!;
      server.expireAccessTokens();

      final step = await api.startTwoStepReplacement(server.twoStepCode);

      check(step.kind).equals(OpenWebUiTwoStepKind.enroll);
      check(
        server.requests.where((r) => r == 'POST /api/v1/auths/mfa/replace'),
      ).length.equals(2);
      check(server.twoStepCodes).deepEquals([server.twoStepCode]);
      check(server.refreshes).length.equals(1);
      check(sameOpenWebUiSession(process.current.token!, token)).isTrue();
    });

    test('a renewal that meets a sign-in proxy\'s page while the user signs '
        'out never shows the proxy\'s need over the sign-out', () async {
      final process = await signedIn();
      server.holdRefresh = Completer<void>();
      final renewing = withClock(
        Clock.fixed(clock.now().add(const Duration(minutes: 14))),
        process.auth.renewBrowserSessionIfExpiring,
      );
      await server.refreshAsked.future;
      final seen = <AuthStatus>[];
      final watching = process.container.listen<AsyncValue<AuthState>>(
        authStateManagerProvider,
        (_, next) {
          if (next.value case final state?) seen.add(state.status);
        },
      );
      addTearDown(watching.close);

      final signingOut = process.auth.logout();
      await pumpEventQueue();
      server.proxyPageOnRefresh = true;
      server.holdRefresh!.complete();
      await renewing;
      await signingOut;

      check(seen).not((it) => it.contains(AuthStatus.error));
      check(process.current.status).equals(AuthStatus.unauthenticated);
    });

    test('offline when the token runs out, the account stays signed in, its '
        'session kept, and renews once the network is back', () async {
      final process = await signedIn();
      final saved = await savedSignIn();
      server
        ..expireAccessTokens()
        ..refreshOffline = true;
      final api = process.container.read(apiServiceProvider)!;

      await check(api.getCurrentUser()).throws<Object>();
      await process.settled();

      check(process.current.status)
        ..not((it) => it.equals(AuthStatus.credentialError))
        ..not((it) => it.equals(AuthStatus.unauthenticated));
      check(await savedSignIn()).deepEquals(saved);

      server.refreshOffline = false;
      check((await api.getCurrentUser()).id).equals('user-a');
    });
  });

  group('ending', () {
    Future<void> checkSignedOutForGood(SignOutProcess process) async {
      final after = await process.settled();
      check(after.token).isNull();
      check(
        classifySignInFailure(after.error ?? ''),
      ).equals(SignInFailure.openWebUiSessionEnded);
      final kept = await stored();
      check(kept['user_credentials_v2']).isNull();
      check(kept['auth_token_v2']).isNull();
    }

    test('a session revoked from the web signs the app out at its next '
        'refusal; no password signs it back in', () async {
      final process = await signedIn();
      server.revoke(sessionOf(await tokenEverywhere(process))!);

      await check(
        process.container.read(apiServiceProvider)!.getCurrentUser(),
      ).throws<Object>();

      await checkSignedOutForGood(process);
      check(server.requests.where((r) => r.endsWith('/signin'))).length.equals(1);
    });

    test('a refresh token spent twice revokes the session, and the app '
        'signs out', () async {
      final process = await signedIn();
      final copy = (await stored())['user_credentials_v2']!;
      server.expireAccessTokens();
      await process.container.read(apiServiceProvider)!.getCurrentUser();
      // The rotated refresh token is lost: the spent one comes back.
      await device.secure.write(key: 'user_credentials_v2', value: copy);
      server.expireAccessTokens();

      await check(
        process.container.read(apiServiceProvider)!.getCurrentUser(),
      ).throws<Object>();

      await checkSignedOutForGood(process);
    });

    test('signing out ends the session at the server and leaves its '
        'refresh token nowhere', () async {
      final process = await signedIn();
      final sid = sessionOf(await tokenEverywhere(process))!;
      final refresh = OpenWebUiNativeSession.tryDecode(
        (await savedSignIn())['password'] as String?,
      )!.refreshToken;

      await process.auth.logout();

      check(server.sessionLive(sid)).isFalse();
      check(
        (await stored()).values.any((value) => value.contains(refresh)),
      ).isFalse();
    });
  });
}
