import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/admin/openwebui_admin_users.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

/// What goes out with a password to an http address that may send the app on
/// to https.
void main() {
  (ApiService, _Server) server(
    String url, {
    String? redirect,
    int status = 301,
    bool healthOnly = false,
    bool openWebUi = false,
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
    final network = _Server(
      redirect,
      status,
      healthOnly: healthOnly,
      openWebUi: openWebUi,
    );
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
          redirect: 'https://chat.example',
          status: status,
        );
        await check(send(api)).throws<Object>((error) {
          // Nothing was sent, so nothing was changed either.
          if (what.contains('sign-in')) return;
          error
              .has(
                (error) =>
                    error is PasswordNeedsHttps ||
                    error is OpenWebUiAdminException &&
                        error.failure == OpenWebUiAdminFailure.notSent,
                'told as not done',
              )
              .isTrue();
        });
        check(network.asked).single.startsWith('GET http://chat.example/api/');
        check(network.withSession).isEmpty();
      }
    });

    test('$what stays here when a port leads to the same at https on '
        'another', () async {
      for (final (from, to) in [
        ('http://chat.example:8080', 'https://chat.example:8443'),
        ('http://chat.example:8080', 'https://chat.example'),
        ('http://chat.example', 'https://chat.example:8443'),
      ]) {
        final (api, network) = server(from, redirect: to);
        await check(send(api)).throws<Object>();
        check(network.asked).single.startsWith('GET $from/api/');
        check(network.withSession).isEmpty();
      }
    });

    test('$what goes to a port of its own whose server answers there, or '
        'leads elsewhere on the host', () async {
      for (final to in [null, 'https://chat.example:8443/other']) {
        final (api, network) = server('http://chat.example:3000', redirect: to);
        await send(api);
        check(network.asked).length.equals(2);
        check(network.asked.last).startsWith('POST http://chat.example:3000/');
      }
    });

    test('$what stays here when http leads to https only in the '
        'end', () async {
      final (api, network) = server('http://chat.example');
      final path = switch (what) {
        'a sign-in' => 'signin',
        'an LDAP sign-in' => 'ldap',
        'a changed password' => 'update/password',
        'a person added' => 'add',
        _ => null,
      };
      final first = path == null
          ? '/api/v1/users/user-b/update'
          : '/api/v1/auths/$path';
      network.hops = {
        first: '/one',
        '/one': 'http://chat.example/two',
        '/two': 'https://chat.example$first',
      };
      await check(send(api)).throws<Object>();
      check(network.asked).deepEquals([
        'GET http://chat.example$first',
        'GET http://chat.example/one',
        'GET http://chat.example/two',
      ]);
      check(network.withSession).isEmpty();
    });

    test('$what stays here when its address gives no answer', () async {
      final (api, network) = server('http://chat.example');
      network.fails = true;
      await check(send(api)).throws<Object>((error) {
        error
            .has(
              (error) =>
                  error is PasswordNotSent ||
                  error is OpenWebUiAdminException &&
                      error.failure == OpenWebUiAdminFailure.notSent,
              'told as not sent',
            )
            .isTrue();
      });
      check(network.asked).single.startsWith('GET ');
    });

    test('$what goes to a server that answers at http', () async {
      final (api, network) = server('http://chat.example');
      await send(api);
      check(network.asked).length.equals(2);
      check(network.asked.last).startsWith('POST http://chat.example/api/');
      check(network.asked.first)
          .equals(network.asked.last.replaceFirst('POST', 'GET'));
      check(network.withSession).not((it) => it.contains(network.asked.first));
    });

    test('$what goes to a server that sends only /health on to '
        'https', () async {
      final (api, network) = server(
        'http://chat.example',
        redirect: 'https://chat.example',
        healthOnly: true,
      );
      await send(api);
      check(network.asked.last).startsWith('POST http://chat.example/api/');
    });
  });

  test('only the head of the answer is waited for, and not for ever', () async {
    final (api, network) = server(
      'http://chat.example',
      redirect: 'https://chat.example',
    );
    network.neverEnds = true;
    await check(login(api)).throws<Object>();

    fakeAsync((time) {
      final (api, network) = server('http://chat.example');
      network.neverAnswers = true;
      Object? refused;
      unawaited(login(api).then<void>((_) {}, onError: (e) => refused = e));
      time.elapse(const Duration(seconds: 15));
      check(refused).isNull();
      time.elapse(const Duration(seconds: 10));
      check(refused).isNotNull();
      check(network.asked).length.equals(1);
    });
  });

  test('redirects over http that end there let a password go, and those '
      'without an end do not', () async {
    const first = '/api/v1/auths/signin';
    final (api, network) = server('http://chat.example');
    network.hops = {first: '/one'};
    await login(api);
    check(network.asked.last).equals('POST http://chat.example$first');

    final (endless, asked) = server('http://chat.example');
    asked.hops = {first: '/one', '/one': '/two', '/two': '/one'};
    await check(login(endless)).throws<PasswordNotSent>();
    check(asked.asked.where((request) => request.startsWith('POST'))).isEmpty();
  });

  test('the address a sign-in had to go to is known once it was '
      'refused', () async {
    final (api, network) = server(
      'http://chat.example/owui',
      redirect: 'https://chat.example',
    );
    check(api.httpsOfPassword(ldap: false)).isNull();
    await check(login(api)).throws<Object>();
    check(api.httpsOfPassword(ldap: false)).equals('https://chat.example/owui');
    // The other way to sign in was not asked about.
    check(api.httpsOfPassword(ldap: true)).isNull();
    network.fails = true;
    await check(login(api)).throws<Object>();
    check(api.httpsOfPassword(ldap: false)).isNull();
  });

  test('the refusal reads as a server that redirects, and names the '
      'port', () async {
    for (final to in ['https://chat.example', 'https://chat.example:8443']) {
      final (api, _) = server('http://chat.example/owui', redirect: to);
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
      check(api.httpsOfPassword(ldap: false)).equals('$to/owui');
    }
  });

  test('with a header of the server, nothing is asked at another port, where '
      'its certificate would be shown', () async {
    final (api, network) = server(
      'http://chat.example:8080',
      headers: const {'X-Gate': 'synthetic'},
    );
    const first = '/api/v1/auths/signin';
    network.hops = {first: '/one', '/one': 'https://chat.example:8443/one'};
    await login(api);
    check(network.asked).not((it) => it.any((asked) => asked.contains('8443')));
  });

  test('nothing is asked where no redirect is one to take', () async {
    const url = 'https://chat.example';
    final (api, network) = server(url);
    await login(api);
    check(network.asked).deepEquals(['POST $url/api/v1/auths/signin']);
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
    check(opened.asked).deepEquals([
      'GET http://chat.example/api/v1/auths/signin',
      'GET https://chat.example/api/config',
      'POST http://chat.example/api/v1/auths/signin',
    ]);

    // Open WebUI answers there without the header: it is no proxy's.
    final (moved, movedAsked) = server(
      'http://chat.example',
      redirect: page,
      headers: const {'X-Gate': 'synthetic'},
      openWebUi: true,
    );
    await check(login(moved)).throws<Object>();
    check(movedAsked.asked).length.equals(2);
    check(movedAsked.withSession).isEmpty();

    final (shut, asked) = server('http://chat.example', redirect: page);
    await check(login(shut)).throws<Object>();
    check(asked.asked).length.equals(1);
  });
}

