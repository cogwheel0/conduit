import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:test/test.dart';

import '../support/behind_proxy.dart';
import '../support/on_fake_time.dart';
import '../support/sign_out_device.dart';

/// Whether a proxy in front of the server asks for its sign-in, by the answer
/// to who is signed in: the account stays signed in, and the app is not taken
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

  Future<SignOutProcess> start({bool inPlace = true, bool settle = true}) =>
      device.start(
        openWebUi: server,
        proxySignInShownInPlace: inPlace,
        settle: settle,
      );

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
    ServerConfig second = other,
    bool inPlace = true,
    String version = '0.14.1',
  }) async {
    server.openWebUi.version = version;
    await device.storage.saveServerConfigs([first]);
    await device.storage.setActiveServerId(first.id);
    final process = await start(inPlace: inPlace);
    await signIn(process, 'a@example.test', 'inv-a');
    if (both) {
      check(await process.auth.selectUnauthenticatedServerConfig(second))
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

  Future<void> quietly(Future<Object?> request) =>
      request.then((_) {}, onError: (Object _) {});

  /// A request of the app's own, and the question it may have asked.
  Future<void> ask(SignOutProcess process) async {
    await quietly(process.container.read(apiServiceProvider)!.getModels());
    await Future<void>.delayed(const Duration(seconds: 1));
  }

  /// The account in use is [now], on its address and with its headers.
  Future<void> use(
    SignOutProcess process,
    ServerConfig now, [
    ServerConfig? beside,
  ]) async {
    await device.storage.saveServerConfigs([now, ?beside]);
    process.container
      ..invalidate(serverConfigsProvider)
      ..invalidate(activeServerProvider);
    await process.container.read(activeServerProvider.future);
  }

  /// Past the time in which it is not asked again.
  Future<void> later() => Future<void>.delayed(const Duration(minutes: 1));

  int sessionChecks() => server.openWebUiAndProxyRequests
      .where((r) => r == 'GET /api/v1/auths/')
      .length;

  int healthChecks() =>
      server.openWebUiAndProxyRequests.where((r) => r == 'GET /health').length;

  for (final MapEntry(key: what, value: answer) in proxyAnswers.entries) {
    // A 404 is no answer about a sign-in: the address can be wrong.
    final asks = answer.status != 404;
    test(
      '$what as the app starts: ${asks ? 'said, and gone once the server '
                'answers' : 'nothing is said'}',
      () {
        onFakeTime(() async {
          await signedIn();
          await device.restart();
          server.proxy = answer;
          final process = await start();
          await later();
          check(needed(process)).equals(asks ? 'a' : null);
          check(process.current.status).equals(AuthStatus.authenticated);

          server.proxy = null;
          await ask(process);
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
      await later();
      await ask(process);
      check(needed(process)).equals('a');
      check(sessionChecks()).equals(1);
      check(process.current.status).equals(AuthStatus.authenticated);
    });
  });

  group('a proxy put in front of the server after the account was added', () {
    const back = 'https%3A%2F%2Fa.example%2Foauth2%2Fcallback';
    ProxyAnswer sentTo(String location) =>
        (status: 302, type: null, location: location, body: '');
    final signIn = sentTo('https://idp.example/authorize?redirect_uri=$back');

    Future<SignOutProcess> behind(ServerConfig server) async {
      final process = await signedIn(first: server);
      await later();
      return process;
    }

    test('is said, and gone once the server answers', () {
      onFakeTime(() async {
        final process = await behind(account.copyWith(customHeaders: const {}));
        server
          ..proxy = signIn
          ..openWebUiAndProxyRequests.clear();
        for (var i = 0; i < 5; i++) {
          await ask(process);
        }
        check(needed(process)).equals('a');
        await later();
        check(sessionChecks()).equals(1);
        check(process.current.status).equals(AuthStatus.authenticated);
        check(process.container.read(proxySignInNeededProvider.notifier).ask())
            .isTrue();

        server.proxy = null;
        await later();
        await ask(process);
        check(needed(process)).isNull();
      });
    });

    test('is said for the next account, though an answer for the last one, '
        'which led to no sign-in, comes after the change', () {
      onFakeTime(() async {
        final process = await signedIn(
          first: account.copyWith(customHeaders: const {}),
          both: true,
          second: other.copyWith(customHeaders: const {}),
        );
        await later();
        final hold = Completer<void>();
        server
          ..proxy = sentTo('https://moved.example/home')
          ..openWebUiAndProxyRequests.clear()
          ..proxied = (path) {
            if (path == '/api/v1/auths/') server.held = hold;
            return true;
          };
        await ask(process);
        check(sessionChecks()).equals(1);

        server
          ..proxy = null
          ..proxied = null
          ..held = null;
        check(await process.auth.switchToAccount('b')).isTrue();
        await process.settled();
        await later();
        hold.complete();
        await Future<void>.delayed(const Duration(seconds: 1));
        server.proxy = sentTo(
          'https://idp.example/authorize?redirect_uri=https%3A%2F%2Fb.example%2F',
        );
        await ask(process);
        check(needed(process)).equals('b');
      });
    });

    /// Authelia's answer to a request that wants no page.
    const refusal = (
      status: 401,
      type: 'text/html; charset=utf-8',
      location: 'https://login.example/?rd=https%3A%2F%2Fa.example%2F',
      body: '<a href="https://login.example/">401 Unauthorized</a>',
    );

    for (final (what, answer) in [
      ('a page and an address', refusal),
      ('plain text', proxyAnswers['a 401 in plain text']!),
      ('a 403 page', proxyAnswers['a page that refuses']!),
    ]) {
      test('is said when it refuses with $what what the server answers '
          'anybody, and gone once the server answers', () {
        onFakeTime(() async {
          final process = await behind(
            account.copyWith(customHeaders: const {}),
          );
          server
            ..proxy = answer
            ..openWebUiAndProxyRequests.clear();
          // Asked as after a message that was refused: the first to be turned
          // away, and reported as the session's.
          await quietly(
            process.container.read(apiServiceProvider)!.getCurrentUser(),
          );
          for (var i = 0; i < 5; i++) {
            await ask(process);
          }
          await later();
          check(needed(process)).equals('a');
          check(process.current.status).equals(AuthStatus.authenticated);
          check(healthChecks()).equals(1);
          check(server.healthHeaders.single.keys.map((k) => k.toLowerCase()))
              .not((it) => it.contains('authorization'));

          server.proxy = null;
          await ask(process);
          check(needed(process)).isNull();
          check(process.current.status).equals(AuthStatus.authenticated);
        });
      });
    }

    for (final (what, forPages, forHealth, named) in [
      // Which names no way back.
      (
        'leads only a browser to its sign-in',
        sentTo('https://idp.example/login'),
        null,
        true,
      ),
      ('leads anybody without a session there', null, signIn, true),
      (
        'refuses one address of a server that moved',
        null,
        sentTo('https://moved.example/health'),
        false,
      ),
    ]) {
      test('one that $what is ${named ? '' : 'not '}said', () {
        onFakeTime(() async {
          final process = await behind(
            account.copyWith(customHeaders: const {}),
          );
          server
            ..proxy = refusal
            ..forPages = forPages
            ..forHealth = forHealth;
          await quietly(
            process.container.read(apiServiceProvider)!.getCurrentUser(),
          );
          await later();
          check(needed(process)).equals(named ? 'a' : null);
          check(process.current.status)
              .equals(named ? AuthStatus.authenticated : AuthStatus.error);
        });
      });
    }

    for (final (what, during, after) in [
      ('is said, with no connection issue before', refusal, 'a'),
      ('is over once the server itself answers', null, null),
    ]) {
      test('a session refused soon after another question $what', () {
        onFakeTime(() async {
          final process = await behind(
            account.copyWith(customHeaders: const {}),
          );
          final states = <AuthStatus>[];
          process.container.listen(
            authStateManagerProvider,
            (_, now) => states.add(now.requireValue.status),
          );
          // Its server restarts as the first is asked.
          server
            ..proxy = refusal
            ..forHealth = (status: 503, type: null, location: null, body: '');
          await ask(process);

          server.forHealth = null;
          await quietly(
            process.container.read(apiServiceProvider)!.getCurrentUser(),
          );
          await Future<void>.delayed(const Duration(seconds: 1));
          // Not asked yet.
          check(needed(process)).isNull();
          server.proxy = during;
          await ask(process);
          await later();
          check(needed(process)).equals(after);
          check(states).not((it) => it.contains(AuthStatus.error));
        });
      });
    }

    for (final (what, putOff, out) in [
      ('while it is asked about', false, true),
      ('while that is put off', true, false),
      ('while what was put off is asked', true, true),
    ]) {
      test('a refusal says nothing over a sign-in with the same key that ends '
          '$what', () {
        onFakeTime(() async {
          final process = await behind(
            account.copyWith(customHeaders: const {}),
          );
          final token = process.current.token!;
          server
            ..proxy = refusal
            ..forHealth = (status: 503, type: null, location: null, body: '');
          if (putOff) await ask(process);
          final hold = Completer<void>();
          var held = false;
          server.proxied = (path) {
            if (path == '/health') {
              server.held = hold;
              held = true;
            }
            return true;
          };
          await quietly(
            process.container.read(apiServiceProvider)!.getCurrentUser(),
          );
          await (putOff && out
              ? later()
              : Future<void>.delayed(const Duration(seconds: 1)));
          check(held).equals(out);
          check(process.current.status).equals(AuthStatus.authenticated);

          server
            ..proxy = null
            ..proxied = null
            ..held = null;
          check(await process.auth.loginWithApiKey(token)).isTrue();
          final states = <AuthStatus>[];
          process.container.listen(
            authStateManagerProvider,
            (_, now) => states.add(now.requireValue.status),
          );
          hold.complete();
          await later();
          check(states).not((it) => it.contains(AuthStatus.error));
          check(process.current.status).equals(AuthStatus.authenticated);
          check(needed(process)).isNull();
        });
      });
    }

    for (final (what, health) in [
      ('the server itself answers anybody', 200),
      ('the server restarts', 503),
    ]) {
      test('a refusal while $what is a connection issue, as before', () {
        onFakeTime(() async {
          final process = await behind(
            account.copyWith(customHeaders: const {}),
          );
          server
            ..openWebUiAndProxyRequests.clear()
            ..openWebUi.healthStatus = health
            ..proxied = ((path) => path != '/health')
            ..proxy = refusal;
          await ask(process);
          check(process.current.status).equals(AuthStatus.authenticated);
          await later();
          await quietly(
            process.container.read(apiServiceProvider)!.getCurrentUser(),
          );
          await later();
          check(needed(process)).isNull();
          check(process.current.status).equals(AuthStatus.error);
          check(healthChecks()).isLessOrEqual(2);
        });
      });
    }

    test('the server\'s own refusal of a session asks nothing more', () {
      onFakeTime(() async {
        final process = await behind(account.copyWith(customHeaders: const {}));
        server.openWebUiAndProxyRequests.clear();
        server.openWebUi.refuseTokens = true;
        await quietly(
          process.container.read(apiServiceProvider)!.getCurrentUser(),
        );
        await later();
        check(needed(process)).isNull();
        check(healthChecks()).equals(0);
      });
    });

    for (final (what, location) in [
      ('a way back that can\'t be read', 'https://idp.example/login?rd=%FF'),
      ('two addresses at once', 'https://idp.example/,https://idp.example/b'),
    ]) {
      test('is said after an answer that sent the app to $what', () {
        onFakeTime(() async {
          final process = await behind(
            account.copyWith(customHeaders: const {}),
          );
          server
            ..proxy = sentTo(location)
            ..openWebUiAndProxyRequests.clear();
          await ask(process);
          await later();
          check(needed(process)).isNull();
          check(sessionChecks()).equals(1);

          server.proxy = null;
          await ask(process);
          server.proxy = signIn;
          await ask(process);
          check(needed(process)).equals('a');
        });
      });
    }

    for (final (what, server_, answer, questions) in [
      (
        'an address without a certificate, where a hotel can answer too',
        account.copyWith(url: 'http://a.example'),
        signIn,
        0,
      ),
      (
        'a refusal at such an address',
        account.copyWith(url: 'http://a.example'),
        refusal,
        0,
      ),
      (
        'a certificate that is not checked',
        account.copyWith(allowSelfSignedCertificates: true),
        signIn,
        0,
      ),
      (
        'a server that moved',
        account,
        sentTo('https://moved.example/home?from=reeds'),
        1,
      ),
      ('a page', account, proxyAnswers['a page in place of the answer']!, 0),
    ]) {
      test('nothing is said of $what', () {
        onFakeTime(() async {
          final process = await behind(
            server_.copyWith(customHeaders: const {}),
          );
          server
            ..proxy = answer
            ..openWebUiAndProxyRequests.clear();
          for (var i = 0; i < 5; i++) {
            await ask(process);
            await later();
          }
          check(needed(process)).isNull();
          check(sessionChecks()).equals(questions);
          check(healthChecks()).equals(0);
        });
      });
    }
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

  test('the server answers only when it has itself since being asked for: not '
      'by an answer already on its way, by none, or for another client', () {
    onFakeTime(() async {
      final process = await signedIn();
      Future<bool> answers() => process.container
          .read(proxySignInNeededProvider.notifier)
          .serverAnswers();
      final asks = proxyAnswers['a 401 with an empty object'];
      server
        ..proxy = asks
        ..proxied = ((path) => path == '/api/models');
      check(await answers()).isTrue();
      server.openWebUi.userChecksOffline = true;
      check(await answers()).isFalse();
      check(needed(process)).isNull();

      // Asked as the session there still held; it ends before the answer.
      final held = server.openWebUi
        ..userChecksOffline = false
        ..holdUserChecks = Completer<void>()
        ..userCheckAsked = Completer<void>();
      await later();
      await ask(process);
      await held.userCheckAsked.future;
      server.proxied = null;
      final refusedSince = [answers(), answers()];
      server.openWebUiAndProxyRequests.clear();
      held.holdUserChecks!.complete();
      check(await Future.wait(refusedSince)).deepEquals([false, false]);
      check(sessionChecks()).equals(1);
      check(needed(process)).equals('a');

      server
        ..proxy = null
        ..held = null;
      held.holdUserChecks = null;
      await later();
      await ask(process);
      check(needed(process)).isNull();
      held.holdUserChecks = Completer<void>();
      final before = [answers(), answers()];
      await Future<void>.delayed(const Duration(seconds: 1));
      await use(process, account.copyWith(url: 'https://moved.example'));
      held.holdUserChecks!.complete();
      check(await Future.wait(before)).deepEquals([false, false]);
      check(needed(process)).isNull();
    });
  });

  test('the session refused is no answer of the server, also when another '
      'question follows at once', () {
    onFakeTime(() async {
      final process = await signedIn();
      await later();
      final held = server.openWebUi
        ..refuseTokens = true
        ..holdUserChecks = Completer<void>()
        ..userCheckAsked = Completer<void>();
      final proxy = process.container.read(proxySignInNeededProvider.notifier);
      final answers = proxy.serverAnswers();
      await held.userCheckAsked.future;
      // Past the pause after it, with something new to ask.
      await later();
      proxy.ask();
      held.holdUserChecks!.complete();
      check(await answers).isFalse();
    });
  });

  test('an address the proxy lets through does not end it: asked again only '
      'after a while', () {
    onFakeTime(() async {
      final process = await signedIn();
      final said = <String?>[];
      process.container.listen(
        proxySignInNeededProvider,
        (_, now) => said.add(now),
      );
      server
        ..proxy = proxyAnswers['a 401 with an empty object']
        ..proxied = ((path) => path != '/api/models');
      process.auth.onAuthIssue(AuthFailureKind.proxyPage);
      await later();
      server.openWebUiAndProxyRequests.clear();
      for (var i = 0; i < 5; i++) {
        await ask(process);
      }
      check(said).deepEquals(['a']);
      check(sessionChecks()).equals(1);
    });
  });

  for (final (what, answer, request)
      in <(String, String, Future<Object?> Function(ApiService))>[
        // Whose body is still to be read, or is bytes.
        ('a download', 'a 401 in plain text', (api) => api.getFileContent('f')),
        ('a chat', 'a 401 in plain text', (api) => api.getChatRaw('c')),
        (
          'a chat',
          'a 401 that gives its type twice',
          (api) => api.getChatRaw('c'),
        ),
        (
          'a chat',
          'a page in place of the answer',
          (api) => api.getChatRaw('c'),
        ),
        (
          'a shared chat',
          'a page in place of the answer',
          (api) => api.getSharedChatRaw('s'),
        ),
        (
          'a fork',
          'a page in place of the answer',
          (api) => api.forkChatRaw('c', 'm'),
        ),
        (
          'a clone',
          'a page in place of the answer',
          (api) => api.cloneChatRaw('c'),
        ),
        (
          'a copy of a shared chat',
          'a page in place of the answer',
          (api) => api.cloneSharedChatRaw('s'),
        ),
        (
          'an open chat',
          'a page in place of the answer',
          (api) => api.getConversation('c'),
        ),
        (
          'a new chat',
          'a page in place of the answer',
          (api) => api.createConversation(title: 'Reeds', messages: const []),
        ),
        (
          'a cloned chat',
          'a page in place of the answer',
          (api) => api.cloneConversation('c'),
        ),
        (
          'a search',
          'a page in place of the answer',
          (api) => api.searchChats(query: 'reeds'),
        ),
        (
          'an import',
          'a page in place of the answer',
          (api) => api.importChatsRaw(Uint8List(0)),
        ),
        (
          'a chat',
          "a refusal in plain text with Open WebUI's words",
          (api) => api.getChatRaw('c'),
        ),
        // Nothing fails: the list reads as empty.
        ('a list', 'a page in place of the answer', (api) => api.getModels()),
      ]) {
    test('$what that meets $answer has it ask too', () {
      onFakeTime(() async {
        final process = await signedIn();
        await later();
        server.proxy = proxyAnswers[answer];
        await quietly(request(process.container.read(apiServiceProvider)!));
        await Future<void>.delayed(const Duration(seconds: 1));
        check(needed(process)).equals('a');
      });
    });
  }

  test('a file that is a web page is no sign of a proxy', () {
    onFakeTime(() async {
      final process = await signedIn();
      await later();
      server
        ..proxy = proxyAnswers['a page in place of the answer']
        ..openWebUiAndProxyRequests.clear();
      await quietly(
        process.container.read(apiServiceProvider)!.getFileContent('f'),
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      check(sessionChecks()).equals(0);
      check(needed(process)).isNull();
    });
  });

  for (final (what, request)
      in <(String, Future<Object?> Function(ApiService))>[
        ('the models', (api) => api.getModels()),
        ('a chat, taken as bytes', (api) => api.getChatRaw('c')),
      ]) {
    test(
      "Open WebUI's own 403 for $what ends it: the proxy let it through",
      () {
        onFakeTime(() async {
          final process = await signedIn();
          await later();
          server.proxy = proxyAnswers['a 401 with an empty object'];
          await ask(process);
          check(needed(process)).equals('a');
          await later();

          server
            ..proxy = (
              status: 403,
              type: 'application/json',
              location: null,
              body: '{"detail":"Not enough permissions"}',
            )
            ..proxied = ((path) => path != '/api/v1/auths/');
          await quietly(request(process.container.read(apiServiceProvider)!));
          await Future<void>.delayed(const Duration(seconds: 1));
          check(needed(process)).isNull();
          check(process.current.status).equals(AuthStatus.authenticated);
        });
      },
    );
  }

  for (final (where, inPlace, first) in [
    ('a host that says nothing in place', false, account),
    (
      "an account without a proxy's cookie",
      true,
      const ServerConfig(id: 'a', name: 'A', url: 'https://a.example'),
    ),
  ]) {
    for (final status in [401, 403]) {
      test("Open WebUI's own $status for a chat is no connection issue on "
          '$where', () {
        onFakeTime(() async {
          final process = await signedIn(first: first, inPlace: inPlace);
          await later();
          server
            ..proxy = (
              status: status,
              type: 'application/json',
              location: null,
              body: '{"detail":"Not enough permissions"}',
            )
            ..proxied = ((path) => path != '/api/v1/auths/');
          await quietly(
            process.container.read(apiServiceProvider)!.getChatRaw('c'),
          );
          await later();
          check(needed(process)).isNull();
          check(process.current.status).equals(AuthStatus.authenticated);
        });
      });
    }
  }

  for (final what in ['a page in place of the answer', 'a 401 in plain text']) {
    test('a session renewal that meets $what has it ask', () {
      onFakeTime(() async {
        final process = await signedIn(version: '0.14.2');
        server.proxy = proxyAnswers[what];
        await Future<void>.delayed(const Duration(minutes: 40));
        check(needed(process)).equals('a');
        check(process.current.status).equals(AuthStatus.authenticated);
      });
    });

    test('a start without a token whose renewal meets $what shows the '
        'connection issue', () {
      onFakeTime(() async {
        await signedIn(version: '0.14.2');
        await device.restart();
        await device.secure.delete(key: 'auth_token_v2');
        server.proxy = proxyAnswers[what];
        final process = await start(settle: false);
        await later();
        check(needed(process)).isNull();
        check(process.current.status).equals(AuthStatus.error);
        check(process.current.isLoading).isFalse();
      });
    });
  }

  test('an address that moved is no proxy asking, one to a page of its own '
      'is', () {
    onFakeTime(() async {
      for (final (to, expected) in [
        ('https://a.example/api/v1/auths/', null),
        ('https://www.a.example/api/v1/auths/', null),
        ('https://login.example/sign-in', 'a'),
      ]) {
        final process = await signedIn(
          first: account.copyWith(url: 'http://a.example'),
        );
        server.proxy = (status: 302, type: null, location: to, body: '');
        process.auth.onAuthIssue(AuthFailureKind.proxySessionExpired);
        await later();
        check(because: to, needed(process)).equals(expected);
        server.proxy = null;
        await device.restart();
      }
    });
  });

  test('one question at a time, however slow its answer', () {
    onFakeTime(() async {
      final process = await signedIn();
      server
        ..proxy = proxyAnswers['a 401 with an empty object']
        ..held = Completer<void>()
        ..openWebUiAndProxyRequests.clear();
      for (var i = 0; i < 3; i++) {
        process.auth.onAuthIssue(AuthFailureKind.proxyPage);
        await later();
      }
      check(sessionChecks()).equals(1);
      server.held!.complete();
      await Future<void>.delayed(const Duration(seconds: 1));
      check(needed(process)).equals('a');
    });
  });

  test('what is seen within the pause is asked about as it ends, once', () {
    onFakeTime(() async {
      final process = await signedIn();
      server
        ..proxy = proxyAnswers['a 401 with an empty object']
        ..proxied = ((path) => path == '/api/models');
      await ask(process);
      check(needed(process)).isNull();
      // The proxy guards every address now.
      server
        ..proxied = null
        ..openWebUiAndProxyRequests.clear();
      await ask(process);
      await ask(process);
      check(sessionChecks()).equals(0);
      await later();
      check(needed(process)).equals('a');
      check(sessionChecks()).equals(1);
      await later();
      check(sessionChecks()).equals(1);

      // Let through just after a question: said within the pause too.
      server.proxy = null;
      await ask(process);
      check(needed(process)).isNull();
      server.proxy = proxyAnswers['a 401 with an empty object'];
      await ask(process);
      check(needed(process)).isNull();
      await later();
      check(needed(process)).equals('a');
    });
  });

  test('a refusal seen while a question is out, or before another answer in '
      'its pause, is not forgotten', () {
    onFakeTime(() async {
      final process = await signedIn();
      final refusal = proxyAnswers['a 401 with an empty object']!;
      const down = (status: 502, type: null, location: null, body: '');
      for (final other in [
        // The question ends without an answer that tells.
        () => server.held!.complete(),
        // An answer that is not the proxy's comes after it.
        () {
          server
            ..held!.complete()
            ..proxied = ((path) => path == '/api/v1/auths/');
          ask(process).ignore();
        },
      ]) {
        server
          ..proxied = null
          ..held = Completer<void>()
          ..proxy = down;
        process.auth.onAuthIssue(AuthFailureKind.proxyPage);
        await Future<void>.delayed(const Duration(seconds: 1));
        process.container.read(apiServiceProvider)!.onAnswered!(
          byProxy: true,
          sentElsewhere: false,
          refused: false,
        );
        other();
        await Future<void>.delayed(const Duration(seconds: 1));
        server.proxy = refusal;
        await later();
        check(needed(process)).equals('a');
        server.proxy = null;
        await ask(process);
        await later();
        check(needed(process)).isNull();
      }
    });
  });

  test('a server in trouble is not asked over and over', () {
    onFakeTime(() async {
      final process = await signedIn();
      server.proxy = proxyAnswers['a 401 with an empty object'];
      await ask(process);
      await later();
      server
        ..proxy = (
          status: 502,
          type: 'text/plain',
          location: null,
          body: 'Bad Gateway',
        )
        ..openWebUiAndProxyRequests.clear();
      await ask(process);
      await Future<void>.delayed(const Duration(minutes: 10));
      check(sessionChecks()).isLessOrEqual(1);
      check(needed(process)).equals('a');
    });
  });

  test('a server in trouble leaves it as it was', () {
    onFakeTime(() async {
      final process = await signedIn();
      const down = (
        status: 502,
        type: 'application/json',
        location: null,
        body: '{"detail":"Bad Gateway"}',
      );
      for (final (before, expected) in [
        (null, null),
        (proxyAnswers['a 401 in plain text'], 'a'),
      ]) {
        await later();
        server.proxy = before;
        await ask(process);
        await later();
        server.proxy = down;
        await ask(process);
        process.auth.onAuthIssue(AuthFailureKind.proxyPage);
        await later();
        check(needed(process)).equals(expected);
      }
    });
  });

  test("the server's own refusal of the session, let through by the proxy, "
      'ends it as any does', () {
    onFakeTime(() async {
      final process = await signedIn();
      await later();
      server
        ..proxy = proxyAnswers['a 401 with an empty object']
        ..proxied = ((path) => path == '/api/models')
        ..openWebUi.refuseTokens = true;
      await ask(process);
      await later();
      check(needed(process)).isNull();
      check(process.current.isAuthenticated).isFalse();
    });
  });

  test('an answer to the client just replaced says nothing: another account, '
      'or another address of the same one', () {
    onFakeTime(() async {
      final process = await signedIn(both: true);
      for (final replace in <Future<Object?> Function()>[
        () => use(process, account.copyWith(url: 'https://a2.example'), other),
        () => process.auth.switchToAccount('b'),
      ]) {
        await later();
        server
          ..proxy = proxyAnswers['a 401 with an empty object']
          ..proxied = null
          ..held = Completer<void>();
        process.auth.onAuthIssue(AuthFailureKind.proxyPage);
        await Future<void>.delayed(const Duration(seconds: 1));
        final held = server.held!;
        server
          ..held = null
          ..proxied = ((_) => false);
        await replace();
        held.complete();
        await later();
        check(needed(process)).isNull();
        check(process.current.status).equals(AuthStatus.authenticated);
      }
    });
  });

  for (final admits in [true, false]) {
    test(
      'new cookies of the proxy ${admits ? 'it takes end it' : 'it does not '
                'take do not'}',
      () {
        onFakeTime(() async {
          final process = await signedIn();
          await later();
          server
            ..proxy = proxyAnswers['a 401 with an empty object']
            ..admitted = 'proxy_session=${admits ? 'new' : 'other'}';
          await ask(process);
          check(needed(process)).equals('a');
          // As a renewal saves them.
          await use(
            process,
            account.copyWith(customHeaders: {'Cookie': 'proxy_session=new'}),
          );
          await ask(process);
          check(needed(process)).equals(admits ? null : 'a');
          check(process.current.status).equals(AuthStatus.authenticated);
        });
      },
    );
  }

  test('a renewal turned away at an address no longer in use shows no '
      'connection issue', () {
    onFakeTime(() async {
      final process = await signedIn(version: '0.14.2', inPlace: false);
      server
        ..proxy = proxyAnswers['a 401 in plain text']
        ..proxiedHost = 'a.example'
        ..proxied = ((path) => path == '/api/v1/auths/sessions/refresh')
        ..held = Completer<void>();
      await Future<void>.delayed(const Duration(minutes: 40));
      check(server.openWebUiAndProxyRequests)
          .contains('POST /api/v1/auths/sessions/refresh');
      await use(process, account.copyWith(url: 'https://a2.example'));
      server.held!.complete();
      await Future<void>.delayed(const Duration(seconds: 1));
      check(process.current.status).equals(AuthStatus.authenticated);
    });
  });

  test('signing in again with the same key starts afresh', () {
    onFakeTime(() async {
      final process = await signedIn();
      await later();
      server.proxy = proxyAnswers['a 401 with an empty object'];
      await ask(process);
      check(needed(process)).equals('a');
      final token = process.current.token!;
      server.proxy = null;
      check(await process.auth.loginWithApiKey(token)).isTrue();
      check(needed(process)).isNull();
    });
  });

  test('it goes with the client it was said of: moved to an address without a '
      'proxy, or signed in to anew', () {
    onFakeTime(() async {
      final process = await signedIn();
      Future<void> turnedAway() async {
        await later();
        server.proxy = proxyAnswers['a 401 with an empty object'];
        process.auth.onAuthIssue(AuthFailureKind.proxyPage);
        await later();
        check(needed(process)).equals('a');
        server.proxy = null;
      }

      await turnedAway();
      await signIn(process, 'a@example.test', 'inv-a');
      check(needed(process)).isNull();

      await turnedAway();
      await use(
        process,
        account.copyWith(url: 'https://lan.example', customHeaders: const {}),
      );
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
      await later();
      check(needed(process)).equals('a');
      await process.auth.switchToAccount('b');
      check(needed(process)).isNull();

      server.proxiedHost = null;
      process.auth.onAuthIssue(AuthFailureKind.proxyPage);
      await later();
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
        'issue ${inPlace ? 'does not show' : 'shows'}', () {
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
        check(process.current.status)
            .equals(inPlace ? AuthStatus.authenticated : AuthStatus.error);
        check(needed(process)).equals(inPlace ? 'a' : null);
      });
    });
  }
}
