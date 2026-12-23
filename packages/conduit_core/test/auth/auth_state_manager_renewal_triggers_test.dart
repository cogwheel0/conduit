import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show AuthFailureKind;
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_native_session.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_account_client.dart';
import 'package:crypto/crypto.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/on_fake_time.dart';
import '../support/sign_out_device.dart';

/// Which triggers renew an Open WebUI 0.14.2 session this app keeps in the
/// auth states where one may not: the timer ahead of expiry, a return to
/// the app, a request's refusal, and the start's check of the token. On
/// fake time, over the real storage with every box in memory, against a
/// fake of the server's session routes. A signed-in account renewing on
/// every trigger is covered beside each trigger's own tests.
void main() {
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
  const email = 'a@example.test';
  const password = 'invented-password-a';

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open(inMemory: true);
    server = FakeOpenWebUiSessions()
      ..users[email] = (id: 'user-a', password: password);
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  Future<SignOutProcess> signedIn() async {
    await device.storage.saveServerConfigs([account]);
    await device.storage.setActiveServerId(account.id);
    final process = await device.start(openWebUi: server);
    check(
      await process.auth.login(email, password, rememberCredentials: true),
    ).isTrue();
    return process;
  }

  /// Signed in, then the app closed for 20 minutes with the server out of
  /// reach (so nothing renewed it), its cached user gone, and started again
  /// with the server as [online] says, before it settles; the start's check
  /// of the token held when [holdCheck].
  Future<({SignOutProcess process, String began})> startedWithNoUser({
    required bool online,
    bool holdCheck = false,
  }) async {
    final first = await signedIn();
    final began = first.current.token!;
    server.offline = true;
    await device.restart();
    await Future<void>.delayed(const Duration(minutes: 20));
    await device.storage.saveLocalUser(null);
    server.offline = !online;
    if (holdCheck) {
      server
        ..holdUserChecks = Completer<void>()
        ..userCheckAsked = Completer<void>();
    }
    final process = await device.start(openWebUi: server, settle: false);
    return (process: process, began: began);
  }

  test('loading at start: a return to the app renews nothing while the '
      'start checks the token, and the refusal that check meets renews the '
      'session, with no sign-in', () {
    onFakeTime(() async {
      final (:process, :began) = await startedWithNoUser(
        online: true,
        holdCheck: true,
      );
      await server.userCheckAsked.future;
      check(process.current.status).equals(AuthStatus.loading);

      await process.auth.renewBrowserSessionIfExpiring();
      check(server.refreshes).isEmpty();

      server.holdUserChecks!.complete();
      final after = await process.settled();
      check(after.status).equals(AuthStatus.authenticated);
      check(after.user?.id).equals('user-a');
      check(after.token).not((it) => it.equals(began));
      check(sameOpenWebUiSession(after.token!, began)).isTrue();
      check(server.refreshes).length.equals(1);
    });
  });

  for (final showLoading in [true, false]) {
    test('a sign-in under way, ${showLoading ? '' : 'not '}showing loading: '
        'neither the timer, a return to the app nor a refusal renews the '
        'token it replaces, and the sign-in signs in', () {
      onFakeTime(() async {
        final process = await signedIn();
        final kept = process.current.token!;
        // Just short of the timer, at four fifths of the token's 15 minutes.
        await Future<void>.delayed(const Duration(minutes: 11, seconds: 50));
        server
          ..holdSignIns = Completer<void>()
          ..signInAsked = Completer<void>();
        final signingIn = process.auth.login(
          email,
          password,
          rememberCredentials: true,
          showLoading: showLoading,
        );
        await server.signInAsked.future;

        await Future<void>.delayed(const Duration(seconds: 20));
        await process.auth.renewBrowserSessionIfExpiring();
        check(await process.auth.renewOpenWebUiSession(kept)).isNull();
        check(server.refreshes).isEmpty();

        server.holdSignIns!.complete();
        check(await signingIn).isTrue();
        check(process.current.status).equals(AuthStatus.authenticated);
        check(sameOpenWebUiSession(process.current.token!, kept)).isFalse();
        check(server.refreshes).isEmpty();
      });
    });
  }

  // Each sign-in entry point marks its attempt and ends the mark itself:
  // one case for each, as a test failing at one never reaches the other.
  for (final withToken in [false, true]) {
    final how = withToken ? 'with a token' : 'with a password';

    test('a sign-in $how that fails without publishing its error leaves the '
        'token it would have replaced renewing', () {
      onFakeTime(() async {
        final process = await signedIn();
        final kept = process.current.token!;

        await check(
          withToken
              ? process.auth.loginWithApiKey(
                  'not-a-token',
                  publishErrors: false,
                )
              : process.auth.login(
                  email,
                  'not-the-password',
                  rememberCredentials: true,
                  publishErrors: false,
                ),
        ).throws<Object>();
        server.expireAccessTokens();

        check(await process.auth.renewOpenWebUiSession(kept)).isNotNull();
        check(server.refreshes).length.equals(1);
      });
    });

    test('a sign-in $how not showing loading keeps the token it replaces '
        'from renewal, a connection issue shown meanwhile included, and '
        'signs in', () {
      onFakeTime(() async {
        final process = await signedIn();
        final kept = process.current.token!;
        if (withToken) {
          server
            ..holdUserChecks = Completer<void>()
            ..userCheckAsked = Completer<void>();
        } else {
          server
            ..holdSignIns = Completer<void>()
            ..signInAsked = Completer<void>();
        }
        final signingIn = withToken
            ? process.auth.loginWithApiKey(kept, showLoading: false)
            : process.auth.login(
                email,
                password,
                rememberCredentials: true,
                showLoading: false,
              );
        await (withToken ? server.userCheckAsked : server.signInAsked).future;

        process.auth.onAuthIssue(AuthFailureKind.proxyPage);
        check(process.current.status).equals(AuthStatus.error);
        check(await process.auth.renewOpenWebUiSession(kept)).isNull();
        check(server.refreshes).isEmpty();

        (withToken ? server.holdUserChecks : server.holdSignIns)!.complete();
        check(await signingIn).isTrue();
        check(process.current.status).equals(AuthStatus.authenticated);
        check(server.refreshes).isEmpty();
      });
    });
  }

  for (final own in [false, true]) {
    test(own
        ? 'a sign-out waits for a browser renewal of its own account until it '
              'ends, past a session renewal\'s limit'
        : 'a sign-out waits for a browser renewal of another account no '
              'longer than for a session\'s, and finishes', () {
      onFakeTime(() async {
        final process = await signedIn();
        const other = ServerConfig(
          id: 'b',
          name: 'B',
          url: 'https://b.example',
        );
        server.users['b@example.test'] = (id: 'user-b', password: 'invented-b');
        check(
          await process.auth.selectUnauthenticatedServerConfig(other),
        ).isTrue();
        await process.container.read(activeServerProvider.future);
        check(
          await process.auth.login(
            'b@example.test',
            'invented-b',
            rememberCredentials: true,
          ),
        ).isTrue();
        check(await process.auth.switchToAccount(account.id)).isTrue();
        final browserHold = device.holdNextRenewalHold(
          of: own ? account.id : 'b',
        );
        var signedOut = false;
        final signingOut = process.auth.logout().whenComplete(
          () => signedOut = true,
        );
        await browserHold.reached.future;

        await Future<void>.delayed(
          OpenWebUiSessionRenewer.holdWaitLimit + const Duration(seconds: 1),
        );
        check(signedOut).equals(!own);
        if (!own) {
          // Its hold is let go though the renewal it waited for never ended:
          // a later hold of that account is not stuck behind it.
          var heldAgain = false;
          unawaited(
            process.container
                .read(browserSignInServiceProvider)
                .holdRenewalsOf(['b'])
                .then((release) {
                  heldAgain = true;
                  release();
                }),
          );
          await Future<void>.delayed(const Duration(seconds: 1));
          check(heldAgain).isTrue();
        }

        browserHold.release.complete();
        await signingOut;
        check(process.current.status).equals(AuthStatus.unauthenticated);
      });
    });
  }

  test('with no account kept as in use, a sign-out still waits for a '
      'browser renewal of the account storage counts as in use until it ends',
      () {
    onFakeTime(() async {
      final process = await signedIn();
      // Neither the preference nor the active server says which account:
      // the sign-out names none.
      await PreferencesStore.remove(PreferenceKeys.activeServerId);
      process.container.invalidate(activeServerProvider);
      final browserHold = device.holdNextRenewalHold(of: account.id);
      var signedOut = false;
      final signingOut = process.auth.logout().whenComplete(
        () => signedOut = true,
      );
      await browserHold.reached.future;

      await Future<void>.delayed(
        OpenWebUiSessionRenewer.holdWaitLimit + const Duration(seconds: 1),
      );
      check(signedOut).isFalse();

      browserHold.release.complete();
      await signingOut;
    });
  });

  test('a merge waits for a browser renewal of the account it folds away '
      'until it ends, past a session renewal\'s limit: nothing moves before',
      () {
    onFakeTime(() async {
      await device.duplicateAccounts();
      final process = await device.start();
      final browserHold = device.holdNextRenewalHold(of: 'a-new');
      var merged = false;
      final merging = process.auth
          .mergeActiveAccountInto(
            'a',
            expectedSourceAccountId: 'a-new',
            expectedToken: tokenNew,
          )
          .whenComplete(() => merged = true);
      await browserHold.reached.future;

      await Future<void>.delayed(
        OpenWebUiSessionRenewer.holdWaitLimit + const Duration(seconds: 1),
      );
      check(merged).isFalse();
      check(await device.storage.getActiveServerId()).equals('a-new');

      browserHold.release.complete();
      check(await merging).isTrue();
      check(await device.storage.getActiveServerId()).equals('a');
    });
  });

  test('a web sign-in finishing keeps the token it replaces from renewal '
      'while it checks its own, and signs in', () {
    onFakeTime(() async {
      final process = await signedIn();
      final kept = process.current.token!;
      await process.auth.beginOpenWebUiWebSignIn();
      final callback = server.approve(server.webSignIns.keys.single, email);
      server
        ..holdUserChecks = Completer<void>()
        ..userCheckAsked = Completer<void>();
      final signingIn = process.auth.completeOpenWebUiWebSignIn(callback);
      await server.userCheckAsked.future;

      final renewing = process.auth.renewOpenWebUiSession(kept);
      await Future<void>.delayed(const Duration(seconds: 1));
      check(server.refreshes).isEmpty();

      server.holdUserChecks!.complete();
      check(await renewing).isNull();
      check(await signingIn).isTrue();
      check(process.current.status).equals(AuthStatus.authenticated);
      check(sameOpenWebUiSession(process.current.token!, kept)).isFalse();
      check(server.refreshes).isEmpty();
    });
  });

  test('signing out: a refusal meanwhile renews nothing, and sends no '
      'refresh after', () {
    onFakeTime(() async {
      final process = await signedIn();
      final kept = process.current.token!;
      final hold = device.holdNextRenewalHold();

      final signingOut = process.auth.logout();
      await hold.reached.future;
      final renewing = process.auth.renewOpenWebUiSession(kept);
      hold.release.complete();
      await signingOut;

      check(await renewing).isNull();
      check(server.refreshes).isEmpty();
      check(process.current.status).equals(AuthStatus.unauthenticated);
    });
  });

  test('wiping the app\'s data: a refusal meanwhile renews nothing, and '
      'sends no refresh after', () {
    onFakeTime(() async {
      final process = await signedIn();
      final kept = process.current.token!;
      Future<String?>? renewing;

      await process.auth.logoutAndClearAppData(
        keepServerDetails: false,
        beforeClear: () async {
          renewing = process.auth.renewOpenWebUiSession(kept);
          await pumpEventQueue();
        },
      );

      check(renewing).isNotNull();
      check(await renewing!).isNull();
      check(server.refreshes).isEmpty();
    });
  });

  test('a retry of a refresh whose answer was lost, withdrawn by a switch, '
      'keeps its request id: back on the account, the next refresh asks '
      'with it, gets that rotation back, and the session lives', () {
    onFakeTime(() async {
      final process = await signedIn();
      const other = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
      server.users['b@example.test'] = (id: 'user-b', password: 'invented-b');
      check(
        await process.auth.selectUnauthenticatedServerConfig(other),
      ).isTrue();
      await process.container.read(activeServerProvider.future);
      check(
        await process.auth.login(
          'b@example.test',
          'invented-b',
          rememberCredentials: true,
        ),
      ).isTrue();
      check(await process.auth.switchToAccount(account.id)).isTrue();
      final kept = process.current.token!;
      final saved =
          jsonDecode((await device.secure.readAll())['user_credentials_v2']!)
              as Map<String, dynamic>;
      final spent = OpenWebUiNativeSession.tryDecode(
        saved['password'] as String,
      )!.refreshToken;

      // The server rotates, but its answer never arrives.
      server.dropNextRefreshAnswer = true;
      await process.auth.renewOpenWebUiSession(kept);
      check(server.refreshes).length.equals(1);
      final first = server.refreshes.single.requestId;

      // Its retry reads that request id, and the user switches to B meanwhile.
      final reading = device.secure.gate(
        'openwebui_session_request_v2:${sha256.convert(utf8.encode(spent))}',
      );
      final retry = process.auth.renewOpenWebUiSession(kept);
      await reading.reached.future;
      final switching = process.auth.switchToAccount('b');
      await Future<void>.delayed(const Duration(seconds: 11));
      reading.release.complete();
      check(await switching).isTrue();
      await retry;
      check(server.refreshes).length.equals(1);

      // Back on A, its next refresh is that retry.
      check(await process.auth.switchToAccount(account.id)).isTrue();
      await process.auth.renewOpenWebUiSession(process.current.token!);

      check(server.refreshes).length.equals(2);
      check(server.refreshes.last.requestId).equals(first);
      check(process.current.status).equals(AuthStatus.authenticated);
      check(sameOpenWebUiSession(process.current.token!, kept)).isTrue();
    });
  });

  test('the request id of a refresh whose answer was lost goes with its '
      'account: removed, its record is gone, while one an account still '
      'holds stays', () {
    onFakeTime(() async {
      String recordOf(Map<String, String> stored, String credentialsKey) {
        final saved = jsonDecode(stored[credentialsKey]!) as Map;
        final refresh = OpenWebUiNativeSession.tryDecode(
          saved['password'] as String,
        )!.refreshToken;
        return 'openwebui_session_request_v2:'
            '${sha256.convert(utf8.encode(refresh))}';
      }

      final process = await signedIn();
      server.dropNextRefreshAnswer = true;
      await process.auth.renewOpenWebUiSession(process.current.token!);
      final ofA = recordOf(
        await device.secure.readAll(),
        'user_credentials_v2',
      );

      const other = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
      server.users['b@example.test'] = (id: 'user-b', password: 'invented-b');
      check(
        await process.auth.selectUnauthenticatedServerConfig(other),
      ).isTrue();
      await process.container.read(activeServerProvider.future);
      check(
        await process.auth.login(
          'b@example.test',
          'invented-b',
          rememberCredentials: true,
        ),
      ).isTrue();
      server.dropNextRefreshAnswer = true;
      await process.auth.renewOpenWebUiSession(process.current.token!);
      final ofB = recordOf(
        await device.secure.readAll(),
        'user_credentials_v2',
      );
      check(await device.secure.readAll()).containsKey(ofA);

      check(await process.auth.signOutAccount(account.id)).isTrue();

      final left = await device.secure.readAll();
      check(left).not((it) => it.containsKey(ofA));
      check(left).containsKey(ofB);
    });
  });

  test('an account not in use removed while a renewal of its session, '
      'admitted before, still waits to send: its refresh token is never '
      'sent', () {
    onFakeTime(() async {
      final process = await signedIn();
      const other = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
      server.users['b@example.test'] = (id: 'user-b', password: 'invented-b');
      check(
        await process.auth.selectUnauthenticatedServerConfig(other),
      ).isTrue();
      await process.container.read(activeServerProvider.future);
      check(
        await process.auth.login(
          'b@example.test',
          'invented-b',
          rememberCredentials: true,
        ),
      ).isTrue();
      final ref = process.container.read(Provider<Ref>((ref) => ref));
      final stored = await device.secure.readAll();
      final vaulted = stored['auth_token_server_v1:${account.id}']!;
      final saved =
          jsonDecode(stored['user_credentials_server_v1:${account.id}']!)
              as Map<String, dynamic>;
      final refresh = OpenWebUiNativeSession.tryDecode(
        saved['password'] as String,
      )!.refreshToken;
      // The renewal is admitted, and held where it reads its request id.
      final pending = device.secure.gate(
        'openwebui_session_request_v2:'
        '${sha256.convert(utf8.encode(refresh))}',
      );
      final renewing = renewVaultedOpenWebUiSession(
        ref,
        account.id,
        config: account,
        staleToken: vaulted,
      ).catchError((Object _) => null);
      await pending.reached.future;

      // The removal's hold waits for it as long as it may, then goes on.
      check(await process.auth.signOutAccount(account.id)).isTrue();
      pending.release.complete();

      check(await renewing).isNull();
      check(server.refreshes).isEmpty();
    });
  });

  for (final (removed, late) in [
    ('while a renewal of its session waits for its answer', true),
    ('after a renewal of its session that could not be saved', false),
  ]) {
    test('an account not in use removed $removed: the session ends with the '
        'renewed token, on its own server', () {
      onFakeTime(() async {
        // Made on fake time: its completers' listeners run there.
        server = FakeOpenWebUiSessions()
          ..users[email] = (id: 'user-a', password: password);
        final process = await signedIn();
        final session = jwtClaims(process.current.token!)!['sid'] as String;
        const other = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
        server.users['b@example.test'] = (id: 'user-b', password: 'invented-b');
        check(await process.auth.selectUnauthenticatedServerConfig(other))
            .isTrue();
        await process.container.read(activeServerProvider.future);
        check(
          await process.auth.login(
            'b@example.test',
            'invented-b',
            rememberCredentials: true,
          ),
        ).isTrue();
        final inUse = jwtClaims(process.current.token!)!['sid'] as String;
        final ref = process.container.read(Provider<Ref>((ref) => ref));
        final tokenKey = 'auth_token_server_v1:${account.id}';
        final vaulted = (await device.secure.readAll())[tokenKey]!;

        server
          ..expireAccessTokens()
          ..holdRefresh = Completer<void>();
        final renewing = renewVaultedOpenWebUiSession(
          ref,
          account.id,
          config: account,
          staleToken: vaulted,
        ).catchError((Object _) => null);
        await server.refreshAsked.future;
        if (late) {
          check(await process.auth.signOutAccount(account.id)).isTrue();
          check(server.sessionLive(session)).isTrue();
          server.holdRefresh!.complete();
          check(await renewing).isNull();
        } else {
          device.secure.unreadableKey = tokenKey;
          server.holdRefresh!.complete();
          check(await renewing).isNull();
          device.secure.unreadableKey = null;
          check((await device.secure.readAll())[tokenKey]).equals(vaulted);
          check(await process.auth.signOutAccount(account.id)).isTrue();
        }
        await pumpEventQueue();
        check(server.sessionLive(session)).isFalse();
        check(server.signOuts.last.host).equals(Uri.parse(account.url).host);
        check(server.sessionLive(inUse)).isTrue();
      });
    });
  }

  test('the connection issue a sign-in proxy\'s page shows: neither the '
      'timer nor a return to the app renews, and a refusal does', () {
    onFakeTime(() async {
      final process = await signedIn();
      final api = process.container.read(apiServiceProvider)!;
      server.proxyPageOnUserChecks = true;
      await check(api.getCurrentUser()).throws<Object>();
      check(process.current.status).equals(AuthStatus.error);
      final kept = process.current.token!;

      await Future<void>.delayed(const Duration(minutes: 13));
      await process.auth.renewBrowserSessionIfExpiring();
      check(server.refreshes).isEmpty();

      server
        ..proxyPageOnUserChecks = false
        ..expireAccessTokens();
      check((await api.getCurrentUser()).id).equals('user-a');
      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).not((it) => it.equals(kept));
      check(sameOpenWebUiSession(process.current.token!, kept)).isTrue();
      check(server.refreshes).length.equals(1);
    });
  });

  test('signed out: no trigger renews the session that ended', () {
    onFakeTime(() async {
      final process = await signedIn();
      final ended = process.current.token!;
      await process.auth.logout();
      check(process.current.status).equals(AuthStatus.unauthenticated);

      await Future<void>.delayed(const Duration(minutes: 13));
      await process.auth.renewBrowserSessionIfExpiring();
      check(await process.auth.renewOpenWebUiSession(ended)).isNull();
      check(server.refreshes).isEmpty();
    });
  });

  test('signed out after a start offline with no cached user, the token '
      'kept: the first refusal once online renews the session', () {
    onFakeTime(() async {
      final (:process, :began) = await startedWithNoUser(online: false);
      check((await process.settled()).status)
          .equals(AuthStatus.unauthenticated);
      check(process.current.token).equals(began);

      server.offline = false;
      final api = process.container.read(apiServiceProvider)!;
      check((await api.getCurrentUser()).id).equals('user-a');
      check(process.current.status).equals(AuthStatus.authenticated);
      check(sameOpenWebUiSession(process.current.token!, began)).isTrue();
      check(server.refreshes).length.equals(1);
    });
  });
}
