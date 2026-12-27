import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/proxy_renewal.dart';
import 'package:conduit_core/auth/proxy_session.dart';
import 'package:conduit_core/models/browser_sign_in_session.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart'
    show withSessionHeaders;
import 'package:dio/dio.dart' show DioException;
import 'package:riverpod/riverpod.dart' show AsyncValue, AsyncValueExtensions;
import 'package:test/test.dart';

import '../support/cookie_proxy.dart';
import '../support/fake_openwebui_sessions.dart';
import '../support/sign_out_device.dart';

/// How the account signs in again.
enum _Saved { session, password, browser, token }

/// What the renewal meets behind the proxy's new session.
enum _Server {
  issuesAndAccepts,
  issuesAndRefuses,
  issuesForAnother,
  endsTheSession,
  refusesThePassword,
  givesNoAnswer,
}

enum _Outcome { renewed, ended, asBefore }

/// What the renewal left by its own write.
enum _Left { itsSession, aSessionByPassword, aSessionByBrowser, none }

/// What the last question meets, once the session is saved.
enum _Last { answers, theProxyLetsGo, noNetwork }

enum _Meanwhile { nothing, anotherAccount, aNewerSignIn }

/// What becomes of the new cookie and of the account, for every kind of saved
/// sign-in and every answer. A cookie stays with a session renewed through it,
/// or where the session is over; whatever else happens leaves all as it was.
void main() {
  const email = 'a@example.test';
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  late CookieProxy proxy;
  late SignOutProcess process;
  late String began;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
    server = FakeOpenWebUiSessions(version: '0.14.3')
      ..users[email] = (id: 'user-a', password: 'invented-password-a')
      ..users['b@example.test'] = (id: 'user-b', password: 'invented-b');
    proxy = await CookieProxy.start(server);
    final account = ServerConfig(
      id: 'a',
      name: 'A',
      url: proxy.url,
      customHeaders: const {'Cookie': 'proxy_session=old'},
    );
    await device.storage.saveServerConfigs([account]);
    await device.storage.setActiveServerId(account.id);
    process = await device.start(openWebUi: Loopback());
    check(
      await process.auth.login(
        email,
        'invented-password-a',
        rememberCredentials: true,
      ),
    ).isTrue();
    began = process.current.token!;
    OpenWebUiServerVersions.heard(account.url, '0.14.3');
    proxy.people
      ..remove('proxy_session=old')
      ..['proxy_session=renewed'] = email
      ..['proxy_session=other'] = 'b@example.test';
    process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
  });

  tearDown(() async {
    await proxy.close();
    await device.close();
    OpenWebUiServerVersions.debugReset();
    PreferencesStore.debugReset();
  });

  Future<void> save(_Saved kind) => switch (kind) {
    _Saved.session => Future.value(),
    _Saved.password => device.storage.saveCredentials(
      serverId: 'a',
      username: email,
      password: 'invented-password-a',
    ),
    _Saved.browser => device.storage.saveCredentials(
      serverId: 'a',
      username: 'jwt_user',
      password: began,
      authType: AuthTypes.ssoBrowser,
    ),
    _Saved.token => device.storage.saveCredentials(
      serverId: 'a',
      username: 'jwt_user',
      password: began,
      authType: AuthTypes.token,
    ),
  };

  /// Has the server answer [kind] so; the cookie the user came back with.
  String answers(_Saved kind, _Server answer) {
    device.browserRenews = () => (
      token: server.issueTo('user-a'),
      session: const BrowserSignInSession(
        serverId: 'server',
        provider: 'oidc',
        clientId: 'conduit',
        issuer: 'https://id.example.test',
        tokenEndpoint: 'https://id.example.test/token',
        refreshToken: 'invented-refresh',
        owuiUserId: 'user-a',
      ),
    );
    // A kept token with time left is all that a token sign-in has to show.
    final live =
        kind == _Saved.token &&
        answer != _Server.endsTheSession &&
        answer != _Server.givesNoAnswer;
    if (!live) server.expireAccessTokens();
    switch (answer) {
      case _Server.issuesAndAccepts:
        break;
      case _Server.issuesAndRefuses:
        return 'other';
      case _Server.issuesForAnother:
        proxy.signsInItsOwn = true;
        return 'other';
      case _Server.endsTheSession:
        server.revoke(jwtClaims(began)!['sid'] as String);
        device.browserRenewalFails = BrowserSignInFailure.refreshExpired;
      case _Server.refusesThePassword:
        server.users[email] = (id: 'user-a', password: 'invented-other');
      case _Server.givesNoAnswer:
        proxy.unanswered = switch (kind) {
          _Saved.session => '/api/v1/auths/sessions/refresh',
          _Saved.password => '/api/v1/auths/signin',
          _Saved.token => '/api/v1/auths/',
          _Saved.browser => null,
        };
        device.browserRenewalFails = BrowserSignInFailure.network;
    }
    return 'renewed';
  }

  _Outcome expected(_Saved kind, _Server answer) => switch (answer) {
    _Server.issuesAndAccepts => _Outcome.renewed,
    // A password outlives the session it opened.
    _Server.endsTheSession =>
      kind == _Saved.password ? _Outcome.renewed : _Outcome.ended,
    _Server.refusesThePassword => _Outcome.ended,
    _ => _Outcome.asBefore,
  };

  Future<ProxyRenewalOutcome> renew(String cookie) async =>
      renewProxySessionInPlace(
    process.container,
    activeServer: (await device.storage.getServerConfigsStrict()).single,
    capture: ProxyAuthCapture(cookies: {'proxy_session': cookie}),
  );

  for (final kind in _Saved.values) {
    for (final answer in _Server.values) {
      if (answer == _Server.refusesThePassword && kind != _Saved.password) {
        continue;
      }
      for (final clears in [true, false]) {
        for (final alone in [true, false]) {
          test('${kind.name}, the server ${answer.name}'
              '${clears ? '' : ', nothing can be cleared'}'
              '${alone ? '' : ', another silent sign-in at the same time'}',
              () async {
            await save(kind);
            final saved = await device.storage.getSavedCredentialsStrict();
            final cookie = answers(kind, answer);
            if (!clears) {
              device.secure.alwaysRefusedDeleteKey = 'user_credentials_v2';
            }
            Future<void>? other;
            if (!alone) {
              proxy.hooks['GET /api/v1/auths/'] = () async {
                other = process.auth.silentLogin().then((_) {});
              };
            }

            Object? failed;
            try {
              await renew(cookie);
            } catch (error) {
              failed = error;
            }
            await other;
            final after = await process.settled();
            final stored = (await device.storage.getServerConfigsStrict())
                .single
                .customHeaders['Cookie'];
            final savedNow = await device.storage.getSavedCredentialsStrict();
            final tokenNow = (await device.secure.readAll())['auth_token_v2'];

            void isAsBefore() {
              check(stored).equals('proxy_session=old');
              check(after.token).equals(began);
              check(after.user?.id).equals('user-a');
              check(after.status).equals(AuthStatus.error);
              check(tokenNow).equals(began);
              check(savedNow).isNotNull().deepEquals(saved!);
            }

            void isAs(_Outcome outcome) {
              switch (outcome) {
                case _Outcome.asBefore:
                  isAsBefore();
                case _Outcome.renewed:
                  check(stored).equals('proxy_session=renewed');
                  // A session that needed no renewal is shown again by the
                  // check that follows, which leaves the issue to a sign-in
                  // begun meanwhile.
                  if (alone || kind != _Saved.token) {
                    check(after.status).equals(AuthStatus.authenticated);
                  }
                  check(after.user?.id).equals('user-a');
                  check(tokenNow).equals(after.token);
                  check(savedNow).isNotNull();
                case _Outcome.ended:
                  check(stored).equals('proxy_session=renewed');
                  check(after.status).equals(AuthStatus.credentialError);
                  check(after.token).isNull();
                  check(tokenNow).isNull();
                  // Not read any more, also when it can't be deleted.
                  check(savedNow).isNull();
              }
            }

            final outcome = expected(kind, answer);
            // A live token refused is told as it was refused.
            if (alone &&
                !(kind == _Saved.token && answer == _Server.issuesAndRefuses)) {
              check(failed is ProxyRenewalWrongUser).equals(cookie == 'other');
            }
            // The other sign-in can have taken the session over: then the
            // renewal leaves all to it, and never half of its own.
            if (!alone && failed != null) {
              isAsBefore();
            } else {
              check(failed == null).equals(outcome != _Outcome.asBefore);
              isAs(outcome);
            }

            // Nothing that was needed for it is lost: the right person's
            // sign-in at the proxy, with the server back, renews it.
            if (stored == 'proxy_session=old' &&
                (outcome != _Outcome.ended)) {
              proxy
                ..unanswered = null
                ..signsInItsOwn = false;
              device
                ..browserRenewalFails = null
                ..secure.alwaysRefusedDeleteKey = null;
              if (kind != _Saved.token) {
                await renew('renewed');
                check((await process.settled()).status)
                    .equals(AuthStatus.authenticated);
              }
            }
          });
        }
      }
    }
  }

  // From its own write on, the session in place can be the renewal's own. It
  // answers for that one alone: a proxy that lets go shows the connection issue
  // on it, and whatever took the account over is left as it is.
  for (final left in _Left.values) {
    for (final last in _Last.values) {
      // Nothing more is asked about a session that ended.
      if (left == _Left.none && last != _Last.answers) continue;
      for (final meanwhile in _Meanwhile.values) {
        test('after it left ${left.name}, ${last.name}, '
            'meanwhile ${meanwhile.name}', () async {
          await device.storage.saveServerConfigs([
            ...await device.storage.getServerConfigsStrict(),
            const ServerConfig(id: 'b', name: 'B', url: 'http://127.0.0.1:1'),
          ]);
          proxy.people['proxy_session=newer'] = email;
          final kind = switch (left) {
            _Left.itsSession || _Left.none => _Saved.session,
            _Left.aSessionByPassword => _Saved.password,
            _Left.aSessionByBrowser => _Saved.browser,
          };
          await save(kind);
          answers(
            kind,
            left == _Left.none
                ? _Server.endsTheSession
                : _Server.issuesAndAccepts,
          );
          final from = (await device.storage.getServerConfigsStrict())
              .singleWhere((config) => config.id == 'a');

          String? newer;
          Future<void> happens() async {
            switch (meanwhile) {
              case _Meanwhile.nothing:
                break;
              case _Meanwhile.anotherAccount:
                await process.auth.switchToAccount('b');
              case _Meanwhile.aNewerSignIn:
                newer = server.issueTo('user-a');
                check(
                  await process.auth.commitPrevalidatedProxySession(
                    serverConfig: from.copyWith(
                      customHeaders: const {'Cookie': 'proxy_session=newer'},
                    ),
                    token: newer!,
                    user: const User(
                      id: 'user-a',
                      username: 'a',
                      email: email,
                      role: 'user',
                    ),
                  ),
                ).isTrue();
            }
          }

          Future<void>? happened;
          final written = process.container.listen<AsyncValue<AuthState>>(
            authStateManagerProvider,
            (_, next) {
              final now = next.value;
              if (happened != null ||
                  now == null ||
                  !(now.isAuthenticated ||
                      now.status == AuthStatus.credentialError)) {
                return;
              }
              // Once the commit that shows this is through.
              final going = happened = Future(happens);
              // Whoever asks from here on is answered once that is done.
              Future<void> answer() async {
                proxy.hooks['GET /api/v1/auths/'] = answer;
                await going;
                switch (last) {
                  case _Last.answers:
                    break;
                  case _Last.theProxyLetsGo:
                    proxy.people.remove('proxy_session=renewed');
                  case _Last.noNetwork:
                    proxy.unanswered = '/api/v1/auths/';
                }
              }

              proxy.hooks['GET /api/v1/auths/'] = answer;
            },
          );
          addTearDown(written.close);

          Object? outcome;
          try {
            outcome = await renewProxySessionInPlace(
              process.container,
              activeServer: from,
              capture: const ProxyAuthCapture(
                cookies: {'proxy_session': 'renewed'},
              ),
              // As a host asks: about the session as the renewal began.
              canCommit: sessionStillInUse(process.container),
            );
          } catch (error) {
            outcome = error;
          }
          check(happened).isNotNull();
          await happened;
          final after = await process.settled();
          final cookie = (await device.storage.getServerConfigsStrict())
              .singleWhere((config) => config.id == 'a')
              .customHeaders['Cookie'];
          final fails = last != _Last.answers;
          // What is sent goes with what is kept.
          final inUse = await process.container.read(
            activeServerProvider.future,
          );
          if (inUse?.id == 'a') {
            check(
              process.container
                  .read(apiServiceProvider)
                  ?.serverConfig
                  .customHeaders['Cookie'],
            ).equals(cookie);
          }

          switch (meanwhile) {
            case _Meanwhile.nothing:
              if (fails) {
                check(outcome).isA<Object>().not(
                  (it) => it.isA<ProxyRenewalOutcome>(),
                );
                check(cookie).equals('proxy_session=old');
                check(after.status).equals(AuthStatus.error);
                check(after.token).isNotNull();
              } else {
                check(outcome).equals(ProxyRenewalOutcome.renewed);
                check(cookie).equals('proxy_session=renewed');
                check(after.status).equals(
                  left == _Left.none
                      ? AuthStatus.credentialError
                      : AuthStatus.authenticated,
                );
              }
            case _Meanwhile.anotherAccount:
              if (left != _Left.none) {
                check(outcome).equals(ProxyRenewalOutcome.overtaken);
              }
              check(await device.storage.getEffectiveActiveServerId())
                  .equals('b');
              check(cookie)
                  .equals('proxy_session=${fails ? 'old' : 'renewed'}');
              check(after.status).not((it) => it.equals(AuthStatus.error));
              check(after.isAuthenticated).isFalse();
            case _Meanwhile.aNewerSignIn:
              if (left != _Left.none) {
                check(outcome).equals(ProxyRenewalOutcome.overtaken);
              }
              check(cookie).equals('proxy_session=newer');
              check(after.token).equals(newer!);
              check(after.status).equals(AuthStatus.authenticated);
          }
        });
      }
    }
  }

  // The cookies are in place before the session's end is shown. A sign-in that
  // begins in between has the account: the end is not shown, and nothing ever
  // showed whose the cookies are.
  for (final (how, cookie) in [
    ('comes to nothing', 'old'),
    ('writes a cookie of its own', 'newer'),
  ]) {
    test('a sign-in begun as the cookies of an ended session are saved, which '
        '$how', () async {
      answers(_Saved.session, _Server.endsTheSession);
      proxy.people['proxy_session=newer'] = email;
      final from = (await device.storage.getServerConfigsStrict()).single;
      final held = Completer<void>();
      proxy.hooks['POST /api/v1/auths/signin'] = () => held.future;
      Future<bool>? signIn;
      var asked = 0;
      final outcome = await renewProxySessionInPlace(
        process.container,
        activeServer: from,
        capture: const ProxyAuthCapture(cookies: {'proxy_session': 'renewed'}),
        // Asked last right before the cookies are saved.
        canCommit: () {
          if (++asked < 2) return true;
          signIn = cookie == 'old'
              ? process.auth
                    .login(email, 'invented-password-a')
                    .onError((_, _) => false)
              : process.auth.commitPrevalidatedProxySession(
                  serverConfig: from.copyWith(
                    customHeaders: const {'Cookie': 'proxy_session=newer'},
                  ),
                  token: server.issueTo('user-a'),
                  user: const User(
                    id: 'user-a',
                    username: 'a',
                    email: email,
                    role: 'user',
                  ),
                );
          return true;
        },
      );
      held.complete();
      check(await signIn!).equals(cookie == 'newer');
      check(outcome).equals(ProxyRenewalOutcome.overtaken);
      check(
        (await device.storage.getServerConfigsStrict())
            .single
            .customHeaders['Cookie'],
      ).equals('proxy_session=$cookie');
    });
  }

  // What the live client, and the check of the server's health, send.
  for (final kind in _Saved.values) {
    for (final shownSignedIn in [true, false]) {
      test('once a renewal of ${kind.name} has saved the new cookie, no request '
          'goes out with the earlier one, and one under way is answered'
          '${shownSignedIn ? ', signed in throughout' : ''}', () async {
        await save(kind);
        if (shownSignedIn) {
          proxy.people['proxy_session=old'] = email;
          await process.auth.retryConnectionIssue();
          check(process.current.isAuthenticated).isTrue();
        }
        answers(kind, _Server.issuesAndAccepts);
        final container = process.container;
        final released = Completer<void>();
        final arrived = Completer<void>();
        proxy.hooks['GET /api/v1/under-way'] = () async {
          arrived.complete();
          await released.future;
        };
        Future<int?> ask(String path) async {
          final dio = container.read(apiServiceProvider)!.dio;
          try {
            return (await dio.get<Object?>(path)).statusCode;
          } on DioException catch (error) {
            return error.response?.statusCode;
          }
        }

        final underWay = ask('/api/v1/under-way');
        await arrived.future;
        proxy.people.remove('proxy_session=old');

        final asks = <Future<Object?>>[];
        void saved() {
          final health = container.read(connectivityServiceProvider);
          asks
            ..add(ask('/api/v1/after'))
            // Once it has heard that there is a network.
            ..add(Future(health.checkNow));
        }

        proxy.cookiesFor.remove('/health');
        // The server is read again, or the session shown, once it is saved.
        final reads = container.listen<AsyncValue<ServerConfig?>>(
          activeServerProvider,
          (_, next) {
            if (next.isLoading ||
                next.value?.customHeaders['Cookie'] ==
                    'proxy_session=renewed') {
              saved();
            }
          },
        );
        final shows = container.listen<AsyncValue<AuthState>>(
          authStateManagerProvider,
          (_, next) {
            if (next.value?.isAuthenticated == true) saved();
          },
        );
        await renew('renewed');
        saved();
        reads.close();
        shows.close();
        await Future.wait(asks);
        for (final path in ['/api/v1/after', '/health']) {
          check(because: path, proxy.cookiesFor[path])
              .isNotNull()
              .every((it) => it.equals('proxy_session=renewed'));
        }
        released.complete();
        // The proxy's answer, as its cookie has run out: not cancelled.
        check(await underWay).equals(302);
      });
    }
  }

  // Its cookies are saved as the account changes: the server is read again for
  // the other account then, not for the save.
  for (final early in [true, false]) {
    test("cookies saved for one account's server as another is taken into use "
        '${early ? 'before' : 'while'} it is read are not sent to that one, nor '
        "is the first account's token", () async {
      const other = 'b@example.test';
      final elsewhere = await CookieProxy.start(
        FakeOpenWebUiSessions(version: '0.14.3')
          ..users[other] = (id: 'user-b', password: 'invented-b'),
      );
      addTearDown(elsewhere.close);
      elsewhere.people['proxy_session=b'] = other;
      proxy.people['proxy_session=old'] = email;
      await process.auth.retryConnectionIssue();
      final container = process.container;
      final from = (await device.storage.getServerConfigsStrict()).single;
      await device.storage.saveServerConfigs([
        from,
        ServerConfig(
          id: 'b',
          name: 'B',
          url: elsewhere.url,
          customHeaders: const {'Cookie': 'proxy_session=b'},
        ),
      ]);
      container.invalidate(serverConfigsProvider);
      await process.auth.switchToAccount('b');
      check(
        await process.auth.login(
          other,
          'invented-b',
          rememberCredentials: true,
        ),
      ).isTrue();
      final theirs = process.current.token!;
      await process.auth.switchToAccount('a');
      final ours = (await process.settled()).token!;
      check(ours).not((it) => it.equals(theirs));
      elsewhere.tokens.clear();

      final asks = <Future<void>>[];
      void ask() {
        if (container.read(apiServiceProvider) case final api?) {
          asks.add(
            api.dio
                .get<Object?>('/api/v1/meanwhile')
                .then((_) {}, onError: (Object _) {}),
          );
        }
      }

      var saved = false;
      void save() {
        if (saved) return;
        saved = true;
        container
            .read(savedSessionHeadersProvider)
            .saved(from, const {'Cookie': 'proxy_session=renewed'});
      }

      final subscriptions = [
        container.listen(activeServerProvider, (_, next) {
          if (next.isLoading) save();
          ask();
        }),
        container.listen(authStateManagerProvider, (_, _) => ask()),
        container.listen(apiAuthTokenMirrorProvider, (_, _) => ask()),
      ];
      addTearDown(() {
        for (final subscription in subscriptions) {
          subscription.close();
        }
      });
      if (early) save();
      await process.auth.switchToAccount('b');
      await process.settled();
      check(saved).isTrue();
      ask();
      await Future.wait(asks);
      check(elsewhere.tokens).deepEquals({theirs});
      check(proxy.tokens).not((it) => it.contains(theirs));
      check(elsewhere.cookiesFor['/api/v1/meanwhile'])
          .isNotNull()
          .every((it) => it.equals('proxy_session=b'));
    });
  }

  test('a save as the server is read again for another reason leaves it '
      'loading', () async {
    final container = process.container;
    final from = (await container.read(activeServerProvider.future))!;
    container.listen(apiServiceProvider, (_, _) {});
    // As a change of account, or a sign-out, has it read.
    container.invalidate(serverConfigsProvider);
    await container.read(serverConfigsProvider.future);
    check(container.read(activeServerProvider).isLoading).isTrue();
    final before = container.read(apiServiceProvider);
    container
        .read(savedSessionHeadersProvider)
        .saved(from, const {'Cookie': 'proxy_session=renewed'});
    check(container.read(activeServerProvider).isLoading).isTrue();
    check(container.read(apiServiceProvider)).identicalTo(before);
  });

  test('a save as the same server is read again goes out at once, and the '
      'reading still says what the server is', () async {
    final container = process.container;
    final from = (await container.read(activeServerProvider.future))!;
    container.listen(apiServiceProvider, (_, _) {});
    // Another change to it, saved but not read yet.
    await device.storage.saveServerConfigs([from.copyWith(name: 'Renamed')]);
    container
      ..invalidate(serverConfigsProvider)
      ..invalidate(activeServerProvider);
    check(container.read(activeServerProvider).isRefreshing).isTrue();
    container
        .read(savedSessionHeadersProvider)
        .saved(from, const {'Cookie': 'proxy_session=renewed'});
    check(
      container.read(apiServiceProvider)?.serverConfig.customHeaders['Cookie'],
    ).equals('proxy_session=renewed');

    check(
      (await container.read(activeServerProvider.future))?.name,
    ).equals('Renamed');
  });

  test('a save as another account\'s server is read is not shown in its '
      'place', () async {
    final container = process.container;
    final from = (await container.read(activeServerProvider.future))!;
    container.listen(apiServiceProvider, (_, _) {});
    await device.storage.saveServerConfigs([
      from,
      const ServerConfig(id: 'b', name: 'B', url: 'http://127.0.0.1:1'),
    ]);
    await device.storage.setActiveServerId('b');
    container
      ..invalidate(serverConfigsProvider)
      ..invalidate(activeServerProvider);
    check(container.read(activeServerProvider).isRefreshing).isTrue();
    final next = container.read(activeServerProvider.future);
    container
        .read(savedSessionHeadersProvider)
        .saved(from, const {'Cookie': 'proxy_session=renewed'});
    check((await next)?.id).equals('b');
  });

  test('what another sign-in writes over cookies just saved is what goes out '
      'from then on', () async {
    final container = process.container;
    final from = (await container.read(activeServerProvider.future))!;
    container.listen(apiServiceProvider, (_, _) {});
    String? sent() => container
        .read(apiServiceProvider)
        ?.serverConfig
        .customHeaders['Cookie'];
    void save(String cookie, {required String over}) => container
        .read(savedSessionHeadersProvider)
        .saved(
          withSessionHeaders(from, {'Cookie': 'proxy_session=$over'}),
          {'Cookie': 'proxy_session=$cookie'},
        );
    save('renewed', over: 'old');
    check(sent()).equals('proxy_session=renewed');
    // Taken back, and saved again, before anything was read.
    save('old', over: 'renewed');
    check(sent()).equals('proxy_session=old');
    save('newer', over: 'old');
    check(sent()).equals('proxy_session=newer');
    // Of the account's other address, which is not the one in use.
    container
        .read(savedSessionHeadersProvider)
        .saved(from.copyWith(url: 'http://127.0.0.1:1'), const {
          'Cookie': 'proxy_session=elsewhere',
        });
    check(sent()).equals('proxy_session=newer');
  });

  test('a renewal rolled back once it was shown leaves the live client with '
      'the earlier cookie', () async {
    answers(_Saved.session, _Server.issuesAndAccepts);
    device.commitFailsAfterShown = true;
    await check(renew('renewed')).throws<Object>();
    await process.settled();
    await process.container.read(activeServerProvider.future);
    final live = process.container.read(apiServiceProvider)!;
    check(live.serverConfig.customHeaders['Cookie'])
        .equals('proxy_session=old');
    check(live.authToken).isNotNull().equals(process.current.token!);
  });
}
