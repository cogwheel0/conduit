import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:test/test.dart';

import '../support/behind_proxy.dart';
import '../support/on_fake_time.dart';
import '../support/sign_out_device.dart';

/// Whether a proxy in front of the server asks for its sign-in, by the last
/// answer that tells: the account stays signed in, and the app is not taken
/// away where the host says it in place.
void main() {
  const account = ServerConfig(
    id: 'a',
    name: 'A',
    url: 'https://a.example',
    customHeaders: {'Cookie': 'proxy_session=a'},
  );
  const other = ServerConfig(
    id: 'b',
    name: 'B',
    url: 'https://b.example',
    customHeaders: {'Cookie': 'proxy_session=b'},
  );

  late SignOutDevice device;
  late BehindProxy server;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open(inMemory: true);
    server = BehindProxy()
      ..openWebUi.users['a@example.test'] = (id: 'user-a', password: 'inv-a')
      ..openWebUi.users['b@example.test'] = (id: 'user-b', password: 'inv-b');
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
    OpenWebUiServerVersions.debugReset();
  });

  Future<SignOutProcess> start({bool inPlace = true}) =>
      device.start(openWebUi: server, proxySignInShownInPlace: inPlace);

  Future<void> signIn(
    SignOutProcess process,
    String email,
    String password,
  ) async {
    check(await process.auth.login(email, password, rememberCredentials: true))
        .isTrue();
  }

  /// Signed in to [first] and using it, with [other] signed in beside it when
  /// [both].
  Future<SignOutProcess> signedIn({
    ServerConfig first = account,
    bool both = false,
    bool inPlace = true,
  }) async {
    server.openWebUi.version = '0.14.1';
    await device.storage.saveServerConfigs([first]);
    await device.storage.setActiveServerId(first.id);
    final process = await start(inPlace: inPlace);
    await signIn(process, 'a@example.test', 'inv-a');
    if (both) {
      check(await process.auth.selectUnauthenticatedServerConfig(other))
          .isTrue();
      await process.container.read(activeServerProvider.future);
      await signIn(process, 'b@example.test', 'inv-b');
      check(await process.auth.switchToAccount(first.id)).isTrue();
      await process.settled();
    }
    return process;
  }

  String? needed(SignOutProcess process) =>
      process.container.read(proxySignInNeededProvider);

  Future<void> ask(SignOutProcess process) => process.container
      .read(apiServiceProvider)!
      .getModels()
      .then((_) {}, onError: (Object _) {});

  int sessionChecks() => server.openWebUiAndProxyRequests
      .where((r) => r == 'GET /api/v1/auths/')
      .length;

  for (final MapEntry(key: what, value: answer) in proxyAnswers.entries) {
    // A 404 is no answer about a sign-in: the address can be wrong.
    final asks = answer.status != 404;
    test(
      '$what as the app starts: ${asks ? 'said, once asked, and gone with '
                'the server\'s own answer' : 'nothing is said'}',
      () {
        onFakeTime(() async {
          await signedIn();
          await device.restart();
          server
            ..proxy = answer
            ..openWebUiAndProxyRequests.clear();
          final process = await start();
          await Future<void>.delayed(const Duration(minutes: 1));
          // A page with no redirect can be Open WebUI's own web app.
          final said =
              asks && !(answer.status == 200 && answer.location == null);
          check(needed(process)).equals(said ? 'a' : null);
          if (asks) check(sessionChecks()).equals(1);
          check(process.current.status).equals(AuthStatus.authenticated);

          server.proxy = null;
          await ask(process);
          await Future<void>.delayed(const Duration(seconds: 1));
          check(needed(process)).isNull();
        });
      },
    );
  }

  test('while the app is in use, a request turned away has it ask who is '
      'signed in, once', () {
    onFakeTime(() async {
      final process = await signedIn();
      await Future<void>.delayed(const Duration(minutes: 1));
      server
        ..proxy = proxyAnswers['a redirect to another host']
        ..openWebUiAndProxyRequests.clear();
      check(needed(process)).isNull();
      for (var i = 0; i < 5; i++) {
        await ask(process);
      }
      await Future<void>.delayed(const Duration(minutes: 5));
      await ask(process);
      check(needed(process)).equals('a');
      check(sessionChecks()).equals(1);
      check(process.current.status).equals(AuthStatus.authenticated);
    });
  });

  test('a proxy that turns away one address alone: asked again only after a '
      'while, and nothing is said', () {
    onFakeTime(() async {
      final process = await signedIn();
      await Future<void>.delayed(const Duration(minutes: 1));
      server
        ..proxy = proxyAnswers['a 401 with an empty object']
        ..proxied = ((path) => path == '/api/models')
        ..openWebUiAndProxyRequests.clear();
      for (var i = 0; i < 5; i++) {
        await ask(process);
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      check(needed(process)).isNull();
      check(sessionChecks()).equals(1);
    });
  });

  test('an address the proxy lets through does not end it: asked again only '
      'after a while', () {
    onFakeTime(() async {
      final process = await signedIn();
      await Future<void>.delayed(const Duration(minutes: 1));
      final said = <String?>[];
      process.container.listen(
        proxySignInNeededProvider,
        (_, now) => said.add(now),
      );
      server
        ..proxy = proxyAnswers['a 401 with an empty object']
        ..proxied = ((path) => path != '/api/models');
      process.auth.onAuthIssue(AuthFailureKind.proxyPage);
      server.openWebUiAndProxyRequests.clear();
      for (var i = 0; i < 5; i++) {
        await ask(process);
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      check(said).deepEquals(['a']);
      check(sessionChecks()).equals(1);
    });
  });

  test('a late answer of the account just left changes nothing', () {
    onFakeTime(() async {
      final process = await signedIn(both: true);
      await Future<void>.delayed(const Duration(minutes: 1));
      final left = process.container.read(apiServiceProvider)!;
      server
        ..proxy = proxyAnswers['a 401 with an empty object']
        ..proxiedHost = 'a.example'
        ..held = Completer<void>();
      final late = left.getCurrentUser().then<void>((_) {}, onError: (_) {});
      await Future<void>.delayed(Duration.zero);

      final held = server.held!;
      server.held = null;
      await process.auth.switchToAccount('b');
      held.complete();
      await late;
      await Future<void>.delayed(const Duration(minutes: 1));
      check(needed(process)).isNull();
      check(process.current.status).equals(AuthStatus.authenticated);

      process.container
          .read(proxySignInNeededProvider.notifier)
          .answered('a', byProxy: true);
      check(needed(process)).isNull();
    });
  });

  test('switching the account, or signing out, ends it', () {
    onFakeTime(() async {
      final process = await signedIn(both: true);
      server
        ..proxy = proxyAnswers['a 401 with an empty object']
        ..proxiedHost = 'a.example';
      process.auth.onAuthIssue(AuthFailureKind.proxyPage);
      check(needed(process)).equals('a');
      await process.auth.switchToAccount('b');
      check(needed(process)).isNull();

      server.proxiedHost = null;
      process.auth.onAuthIssue(AuthFailureKind.proxyPage);
      check(needed(process)).equals('b');
      await process.auth.logout();
      check(needed(process)).isNull();
    });
  });

  for (final (host, inPlace, server_) in [
    ('that says it in place', true, account),
    ('that does not', false, account),
    ('that does, for an account without a proxy cookie', true, null),
  ]) {
    test('asked who is signed in while in use, on a host $host: the connection '
        'issue ${inPlace && server_ != null ? 'does not show' : 'shows'}', () {
      onFakeTime(() async {
        final process = await signedIn(
          first: server_ ?? account.copyWith(customHeaders: const {}),
          inPlace: inPlace,
        );
        server.proxy = proxyAnswers['a 401 with an empty object'];
        await process.container
            .read(apiServiceProvider)!
            .getCurrentUser()
            .then<void>((_) {}, onError: (_) {});
        await Future<void>.delayed(const Duration(minutes: 1));
        check(process.current.hasValidToken).isTrue();
        check(process.current.status).equals(
          inPlace && server_ != null
              ? AuthStatus.authenticated
              : AuthStatus.error,
        );
        check(needed(process)).equals(server_ == null ? null : 'a');
      });
    });
  }

  test('the server\'s own refusal, and a gateway that cannot reach it, are no '
      'proxy asking', () {
    onFakeTime(() async {
      final process = await signedIn();
      server.proxy = (
        status: 502,
        type: 'text/html',
        location: null,
        body: '<html>Bad Gateway</html>',
      );
      await ask(process);
      await process.container
          .read(apiServiceProvider)!
          .getCurrentUser()
          .then<void>((_) {}, onError: (_) {});
      check(needed(process)).isNull();

      server
        ..proxy = null
        ..openWebUi.refuseTokens = true;
      await ask(process);
      await Future<void>.delayed(const Duration(minutes: 1));
      check(needed(process)).isNull();
    });
  });
}