/// Sends each GET at http on to [redirect], at its own path when that has none:
/// `/health` alone with [healthOnly], else all but that. At https it is
/// [openWebUi] or a proxy's page.
final class _Server implements HttpClientAdapter {
  _Server(
    this.redirect,
    this.status, {
    required this.healthOnly,
    required this.openWebUi,
  });

  final String? redirect;
  final int status;
  final bool healthOnly;
  final bool openWebUi;
  bool neverEnds = false;
  bool neverAnswers = false;
  bool fails = false;

  /// Where a GET of each of these paths leads.
  Map<String, String> hops = const {};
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
    if (fails) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'synthetic',
      );
    }
    if (neverAnswers) return Completer<ResponseBody>().future;
    if (hops[options.uri.path] case final to? when options.method == 'GET') {
      return ResponseBody.fromString(
        '',
        302,
        headers: {
          'location': [to],
        },
      );
    }
    final leads =
        redirect != null &&
        options.method == 'GET' &&
        options.uri.isScheme('http') &&
        options.uri.path.endsWith('/health') == healthOnly;
    final headers = {
      Headers.contentTypeHeader: [Headers.jsonContentType],
      if (leads)
        'location': [
          Uri.parse(redirect!).path.isEmpty
              ? '$redirect${options.uri.path}'
              : redirect!,
        ],
    };
    if (leads && neverEnds) {
      return ResponseBody(
        StreamController<Uint8List>().stream,
        status,
        headers: headers,
      );
    }
    return ResponseBody.fromString(
      openWebUi && options.uri.path == '/api/config'
          ? '{"status":true,"version":"0.14.2","features":{}}'
          : '{"id":"user-b","token":"synthetic"}',
      leads ? status : 200,
      headers: headers,
    );
  }

  @override
  void close({bool force = false}) {}
}
