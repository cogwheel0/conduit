import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/on_fake_time.dart';
import '../support/sign_out_device.dart';

/// A sign-in proxy in front of the server whose session there has ended
/// answers in Open WebUI's place, in ways of its own. None of them says
/// anything of the account's own session or password: both stay, and work
/// again once the proxy lets the app through.
void main() {
  const email = 'a@example.test';
  const password = 'invented-a';
  const account = ServerConfig(
    id: 'a',
    name: 'A',
    url: 'https://a.example',
    customHeaders: {'Cookie': 'proxy_session=a'},
  );

  late SignOutDevice device;
  late _BehindProxy server;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open(inMemory: true);
    server = _BehindProxy()
      ..openWebUi.users[email] = (id: 'user-a', password: password);
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
    OpenWebUiServerVersions.debugReset();
  });

  Future<Map<String, String?>> saved() async {
    final stored = await device.secure.readAll();
    return {
      for (final key in ['auth_token_v2', 'user_credentials_v2'])
        key: stored[key],
    };
  }

  /// Signed in on [version], with a pasted token when [pasted], then the app
  /// ended.
  Future<void> signedIn(String version, {bool pasted = false}) async {
    server.openWebUi.version = version;
    await device.storage.saveServerConfigs([account]);
    await device.storage.setActiveServerId(account.id);
    final process = await device.start(openWebUi: server);
    check(
      await process.auth.login(email, password, rememberCredentials: true),
    ).isTrue();
    if (pasted) {
      final token = process.current.token!;
      check(
        await process.auth.loginWithApiKey(token, rememberCredentials: true),
      ).isTrue();
    }
    await device.restart();
  }

  for (final MapEntry(key: what, value: answer) in _answers.entries) {
    for (final (kept, version, pasted) in [
      ('a saved password', '0.14.1', false),
      ('a pasted token', '0.14.1', true),
      ('a session of 0.14.2', '0.14.2', false),
    ]) {
      test('$what, as the app starts and for an hour: $kept stays, and signs '
          'in again after', () {
        onFakeTime(() async {
          await signedIn(version, pasted: pasted);
          final before = await saved();
          check(before.values).every((it) => it.isNotNull());

          server.proxy = answer;
          final process = await device.start(openWebUi: server);
          await Future<void>.delayed(const Duration(minutes: 40));
          check(process.current.status).not(
            (it) => it.equals(AuthStatus.credentialError),
          );
          check(process.current.hasValidToken).isTrue();
          check(await saved()).deepEquals(before);

          // Asked on the page an ended proxy session can open.
          process.auth.onAuthIssue();
          await process.auth.retryConnectionIssue();
          await Future<void>.delayed(const Duration(minutes: 1));
          check(await saved()).deepEquals(before);

          server.proxy = null;
          await device.restart();
          final next = await device.start(openWebUi: server);
          await Future<void>.delayed(const Duration(minutes: 1));
          check(next.current.status).equals(AuthStatus.authenticated);
          await next.container.read(apiServiceProvider)!.getCurrentUser();
        });
      });
    }
  }

  test('a saved password Open WebUI itself refuses is cleared as before', () {
    onFakeTime(() async {
      await signedIn('0.14.1');
      server.openWebUi
        ..refuseTokens = true
        ..users[email] = (id: 'user-a', password: 'changed-since');
      final process = await device.start(openWebUi: server);
      await Future<void>.delayed(const Duration(minutes: 1));
      check(process.current.status).equals(AuthStatus.credentialError);
      check((await saved()).values).every((it) => it.isNull());
    });
  });
}

typedef _Answer = ({int status, String? type, String? location, String body});

const _page = '<html><body>Sign in to the proxy</body></html>';

/// What proxies answer an app without a session there.
const _answers = <String, _Answer>{
  'a redirect to another host': (
    status: 302,
    type: null,
    location: 'https://idp.example/authorize',
    body: '',
  ),
  'a page that refuses': (
    status: 403,
    type: 'text/html',
    location: null,
    body: _page,
  ),
  'a page in place of the answer': (
    status: 200,
    type: 'text/html',
    location: null,
    body: _page,
  ),
  'a 401 with an empty object': (
    status: 401,
    type: 'application/json',
    location: null,
    body: '{}',
  ),
  'a 403 with its own words in JSON': (
    status: 403,
    type: 'application/json',
    location: null,
    body: '{"error":"forbidden"}',
  ),
  'a 401 in plain text': (
    status: 401,
    type: 'text/plain; charset=utf-8',
    location: null,
    body: '401 Unauthorized',
  ),
  'a 404 of its own': (
    status: 404,
    type: 'text/plain',
    location: null,
    body: 'no such route',
  ),
};

/// Open WebUI, unless [proxy] answers in its place.
final class _BehindProxy implements HttpClientAdapter {
  final openWebUi = FakeOpenWebUiSessions();
  _Answer? proxy;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final answer = proxy;
    if (answer == null) {
      return openWebUi.fetch(options, requestStream, cancelFuture);
    }
    return ResponseBody.fromString(
      answer.body,
      answer.status,
      headers: {
        if (answer.type case final type?) Headers.contentTypeHeader: [type],
        if (answer.location case final location?) 'location': [location],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
