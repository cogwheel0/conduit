import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/openwebui_session_tokens.dart';
import '../support/on_fake_time.dart';
import '../support/sign_out_device.dart';

/// A sign-out, an account's removal and the wipe of the app's data finish
/// on the device in bounded time when the server never answers: for an
/// account signed in with a password before sessions (not yet moved to
/// one), for one with a session, and with a renewal of it under way. On
/// fake time, over the real storage, every box in memory.
void main() {
  late SignOutDevice device;

  late _HeldPreferences preferences;

  setUp(() async {
    PreferencesStore.debugOverride(preferences = _HeldPreferences());
    device = await SignOutDevice.open(inMemory: true);
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  // Each wait has its own bound: the server's answer 5 s, a renewal under
  // way 10 s. Nothing waits for the network beyond them.
  const bound = Duration(seconds: 40);

  /// Runs [body] on fake time, and fails unless it has finished once [bound]
  /// has passed there.
  void finishesWithinBound(Future<void> Function() body) {
    var done = false;
    Object? error;
    StackTrace? stackTrace;
    fakeAsync((async) {
      body().then(
        (_) => done = true,
        onError: (Object e, StackTrace s) {
          error = e;
          stackTrace = s;
          done = true;
        },
      );
      async
        ..elapse(bound)
        ..flushMicrotasks();
    });
    if (error != null) Error.throwWithStackTrace(error!, stackTrace!);
    check(because: 'still waiting after $bound', done).isTrue();
  }

  for (final (what, signIn)
      in <(String, Future<Object?> Function(AuthStateManager))>[
        (
          'through the server\'s page',
          (auth) => auth.beginOpenWebUiWebSignIn(),
        ),
        (
          'with a password',
          (auth) => auth.login('a@example.test', 'invented-a'),
        ),
        (
          'in the browser',
          (auth) => auth.loginWithBrowser(
            config: const BrowserSignInConfig(
              provider: 'oidc',
              clientId: 'demo-client',
            ),
          ),
        ),
        (
          'to another server, chosen',
          (auth) => auth.selectUnauthenticatedServerConfig(serverC),
        ),
        ('with LDAP', (auth) => auth.ldapLogin('a@example.test', 'invented-a')),
      ]) {
    for (final read in [false, true]) {
      test(
        '$what: a sign-in says within 15 seconds that an earlier sign-out is '
        'unfinished while ${read ? 'the accounts, read again after it,' : 'a '
                  'delete of it'} holds storage, and so does the next',
        () {
          const account = ServerConfig(
            id: 'a',
            name: 'A',
            url: 'https://a.example',
          );
          final server = FakeOpenWebUiSessions();
          final took = <Duration>[];
          finishesWithinBound(() async {
            await device.storage.saveServerConfigs([account, serverB]);
            await device.storage.setActiveServerId('a');
            final process = await device.start(openWebUi: server);
            await process.container
                .read(incompleteLogoutFenceProvider.notifier)
                .persist(true);
            if (read) {
              await process.container.read(activeServerProvider.future);
              // Not in storage's cache, as five minutes after they were read.
              device.beforeNextClear = () async => device.storage.clearCache();
              device.afterClear = () =>
                  device.secure.gate('openwebui_registry_v1');
            } else {
              device.secure.stalledDeleteKey = 'auth_token_v2';
            }
            for (var i = 0; i < 2; i++) {
              final began = clock.now();
              final said = await signIn(process.auth)
                  .then<Object?>((_) => null, onError: (Object error) => error);
              check(classifySignInFailure('$said'))
                  .equals(SignInFailure.signOutUnfinished);
              took.add(clock.now().difference(began));
            }
          });
          check(took)
              .every((it) => it.isLessOrEqual(const Duration(seconds: 15)));
          check(server.webSignIns).isEmpty();
        },
      );
    }
  }

  test('a token from a window says within 15 seconds that an earlier '
      'sign-out is unfinished while a delete of it holds storage, and clears '
      'nothing itself', () {
    const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
    late Duration took;
    finishesWithinBound(() async {
      await device.storage.saveServerConfigs([account, serverB]);
      await device.storage.setActiveServerId('a');
      final process = await device.start();
      await process.container.read(activeServerProvider.future);
      await process.container
          .read(incompleteLogoutFenceProvider.notifier)
          .persist(true);
      device.secure.stalledDeleteKey = 'auth_token_v2';
      unawaited(device.storage.clearAuthDataIf(canClear: () => true));
      await pumpEventQueue();
      var asked = false;
      device.beforeNextClear = () async => asked = true;
      final began = clock.now();
      final said = await process.auth
          .loginWithApiKey(
            tokenNew,
            authType: 'sso',
            expectedServerConfig: account,
          )
          .then<Object?>((it) => it, onError: (Object error) => error);
      took = clock.now().difference(began);
      check(classifySignInFailure('$said'))
          .equals(SignInFailure.signOutUnfinished);
      check(asked).isFalse();
    });
    check(took).isLessOrEqual(const Duration(seconds: 15));
  });

  test('a pasted token that waits for storage with no sign-out unfinished is '
      'told as too slow, not as an earlier sign-in', () {
    const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
    finishesWithinBound(() async {
      await device.storage.saveServerConfigs([account, serverB]);
      await device.storage.setActiveServerId('a');
      final process = await device.start();
      await process.container.read(activeServerProvider.future);
      device.secure.stalledDeleteKey = 'auth_token_v2';
      unawaited(device.storage.clearAuthDataIf(canClear: () => true));
      await pumpEventQueue();
      final said = await process.auth
          .loginWithApiKey(tokenNew)
          .then<Object?>((it) => it, onError: (Object error) => error);
      check(classifySignInFailure('$said')).equals(SignInFailure.timedOut);
    });
  });

  test('a sign-in says within 15 seconds that an earlier sign-out is '
      'unfinished while the mark for it cannot be taken away, and works once '
      'that late write is done', () {
    const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
    final server = FakeOpenWebUiSessions()
      ..users['a@example.test'] = (id: 'user-a', password: 'invented-a');
    final took = <Duration>[];
    finishesWithinBound(() async {
      await device.storage.saveServerConfigs([account]);
      await device.storage.setActiveServerId('a');
      final process = await device.start(openWebUi: server);
      await process.container
          .read(incompleteLogoutFenceProvider.notifier)
          .persist(true);
      final held = preferences.holdRemoval = Completer<void>();
      Future<Object?> signIn() => process.auth
          .login('a@example.test', 'invented-a')
          .then<Object?>((it) => it, onError: (Object error) => error);
      for (var i = 0; i < 2; i++) {
        final began = clock.now();
        check(classifySignInFailure('${await signIn()}'))
            .equals(SignInFailure.signOutUnfinished);
        took.add(clock.now().difference(began));
      }
      held.complete();
      await pumpEventQueue();
      check(device.markerSet).isFalse();
      check(await signIn()).equals(true);
    });
    check(took).every((it) => it.isLessOrEqual(const Duration(seconds: 15)));
  });

  test('a web view\'s clean-up that never answers does not hold up a '
      'sign-out once the next sign-in page is to make it', () {
    late Duration took;
    finishesWithinBound(() async {
      await device.twoAccounts();
      device.webView
        ..keepsMark = true
        ..holdPurges = Completer<void>();
      final process = await device.start();
      final began = clock.now();
      await process.auth.logout();
      took = clock.now().difference(began);

      await device.checkSignedOut('a', tokenA);
      await device.checkKept('b', tokenB);
      check(device.markerSet).isFalse();
    });
    // The server's answer alone, which never comes here.
    check(took).isLessOrEqual(const Duration(seconds: 5));
  });

  test('an account is signed out of in bounded time while the web views\' '
      'store cannot take its mark', () {
    finishesWithinBound(() async {
      await device.twoAccounts();
      device.webView
        ..holdMark = Completer<void>()
        ..holdPurges = Completer<void>();
      final process = await device.start();
      await process.auth.signOutAccount('a', thenActivate: 'b');
      check(device.webView.marks).length.equals(1);
      check(device.webView.purgeAsked.isCompleted).isTrue();
      await device.checkSignedOut('a', tokenA);
      await device.checkKept('b', tokenB);
    });
  });

  test('an account is removed without a wait for its server, which is told '
      'then', () {
    late Duration took;
    finishesWithinBound(() async {
      await device.twoAccounts();
      final process = await device.start();
      final began = clock.now();
      await process.auth.signOutAccount('a', thenActivate: 'b');
      took = clock.now().difference(began);
      await device.checkSignedOut('a', tokenA);
      await device.checkKept('b', tokenB);
      await pumpEventQueue();
      check(device.server.endedTokens).deepEquals([tokenA]);
    });
    check(took).equals(Duration.zero);
  });

  test('a sign-in goes on in bounded time while the web view\'s clean-up for '
      'an earlier sign-out never answers, and nothing that comes of it later '
      'counts', () async {
    const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
    final server = FakeOpenWebUiSessions()
      ..users['a@example.test'] = (id: 'user-a', password: 'invented-a');
    late SignOutProcess process;
    finishesWithinBound(() async {
      await device.storage.saveServerConfigs([account, serverB]);
      await device.storage.setActiveServerId('a');
      process = await device.start(openWebUi: server);
      await process.container
          .read(incompleteLogoutFenceProvider.notifier)
          .persist(true);
      final held = device.webView.holdPending = Completer<void>();
      await process.auth.beginOpenWebUiWebSignIn();
      held.complete();
      await pumpEventQueue();
    });
    check(server.webSignIns).length.equals(1);
    check(device.markerSet).isTrue();
  });

  final ways = <String, Future<void> Function(SignOutProcess process)>{
    'a sign-out': (process) => process.auth.logout(),
    'the account\'s removal': (process) =>
        process.auth.signOutAccount('a', thenActivate: 'b'),
    // As the sign-out flow runs it: every account's renewals held until
    // the wipe is done.
    'the wipe of the app\'s data': (process) async {
      final wiped = Completer<void>();
      await process.auth.browserSignInSessionsForRevocation(
        holdRenewalsUntil: wiped.future,
      );
      await process.auth
          .logoutAndClearAppData(
            keepServerDetails: false,
            beforeClear: () async {},
          )
          .whenComplete(wiped.complete);
    },
  };

  for (final MapEntry(key: way, value: signOut) in ways.entries) {
    for (final (kind, token) in [
      ('signed in with a password before sessions', tokenA),
      ('with a session', sessionToken(user: 'user-a', session: 'session-a')),
    ]) {
      test('$way of an account $kind ends on the device while the server '
          'never answers', () async {
        late SignOutProcess process;
        finishesWithinBound(() async {
          await device.twoAccounts(a: token);
          process = await device.start();
          // The server's sign-out answer never comes.
          await signOut(process);
        });

        check(device.server.endedTokens).contains(token);
        final stored = await device.secure.readAll();
        check(stored.values.contains(token)).isFalse();
      });
    }

    test('$way ends on the device while a renewal of the account\'s session '
        'waits for a server that never answers', () async {
      const account = ServerConfig(
        id: 'a',
        name: 'A',
        url: 'https://a.example',
      );
      final server = FakeOpenWebUiSessions()
        ..users['a@example.test'] = (id: 'user-a', password: 'invented-a');
      late String signedIn;
      finishesWithinBound(() async {
        await device.storage.saveServerConfigs([account, serverB]);
        await device.storage.setActiveServerId('a');
        final process = await device.start(openWebUi: server);
        await process.auth.login(
          'a@example.test',
          'invented-a',
          rememberCredentials: true,
        );
        signedIn = process.current.token!;
        server.hangs = true;
        unawaited(process.auth.renewOpenWebUiSession(signedIn));
        await signOut(process);
      });

      final stored = await device.secure.readAll();
      check(stored.values.any((v) => v == signedIn)).isFalse();
      check(stored['user_credentials_v2']).isNull();
    });
  }

  for (final answers in [true, false]) {
    test('another account\'s session a sign-out that cannot finish hands on '
        'stays refused while its server\'s request runs past the sign-out\'s '
        'limit, and not once that request '
        '${answers ? 'fails' : 'runs past its own limit'}', () {
      const account = ServerConfig(
        id: 'a',
        name: 'A',
        url: 'https://a.example',
      );
      final server = FakeOpenWebUiSessions()
        ..users['a@example.test'] = (id: 'user-a', password: 'invented-a');
      final tokenOfB = sessionToken(user: 'user-b', session: 'session-b');
      onFakeTime(() async {
        await device.storage.saveServerConfigs([account, serverB]);
        await device.storage.setActiveServerId('a');
        final process = await device.start(openWebUi: server);
        await process.auth.login(
          'a@example.test',
          'invented-a',
          rememberCredentials: true,
        );
        await device.secure.write(
          key: 'auth_token_server_v1:b',
          value: tokenOfB,
        );
        server
          ..holdSignOuts = Completer<void>()
          ..holdSignOutsTo = 'b.example'
          ..failSignOutsTo = 'b.example';
        device.webView.purgeSucceeds = false;
        await device.markUnfinishedForAll();
        await process.auth.logout();
        check(device.storage.isOpenWebUiSessionBeingEnded(serverB, tokenOfB))
            .isTrue();

        await Future<void>.delayed(const Duration(seconds: 20));
        check(device.storage.isOpenWebUiSessionBeingEnded(serverB, tokenOfB))
            .isTrue();

        if (answers) {
          server.holdSignOuts!.complete();
          await Future<void>.delayed(Duration.zero);
        } else {
          // The answer never ends: the request is cut off at its total limit.
          await Future<void>.delayed(const Duration(seconds: 80));
        }
        await pumpEventQueue();
        check(device.storage.isOpenWebUiSessionBeingEnded(serverB, tokenOfB))
            .isFalse();
      });
    });
  }

  for (final (way, twice) in [
    ('a sign-out', false),
    ('the account\'s removal', false),
    ('the wipe of the app\'s data', false),
    // The account signs in again and out again before that renewal answers.
    ('a sign-out', true),
    ('the account\'s removal', true),
    ('the wipe of the app\'s data', true),
  ]) {
    final signOut = ways[way]!;
    test('a renewal of the account\'s session answered after $way stopped '
        'waiting for it${twice ? ', and after a second one of a newer '
                  'session' : ''}, its older token run out, ends the session '
        'with its own token', () {
      const account = ServerConfig(
        id: 'a',
        name: 'A',
        url: 'https://a.example',
      );
      late FakeOpenWebUiSessions server;
      late String session;
      onFakeTime(() async {
        // Made on fake time: its completers' listeners run there.
        server = FakeOpenWebUiSessions()
          ..users['a@example.test'] = (id: 'user-a', password: 'invented-a');
        await device.storage.saveServerConfigs([account]);
        await device.storage.setActiveServerId('a');
        final process = await device.start(openWebUi: server);
        await process.auth.login(
          'a@example.test',
          'invented-a',
          rememberCredentials: true,
        );
        final began = process.current.token!;
        session = jwtClaims(began)!['sid'] as String;
        server
          ..expireAccessTokens()
          ..holdRefresh = Completer<void>();
        final renewing = process.auth.renewOpenWebUiSession(began);
        await server.refreshAsked.future;

        // The sign-out waits for the renewal no longer than its limit, and
        // ends the session with the token that ran out: refused.
        await signOut(process);
        check(
          because:
              'ended with the token that ran out: '
              '${server.signOuts.map((it) => it.session)}',
          server.sessionLive(session),
        ).isTrue();
        if (twice) {
          await device.storage.saveServerConfigs([account]);
          check(await process.auth.selectUnauthenticatedServerConfig(account))
              .isTrue();
          await process.container.read(activeServerProvider.future);
          check(
            await process.auth.login(
              'a@example.test',
              'invented-a',
              rememberCredentials: true,
            ),
          ).isTrue();
          check(jwtClaims(process.current.token!)!['sid'])
              .not((it) => it.equals(session));
          await signOut(process);
        }

        server.holdRefresh!.complete();
        await renewing;
        await pumpEventQueue();
      });

      check(server.sessionLive(session)).isFalse();
      check(server.signOuts.last.host).equals('a.example');
    });
  }

  /// Has [server]'s held renewal answered and not saved, the client keeping
  /// the older token: a web sign-in's code is being exchanged meanwhile, and
  /// the server refuses that code.
  Future<void> answeredAndNotSaved(
    SignOutProcess process,
    FakeOpenWebUiSessions server,
  ) async {
    await process.auth.beginOpenWebUiWebSignIn();
    final callback = Uri.parse(
      server.approve(server.webSignIns.keys.single, 'a@example.test'),
    );
    server
      ..holdExchanges = Completer<void>()
      ..exchangeAsked = Completer<void>();
    final completing = process.auth
        .completeOpenWebUiWebSignIn(
          callback
              .replace(
                queryParameters: {
                  ...callback.queryParameters,
                  'code': 'not-the-code',
                },
              )
              .toString(),
        )
        .then((_) {}, onError: (Object _) {});
    await server.exchangeAsked.future;
    server.holdRefresh!.complete();
    await pumpEventQueue();
    server.holdExchanges!.complete();
    await completing;
  }

  test('a removal that fails after a renewal it did not save: the session '
      'goes on, and its next renewal is taken', () {
    onFakeTime(() async {
      const account = ServerConfig(
        id: 'a',
        name: 'A',
        url: 'https://a.example',
      );
      final server = FakeOpenWebUiSessions()
        ..users['a@example.test'] = (id: 'user-a', password: 'invented-a');
      await device.storage.saveServerConfigs([account, serverB]);
      await device.storage.setActiveServerId('a');
      final process = await device.start(openWebUi: server);
      await process.auth.login(
        'a@example.test',
        'invented-a',
        rememberCredentials: true,
      );
      final began = process.current.token!;
      server
        ..expireAccessTokens()
        ..holdRefresh = Completer<void>();
      final renewing = process.auth
          .renewOpenWebUiSession(began)
          .then((_) {}, onError: (Object _) {});
      await server.refreshAsked.future;
      await answeredAndNotSaved(process, server);
      await renewing;

      device.removalThrows = true;
      await check(process.auth.signOutAccount('a', thenActivate: 'b'))
          .throws<StateError>();
      await pumpEventQueue();
      check(server.signOuts).isEmpty();

      await process.auth.renewOpenWebUiSession(process.current.token ?? began);
      check(process.current.status).equals(AuthStatus.authenticated);
      check(process.current.token).isNotNull().not((it) => it.equals(began));
      check(sameOpenWebUiSession(process.current.token!, began)).isTrue();
    });
  });

  // The wipe's steps (see `_takeUpWipedRenewal`) against a renewal of its
  // session that the app does not save, the older access token run out.
  // Each row: when the renewal is answered, which step fails, and whether
  // the server still ends the session (only a failed end request leaves it).
  for (final (
        kind,
        answered,
        fenceFails,
        endFails,
        clientToken,
        clear,
        switches,
      )
      in [
        (
          'answered before the wipe began',
          _Answer.beforeWipe,
          false,
          false,
          true,
          _Clear.clears,
          false,
        ),
        (
          'answered before the wipe began, the client keeping the older token',
          _Answer.beforeWipeClientKept,
          false,
          false,
          true,
          _Clear.clears,
          false,
        ),
        (
          'answered before the wipe began, the fence write failing',
          _Answer.beforeWipe,
          true,
          false,
          true,
          _Clear.clears,
          false,
        ),
        (
          'answered while the fence is written',
          _Answer.atFence,
          false,
          false,
          true,
          _Clear.clears,
          false,
        ),
        (
          'answered while the fence write fails',
          _Answer.atFence,
          true,
          false,
          true,
          _Clear.clears,
          false,
        ),
        (
          'answered while the session\'s end request is out',
          _Answer.atEndRequest,
          false,
          false,
          true,
          _Clear.clears,
          false,
        ),
        (
          'answered after the wipe, its client holding no token',
          _Answer.afterWipe,
          false,
          false,
          false,
          _Clear.clears,
          false,
        ),
        (
          'answered before the wipe began, the end request failing',
          _Answer.beforeWipe,
          false,
          true,
          true,
          _Clear.clears,
          false,
        ),
        (
          'answered before the wipe began, the client keeping the older token, '
              'the local clear throwing',
          _Answer.beforeWipeClientKept,
          false,
          false,
          true,
          _Clear.throws,
          false,
        ),
        (
          'answered before the wipe began, the client keeping the older token, '
              'the local clear throwing while server details are kept',
          _Answer.beforeWipeClientKept,
          false,
          false,
          true,
          _Clear.throwsKeepingServers,
          false,
        ),
        (
          'answered before the wipe began, the fence write failing and the '
              'local clear throwing',
          _Answer.beforeWipe,
          true,
          false,
          true,
          _Clear.throws,
          false,
        ),
        (
          'answered before the wipe began, no client, another account taken '
              'into use while the session is read from storage',
          _Answer.beforeWipe,
          false,
          false,
          true,
          _Clear.clears,
          true,
        ),
        (
          'answered before the wipe began, the local clear throwing while '
              'server details are kept',
          _Answer.beforeWipe,
          false,
          false,
          true,
          _Clear.throwsKeepingServers,
          false,
        ),
      ]) {
    test('the wipe of the app\'s data and a renewal it does not save: '
        '$kind', () {
      const account = ServerConfig(
        id: 'a',
        name: 'A',
        url: 'https://a.example',
      );
      late FakeOpenWebUiSessions server;
      late String began;
      late Map<String, String> kept;
      onFakeTime(() async {
        server = FakeOpenWebUiSessions()
          ..users['a@example.test'] = (id: 'user-a', password: 'invented-a');
        final fenceReached = Completer<void>();
        final fenceHeld = Completer<void>();
        var armed = false;
        PreferencesStore.debugOverride(
          PreferencesStore.instance,
          writeInterceptor: (_, key, value) async {
            if (!armed ||
                key != PreferenceKeys.incompleteLogoutFence ||
                value != true) {
              return null;
            }
            armed = false;
            fenceReached.complete();
            await fenceHeld.future;
            return fenceFails ? false : null;
          },
        );
        await device.storage.saveServerConfigs([
          account,
          if (switches) serverB,
        ]);
        await device.storage.setActiveServerId('a');
        final process = await device.start(openWebUi: server);
        await process.auth.login(
          'a@example.test',
          'invented-a',
          rememberCredentials: true,
        );
        began = process.current.token!;
        server
          ..expireAccessTokens()
          ..holdRefresh = Completer<void>();
        if (endFails) server.failSignOutsTo = 'a.example';
        final renewing = process.auth
            .renewOpenWebUiSession(began)
            .then((_) {}, onError: (Object _) {});
        await server.refreshAsked.future;
        if (answered == _Answer.beforeWipe) {
          // Not saved: another sign-in is being tried as it is answered.
          final trying = process.auth.login('a@example.test', 'not-the-one');
          server.holdRefresh!.complete();
          await trying.then((_) {}, onError: (Object _) {});
          await pumpEventQueue();
        }
        if (answered == _Answer.beforeWipeClientKept) {
          await answeredAndNotSaved(process, server);
          check(
            because: 'the client keeps the token the renewal replaced',
            process.container.read(apiServiceProvider)?.authToken,
          ).equals(began);
        }
        if (!clientToken) {
          process.container.read(apiServiceProvider)!.updateAuthToken(null);
        }
        HeldGate? reading;
        if (switches) {
          // No client: the wipe reads the session from storage, and B is
          // taken into use while it does.
          await process.container
              .read(reviewerModeProvider.notifier)
              .setEnabled(true);
          check(process.container.read(apiServiceProvider)).isNull();
          reading = device.secure.gate('auth_token_v2');
        }
        if (answered == _Answer.atEndRequest) {
          server
            ..holdSignOuts = Completer<void>()
            ..holdSignOutsTo = 'a.example';
        }
        armed = answered == _Answer.atFence || fenceFails;
        if (!armed) fenceHeld.complete();

        device.clearAllThrows = clear != _Clear.clears;
        // As the sign-out flow runs it: every account's renewals held until
        // the wipe is done.
        Future<void> wipe() async {
          final wiped = Completer<void>();
          await process.auth.browserSignInSessionsForRevocation(
            holdRenewalsUntil: wiped.future,
          );
          await process.auth
              .logoutAndClearAppData(
                keepServerDetails: clear == _Clear.throwsKeepingServers,
                beforeClear: () async {},
              )
              .whenComplete(wiped.complete);
        }

        final wiping = wipe().then((_) {}, onError: (Object _) {});
        if (reading != null) {
          await reading.reached.future;
          await PreferencesStore.put(PreferenceKeys.activeServerId, 'b');
          process.container.invalidate(activeServerProvider);
          reading.release.complete();
        }
        switch (answered) {
          case _Answer.beforeWipe || _Answer.beforeWipeClientKept:
            break;
          case _Answer.atFence:
            await fenceReached.future;
            server.holdRefresh!.complete();
            await pumpEventQueue();
          case _Answer.atEndRequest:
            await server.signOutAsked.future;
            server.holdRefresh!.complete();
            await pumpEventQueue();
            server.holdSignOuts!.complete();
          case _Answer.afterWipe:
            // Past the wipe's 10 s wait for the renewal.
            unawaited(
              Future<void>.delayed(
                const Duration(seconds: 11),
                server.holdRefresh!.complete,
              ),
            );
        }
        if (!fenceHeld.isCompleted) fenceHeld.complete();
        await wiping;
        await renewing;
        await pumpEventQueue();
        kept = await device.secure.readAll();
      });

      final session = jwtClaims(began)!['sid'] as String;
      // Nothing of the session is left on the device.
      check(kept.values.where((value) => value.contains(began))).isEmpty();
      if (endFails) {
        // A refused end is not retried: the request carried the renewal's
        // token, the one the server still accepts.
        check(server.sessionLive(session)).isTrue();
        check(
          server.signOuts
              .where((it) => it.session == session)
              .map((it) => it.bearer == began),
        ).deepEquals([false]);
      } else {
        check(server.sessionLive(session)).isFalse();
      }
    });
  }
}

enum _Answer {
  beforeWipe,
  beforeWipeClientKept,
  atFence,
  atEndRequest,
  afterWipe,
}

/// What the wipe's local clear does: it clears, or it clears and then
/// throws (as storage does when it cannot restore the server details it was
/// asked to keep), with the server details kept or not.
enum _Clear { clears, throws, throwsKeepingServers }

/// Preferences whose disk can hold the removal of the sign-out's mark.
final class _HeldPreferences extends InMemoryKeyValueStore {
  Completer<void>? holdRemoval;

  @override
  Future<bool> remove(String key) async {
    if (key == PreferenceKeys.incompleteLogoutFence) await holdRemoval?.future;
    return super.remove(key);
  }
}
