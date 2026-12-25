import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/admin/openwebui_admin_users.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// What goes out with a password to an http address that may send the app on
/// to https.
void main() {
  (ApiService, _Server) server(
    String url, {
    String? redirect,
    int status = 301,
    Map<String, String> headers = const {},
  }) {
    final workers = WorkerManager(worker: const InlineWorkerPort());
    final api = ApiService(
      serverConfig: ServerConfig(
        id: 'server',
        name: 'Harbour',
        url: url,
        customHeaders: headers,
      ),
      workerManager: workers,
      authToken: 'synthetic-session',
    );
    final network = _Server(redirect, status);
    api.dio.httpClientAdapter = network;
    addTearDown(() {
      api.dispose();
      workers.dispose();
    });
    return (api, network);
  }

  Future<void> login(ApiService api) => api.login('ada', 'synthetic-word');
  final requests = <String, Future<void> Function(ApiService)>{
    'a sign-in': login,
    'an LDAP sign-in': (api) => api.ldapLogin('ada', 'synthetic-word'),
    'a changed password': (api) => api.updateAccountPassword(
      password: 'synthetic-word',
      newPassword: 'another-word',
    ),
    "a password set by an admin": (api) => api.updateAdminUser(
      'user-b',
      password: 'synthetic-word',
      authSnapshot: api.captureAuthSnapshot(),
    ),
    'a person added': (api) => api.addAdminUser(
      name: 'Bo',
      email: 'bo@example.test',
      password: 'synthetic-word',
      role: OpenWebUiUserRole.user,
      authSnapshot: api.captureAuthSnapshot(),
    ),
  };

  requests.forEach((what, send) {
    test('$what stays here when http sends the app on to https', () async {
      for (final status in [301, 302, 307, 308]) {
        final (api, network) = server(
          'http://chat.example',
          redirect: 'https://chat.example/health',
          status: status,
        );
        await check(send(api)).throws<Object>();
        check(network.asked).deepEquals(['GET http://chat.example/health']);
        check(network.withSession).isEmpty();
      }
    });

    test('$what goes to a server that answers at http', () async {
      final (api, network) = server('http://chat.example');
      await send(api);
      check(network.asked).length.equals(2);
      check(network.asked.first).equals('GET http://chat.example/health');
      check(network.asked.last).startsWith('POST http://chat.example/api/');
      check(network.withSession).not(
        (it) => it.contains('GET http://chat.example/health'),
      );
    });
  });

  test('the refusal reads as a server that redirects', () async {
    final (api, _) = server(
      'http://chat.example',
      redirect: 'https://chat.example/health',
    );
    try {
      await login(api);
      fail('sent');
    } catch (error) {
      check(
        classifySignInFailure(
          safeLoginFailureMessage(error, credentialRequest: true),
        ),
      ).equals(SignInFailure.serverRedirect);
    }
  });

  test('nothing is asked where no redirect is one to take', () async {
    for (final url in ['https://chat.example', 'http://chat.example:3000']) {
      final (api, network) = server(url);
      await login(api);
      check(network.asked).deepEquals(['POST $url/api/v1/auths/signin']);
    }
  });

  test("a proxy's own page is no reason where the server has a header to pass "
      'it', () async {
    const page = 'https://chat.example/gate';
    final (open, opened) = server(
      'http://chat.example',
      redirect: page,
      headers: const {'X-Gate': 'synthetic'},
    );
    await login(open);
    check(opened.asked).length.equals(2);

    final (shut, asked) = server('http://chat.example', redirect: page);
    await check(login(shut)).throws<Object>();
    check(asked.asked).length.equals(1);
  });
}

/// Answers `/health` with [redirect], when there is one, and anything else as
/// Open WebUI would.
final class _Server implements HttpClientAdapter {
  _Server(this.redirect, this.status);

  final String? redirect;
  final int status;
  final asked = <String>[];
  final withSession = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final request = '${options.method} ${options.uri}';
    asked.add(request);
    if (options.headers.keys.any(
      (name) => const {'authorization', 'x-gate'}.contains(name.toLowerCase()),
    )) {
      withSession.add(request);
    }
    final leads = redirect != null && options.uri.path.endsWith('/health');
    return ResponseBody.fromString(
      '{"id":"user-b","token":"synthetic"}',
      leads ? status : 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
        if (leads) 'location': [redirect!],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
