import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_native_session.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/sign_out_device.dart';

/// A sign-in through a web window on Open WebUI 0.14.2 and later (SSO, a
/// trusted header, a sign-in proxy): the core asks the server for a
/// request, the window shows the server's page and catches its callback,
/// and the core trades the code for a session this app renews. Against a
/// fake of the server's session routes, over the real storage and the
/// production clients. The window is not here: the fake's `approve` is
/// what the server's page answers.
void main() {
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;
  const account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
  const other = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
  const email = 'a@example.test';

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
    server = FakeOpenWebUiSessions()
      ..users[email] = (id: 'user-a', password: 'invented-password-a');
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
    OpenWebUiServerVersions.debugReset();
  });

  Future<SignOutProcess> started() async {
    await device.storage.saveServerConfigs([account, other]);
    await device.storage.setActiveServerId(account.id);
    return device.start(openWebUi: server);
  }

  Iterable<String> exchanges() =>
      server.requests.where((r) => r == 'POST /api/v1/auths/sessions/exchange');

  String requestOf(Uri approvalUrl) => approvalUrl.pathSegments.last;

  Future<void> failsWith(
    Future<Object?> attempt,
    OpenWebUiWebSignInFailure failure,
  ) => check(attempt).throws<OpenWebUiWebSignInException>(
    (e) => e.has((e) => e.failure, 'failure').equals(failure),
  );

  for (final upgraded in [false, true]) {
    test(upgraded
        ? 'a server kept as 0.14.1 that now says 0.14.3 is asked for a web '
              'sign-in: what it says wins over what was kept'
        : 'a server from before 0.14.2, as it says and as kept, has no web '
              'sign-in, and is not asked for one', () async {
      server.version = upgraded ? '0.14.3' : '0.14.1';
      const proxied = ServerConfig(
        id: 'a',
        name: 'A',
        url: 'https://a.example',
        customHeaders: {'Cookie': 'token=proxy-own; theme=dark'},
      );
      await device.storage.saveServerConfigs([proxied]);
      await device.storage.setActiveServerId(proxied.id);
      await device.storage.saveLocalBackendConfig(
        const BackendConfig(version: '0.14.1', serverId: 'a'),
      );
      final process = await device.start(openWebUi: server);

      final beginning = process.auth.beginOpenWebUiWebSignIn();
      if (upgraded) {
        await beginning;
        check(server.webSignIns).length.equals(1);
        check(server.webSignInCookies).deepEquals(['theme=dark']);
      } else {
        await failsWith(beginning, OpenWebUiWebSignInFailure.unsupported);
        check(server.webSignInCookies).isEmpty();
      }
    });
  }

  for (final version in ['0.14.2', '0.14.3']) {
    test('on $version the account signs in with a session this app renews, '
        'named for the kind of device, from the callback the window caught; '
        'no other session is opened or ended', () async {
      server.version = version;
      final process = await started();

      final started_ = await process.auth.beginOpenWebUiWebSignIn(
        provider: 'oidc',
      );
      final requestId = server.webSignIns.keys.single;
      final asked = server.webSignIns[requestId]!;
      check(started_.approvalUrl.toString())
          .equals('https://a.example/auth/sessions/$requestId?provider=oidc');
      check(started_.callbackPrefix).equals(asked['redirect_uri'] as String);
      final name = openWebUiSessionNameFor(Platform.operatingSystem);
      check(asked['name']).equals(name);

      final callback = server.approve(requestId, email);
      check(
        classifyWebSignInNavigation(
          callback,
          callbackPrefix: started_.callbackPrefix,
          serverUrls: [account.url],
        ),
      ).equals(WebSignInNavigation.callback);
      check(await process.auth.completeOpenWebUiWebSignIn(callback)).isTrue();

      final token = process.current.token!;
      check(jwtClaims(token)?['sid']).equals(requestId);
      check(process.container.read(apiServiceProvider)?.authToken)
          .equals(token);
      check((await device.secure.readAll())['auth_token_v2']).equals(token);
      final saved = jsonDecode(
        (await device.secure.readAll())['user_credentials_v2']!,
      ) as Map<String, dynamic>;
      check(saved['authType']).equals(AuthTypes.openWebUiSession);
      check(OpenWebUiNativeSession.tryDecode(saved['password'] as String?))
          .isNotNull()
          .has((s) => s.sessionId, 'session')
          .equals(requestId);
      check(server.liveSessionNames('user-a')).deepEquals([name]);
      check(exchanges()).length.equals(1);
      check(
        server.requests.where(
          (r) => r == 'POST /api/v1/auths/sessions' || r.startsWith('DELETE'),
        ),
      ).isEmpty();
    });
  }

  // A server on this device (a simulator's, or a local Open WebUI): its own
  // approval page loads, nothing else on loopback does, and the callback is
  // still caught.
  for (final url in [
    'http://127.0.0.1:8190',
    'http://localhost:8190',
    'http://[::1]:8190',
  ]) {
    test('a server at $url: the approval page its sign-in answers loads in '
        'the window', () async {
      final local = ServerConfig(id: 'a', name: 'A', url: url);
      await device.storage.saveServerConfigs([local, other]);
      await device.storage.setActiveServerId(local.id);
      final process = await device.start(openWebUi: server);

      final begun = await process.auth.beginOpenWebUiWebSignIn();
      WebSignInNavigation classify(String to) => classifyWebSignInNavigation(
        to,
        callbackPrefix: begun.callbackPrefix,
        serverUrls: [local.url],
      );
      check(classify(begun.approvalUrl.toString()))
          .equals(WebSignInNavigation.allow);
      final port = Uri.parse(url).port;
      check(classify(url.replaceFirst('$port', '${port + 1}')))
          .equals(WebSignInNavigation.block);
      final callback = server.approve(requestOf(begun.approvalUrl), email);
      check(classify(callback)).equals(WebSignInNavigation.callback);
      check(await process.auth.completeOpenWebUiWebSignIn(callback)).isTrue();
    });
  }

  test('finished through the app\'s auth actions, it makes Open WebUI the '
      'backend in use, as a password sign-in does (a LibreChat user adding '
      'an account)', () async {
    final process = await started();
    await process.container
        .read(preferredBackendProvider.notifier)
        .set(PreferredBackend.libreChat);
    final begun = await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(requestOf(begun.approvalUrl), email);

    check(
      await process.container
          .read(authActionsProvider)
          .completeOpenWebUiWebSignIn(callback),
    ).isTrue();
    check(
      process.container.read(preferredBackendProvider),
    ).equals(PreferredBackend.owui);
  });

  test('a callback with another state ends the sign-in without asking the '
      'server; the right one after it finds nothing waiting', () async {
    final process = await started();
    final begun = await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(server.webSignIns.keys.single, email);
    final forged = Uri.parse(callback).replace(
      queryParameters: {
        ...Uri.parse(callback).queryParameters,
        'state': 'a' * 43,
      },
    );
    check(
      classifyWebSignInNavigation(
        forged.toString(),
        callbackPrefix: begun.callbackPrefix,
        serverUrls: [account.url],
      ),
    ).equals(WebSignInNavigation.callback);

    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(forged.toString()),
      OpenWebUiWebSignInFailure.unexpectedAnswer,
    );
    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.expired,
    );

    check(exchanges()).isEmpty();
    check(process.current.token).isNull();
  });

  test('a callback 600 seconds after the sign-in began is too late, and the '
      'server is not asked', () async {
    final process = await started();
    final began = DateTime.now().toUtc();
    final callback = await withClock(Clock.fixed(began), () async {
      await process.auth.beginOpenWebUiWebSignIn();
      return server.approve(server.webSignIns.keys.single, email);
    });

    await withClock(
      Clock.fixed(began.add(openWebUiWebSignInLifetime)),
      () => failsWith(
        process.auth.completeOpenWebUiWebSignIn(callback),
        OpenWebUiWebSignInFailure.expired,
      ),
    );

    check(exchanges()).isEmpty();
    check(process.current.token).isNull();
  });

  test('a sign-in cancelled, or begun again, takes no callback of the one '
      'before; the older window\'s callback, or its close, ends nothing of '
      'the newer one', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final cancelled = server.approve(server.webSignIns.keys.single, email);
    process.auth.cancelOpenWebUiWebSignIn();
    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(cancelled),
      OpenWebUiWebSignInFailure.expired,
    );

    final older = await process.auth.beginOpenWebUiWebSignIn();
    final first = server.approve(requestOf(older.approvalUrl), email);
    final newer = await process.auth.beginOpenWebUiWebSignIn();
    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(first),
      OpenWebUiWebSignInFailure.unexpectedAnswer,
    );
    check(
      process.auth.cancelOpenWebUiWebSignIn(
        callbackPrefix: older.callbackPrefix,
      ),
    ).isFalse();
    check(exchanges()).isEmpty();
    check(process.current.token).isNull();

    final second = server.approve(requestOf(newer.approvalUrl), email);
    check(await process.auth.completeOpenWebUiWebSignIn(second)).isTrue();
    check(exchanges()).length.equals(1);
  });

  test('an account in use because it is the only one stored, with no '
      'choice saved, signs in', () async {
    await device.storage.saveServerConfigs([account]);
    final process = await device.start(openWebUi: server);
    await PreferencesStore.remove(PreferenceKeys.activeServerId);
    check(await device.storage.getEffectiveActiveServerId()).equals(account.id);

    final begun = await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(requestOf(begun.approvalUrl), email);
    check(await process.auth.completeOpenWebUiWebSignIn(callback)).isTrue();
    check(process.current.token).isNotNull();
  });

  test('a code the server refuses (spent, or not this request\'s) signs '
      'nothing in', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final requestId = server.webSignIns.keys.single;
    final callback = server.approve(requestId, email);
    server.webSignIns[requestId]!['consumed'] = true;

    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.refused,
    );

    check(exchanges()).length.equals(1);
    check(process.current.token).isNull();
    check(server.liveSessionNames('user-a')).isEmpty();
  });

  test('a sign-in begun for an account not in use is refused before the '
      'server is asked, as its callback would be', () async {
    final process = await started();
    await failsWith(
      process.auth.beginOpenWebUiWebSignIn(accountId: other.id),
      OpenWebUiWebSignInFailure.superseded,
    );
    check(server.webSignIns).isEmpty();

    final begun = await process.auth.beginOpenWebUiWebSignIn(
      accountId: account.id,
    );
    final callback = server.approve(requestOf(begun.approvalUrl), email);
    check(await process.auth.completeOpenWebUiWebSignIn(callback)).isTrue();
  });

  for (final exchanging in [false, true]) {
    test('a begin refused for an account not in use ends nothing: the '
        'sign-in ${exchanging ? 'whose code is being exchanged' : 'waiting'} '
        'still signs in', () async {
      final process = await started();
      final begun = await process.auth.beginOpenWebUiWebSignIn();
      final callback = server.approve(requestOf(begun.approvalUrl), email);
      final held = Completer<void>();
      Future<bool>? completing;
      if (exchanging) {
        server
          ..holdExchanges = held
          ..exchangeAsked = Completer<void>();
        completing = process.auth.completeOpenWebUiWebSignIn(callback);
        await server.exchangeAsked.future;
      }

      await failsWith(
        process.auth.beginOpenWebUiWebSignIn(accountId: other.id),
        OpenWebUiWebSignInFailure.superseded,
      );

      held.complete();
      check(
        await (completing ?? process.auth.completeOpenWebUiWebSignIn(callback)),
      ).isTrue();
      check(process.current.token).isNotNull();
    });
  }

  test('another account in use when the callback comes: the sign-in is '
      'not for it, and the server is not asked', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(server.webSignIns.keys.single, email);
    await PreferencesStore.put(PreferenceKeys.activeServerId, other.id);

    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.superseded,
    );

    check(exchanges()).isEmpty();
  });

  // The user chose who to sign in as: the account follows them, as after a
  // password sign-in. The app's storage isolation then binds the account to
  // them and keeps the earlier user's data apart, whichever sign-in it was.
  for (final web in [true, false]) {
    test('${web ? 'a page approved' : 'a password sign-in'} as someone other '
        'than the user the account was proved to be signs them in', () async {
      server.users['b@example.test'] = (
        id: 'user-b',
        password: 'invented-password-b',
      );
      final process = await started();
      check(await process.auth.login(email, 'invented-password-a')).isTrue();
      await device.storage.bindAccountUser(account.id, 'user-a');
      final earlier = server.liveSessionNames('user-a');

      if (web) {
        final begun = await process.auth.beginOpenWebUiWebSignIn();
        final callback = server.approve(
          requestOf(begun.approvalUrl),
          'b@example.test',
        );
        check(
          await process.auth.completeOpenWebUiWebSignIn(callback),
        ).isTrue();
      } else {
        check(
          await process.auth.login('b@example.test', 'invented-password-b'),
        ).isTrue();
      }

      check(process.current.user?.id).equals('user-b');
      check(jwtClaims(process.current.token!)?['id']).equals('user-b');
      check((await device.storage.getLocalUser())?.id).equals('user-b');
      // Replaced here; the server's copy of the earlier session is left as
      // a password sign-in leaves it.
      check(server.liveSessionNames('user-a')).deepEquals(earlier);
    });
  }

  test('a sign-in of another kind that finished while the window waited '
      'keeps its session; the callback is not asked for', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(server.webSignIns.keys.single, email);
    check(await process.auth.login(email, 'invented-password-a')).isTrue();
    final signedIn = process.current.token;

    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.superseded,
    );

    check(exchanges()).isEmpty();
    check(process.current.token).equals(signedIn);
  });

  test('another account taken into use and left again while the window '
      'waited: the sign-in ended with the switch, and the server is not '
      'asked', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(server.webSignIns.keys.single, email);
    await process.auth.switchToAccount(other.id);
    await process.auth.switchToAccount(account.id);

    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.superseded,
    );
    check(exchanges()).isEmpty();
    check(process.current.token).isNull();
  });

  test('the app checking its sign-in while the window waits (on resume) '
      'ends nothing: the callback still signs in', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(server.webSignIns.keys.single, email);
    await process.auth.refresh();

    check(await process.auth.completeOpenWebUiWebSignIn(callback)).isTrue();
    check(exchanges()).length.equals(1);
  });

  test('a sign-in cancelled while its request is being made does not come '
      'back when the server answers', () async {
    final process = await started();
    server
      ..holdWebSignInRequests = Completer<void>()
      ..webSignInRequestAsked = Completer<void>();
    final beginning = process.auth.beginOpenWebUiWebSignIn();
    await server.webSignInRequestAsked.future;
    process.auth.cancelOpenWebUiWebSignIn();
    server.holdWebSignInRequests!.complete();

    await failsWith(beginning, OpenWebUiWebSignInFailure.expired);
    final callback = server.approve(server.webSignIns.keys.single, email);
    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.expired,
    );
    check(exchanges()).isEmpty();
  });

  test('a slower sign-in begun first does not replace the one begun after '
      'it', () async {
    final process = await started();
    final held = Completer<void>();
    server
      ..holdWebSignInRequests = held
      ..webSignInRequestAsked = Completer<void>();
    final first = process.auth.beginOpenWebUiWebSignIn();
    await server.webSignInRequestAsked.future;
    server.holdWebSignInRequests = null;
    final second = await process.auth.beginOpenWebUiWebSignIn();
    held.complete();

    await failsWith(first, OpenWebUiWebSignInFailure.expired);
    final callback = server.approve(requestOf(second.approvalUrl), email);
    check(await process.auth.completeOpenWebUiWebSignIn(callback)).isTrue();
    check(exchanges()).length.equals(1);
  });

  for (final wipe in [false, true]) {
    test(
      '${wipe ? 'wiping the app\'s data' : 'signing out'} while the '
      'window waits ends the sign-in: its callback signs nobody back in',
      () async {
        final process = await started();
        check(await process.auth.login(email, 'invented-password-a')).isTrue();
        await process.auth.beginOpenWebUiWebSignIn();
        final callback = server.approve(server.webSignIns.keys.single, email);
        if (wipe) {
          await process.auth.logoutAndClearAppData(
            keepServerDetails: true,
            beforeClear: () async {},
          );
        } else {
          await process.auth.logout();
        }

        await failsWith(
          process.auth.completeOpenWebUiWebSignIn(callback),
          OpenWebUiWebSignInFailure.superseded,
        );
        check(exchanges()).isEmpty();
        check(process.current.token).isNull();
      },
    );
  }

  test('an account whose address was changed while the window waited: the '
      'code and verifier go nowhere, the new address included', () async {
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(server.webSignIns.keys.single, email);
    await device.storage.saveServerConfigs([
      const ServerConfig(id: 'a', name: 'A', url: 'https://moved.example'),
      other,
    ]);
    process.container.invalidate(serverConfigsProvider);
    await process.container.read(activeServerProvider.future);

    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.superseded,
    );
    check(server.exchangeHosts).isEmpty();
    check(process.current.token).isNull();
  });

  test('an address moved, back, and moved again between the two reads of '
      'the stored server: the code and verifier go nowhere', () async {
    const moved = ServerConfig(id: 'a', name: 'A', url: 'https://moved.example');
    final process = await started();
    await process.auth.beginOpenWebUiWebSignIn();
    final callback = server.approve(server.webSignIns.keys.single, email);
    // The client follows the moved address; the stored one goes back.
    await device.storage.saveServerConfigs([moved, other]);
    process.container.invalidate(serverConfigsProvider);
    await process.container.read(activeServerProvider.future);
    check(process.container.read(apiServiceProvider)?.serverConfig.url)
        .equals(moved.url);
    await device.storage.saveServerConfigs([account, other]);
    // Moved again once the first read found the address it was begun on.
    device.afterNextOwnershipCapture = () =>
        device.storage.saveServerConfigs([moved, other]);

    await failsWith(
      process.auth.completeOpenWebUiWebSignIn(callback),
      OpenWebUiWebSignInFailure.superseded,
    );
    check(server.exchangeHosts).isEmpty();
    check(process.current.token).isNull();
  });

  for (final signOut in [false, true]) {
    test('${signOut ? 'a sign-out' : 'another sign-in'} finishing while the '
        'code is being exchanged keeps what it left: the exchange that lands '
        'after commits nothing, and its session is ended', () async {
      final process = await started();
      await process.auth.beginOpenWebUiWebSignIn();
      final request = server.webSignIns.keys.single;
      final callback = server.approve(request, email);
      server
        ..holdExchanges = Completer<void>()
        ..exchangeAsked = Completer<void>();
      final completing = process.auth
          .completeOpenWebUiWebSignIn(callback)
          .then((committed) => committed, onError: (Object _) => false);
      await server.exchangeAsked.future;
      if (signOut) {
        await process.auth.logout();
      } else {
        check(await process.auth.login(email, 'invented-password-a')).isTrue();
      }
      final left = process.current.token;
      server.holdExchanges!.complete();

      check(await completing).isFalse();
      check(process.current.token).equals(left);
      check(server.sessionLive(request)).isFalse();
      if (!signOut) {
        check(server.sessionLive(jwtClaims(left!)!['sid'] as String)).isTrue();
      }
    });
  }

  for (final cancel in [true, false]) {
    test('${cancel ? 'its window closed' : 'another sign-in begun'} while '
        'the code is being exchanged: the exchange that lands after commits '
        'nothing, and the session it carries is ended', () async {
      final process = await started();
      final begun = await process.auth.beginOpenWebUiWebSignIn();
      final callback = server.approve(requestOf(begun.approvalUrl), email);
      final held = Completer<void>();
      server
        ..holdExchanges = held
        ..exchangeAsked = Completer<void>();
      final completing = process.auth.completeOpenWebUiWebSignIn(callback);
      await server.exchangeAsked.future;
      if (cancel) {
        check(
          process.auth.cancelOpenWebUiWebSignIn(
            callbackPrefix: begun.callbackPrefix,
          ),
        ).isTrue();
      } else {
        await process.auth.beginOpenWebUiWebSignIn();
      }
      held.complete();

      await failsWith(completing, OpenWebUiWebSignInFailure.superseded);
      check(process.current.token).isNull();
      check((await device.secure.readAll())['auth_token_v2']).isNull();
      check(server.sessionLive(requestOf(begun.approvalUrl))).isFalse();
    });
  }

  test('another account taken into use while the issued session is being '
      'checked: nothing is kept, and the session is ended', () async {
    final process = await started();
    final begun = await process.auth.beginOpenWebUiWebSignIn();
    final request = requestOf(begun.approvalUrl);
    final callback = server.approve(request, email);
    server
      ..holdUserChecks = Completer<void>()
      ..userCheckAsked = Completer<void>();
    final completing = process.auth
        .completeOpenWebUiWebSignIn(callback)
        .then((committed) => committed, onError: (Object _) => false);
    await server.userCheckAsked.future;
    final switching = process.auth.switchToAccount(other.id);
    server.holdUserChecks!.complete();
    server.holdUserChecks = null;
    await switching;

    check(await completing).isFalse();
    check(server.sessionLive(request)).isFalse();
  });

  test('a server that lets no app keep a session, or has no web sign-in '
      'for apps (0.14.1), says so before any window opens', () async {
    final process = await started();
    server.bearerSessions = false;
    await failsWith(
      process.auth.beginOpenWebUiWebSignIn(),
      OpenWebUiWebSignInFailure.disabled,
    );

    server
      ..bearerSessions = true
      ..version = '0.14.1';
    await failsWith(
      process.auth.beginOpenWebUiWebSignIn(),
      OpenWebUiWebSignInFailure.unsupported,
    );
    check(server.webSignIns).isEmpty();
  });
}
