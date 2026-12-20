import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

const _serverUrl = 'https://host.example/openwebui';
const _captured = 'proxy_session=abc; token=web; refresh_token=r; '
    'mfa_challenge=m';

String _segment(Object json) =>
    base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');

String _token(Map<String, Object> claims) =>
    '${_segment({'alg': 'HS256'})}.${_segment(claims)}.sig';

/// The `Cookie` header a request to [path] goes with, from a fresh client of
/// [serverUrl] with a sign-in proxy's captured cookies and [bearer]; after
/// `/api/config` answered [version] through it, when given.
Future<String?> _cookieSent(
  String? bearer,
  String path, {
  String? version,
  String serverUrl = _serverUrl,
}) async {
  final interceptor = ApiAuthInterceptor(
    serverUrl: serverUrl,
    authToken: bearer,
    customHeaders: const {'Cookie': _captured},
  );
  if (version != null) {
    final answered = _ResponseHandler();
    interceptor.onResponse(
      Response<dynamic>(
        requestOptions: RequestOptions(path: '/api/config'),
        statusCode: 200,
        // As some readers get it: the JSON object's text.
        data: jsonEncode({'status': true, 'version': version}),
      ),
      answered,
    );
    await answered.done;
  }
  final handler = _RequestHandler();
  interceptor.onRequest(RequestOptions(path: path), handler);
  return (await handler.forwarded)?.headers['Cookie'] as String?;
}

void main() {
  setUp(OpenWebUiServerVersions.debugReset);
  tearDown(OpenWebUiServerVersions.debugReset);

  test('Open WebUI\'s own cookies stay out of a proxy\'s Cookie header with '
      'a token that names a session, on the session routes, and on the '
      'sign-in routes unless the server said it is from before 0.14.2; a '
      'token from before 0.14.2 sends the header as it is', () async {
    final session = _token({'id': 'u', 'sid': 's', 'typ': 'session'});
    final legacy = _token({'id': 'u'});
    check(await _cookieSent(session, '/api/models')).equals('proxy_session=abc');
    check(
      await _cookieSent(null, '/api/v1/auths/sessions/refresh'),
    ).equals('proxy_session=abc');
    check(
      await _cookieSent(null, '/api/v1/auths/signin'),
    ).equals('proxy_session=abc');
    check(await _cookieSent(legacy, '/api/models')).equals(_captured);
    for (final path in ['/api/v1/auths/signin', '/api/v1/auths/ldap']) {
      check(
        await _cookieSent(null, path, version: '0.14.1'),
      ).equals(_captured);
      check(
        await _cookieSent(null, path, version: '0.14.2'),
      ).equals('proxy_session=abc');
    }
  });

  test('the version a server gave reaches a new client of it before that '
      'client asks anything, and no client of another server', () async {
    // As the app's kept config for the server tells it.
    OpenWebUiServerVersions.kept('$_serverUrl/', '0.14.1');

    check(await _cookieSent(null, '/api/v1/auths/signin')).equals(_captured);
    check(
      await _cookieSent(
        null,
        '/api/v1/auths/signin',
        serverUrl: 'https://other.example',
      ),
    ).equals('proxy_session=abc');
  });

  test('what a server answers wins over what the app kept for it, and the '
      'next answer wins over that, whichever way the server moved', () async {
    bool before() => OpenWebUiServerVersions.beforeSessions(_serverUrl);

    OpenWebUiServerVersions.kept(_serverUrl, '0.14.1');
    check(before()).isTrue();
    OpenWebUiServerVersions.heard(_serverUrl, '0.14.3');
    check(before()).isFalse();
    // A kept config, older than the answer: it changes nothing.
    OpenWebUiServerVersions.kept(_serverUrl, '0.14.1');
    check(before()).isFalse();
    // Downgraded, then upgraded again, while the app runs.
    OpenWebUiServerVersions.heard(_serverUrl, '0.14.1');
    check(before()).isTrue();
    OpenWebUiServerVersions.heard(_serverUrl, '0.14.2');
    check(before()).isFalse();
  });
}

final class _ResponseHandler extends ResponseInterceptorHandler {
  Future<void> get done async {
    try {
      await future;
    } catch (_) {}
  }
}

final class _RequestHandler extends RequestInterceptorHandler {
  Future<RequestOptions?> get forwarded async {
    try {
      final data = (await future).data;
      return data is RequestOptions ? data : null;
    } catch (_) {
      return null;
    }
  }
}
