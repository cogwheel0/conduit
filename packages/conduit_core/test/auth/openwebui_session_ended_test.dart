/// A session Open WebUI refuses for good while the app is open (#2446): any
/// refused request has the app ask who is signed in, and only that answer ends
/// the session. A saved password signs in again without a word.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/on_fake_time.dart';
import '../support/sign_out_device.dart';

const _account = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
const _other = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
const _whoIsSignedIn = '/api/v1/auths/';
const _unauthorized = (401, '{"detail":"401 Unauthorized"}');

/// Open WebUI, whose tokens so far are refused everywhere once its secret has
/// changed ([changeSecret]). [answers] stands in for single addresses.
final class _Server implements HttpClientAdapter {
  _Server(String version) : openWebUi = FakeOpenWebUiSessions(version: version);

  final FakeOpenWebUiSessions openWebUi;
  final answers = <String, (int, String)>{};
  final requests = <String>[];
  final _seen = <String>{};
  var _dead = const <String>{};

  /// While set, who is signed in is answered once it completes.
  Completer<void>? held;

  void changeSecret() => _dead = {..._seen};

  int get questions => requests.where((r) => r == _whoIsSignedIn).length;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    requests.add(path);
    final bearer = options.headers['Authorization'] as String?;
    if (bearer != null) _seen.add(bearer);
    final refused = _dead.contains(bearer);
    if (path == _whoIsSignedIn) await held?.future;
    final answer = answers[path] ?? (refused ? _unauthorized : null);
    if (answer == null) {
      return openWebUi.fetch(options, requestStream, cancelFuture);
    }
    if (answer.$1 == 0) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'offline',
      );
    }
    return ResponseBody.fromString(
      answer.$2,
      answer.$1,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late SignOutDevice device;
  late _Server server;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open(inMemory: true);
  });
  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
    OpenWebUiServerVersions.debugReset();
  });

  /// Signed in on a server of [version] with a password, or with a token
  /// pasted. An LDAP or single sign-on account keeps a token too.
  Future<SignOutProcess> signedIn({
    String version = '0.14.1',
    bool token = true,
  }) async {
    server = _Server(version)
      ..openWebUi.users['a@example.test'] = (id: 'user-a', password: 'inv-a')
      ..openWebUi.users['b@example.test'] = (id: 'user-b', password: 'inv-b');
    await device.storage.saveServerConfigs([_account]);
    await device.storage.setActiveServerId(_account.id);
    final process = await device.start(openWebUi: server);
    check(
      await process.auth.login(
        'a@example.test',
        'inv-a',
        rememberCredentials: true,
      ),
    ).isTrue();
    if (token) {
      final issued = process.current.token!;
      check(
        await process.auth.loginWithApiKey(issued, rememberCredentials: true),
      ).isTrue();
    }
    await process.settled();
    await Future<void>.delayed(const Duration(minutes: 1));
    server.requests.clear();
    return process;
  }

  ApiService api(SignOutProcess process) =>
      process.container.read(apiServiceProvider)!;

  /// A request of sync's, which fails as it does, and time for what follows.
  Future<void> syncs(SignOutProcess process) async {
    await api(process).getChatRaw('c').then<void>((_) {}, onError: (_) {});
    await Future<void>.delayed(const Duration(seconds: 5));
  }

  SignInFailure? reason(SignOutProcess process) =>
      switch (process.current.error) {
        final error? => classifySignInFailure(error),
        null => null,
      };

  void checkEnded(SignOutProcess process) {
    check(process.current.status).equals(AuthStatus.credentialError);
    check(process.current.hasValidToken).isFalse();
    check(reason(process)).equals(SignInFailure.openWebUiSessionEnded);
  }

  for (final version in ['0.14.1', '0.14.2']) {
    test('$version: a token refused by any request leads to the sign-in page, '
        'which says that the session ended', () {
      onFakeTime(() async {
        final process = await signedIn(version: version);
        server.changeSecret();
        await syncs(process);
        checkEnded(process);

        // And after the next start.
        await device.restart();
        final next = await device.start(openWebUi: server);
        await Future<void>.delayed(const Duration(minutes: 1));
        check(next.current.isAuthenticated).isFalse();
        check(next.current.hasValidToken).isFalse();
        check(reason(next)).not((it) => it.equals(SignInFailure.failed));
      });
    });

    test('$version: a token refused as the app starts is worded as an ended '
        'session, not as a wrong password', () {
      onFakeTime(() async {
        await signedIn(version: version);
        server.changeSecret();
        await device.restart();
        final process = await device.start(openWebUi: server);
        await Future<void>.delayed(const Duration(minutes: 1));
        checkEnded(process);
      });
    });

    test('$version: a right missing at one address, in the same words, ends '
        'nothing', () {
      onFakeTime(() async {
        final process = await signedIn(version: version);
        server.answers['/api/v1/chats/c'] = _unauthorized;
        for (var i = 0; i < 20; i++) {
          await syncs(process);
        }
        check(process.current.isAuthenticated).isTrue();
        // At most one question in 30 seconds.
        check(server.questions).isLessThan(6);
      });
    });
  }

  test('a saved password signs in again without a word', () {
    onFakeTime(() async {
      final process = await signedIn(token: false);
      final before = process.current.token;
      final shown = <AuthStatus>[];
      process.container.listen(authStateManagerProvider, (_, next) {
        if (next.value case final state?) shown.add(state.status);
      });
      server.changeSecret();
      await syncs(process);

      check(process.current.isAuthenticated).isTrue();
      check(process.current.token).not((it) => it.equals(before));
      check(shown).every((it) => it.equals(AuthStatus.authenticated));
    });
  });

  for (final (what, answer, expected) in [
    (
      'says that the password is wrong by now',
      (400, '{"detail":"The email or password provided is incorrect."}'),
      SignInFailure.invalidCredentials,
    ),
    (
      'says that a second step is asked for',
      (
        200,
        '{"next_step":"verify","challenge_token":"invented",'
            '"expires_in":300}',
      ),
      SignInFailure.twoStepRequired,
    ),
    (
      'says that the session ended, as the server takes no passwords any more',
      (
        403,
        '{"detail":"The requested action has been restricted as a security '
            'measure."}',
      ),
      SignInFailure.openWebUiSessionEnded,
    ),
  ]) {
    test('a saved password that signs in no more $what', () {
      onFakeTime(() async {
        final process = await signedIn(token: false);
        server
          ..changeSecret()
          ..answers['/api/v1/auths/signin'] = answer;
        await syncs(process);

        check(process.current.status).equals(AuthStatus.credentialError);
        check(process.current.hasValidToken).isFalse();
        check(reason(process)).equals(expected);
      });
    });
  }

  for (final (what, answer) in [
    ('offline', (0, '')),
    ('restarting', (502, '{}')),
  ]) {
    test('a server $what answers no question: asked again after a while, and '
        'then it counts', () {
      onFakeTime(() async {
        final process = await signedIn();
        server
          ..changeSecret()
          ..answers[_whoIsSignedIn] = answer;
        await syncs(process);
        check(server.questions).equals(1);
        check(process.current.isAuthenticated).isTrue();

        server.answers.clear();
        await Future<void>.delayed(const Duration(seconds: 30));
        await syncs(process);
        checkEnded(process);
      });
    });
  }

  test('a real end in the pause after a good answer is found when the pause is '
      'over, with no further request', () {
    onFakeTime(() async {
      final process = await signedIn();
      server.answers['/api/v1/chats/c'] = _unauthorized;
      await syncs(process);
      check(server.questions).equals(1);
      check(process.current.isAuthenticated).isTrue();

      server.changeSecret();
      await syncs(process);
      check(process.current.isAuthenticated).isTrue();
      await Future<void>.delayed(const Duration(seconds: 30));
      checkEnded(process);
    });
  });

  test('a saved sign-in that can\'t be read as the session ends keeps '
      'everything, and the next refusal ends it', () {
    onFakeTime(() async {
      final process = await signedIn();
      server.changeSecret();
      // What could renew the session is read, but not what is to be cleared.
      device.secure
        ..unreadableKey = 'user_credentials_v2'
        ..readsLeft = 2;
      await syncs(process);
      check(process.current.isAuthenticated).isTrue();

      device.secure.unreadableKey = null;
      await Future<void>.delayed(const Duration(seconds: 30));
      await syncs(process);
      checkEnded(process);
    });
  });

  test('the answer about an account no longer in use does nothing', () {
    onFakeTime(() async {
      final process = await signedIn();
      server
        ..changeSecret()
        ..held = Completer<void>();
      await syncs(process);
      check(server.questions).equals(1);

      final held = server.held!;
      server.held = null;
      await process.auth.selectUnauthenticatedServerConfig(_other);
      await process.container.read(activeServerProvider.future);
      check(
        await process.auth.login(
          'b@example.test',
          'inv-b',
          rememberCredentials: true,
        ),
      ).isTrue();
      held.complete();
      await Future<void>.delayed(const Duration(minutes: 2));

      check(process.current.isAuthenticated).isTrue();
      check(process.current.user?.id).equals('user-b');
    });
  });

  test('nor one about a token that was replaced meanwhile', () {
    onFakeTime(() async {
      final process = await signedIn(token: false);
      server
        ..changeSecret()
        ..held = Completer<void>();
      await syncs(process);

      final held = server.held!;
      server.held = null;
      check(
        await process.auth.login(
          'a@example.test',
          'inv-a',
          rememberCredentials: true,
        ),
      ).isTrue();
      final renewed = process.current.token;
      held.complete();
      await Future<void>.delayed(const Duration(minutes: 2));

      check(process.current.isAuthenticated).isTrue();
      check(process.current.token).equals(renewed);
    });
  });

  test('a proxy that answers in the server\'s place ends nothing', () {
    onFakeTime(() async {
      final process = await signedIn();
      for (final path in ['/api/v1/chats/c', _whoIsSignedIn]) {
        server.answers[path] = (401, jsonEncode({'error': 'sign in first'}));
      }
      await syncs(process);
      check(server.questions).equals(0);
      check(process.current.isAuthenticated).isTrue();
    });
  });
}
