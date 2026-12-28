import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart' show AsyncValue;
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/fake_sign_in_proxy.dart';
import '../support/sign_out_device.dart';

/// A web sign-in on Open WebUI 0.14.2 and later behind a sign-in proxy whose
/// session, kept with the account, has run out: the core says so, the host
/// signs in at the proxy, and the sign-in begins again with what that left.
void main() {
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  late FakeSignInProxy proxy;
  const email = 'a@example.test';
  const kept = 'proxy_session=first';
  const account = ServerConfig(
    id: 'a',
    name: 'A',
    url: 'https://a.example',
    customHeaders: {'Cookie': kept, 'X-Team': 'blue'},
  );
  const other = ServerConfig(
    id: 'b',
    name: 'B',
    url: 'https://b.example',
    customHeaders: {'Cookie': 'proxy_session=other'},
  );
  const fresh = {'proxy_session': 'second'};

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
    server = FakeOpenWebUiSessions()
      ..users[email] = (id: 'user-a', password: 'invented-password-a');
    proxy = FakeSignInProxy(server);
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
    OpenWebUiServerVersions.debugReset();
  });

  Future<SignOutProcess> started([ServerConfig account = account]) async {
    await device.storage.saveServerConfigs([account, other]);
    await device.storage.setActiveServerId(account.id);
    return device.start(openWebUi: proxy);
  }

  Future<Map<String, String?>> cookies() async => {
    for (final config in await device.storage.getServerConfigsStrict())
      config.id: config.customHeaders['Cookie'],
  };
  final untouched = {'a': kept, 'b': 'proxy_session=other'};

  Future<void> failsWith(
    Future<Object?> attempt,
    OpenWebUiWebSignInFailure failure,
  ) => check(attempt).throws<OpenWebUiWebSignInException>(
    (e) => e.has((e) => e.failure, 'failure').equals(failure),
  );

  /// The proxy's refusal, as the host gets it.
  Future<OpenWebUiWebSignInException> turnedAway(SignOutProcess process) async {
    try {
      await process.auth.beginOpenWebUiWebSignIn();
    } on OpenWebUiWebSignInException catch (error) {
      check(error.failure)
          .equals(OpenWebUiWebSignInFailure.proxySignInRequired);
      return error;
    }
    throw StateError('the proxy let it through');
  }

  String approved() => server.approve(server.webSignIns.keys.last, email);

  for (final plainly in [false, true]) {
    test(
      'a proxy that turns the request away'
      '${plainly ? ' with a bare 401' : ''} is told apart from the server, '
      'and with its fresh cookies the account signs in and keeps them',
      () async {
        final process = await started();
        proxy
          ..live = 'second'
          ..refusesPlainly = plainly;

        final at = await turnedAway(process);
        check(server.webSignIns).isEmpty();
        check(await cookies()).deepEquals(untouched);

        await process.auth.beginOpenWebUiWebSignIn(
          // The proxy's window is a browser: Open WebUI's own come along.
          atProxy: OpenWebUiProxySignIn(at, {
            ...fresh,
            'token': 'web',
            'owui-session': 'web',
          }),
        );
        check(await cookies()).deepEquals(untouched);
        // What a request goes out with, from the moment it shows signed in.
        final sent = <String?>[];
        final shows = process.container.listen<AsyncValue<AuthState>>(
          authStateManagerProvider,
          (_, next) {
            if (next.value?.isAuthenticated != true) return;
            sent.add(
              process.container
                  .read(apiServiceProvider)
                  ?.serverConfig
                  .customHeaders['Cookie'],
            );
          },
        );
        addTearDown(shows.close);
        check(await process.auth.completeOpenWebUiWebSignIn(approved()))
            .isTrue();
        check(sent).isNotEmpty();
        check(sent).every((it) => it.equals('proxy_session=second'));

        check(await cookies())
            .deepEquals({'a': 'proxy_session=second', 'b': untouched['b']});
        await process.container.read(activeServerProvider.future);
        final api = process.container.read(apiServiceProvider)!;
        check(api.serverConfig.customHeaders)
            .deepEquals({'Cookie': 'proxy_session=second', 'X-Team': 'blue'});
        check(api.authToken).equals(process.current.token);
        check(process.current.isAuthenticated).isTrue();
      },
    );
  }

  test(
    'cancelled, refused by the server or by the proxy again, or overtaken '
    'by another account, it leaves the account\'s cookies as they were',
    () async {
      final process = await started();
      proxy.live = 'second';
      Future<void> begin() async {
        final at = await turnedAway(process);
        await process.auth
            .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh));
      }

      final at = await turnedAway(process);

      await check(
        process.auth.beginOpenWebUiWebSignIn(
          atProxy: OpenWebUiProxySignIn(at, {'proxy_session': 'wrong'}),
        ),
      ).throws<OpenWebUiWebSignInException>(
        (e) => e
          ..has((e) => e.failure, 'failure')
              .equals(OpenWebUiWebSignInFailure.proxySignInRequired)
          ..has((e) => e.request?.through, 'cookies kept').isNull(),
      );
      check(await cookies()).deepEquals(untouched);

      await begin();
      final cancelled = approved();
      process.auth.cancelOpenWebUiWebSignIn();
      await failsWith(
        process.auth.completeOpenWebUiWebSignIn(cancelled),
        OpenWebUiWebSignInFailure.expired,
      );
      check(await cookies()).deepEquals(untouched);

      await begin();
      final refused = approved();
      server.webSignIns.values.last['consumed'] = true;
      await failsWith(
        process.auth.completeOpenWebUiWebSignIn(refused),
        OpenWebUiWebSignInFailure.refused,
      );
      check(await cookies()).deepEquals(untouched);

      await begin();
      final late = approved();
      await device.storage.setActiveServerId(other.id);
      await failsWith(
        process.auth.completeOpenWebUiWebSignIn(late),
        OpenWebUiWebSignInFailure.superseded,
      );
      check(await cookies()).deepEquals(untouched);
    },
  );

  test('a proxy that renews its cookie while the page is open is passed with '
      'the one the window has at the end, which is kept', () async {
    final process = await started();
    proxy.live = 'second';
    final at = await turnedAway(process);
    await process.auth
        .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh));
    proxy.live = 'third';
    check(
      await process.auth.completeOpenWebUiWebSignIn(
        approved(),
        proxyCookies: {'proxy_session': 'third', 'owui-session': 'web'},
      ),
    ).isTrue();
    check(await cookies())
        .deepEquals({'a': 'proxy_session=third', 'b': untouched['b']});
  });

  test('a proxy that takes the cookie it had, and renews it while the page is '
      'open, is passed with the new one', () async {
    final process = await started();
    proxy.live = 'second';
    final at = await turnedAway(process);
    proxy.live = 'first';
    await process.auth.beginOpenWebUiWebSignIn(
      atProxy: OpenWebUiProxySignIn(at, {'proxy_session': 'first'}),
    );
    proxy.live = 'third';
    check(
      await process.auth.completeOpenWebUiWebSignIn(
        approved(),
        proxyCookies: {'proxy_session': 'third'},
      ),
    ).isTrue();
    check((await cookies())['a']).equals('proxy_session=third');
  });

  test('a proxy that takes the cookie it had lets the account sign in also '
      'when the device can\'t write its servers: nothing of them changed',
      () async {
    final process = await started();
    proxy.live = 'second';
    final at = await turnedAway(process);
    proxy.live = 'first';
    await process.auth.beginOpenWebUiWebSignIn(
      atProxy: OpenWebUiProxySignIn(at, {'proxy_session': 'first'}),
    );
    device.secure.unwritableKey = 'openwebui_registry_v1';
    check(await process.auth.completeOpenWebUiWebSignIn(approved())).isTrue();
    device.secure.unwritableKey = null;
    check(process.current.isAuthenticated).isTrue();
    check(await cookies()).deepEquals(untouched);
  });

  test('cookies that come with the callback of a sign-in no proxy turned away '
      'are not taken', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    check(
      await process.auth.completeOpenWebUiWebSignIn(
        approved(),
        proxyCookies: {'proxy_session': 'made-up'},
      ),
    ).isTrue();
    check(await cookies()).deepEquals(untouched);
  });

  test('a commit that fails puts the earlier cookies back', () async {
    final process = await started();
    proxy.live = 'second';
    final at = await turnedAway(process);
    await process.auth
        .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh));
    device.commitFailsAfterShown = true;

    // Told either way, as a false or a throw.
    check(
      await process.auth
          .completeOpenWebUiWebSignIn(approved())
          .then((committed) => committed, onError: (Object _) => false),
    ).isFalse();

    check(process.current.isAuthenticated).isFalse();
    check(await cookies()).deepEquals(untouched);
  });

  test('signed out in Conduit, which forgets the proxy session, the account '
      'signs in through the proxy again and keeps the new one', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    await process.auth.completeOpenWebUiWebSignIn(approved());
    check(process.current.isAuthenticated).isTrue();
    await process.auth.logout();
    check((await cookies())['a']).isNull();

    final at = await turnedAway(process);
    proxy.live = 'second';
    await process.auth
        .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh));
    check((await cookies())['a']).isNull();
    check(await process.auth.completeOpenWebUiWebSignIn(approved())).isTrue();

    check(process.current.isAuthenticated).isTrue();
    check((await cookies())['a']).equals('proxy_session=second');
    await process.container.read(activeServerProvider.future);
    check(
      process.container
          .read(apiServiceProvider)!
          .serverConfig
          .customHeaders['Cookie'],
    ).equals('proxy_session=second');
  });

  // A window of a server before 0.14.2 reads its token itself: it is the
  // account's only if that is still reached as when the window opened.
  for (final (what, now, works) in [
    ('unchanged', account, true),
    (
      'saved with a slash at the end',
      account.copyWith(url: '${account.url}/'),
      true,
    ),
    (
      'behind another proxy session',
      account.copyWith(
        customHeaders: const {'Cookie': 'proxy_session=new', 'X-Team': 'blue'},
      ),
      false,
    ),
    (
      'at another address',
      account.copyWith(url: 'https://moved.example'),
      false,
    ),
  ]) {
    test('a token from a window is ${works ? 'taken' : 'refused'} by the '
        'account, now $what', () async {
      await device.storage.saveServerConfigs([now, other]);
      await device.storage.setActiveServerId(now.id);
      final process = await device.start();
      await process.container.read(activeServerProvider.future);
      final signedIn = await process.auth
          .loginWithApiKey(
            tokenNew,
            authType: 'sso',
            expectedServerConfig: account,
          )
          .then((it) => it, onError: (Object _) => false);
      check(signedIn).equals(works);
    });
  }

  for (final (what, now, hosts) in [
    ('unchanged', account, {'a.example'}),
    (
      'at another address',
      account.copyWith(url: 'https://moved.example'),
      <String>{},
    ),
  ]) {
    test('a token from a window goes only to the address it came from: the '
        'account is $what', () async {
      await device.storage.saveServerConfigs([now, other]);
      await device.storage.setActiveServerId(now.id);
      final sent = _Sent(server);
      final process = await device.start(openWebUi: sent);
      await process.container.read(activeServerProvider.future);
      await process.auth
          .loginWithApiKey(
            tokenNew,
            authType: 'sso',
            expectedServerConfig: account,
          )
          .then<Object?>((it) => it, onError: (Object error) => error);
      check(sent.hostsGiven(tokenNew)).deepEquals(hosts);
    });
  }

  // Its window was stopped: nothing it began signs in, or is told as failed.
  for (final fails in [false, true]) {
    test('a token withdrawn while the server checks it signs nobody in, the '
        'check ${fails ? 'failing' : 'passing'}', () async {
      await device.storage.saveServerConfigs([account, other]);
      await device.storage.setActiveServerId(account.id);
      final process = await device.start();
      await process.container.read(activeServerProvider.future);
      final before = await device.storage.getAuthToken();
      var wanted = true;
      var asked = false;
      device.server.answerUser = (_) async {
        asked = true;
        wanted = false;
        if (fails) throw StateError('the server failed');
        return const User(
          id: 'user-a',
          username: 'a',
          email: email,
          role: 'user',
        );
      };
      final signedIn = await process.auth
          .loginWithApiKey(
            tokenNew,
            rememberCredentials: true,
            authType: 'sso',
            expectedServerConfig: account,
            canCommit: () => wanted,
          )
          .then((it) => it, onError: (Object _) => false);
      check(asked).isTrue();
      check(signedIn).isFalse();
      check(await device.storage.getAuthToken()).equals(before);
      check(await device.storage.getSavedCredentials()).isNull();
      check(process.current)
        ..has((it) => it.status, 'status').equals(AuthStatus.unauthenticated)
        ..has((it) => it.error, 'error').isNull();
    });
  }

  group('an earlier sign-out left unfinished on the device', () {
    /// Signed in, then signed out while the web view could not be purged, with
    /// a mark that doesn't say whose sign-out it is.
    Future<SignOutProcess> unfinished() async {
      final process = await started();
      await process.auth.beginOpenWebUiWebSignIn();
      await process.auth.completeOpenWebUiWebSignIn(approved());
      check(process.current.isAuthenticated).isTrue();
      device.webView.purgeSucceeds = false;
      await device.markUnfinishedForAll();
      await process.auth.logout();
      check(device.markerSet).isTrue();
      server.webSignInCookies.clear();
      proxy.live = 'second';
      return process;
    }

    Future<void> signsIn(SignOutProcess process) async {
      final ended = process.current.token;
      check(ended).isNull();
      final at = await turnedAway(process);
      check(at.server!.customHeaders['Cookie']).isNull();
      await process.auth
          .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh));
      check(await process.auth.completeOpenWebUiWebSignIn(approved()))
          .isTrue();
      check(process.current.isAuthenticated).isTrue();
      check(device.markerSet).isFalse();
      // Nothing of the session before: neither its proxy cookie, sent or
      // kept, nor another account's, which the clean-up clears too.
      check(server.webSignInCookies).isNotEmpty();
      check(server.webSignInCookies)
          .every((it) => it.equals('proxy_session=second'));
      check(await cookies()).deepEquals({'a': 'proxy_session=second', 'b': null});
    }

    test('is finished by the next sign-in, which goes through the proxy',
        () async {
      final process = await unfinished();
      device.webView.purgeSucceeds = true;
      await signsIn(process);
    });

    test('takes with it whatever that sign-out could not delete: no old '
        'session or proxy cookie is sent, kept or come back to', () async {
      final process = await unfinished();
      // What deletes that were refused leave: both accounts' proxy cookies,
      // the old session's token and the other account's sign-in.
      await device.storage.saveServerConfigs([account, other]);
      await device.secure.write(key: 'auth_token_v2', value: tokenA);
      await device.secure.write(key: 'auth_token_server_v1:b', value: tokenB);
      device.webView.purgeSucceeds = true;
      await signsIn(process);
      check(process.current.token).not((it) => it.equals(tokenA));
      check(await device.secure.read(key: 'auth_token_v2'))
          .equals(process.current.token);
      check(await device.secure.read(key: 'auth_token_server_v1:b')).isNull();
    });

    test('that a restart could not finish either is finished by the next '
        'sign-in', () async {
      await unfinished();
      await device.restart();
      final next = await device.start(openWebUi: proxy);
      check(device.markerSet).isTrue();
      device.webView.purgeSucceeds = true;
      await signsIn(next);
    });

    /// What deletes that were refused leave: both accounts' proxy cookies
    /// and sign-ins, the old session's token included.
    Future<void> leave() async {
      await device.storage.saveServerConfigs([account, other]);
      String password(String id, String username) => jsonEncode({
        'serverId': id,
        'username': username,
        'password': 'invented-password-a',
        'authType': 'credentials',
      });
      await device.storage.bindAccountUser('b', 'user-b');
      await device.secure.write(key: 'auth_token_v2', value: tokenA);
      await device.secure
          .write(key: 'user_credentials_v2', value: password('a', email));
      await device.secure.write(key: 'auth_token_server_v1:b', value: tokenB);
      await device.secure.write(
        key: 'user_credentials_server_v1:b',
        value: password('b', 'b@example.test'),
      );
      proxy
        ..open = true
        ..sent.clear();
    }

    /// Nothing of either old account is stored, nor was its cookie sent.
    Future<void> nothingLeft() async {
      final stored = await device.secure.readAll();
      check(stored['auth_token_v2']).not((it) => it.equals(tokenA));
      check(stored['auth_token_server_v1:b']).isNull();
      check(stored['user_credentials_server_v1:b']).isNull();
      check((await cookies())['b']).isNull();
      check(proxy.sent.map((it) => it.cookie).toSet())
        ..not((it) => it.contains(kept))
        ..not((it) => it.contains('proxy_session=other'));
      check(device.markerSet).isFalse();
    }

    // A new sign-in takes the mark away, so nothing may be left by then that
    // signs the other account in again.
    for (final (what, key) in [
      ('session', 'auth_token_server_v1:b'),
      ('saved password', 'user_credentials_server_v1:b'),
    ]) {
      test('and a $what of another account that the device refuses to delete '
          'is no use after a new sign-in, nor after a restart', () async {
        final process = await unfinished();
        await leave();
        server.users['b@example.test'] = (
          id: 'user-b',
          password: 'invented-password-a',
        );
        device
          ..webView.purgeSucceeds = true
          ..secure.alwaysRefusedDeleteKey = key;
        await process.container.read(activeServerProvider.future);
        check(await process.auth.login(email, 'invented-password-a')).isTrue();
        check(device.markerSet).isFalse();
        // Emptied, not only of no use to this server.
        check((await device.secure.readAll())[key]).equals('');

        await device.restart();
        final next = await device.start(openWebUi: proxy);
        check(next.current.user?.id).equals('user-a');
        check(await next.auth.switchToAccount('b')).isFalse();
        await next.settled();
        check(next.current.isAuthenticated).isFalse();
        // Nor is it in the way of anything done with the accounts later.
        await next.auth.switchToAccount('a');
        check((await next.settled()).user?.id).equals('user-a');
        await next.auth.logout();
        check(device.markerSet).isFalse();
        for (final kept in [tokenB, 'b@example.test']) {
          check((await device.secure.readAll()).values)
              .not((it) => it.any((it) => it.contains(kept)));
        }
      });
    }

    const added = ServerConfig(
      id: 'c',
      name: 'C',
      url: 'https://c.example',
      customHeaders: {'Cookie': 'proxy_session=second'},
    );

    test('is finished before another server is chosen: no old session or '
        'cookie is left to come back to, and the new cookie is sent', () async {
      final process = await unfinished();
      await leave();
      device.webView.purgeSucceeds = true;

      check(await process.auth.selectUnauthenticatedServerConfig(added))
          .isTrue();
      await pumpEventQueue();
      final back = await process.auth.switchToAccount('b');
      check(back).isFalse();
      await nothingLeft();
      check(await process.auth.selectUnauthenticatedServerConfig(added))
          .isTrue();
      await process.container.read(activeServerProvider.future);
      check(await process.auth.login(email, 'invented-password-a')).isTrue();
      check(server.signInCookies.last).equals('proxy_session=second');
    });

    for (final (what, signIn) in <(String, Future<bool> Function(AuthStateManager))>[
      ('a password', (auth) => auth.login(email, 'invented-password-a')),
      ('an LDAP', (auth) => auth.ldapLogin(email, 'invented-password-a')),
      ('a token', (auth) => auth.loginWithApiKey(tokenNew)),
      (
        'a browser',
        (auth) => auth.loginWithBrowser(
          config: const BrowserSignInConfig(
            provider: 'oidc',
            clientId: 'demo-client',
          ),
        ),
      ),
    ]) {
      test('is finished before $what sign-in to the server in use, whether '
          'that works or not', () async {
        final process = await unfinished();
        await leave();
        device.webView.purgeSucceeds = true;
        await process.container.read(activeServerProvider.future);
        process.container.read(apiServiceProvider);
        await pumpEventQueue();
        final signedIn = await signIn(process.auth)
            .then<bool>((done) => done, onError: (Object _) => false);
        if (what == 'a password') check(signedIn).isTrue();
        // Before the switch, which would recover it by itself.
        await nothingLeft();
        check(await process.auth.switchToAccount('b')).isFalse();
        await nothingLeft();
      });
    }

    test('and that cannot be finished refuses another server behind a proxy, '
        'whose cookie would be held back, and takes one without', () async {
      final process = await unfinished();
      await leave();
      await failsWith(
        process.auth.selectUnauthenticatedServerConfig(added),
        OpenWebUiWebSignInFailure.signOutUnfinished,
      );
      check(await device.storage.getActiveServerId()).equals('a');
      check((await cookies()).keys).deepEquals(['a', 'b']);
      check(device.markerSet).isTrue();

      for (final headers in [
        const <String, String>{'Cookie': ' '},
        const <String, String>{},
      ]) {
        check(
          await process.auth.selectUnauthenticatedServerConfig(
            added.copyWith(customHeaders: headers),
          ),
        ).isTrue();
      }
      await pumpEventQueue();
      check(device.markerSet).isTrue();
      await process.container.read(activeServerProvider.future);
      check(await process.auth.login(email, 'invented-password-a')).isTrue();
    });

    test('and that still cannot be finished is what the sign-in says, not '
        'that the proxy wants a sign-in, until it can', () async {
      final process = await unfinished();
      await failsWith(
        process.auth.beginOpenWebUiWebSignIn(),
        OpenWebUiWebSignInFailure.signOutUnfinished,
      );
      check(device.markerSet).isTrue();
      device.webView.purgeSucceeds = true;
      await signsIn(process);
    });

    test('and that cannot be finished keeps nobody out of a server with no '
        'proxy in front', () async {
      final process = await unfinished();
      proxy.live = 'none';
      proxy.open = true;
      await process.auth.beginOpenWebUiWebSignIn();
      check(await process.auth.completeOpenWebUiWebSignIn(approved()))
          .isTrue();
      check(process.current.isAuthenticated).isTrue();
    });

    test('never takes a sign-in that commits while it is being finished',
        () async {
      final process = await unfinished();
      device.webView
        ..purgeSucceeds = true
        ..holdPending = Completer<void>();
      final beginning = process.auth
          .beginOpenWebUiWebSignIn()
          .then<Object?>((_) => null, onError: (Object error) => error);
      await Future.any([device.webView.pendingAsked.future, beginning]);
      check(device.webView.pendingAsked.isCompleted).isTrue();
      check(
        await process.auth.commitPrevalidatedProxySession(
          serverConfig: serverA,
          token: tokenNew,
          user: users[tokenNew]!,
        ),
      ).isTrue();
      device.webView.holdPending!.complete();
      await beginning;

      check(process.current.token).equals(tokenNew);
      check(await device.secure.read(key: 'auth_token_v2')).equals(tokenNew);
      check((await cookies())['a']).equals(serverA.customHeaders['Cookie']);
    });

    test('a newer sign-out begun while it is being finished keeps its own '
        'mark', () async {
      final process = await unfinished();
      device.webView
        ..purgeSucceeds = true
        ..holdPending = Completer<void>();
      final beginning = process.auth
          .beginOpenWebUiWebSignIn()
          .then<Object?>((_) => null, onError: (Object error) => error);
      await Future.any([device.webView.pendingAsked.future, beginning]);
      check(device.webView.pendingAsked.isCompleted).isTrue();
      device.webView.purgeSucceeds = false;
      await process.auth.logout();
      device.webView.pendingAnswer = true;
      device.webView.holdPending!.complete();
      await beginning;

      check(device.markerSet).isTrue();
    });

    test('is not finished by a sign-in begun before it, whose proxy window '
        'comes back after it: nothing is cleared, and that sign-in is over',
        () async {
      final process = await started();
      proxy.live = 'second';
      final at = await turnedAway(process);
      device.webView.purgeSucceeds = false;
      await device.markUnfinishedForAll();
      await process.auth.logout();
      check(device.markerSet).isTrue();
      await device.secure.write(key: 'auth_token_server_v1:b', value: tokenB);
      device.webView.purgeSucceeds = true;

      await failsWith(
        process.auth
            .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh)),
        OpenWebUiWebSignInFailure.expired,
      );
      check(await device.secure.read(key: 'auth_token_server_v1:b'))
          .equals(tokenB);
      check(device.markerSet).isTrue();
      await signsIn(process);
    });

    /// What a clear that was refused leaves, and nothing in the way of
    /// clearing it now.
    Future<SignOutProcess> withLeftovers() async {
      final process = await unfinished();
      await device.storage.saveServerConfigs([account, other]);
      await device.secure.write(key: 'auth_token_server_v1:b', value: tokenB);
      device.webView.purgeSucceeds = true;
      device.webView.pendingPurgesFinished = 0;
      return process;
    }

    for (final (what, failure, begin)
        in <
          (
            String,
            OpenWebUiWebSignInFailure,
            Future<Object?> Function(SignOutProcess),
          )
        >[
          (
            'for another account than the one in use',
            OpenWebUiWebSignInFailure.superseded,
            (process) => process.auth.beginOpenWebUiWebSignIn(accountId: 'b'),
          ),
          (
            'called off while the clean-up waits for storage',
            OpenWebUiWebSignInFailure.expired,
            (process) {
              device.beforeNextClear =
                  () async => process.auth.cancelOpenWebUiWebSignIn();
              return process.auth.beginOpenWebUiWebSignIn();
            },
          ),
          (
            'whose window is gone while the clean-up waits for storage',
            OpenWebUiWebSignInFailure.expired,
            (process) {
              var open = true;
              device.beforeNextClear = () async => open = false;
              return process.auth.beginOpenWebUiWebSignIn(wanted: () => open);
            },
          ),
          (
            'called off before it began',
            OpenWebUiWebSignInFailure.expired,
            (process) {
              final beginning = process.auth.beginOpenWebUiWebSignIn();
              process.auth.cancelOpenWebUiWebSignIn();
              return beginning;
            },
          ),
        ]) {
      test('is not finished by a request $what: nothing is cleared', () async {
        final process = await withLeftovers();
        await failsWith(begin(process), failure);
        check(await cookies()).deepEquals(untouched);
        check(await device.secure.read(key: 'auth_token_server_v1:b'))
            .equals(tokenB);
        check(device.webView.pendingPurgesFinished).equals(0);
        check(device.markerSet).isTrue();
      });
    }

    // The page finishes it as its window opens. Its token comes in much
    // later, and by then the window may be another account's.
    test('is not finished by a token from a window: one of an account no '
        'longer selected is refused, and nothing is cleared', () async {
      await unfinished();
      await device.restart();
      final process = await device.start();
      check(device.markerSet).isTrue();
      await device.storage.saveServerConfigs([account, other]);
      await device.storage.setActiveServerId('b');
      await device.secure.write(key: 'auth_token_server_v1:a', value: tokenA);
      device.webView.purgeSucceeds = true;
      process.container
        ..invalidate(serverConfigsProvider)
        ..invalidate(activeServerProvider);
      await process.container.read(activeServerProvider.future);

      await check(
        process.auth.loginWithApiKey(
          tokenNew,
          authType: 'sso',
          expectedServerConfig: account,
        ),
      ).throws<Object>();

      check(await cookies()).deepEquals(untouched);
      check(await device.secure.read(key: 'auth_token_server_v1:a'))
          .equals(tokenA);
      check(device.markerSet).isTrue();
    });

    // [open] is the host's own word, where the way in takes one. The others
    // end only as a newer attempt begins, here one that asks for no clean-up
    // while they wait behind another sign-in's.
    for (final (way, takesHost, signIn)
        in <
          (
            String,
            bool,
            Future<Object?> Function(AuthStateManager, bool Function() open),
          )
        >[
          (
            'the choice of a server',
            true,
            (auth, open) =>
                auth.selectUnauthenticatedServerConfig(added, canCommit: open),
          ),
          (
            'a browser sign-in',
            true,
            (auth, open) => auth.loginWithBrowser(
              config: const BrowserSignInConfig(
                provider: 'oidc',
                clientId: 'demo-client',
              ),
              canCommit: open,
            ),
          ),
          (
            'a password sign-in',
            false,
            (auth, _) => auth.login(email, 'invented-password-a'),
          ),
          (
            'an LDAP sign-in',
            false,
            (auth, _) => auth.ldapLogin(email, 'invented-password-a'),
          ),
          (
            'a token sign-in',
            false,
            (auth, _) => auth.loginWithApiKey(tokenNew),
          ),
        ]) {
      for (final early in [if (takesHost) true, false]) {
        test('is not finished by $way called off '
            '${early ? 'before it began' : 'while the clean-up waits for '
                      'storage'}: nothing is cleared', () async {
          final process = await withLeftovers();
          var open = !early;
          Future<Object?> ended(Future<Object?> attempt) =>
              attempt.then((it) => it, onError: (Object error) => error);
          Future<Object?> start() =>
              ended(signIn(process.auth, () => open));
          if (takesHost) {
            if (!early) device.beforeNextClear = () async => open = false;
            await start();
          } else {
            Future<Object?>? waiting;
            device.beforeNextClear = () async {
              waiting = start();
              open = false;
              await ended(process.auth.loginWithApiKey('sk-made-up'));
            };
            await ended(process.auth.beginOpenWebUiWebSignIn());
            await waiting;
          }
          check(open).isFalse();
          check(await cookies()).deepEquals(untouched);
          check(await device.secure.read(key: 'auth_token_server_v1:b'))
              .equals(tokenB);
          check(device.webView.pendingPurgesFinished).equals(0);
          check(device.markerSet).isTrue();
        });
      }
    }

    test('is finished once for two sign-ins that ask at the same time',
        () async {
      final process = await withLeftovers();
      final held = device.webView.holdPending = Completer<void>();
      Future<Object?> begin() => process.auth
          .beginOpenWebUiWebSignIn()
          .then<Object?>((_) => null, onError: (Object error) => error);
      final both = [begin(), begin()];
      await Future.any([device.webView.pendingAsked.future, both.last]);
      await pumpEventQueue();
      held.complete();
      await Future.wait(both);
      check(device.webView.pendingPurgesFinished).equals(1);
      check(device.markerSet).isFalse();
    });

    test('and cleared only in part still lets a server with no proxy in '
        'front sign in', () async {
      final process = await withLeftovers();
      // The client in memory carries the cookie storage loses below.
      process.container
        ..invalidate(serverConfigsProvider)
        ..invalidate(activeServerProvider);
      await process.container.read(activeServerProvider.future);
      check(
        process.container
            .read(apiServiceProvider)!
            .serverConfig
            .customHeaders['Cookie'],
      ).equals(kept);
      device.secure.alwaysRefusedDeleteKey = 'auth_token_v2';
      proxy.open = true;
      check(await process.auth.finishUnfinishedSignOut(wanted: () => true)).isFalse();
      check(
        process.container.read(apiServiceProvider)!.serverConfig,
      ).equals((await device.storage.getServerConfigsStrict()).first);
      await process.auth.beginOpenWebUiWebSignIn();
      check((await cookies())['a']).isNull();
      device.secure.alwaysRefusedDeleteKey = null;
      check(await process.auth.completeOpenWebUiWebSignIn(approved()))
          .isTrue();
    });

    test('after a reset that failed part-way keeps what that reset could not '
        'delete of Direct connections and Hermes hidden, until a sign-in is '
        'kept', () async {
      final process = await withLeftovers();
      final container = process.container;
      final direct = container.read(directConnectionProfilesProvider.notifier);
      final fence = container.read(incompleteLogoutFenceProvider.notifier);
      final profile = DirectConnectionProfile(
        id: 'profile-one',
        name: 'Local',
        adapterKey: 'openai-compatible',
        baseUrl: 'https://direct.example/v1',
      );
      final held = container.listen(directConnectionProfilesProvider, (_, _) {});
      addTearDown(held.close);
      await direct.upsert(profile);
      await direct.revokeRuntimeAfterIncompleteAppDataClear();
      fence.setSuppressed(true);
      Future<void> hidden() async {
        await pumpEventQueue();
        check(await container.read(directConnectionProfilesProvider.future))
            .isEmpty();
        await check(direct.upsert(profile)).throws<StateError>();
        await check(
          container
              .read(hermesConfigProvider.notifier)
              .saveConnection(baseUrl: 'https://hermes.example/v1'),
        ).throws<StateError>();
      }

      await hidden();
      final at = await turnedAway(process);
      check(device.markerSet).isFalse();
      await hidden();
      await process.auth
          .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh));
      await hidden();
      // Called off once it is shown, either way a session is stored: it is
      // rolled back, and nothing was kept.
      var shown = false;
      final callsOff = container.listen(authStateManagerProvider, (_, next) {
        if (next.value?.isAuthenticated ?? false) {
          shown = true;
          process.auth.cancelOpenWebUiWebSignIn();
        }
      });
      check(await process.auth.completeOpenWebUiWebSignIn(approved()))
          .isFalse();
      check(shown).isTrue();
      await hidden();
      shown = false;
      check(
        await process.auth
            .commitPrevalidatedProxySession(
              serverConfig: serverA,
              token: tokenNew,
              user: users[tokenNew]!,
              canCommit: () => !shown,
            )
            .then((kept) => kept, onError: (Object _) => false),
      ).isFalse();
      check(shown).isTrue();
      callsOff.close();
      await hidden();
      await process.auth
          .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(await turnedAway(process), fresh));
      check(await process.auth.completeOpenWebUiWebSignIn(approved()))
          .isTrue();
      await pumpEventQueue();
      check(await container.read(directConnectionProfilesProvider.future))
          .length
          .equals(1);
    });
  });

  test('the account\'s cookies stay as they were until the session commits, '
      'and one ended just before that is ended at the server too', () async {
    final process = await started();
    proxy.live = 'second';
    final at = await turnedAway(process);
    await process.auth
        .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh));

    // The third read of who owns the session is the commit's own.
    var reads = 0;
    Future<void> read() async {
      if (++reads < 3) {
        device.afterNextOwnershipCapture = read;
        return;
      }
      check(await cookies()).deepEquals(untouched);
      process.auth.cancelOpenWebUiWebSignIn();
    }

    device.afterNextOwnershipCapture = read;
    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(approved()),
      OpenWebUiWebSignInFailure.superseded,
    );
    check(reads).equals(3);
    check(await cookies()).deepEquals(untouched);
    check(server.sessionLive(server.webSignIns.keys.last)).isFalse();
  });

  test('a session the proxy now keeps in several cookies replaces the one '
      'it kept', () async {
    final process = await started();
    proxy.live = 'second';
    final at = await turnedAway(process);
    await process.auth.beginOpenWebUiWebSignIn(
      atProxy: OpenWebUiProxySignIn(at, {...fresh, 'proxy_session_1': 'more'}),
    );
    await process.auth.completeOpenWebUiWebSignIn(approved());
    check((await cookies())['a'])
        .equals('proxy_session=second; proxy_session_1=more');

    await process.auth.logout();
    await device.storage.saveServerConfigs([account, other]);
    proxy.live = 'third';
    final again = await turnedAway(process);
    check(
      withFreshProxyCookies(again.server!, {
        'proxy_session_0': 'a',
        'proxy_session_1': 'b',
      }).customHeaders,
    ).deepEquals({
      'X-Team': 'blue',
      'Cookie': 'proxy_session_0=a; proxy_session_1=b',
    });
  });

  group('a refusal goes on once, and only its own sign-in:', () {
    late SignOutProcess process;

    setUp(() async {
      process = await started();
      proxy.live = 'second';
    });

    Future<void> goOn(OpenWebUiWebSignInException at) => process.auth
        .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh));

    test('two tries of one window make one approval, which signs in',
        () async {
      final at = await turnedAway(process);
      final first = goOn(at);
      await failsWith(goOn(at), OpenWebUiWebSignInFailure.expired);
      await first;
      await failsWith(goOn(at), OpenWebUiWebSignInFailure.expired);
      check(server.webSignIns).length.equals(1);
      check(await process.auth.completeOpenWebUiWebSignIn(approved()))
          .isTrue();
    });

    test('a newer sign-in ends the earlier window\'s, which leaves the newer '
        'one\'s approval alone', () async {
      final abandoned = await turnedAway(process);
      final at = await turnedAway(process);
      await failsWith(goOn(abandoned), OpenWebUiWebSignInFailure.expired);
      await goOn(at);
      await failsWith(goOn(abandoned), OpenWebUiWebSignInFailure.expired);
      check(server.webSignIns).length.equals(1);
      check(await process.auth.completeOpenWebUiWebSignIn(approved()))
          .isTrue();
    });

    test('a try for another account than the one in use leaves it to the '
        'window it is for', () async {
      final at = await turnedAway(process);
      await failsWith(
        process.auth.beginOpenWebUiWebSignIn(
          accountId: 'b',
          atProxy: OpenWebUiProxySignIn(at, fresh),
        ),
        OpenWebUiWebSignInFailure.superseded,
      );
      await goOn(at);
      check(await process.auth.completeOpenWebUiWebSignIn(approved()))
          .isTrue();
    });

    // Whichever step of the one meets whichever of the other.
    test('a newer sign-in wins, whenever it and an earlier one that goes on '
        'meet', () async {
      for (var steps = -40; steps <= 40; steps++) {
        proxy.open = false;
        final at = await turnedAway(process);
        proxy.open = true;
        late Future<Object?> earlier, newer;
        void goesOn() =>
            earlier = goOn(at).then((_) => null, onError: (Object _) => null);
        void begins() => newer = process.auth.beginOpenWebUiWebSignIn();
        steps < 0 ? begins() : goesOn();
        for (var i = 0; i < steps.abs(); i++) {
          await null;
        }
        steps < 0 ? goesOn() : begins();
        // The newer one works, whatever becomes of the other.
        await newer;
        await earlier;
        process.auth.cancelOpenWebUiWebSignIn();
      }
    });

    test('one ended by a newer sign-in stays ended once that one\'s window is '
        'closed', () async {
      final abandoned = await turnedAway(process);
      final at = await turnedAway(process);
      final newer = await process.auth
          .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh));
      process.auth
          .cancelOpenWebUiWebSignIn(callbackPrefix: newer.callbackPrefix);
      await failsWith(goOn(abandoned), OpenWebUiWebSignInFailure.expired);
      check(server.webSignIns).length.equals(1);
    });

    test('after a sign-out, neither the window from before it nor the late '
        'refusal of a request it ended stands in for the new one', () async {
      final before = await turnedAway(process);
      proxy.hold = Completer<void>();
      final late = failsWith(
        process.auth.beginOpenWebUiWebSignIn(),
        OpenWebUiWebSignInFailure.expired,
      );
      await proxy.asked.future;
      final held = proxy.hold!;
      proxy.hold = null;
      await process.auth.logout();

      final at = await turnedAway(process);
      held.complete();
      await late;
      await failsWith(goOn(before), OpenWebUiWebSignInFailure.expired);
      await goOn(at);
      check(await process.auth.completeOpenWebUiWebSignIn(approved()))
          .isTrue();
    });
  });

  test('a window that brings nothing a proxy set goes on without the session '
      'that ran out', () async {
    final process = await started();
    proxy.live = 'second';
    final at = await turnedAway(process);
    proxy.open = true;
    server.webSignInCookies.clear();
    await process.auth.beginOpenWebUiWebSignIn(
      atProxy: OpenWebUiProxySignIn(at, const {
        'owui-session': 'web',
        'proxy_session': 'not a cookie',
      }),
    );
    check(server.webSignInCookies.whereType<String>()).isEmpty();
    check(await process.auth.completeOpenWebUiWebSignIn(approved())).isTrue();
    check(await cookies()).deepEquals({'a': null, 'b': untouched['b']});
  });

  test('a session header written since the refusal leaves the window\'s '
      'cookies in use, at the begin and with the callback', () async {
    final process = await started();
    proxy.live = 'second';
    final at = await turnedAway(process);
    await device.storage.saveServerConfigs([
      account.copyWith(
        customHeaders: {
          ...account.customHeaders,
          'Cookie': 'proxy_session=other-window',
        },
      ),
      other,
    ]);
    process.container
      ..invalidate(serverConfigsProvider)
      ..invalidate(activeServerProvider);
    await process.container.read(activeServerProvider.future);
    await process.auth
        .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh));
    proxy.live = 'third';
    check(
      await process.auth.completeOpenWebUiWebSignIn(
        approved(),
        proxyCookies: {'proxy_session': 'third'},
      ),
    ).isTrue();
    check((await cookies())['a']).equals('proxy_session=third');
  });

  test('cookies from another address than the account is reached at now are '
      'not sent, nor kept', () async {
    final process = await started();
    proxy.live = 'second';
    final at = await turnedAway(process);
    await device.storage
        .saveServerConfigs([account.copyWith(url: 'https://c.example'), other]);
    proxy.live = 'first';
    server.webSignInCookies.clear();

    await process.auth
        .beginOpenWebUiWebSignIn(atProxy: OpenWebUiProxySignIn(at, fresh));

    check(server.webSignInCookies.whereType<String>())
        .every((it) => it.not((it) => it.contains('second')));
  });

  for (final (what, answers, plainly) in [
    ('a bare 401', null, true),
    ('a page', (status: 401, page: true), false),
    ('its own sign-in page\'s address', null, false),
  ]) {
    test('a proxy that lets the server\'s settings through and answers the '
        'sign-in with $what is a proxy, with no session kept', () async {
      final process = await started(
        const ServerConfig(id: 'a', name: 'A', url: 'https://a.example'),
      );
      proxy
        ..live = 'second'
        ..letsConfigThrough = true
        ..answers = answers
        ..refusesPlainly = plainly;
      check((await turnedAway(process)).server!.url).equals('https://a.example');
    });
  }

  for (final (what, status, page, readsConfig, headers) in [
    ('a maintenance page', 503, true, false, <String, String>{}),
    ('a wrong address behind a load balancer', 404, true, false, <String, String>{}),
    ('an address that moved', 301, false, true, <String, String>{}),
    (
      'an address that moved, of an account with a proxy session,',
      301,
      false,
      true,
      {'Cookie': kept},
    ),
  ]) {
    test('$what is not a proxy asking for its sign-in', () async {
      final process = await started(
        ServerConfig(
          id: 'a',
          name: 'A',
          url: 'https://a.example',
          customHeaders: headers,
        ),
      );
      proxy
        ..answers = (status: status, page: page)
        ..letsConfigThrough = readsConfig;
      Object? failure;
      try {
        await process.auth.beginOpenWebUiWebSignIn();
      } catch (error) {
        failure = error is OpenWebUiWebSignInException ? error.failure : error;
      }
      check(failure).isNotNull();
      check(
        failure,
      ).not((it) => it.equals(OpenWebUiWebSignInFailure.proxySignInRequired));
    });
  }

  for (final (what, status, to) in [
    ('to the same path with a slash', 307, '/api/v1/auths/sessions/requests/'),
    ('to nowhere', 302, ''),
    ('that is none', 304, ''),
  ]) {
    test('a redirect $what is not a proxy asking for its sign-in', () async {
      final process = await started();
      proxy
        ..answers = (status: status, page: false)
        ..redirectsTo = to
        ..letsConfigThrough = true;
      final failure = await process.auth.beginOpenWebUiWebSignIn().then<Object?>(
        (_) => null,
        onError: (Object error) =>
            error is OpenWebUiWebSignInException ? error.failure : error,
      );
      check(failure).isNotNull();
      check(
        failure,
      ).not((it) => it.equals(OpenWebUiWebSignInFailure.proxySignInRequired));
    });
  }

  test(
    'Open WebUI refusing the request itself is not the proxy\'s refusal',
    () async {
      final process = await started();
      server.bearerSessions = false;
      await failsWith(
        process.auth.beginOpenWebUiWebSignIn(),
        OpenWebUiWebSignInFailure.disabled,
      );
    },
  );
}

/// [server], and which hosts each request went to with what in it.
final class _Sent implements HttpClientAdapter {
  _Sent(this.server);

  final HttpClientAdapter server;
  final _requests = <(String host, String said)>[];

  Set<String> hostsGiven(String token) => {
    for (final (host, said) in _requests)
      if (said.contains(token)) host,
  };

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    _requests.add((
      options.uri.host,
      '${options.uri} ${options.headers} ${options.data}',
    ));
    return server.fetch(options, requestStream, cancelFuture);
  }

  @override
  void close({bool force = false}) => server.close(force: force);
}
