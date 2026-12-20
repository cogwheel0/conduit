import 'dart:convert';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/network/conduit_user_agent.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

const _serverUrl = 'https://host.example/openwebui';

void main() {
  group('ApiAuthInterceptor', () {
    test('signin request remains public without auth header', () async {
      final interceptor = ApiAuthInterceptor(serverUrl: _serverUrl);
      final handler = _TestRequestInterceptorHandler();
      final options = RequestOptions(path: '/api/v1/auths/signin');

      interceptor.onRequest(options, handler);
      final forwarded = await handler.forwardedRequest;

      expect(forwarded, isNotNull);
      expect(forwarded!.headers.containsKey('Authorization'), isFalse);
    });

    test('two-step sign-in requests reach the server without a session', () async {
      // They authenticate with the challenge token in their body; the sign-in
      // they finish has no session yet, and must not send another one.
      for (final path in [
        '/api/v1/auths/mfa/verify',
        '/api/v1/auths/mfa/enroll/start',
        '/api/v1/auths/mfa/enroll/confirm',
        '/api/v1/auths/mfa/recover',
      ]) {
        for (final token in [null, 'other-session']) {
          final interceptor = ApiAuthInterceptor(
            serverUrl: _serverUrl,
            authToken: token,
          );
          final handler = _TestRequestInterceptorHandler();

          interceptor.onRequest(RequestOptions(path: path), handler);
          final forwarded = await handler.forwardedRequest;

          expect(forwarded, isNotNull, reason: '$path ($token)');
          expect(
            forwarded!.headers.containsKey('Authorization'),
            isFalse,
            reason: '$path ($token)',
          );
        }
      }
    });

    test('browser sign-in routes reach the server without a session', () async {
      // The login route says where a provider signs in, and the exchange
      // route trades its token for a session: both before one exists. The
      // address's headers and the account's proxy cookie still go.
      for (final path in [
        '/oauth/oidc/login',
        '/oauth/microsoft/login',
        '/oauth/my_idp-2/login',
        '/api/v1/auths/oauth/google/token/exchange',
      ]) {
        for (final token in [null, 'other-session']) {
          final interceptor = ApiAuthInterceptor(
            serverUrl: _serverUrl,
            authToken: token,
            customHeaders: const {
              'X-Tenant': 'one',
              'Cookie': 'proxy_session=abc',
            },
          );
          final handler = _TestRequestInterceptorHandler();

          interceptor.onRequest(
            RequestOptions(baseUrl: _serverUrl, path: path),
            handler,
          );
          final forwarded = await handler.forwardedRequest;

          expect(forwarded, isNotNull, reason: '$path ($token)');
          expect(
            forwarded!.headers.containsKey('Authorization'),
            isFalse,
            reason: '$path ($token)',
          );
          expect(forwarded.headers['X-Tenant'], 'one');
          expect(forwarded.headers['Cookie'], 'proxy_session=abc');
        }
      }
    });

    test('only the browser sign-in routes are public', () async {
      for (final path in [
        '/oauth/OIDC/login',
        '/oauth/oidc/login/callback',
        '/oauth/oidc/callback',
        '/oauth/a.b/login',
        '/api/v1/auths/oauth/oidc/token/exchange/more',
        '/api/v1/auths/oauth/oidc/token',
      ]) {
        final interceptor = ApiAuthInterceptor(serverUrl: _serverUrl);
        final handler = _TestRequestInterceptorHandler();

        interceptor.onRequest(RequestOptions(path: path), handler);
        final rejected = await handler.rejectedError;

        expect(rejected?.response?.statusCode, 401, reason: path);
      }
    });

    test(
      'optional config request attaches auth header when token exists',
      () async {
        final interceptor = ApiAuthInterceptor(
          serverUrl: _serverUrl,
          authToken: 'token',
        );
        final handler = _TestRequestInterceptorHandler();
        final options = RequestOptions(path: '/api/config');

        interceptor.onRequest(options, handler);
        final forwarded = await handler.forwardedRequest;

        expect(forwarded, isNotNull);
        expect(forwarded!.headers['Authorization'], 'Bearer token');
      },
    );

    test('cross-origin absolute request strips server credentials', () async {
      final interceptor = ApiAuthInterceptor(
        serverUrl: _serverUrl,
        authToken: 'server-token',
        customHeaders: const {'X-Proxy-Credential': 'server-proxy-secret'},
      );
      final handler = _TestRequestInterceptorHandler();
      final options = RequestOptions(
        path: 'https://cdn.example/avatar.png',
        headers: {
          'authorization': 'Bearer inherited-token',
          'x-proxy-credential': 'inherited-proxy-secret',
          'X-Request-Header': 'preserved',
        },
      );

      interceptor.onRequest(options, handler);
      final forwarded = await handler.forwardedRequest;

      expect(forwarded, isNotNull);
      final headerNames = forwarded!.headers.keys
          .map((header) => header.toLowerCase())
          .toSet();
      expect(headerNames, isNot(contains('authorization')));
      expect(headerNames, isNot(contains('x-proxy-credential')));
      expect(
        forwarded.headers[ConduitUserAgent.headerName],
        ConduitUserAgent.runtimeDefaultValue,
      );
      expect(
        forwarded.headers[ConduitUserAgent.headerName],
        isNot(ConduitUserAgent.value),
      );
      expect(forwarded.headers['X-Request-Header'], 'preserved');
    });

    test('cross-origin base URL strips server credentials', () async {
      final interceptor = ApiAuthInterceptor(
        serverUrl: _serverUrl,
        authToken: 'server-token',
        customHeaders: const {'X-Proxy-Credential': 'server-proxy-secret'},
      );
      final handler = _TestRequestInterceptorHandler();
      final options = RequestOptions(
        baseUrl: 'https://cdn.example',
        path: '/avatar.png',
        headers: {
          'Authorization': 'Bearer inherited-token',
          'X-Proxy-Credential': 'inherited-proxy-secret',
        },
      );

      interceptor.onRequest(options, handler);
      final forwarded = await handler.forwardedRequest;

      expect(forwarded, isNotNull);
      final headerNames = forwarded!.headers.keys
          .map((header) => header.toLowerCase())
          .toSet();
      expect(headerNames, isNot(contains('authorization')));
      expect(headerNames, isNot(contains('x-proxy-credential')));
    });

    test('same-origin absolute request receives server credentials', () async {
      final interceptor = ApiAuthInterceptor(
        serverUrl: _serverUrl,
        authToken: 'server-token',
        customHeaders: const {'X-Proxy-Credential': 'proxy-secret'},
      );
      final handler = _TestRequestInterceptorHandler();
      final options = RequestOptions(path: 'https://host.example/api/models');

      interceptor.onRequest(options, handler);
      final forwarded = await handler.forwardedRequest;

      expect(forwarded, isNotNull);
      expect(forwarded!.headers['Authorization'], 'Bearer server-token');
      expect(forwarded.headers['X-Proxy-Credential'], 'proxy-secret');
      expect(
        forwarded.headers[ConduitUserAgent.headerName],
        ConduitUserAgent.value,
      );
    });

    test('default-port HTTPS upgrade receives server credentials', () async {
      final interceptor = ApiAuthInterceptor(
        serverUrl: 'http://host.example/openwebui',
        authToken: 'server-token',
        customHeaders: const {'X-Proxy-Credential': 'proxy-secret'},
      );
      final handler = _TestRequestInterceptorHandler();

      interceptor.onRequest(
        RequestOptions(path: 'https://host.example/api/models'),
        handler,
      );
      final forwarded = await handler.forwardedRequest;

      expect(forwarded?.headers['Authorization'], 'Bearer server-token');
      expect(forwarded?.headers['X-Proxy-Credential'], 'proxy-secret');
    });

    test(
      'configured User-Agent cannot override the Conduit identity',
      () async {
        final interceptor = ApiAuthInterceptor(
          serverUrl: _serverUrl,
          customHeaders: const {'uSeR-aGeNt': 'spoofed-agent'},
        );
        final handler = _TestRequestInterceptorHandler();
        final options = RequestOptions(path: '/health');

        interceptor.onRequest(options, handler);
        final forwarded = await handler.forwardedRequest;

        expect(forwarded, isNotNull);
        expect(
          forwarded!.headers[ConduitUserAgent.headerName],
          ConduitUserAgent.value,
        );
        expect(forwarded.headers.keys.where(ConduitUserAgent.isHeaderName), [
          ConduitUserAgent.headerName,
        ]);
      },
    );

    test('current auth snapshot forwards its captured token', () async {
      final interceptor = ApiAuthInterceptor(
        serverUrl: _serverUrl,
        authToken: 'account-a',
      );
      final snapshot = interceptor.captureSnapshot();
      final handler = _TestRequestInterceptorHandler();
      final options = RequestOptions(
        path: '/api/v1/files/file-id',
        extra: {ApiAuthInterceptor.authSnapshotExtraKey: snapshot},
      );

      interceptor.onRequest(options, handler);
      final forwarded = await handler.forwardedRequest;

      expect(forwarded?.headers['Authorization'], 'Bearer account-a');
    });

    test('candidate validation tokens are request-scoped and do not rotate session', () async {
      final interceptor = ApiAuthInterceptor(
        serverUrl: _serverUrl,
        authToken: 'settled-session',
      );
      final firstHandler = _TestRequestInterceptorHandler();
      interceptor.onRequest(
        RequestOptions(
          path: '/api/v1/auths/',
          extra: const {
            ApiAuthInterceptor.candidateAuthTokenExtraKey: 'candidate-a',
          },
        ),
        firstHandler,
      );
      final secondHandler = _TestRequestInterceptorHandler();
      interceptor.onRequest(
        RequestOptions(
          path: '/api/v1/auths/',
          extra: const {
            ApiAuthInterceptor.candidateAuthTokenExtraKey: 'candidate-b',
          },
        ),
        secondHandler,
      );

      expect(
        (await firstHandler.forwardedRequest)?.headers['Authorization'],
        'Bearer candidate-a',
      );
      expect(
        (await secondHandler.forwardedRequest)?.headers['Authorization'],
        'Bearer candidate-b',
      );
      expect(interceptor.authToken, 'settled-session');
    });

    test('stale auth snapshot rejects locally after token rotation', () async {
      final interceptor = ApiAuthInterceptor(
        serverUrl: _serverUrl,
        authToken: 'account-a',
      );
      final snapshot = interceptor.captureSnapshot();
      interceptor.updateAuthToken('account-b');
      final handler = _TestRequestInterceptorHandler();
      final options = RequestOptions(
        path: '/api/v1/files/file-id',
        extra: {ApiAuthInterceptor.authSnapshotExtraKey: snapshot},
      );

      interceptor.onRequest(options, handler);
      final rejected = await handler.rejectedError;

      expect(rejected?.type, DioExceptionType.cancel);
      expect(options.headers.containsKey('Authorization'), isFalse);
    });

    test('logout and reauthentication invalidate a snapshot even if the token repeats', () async {
      final interceptor = ApiAuthInterceptor(
        serverUrl: _serverUrl,
        authToken: 'shared-token',
      );
      final snapshot = interceptor.captureSnapshot();
      interceptor.updateAuthToken(null);
      interceptor.updateAuthToken('shared-token');
      final handler = _TestRequestInterceptorHandler();
      final options = RequestOptions(
        path: '/api/chat/completed',
        extra: {ApiAuthInterceptor.authSnapshotExtraKey: snapshot},
      );

      interceptor.onRequest(options, handler);
      final rejected = await handler.rejectedError;

      expect(rejected?.type, DioExceptionType.cancel);
      expect(options.headers.containsKey('Authorization'), isFalse);
    });

    test('admin configs models request requires auth', () async {
      final interceptor = ApiAuthInterceptor(serverUrl: _serverUrl);
      final handler = _TestRequestInterceptorHandler();
      final options = RequestOptions(path: '/api/v1/configs/models');

      interceptor.onRequest(options, handler);
      final error = await handler.rejectedError;

      expect(error, isNotNull);
      expect(error!.response?.statusCode, 401);
    });

    test('ollama ps request requires auth', () async {
      final interceptor = ApiAuthInterceptor(serverUrl: _serverUrl);
      final handler = _TestRequestInterceptorHandler();
      final options = RequestOptions(path: '/ollama/api/ps');

      interceptor.onRequest(options, handler);
      final error = await handler.rejectedError;

      expect(error, isNotNull);
      expect(error!.response?.statusCode, 401);
    });

    test('redirect on auth validation endpoint notifies only cookie-fronted servers', () async {
      Future<int> redirectNotifications(Map<String, String> headers) async {
        var authFailureCount = 0;
        final interceptor = ApiAuthInterceptor(
          serverUrl: _serverUrl,
          authToken: 'token',
          customHeaders: headers,
          onAuthTokenInvalid: (_) => authFailureCount++,
        );
        final requestHandler = _TestRequestInterceptorHandler();
        interceptor.onRequest(
          RequestOptions(path: '/api/v1/auths/'),
          requestHandler,
        );
        final dispatched = await requestHandler.forwardedRequest;
        final handler = _TestErrorInterceptorHandler();
        interceptor.onError(
          DioException(
            requestOptions: dispatched!,
            response: Response<dynamic>(
              requestOptions: dispatched,
              statusCode: 302,
              headers: Headers.fromMap({
                'location': ['https://auth.example/login'],
              }),
            ),
            type: DioExceptionType.badResponse,
          ),
          handler,
        );
        await handler.done;
        return authFailureCount;
      }

      expect(await redirectNotifications({'cookie': 'session=abc'}), 1);
      expect(await redirectNotifications(const {}), 0);
    });

    test('401 on auth validation endpoint notifies auth failure', () async {
      var authFailureCount = 0;
      final interceptor = ApiAuthInterceptor(
        serverUrl: _serverUrl,
        authToken: 'token',
        onAuthTokenInvalid: (_) {
          authFailureCount++;
        },
      );
      final requestHandler = _TestRequestInterceptorHandler();
      interceptor.onRequest(
        RequestOptions(path: '/api/v1/auths/'),
        requestHandler,
      );
      final dispatched = await requestHandler.forwardedRequest;
      final handler = _TestErrorInterceptorHandler();

      interceptor.onError(
        DioException(
          requestOptions: dispatched!,
          response: Response<dynamic>(
            requestOptions: dispatched,
            statusCode: 401,
          ),
          type: DioExceptionType.badResponse,
        ),
        handler,
      );
      await handler.done;

      expect(authFailureCount, 1);
    });

    test(
      '401 dispatched by an older bearer session cannot fail the new session',
      () async {
        var authFailureCount = 0;
        final interceptor = ApiAuthInterceptor(
          serverUrl: _serverUrl,
          authToken: 'account-a',
          onAuthTokenInvalid: (_) {
            authFailureCount++;
          },
        );
        final requestHandler = _TestRequestInterceptorHandler();
        final request = RequestOptions(path: '/api/v1/auths/');
        interceptor.onRequest(request, requestHandler);
        final dispatched = await requestHandler.forwardedRequest;
        expect(dispatched, isNotNull);

        interceptor.updateAuthToken('account-b');
        final errorHandler = _TestErrorInterceptorHandler();
        interceptor.onError(
          DioException(
            requestOptions: dispatched!,
            response: Response<dynamic>(
              requestOptions: dispatched,
              statusCode: 401,
            ),
            type: DioExceptionType.badResponse,
          ),
          errorHandler,
        );
        await errorHandler.done;

        expect(authFailureCount, 0);
      },
    );

    test('Open WebUI\'s own cookies stay out of a proxy\'s Cookie header '
        'with a token that names a session, on the session routes, and on '
        'the sign-in routes unless the server said it is from before 0.14.2; '
        'a token from before 0.14.2 sends the header as it is', () async {
      String segment(Object json) =>
          base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
      String token(Map<String, Object> claims) =>
          '${segment({'alg': 'HS256'})}.${segment(claims)}.sig';
      const captured = 'proxy_session=abc; token=web; refresh_token=r; '
          'mfa_challenge=m';
      Future<String?> cookieSent(
        String? bearer,
        String path, {
        String? version,
      }) async {
        final interceptor = ApiAuthInterceptor(
          serverUrl: _serverUrl,
          authToken: bearer,
          customHeaders: const {'Cookie': captured},
        );
        if (version != null) {
          // What `/api/config` answered through this client before.
          final answered = ResponseInterceptorHandler();
          interceptor.onResponse(
            Response<dynamic>(
              requestOptions: RequestOptions(path: '/api/config'),
              statusCode: 200,
              data: {'status': true, 'version': version},
            ),
            answered,
          );
          await answered.future;
        }
        final handler = _TestRequestInterceptorHandler();
        interceptor.onRequest(RequestOptions(path: path), handler);
        return (await handler.forwardedRequest)?.headers['Cookie'] as String?;
      }

      final session = token({'id': 'u', 'sid': 's', 'typ': 'session'});
      final legacy = token({'id': 'u'});
      expect(await cookieSent(session, '/api/models'), 'proxy_session=abc');
      expect(
        await cookieSent(null, '/api/v1/auths/sessions/refresh'),
        'proxy_session=abc',
      );
      expect(await cookieSent(null, '/api/v1/auths/signin'), 'proxy_session=abc');
      expect(await cookieSent(legacy, '/api/models'), captured);
      for (final path in ['/api/v1/auths/signin', '/api/v1/auths/ldap']) {
        expect(await cookieSent(null, path, version: '0.14.1'), captured);
        expect(
          await cookieSent(null, path, version: '0.14.2'),
          'proxy_session=abc',
        );
      }
    });

    test(
      'cookie suppression removes proxy cookie and invalidates old callbacks',
      () async {
        var authFailureCount = 0;
        final interceptor = ApiAuthInterceptor(
          serverUrl: _serverUrl,
          authToken: 'account-a',
          customHeaders: const {'Cookie': 'proxy_session=secret'},
          onAuthTokenInvalid: (_) {
            authFailureCount++;
          },
        );
        final oldHandler = _TestRequestInterceptorHandler();
        final oldRequest = RequestOptions(path: '/api/v1/auths/');
        interceptor.onRequest(oldRequest, oldHandler);
        final dispatched = await oldHandler.forwardedRequest;
        expect(dispatched?.headers['Cookie'], 'proxy_session=secret');

        interceptor.setCookieCustomHeaderSuppressed(true);
        final newHandler = _TestRequestInterceptorHandler();
        interceptor.onRequest(RequestOptions(path: '/health'), newHandler);
        final cookieFree = await newHandler.forwardedRequest;
        expect(
          cookieFree!.headers.keys.map((key) => key.toLowerCase()),
          isNot(contains('cookie')),
        );

        final errorHandler = _TestErrorInterceptorHandler();
        interceptor.onError(
          DioException(
            requestOptions: dispatched!,
            response: Response<dynamic>(
              requestOptions: dispatched,
              statusCode: 401,
            ),
            type: DioExceptionType.badResponse,
          ),
          errorHandler,
        );
        await errorHandler.done;
        expect(authFailureCount, 0);
      },
    );

    test(
      'a live cookie fence invalidates callbacks dispatched before suppression',
      () async {
        var authFailureCount = 0;
        var suppressCookie = false;
        final interceptor = ApiAuthInterceptor(
          serverUrl: _serverUrl,
          authToken: 'account-a',
          customHeaders: const {'Cookie': 'proxy_session=secret'},
          shouldSuppressCookieCustomHeader: () => suppressCookie,
          onAuthTokenInvalid: (_) => authFailureCount++,
        );
        final requestHandler = _TestRequestInterceptorHandler();
        interceptor.onRequest(
          RequestOptions(path: '/api/v1/auths/'),
          requestHandler,
        );
        final dispatched = await requestHandler.forwardedRequest;
        expect(dispatched?.headers['Cookie'], 'proxy_session=secret');

        suppressCookie = true;
        final errorHandler = _TestErrorInterceptorHandler();
        interceptor.onError(
          DioException(
            requestOptions: dispatched!,
            response: Response<dynamic>(
              requestOptions: dispatched,
              statusCode: 401,
            ),
            type: DioExceptionType.badResponse,
          ),
          errorHandler,
        );
        await errorHandler.done;

        expect(authFailureCount, 0);
      },
    );

    test(
      '401 from cross-origin auth-shaped path does not notify auth failure',
      () async {
        var authFailureCount = 0;
        final interceptor = ApiAuthInterceptor(
          serverUrl: _serverUrl,
          authToken: 'token',
          onAuthTokenInvalid: (_) {
            authFailureCount++;
          },
        );
        await _failRequest(
          interceptor,
          RequestOptions(path: 'https://cdn.example/api/v1/auths/'),
          401,
        );
        expect(authFailureCount, 0);

        await _failRequest(
          interceptor,
          RequestOptions(path: '/api/v1/auths/'),
          401,
        );
        expect(authFailureCount, 1);
      },
    );

    test(
      'auth validation under a server base-path still notifies auth failure',
      () async {
        var authFailureCount = 0;
        final interceptor = ApiAuthInterceptor(
          serverUrl: _serverUrl,
          authToken: 'token',
          onAuthTokenInvalid: (_) {
            authFailureCount++;
          },
        );
        final request = RequestOptions(
          baseUrl: 'https://host.example/openwebui',
          path: '/api/v1/auths/',
        );
        final requestHandler = _TestRequestInterceptorHandler();
        interceptor.onRequest(request, requestHandler);
        final dispatched = await requestHandler.forwardedRequest;
        final handler = _TestErrorInterceptorHandler();

        expect(request.uri.path, '/openwebui/api/v1/auths/');
        interceptor.onError(
          DioException(
            requestOptions: dispatched!,
            response: Response<dynamic>(
              requestOptions: dispatched,
              statusCode: 401,
            ),
            type: DioExceptionType.badResponse,
          ),
          handler,
        );
        await handler.done;

        expect(authFailureCount, 1);
      },
    );

    test(
      'suppressed auth validation error does not notify auth failure',
      () async {
        var authFailureCount = 0;
        final interceptor = ApiAuthInterceptor(
          serverUrl: _serverUrl,
          authToken: 'token',
          onAuthTokenInvalid: (_) {
            authFailureCount++;
          },
        );
        await _failRequest(
          interceptor,
          RequestOptions(
            path: '/api/v1/auths/',
            extra: const {'suppressAuthFailureNotification': true},
          ),
          401,
        );
        expect(authFailureCount, 0);

        await _failRequest(
          interceptor,
          RequestOptions(path: '/api/v1/auths/'),
          401,
        );
        expect(authFailureCount, 1);
      },
    );

    test('a failure says whether a proxy or the server refused', () async {
      Future<List<AuthFailureKind>> failures(
        int statusCode, {
        Map<String, List<String>> headers = const {},
        Map<String, String> customHeaders = const {},
      }) async {
        final kinds = <AuthFailureKind>[];
        final interceptor = ApiAuthInterceptor(
          serverUrl: _serverUrl,
          authToken: 'token',
          customHeaders: customHeaders,
          onAuthTokenInvalid: kinds.add,
        );
        final requestHandler = _TestRequestInterceptorHandler();
        interceptor.onRequest(
          RequestOptions(path: '/api/v1/auths/'),
          requestHandler,
        );
        final dispatched = (await requestHandler.forwardedRequest)!;
        final handler = _TestErrorInterceptorHandler();
        interceptor.onError(
          DioException(
            requestOptions: dispatched,
            response: Response<dynamic>(
              requestOptions: dispatched,
              statusCode: statusCode,
              headers: Headers.fromMap(headers),
            ),
            type: DioExceptionType.badResponse,
          ),
          handler,
        );
        await handler.done;
        return kinds;
      }

      const json = {
        'content-type': ['application/json'],
      };
      const page = {
        'content-type': ['text/html; charset=utf-8'],
      };
      expect(await failures(401, headers: json), [
        AuthFailureKind.sessionRejected,
      ]);
      expect(await failures(403), [AuthFailureKind.sessionRejected]);
      expect(await failures(401, headers: page), [AuthFailureKind.proxyPage]);
      expect(await failures(403, headers: page), [AuthFailureKind.proxyPage]);
      expect(
        await failures(
          302,
          headers: const {
            'location': ['https://auth.example/login'],
          },
          customHeaders: const {'Cookie': 'proxy_session=abc'},
        ),
        [AuthFailureKind.proxySessionExpired],
      );
    });

    test('a refused browser sign-in never reports the session', () async {
      var authFailureCount = 0;
      final interceptor = ApiAuthInterceptor(
        serverUrl: _serverUrl,
        authToken: 'token',
        customHeaders: const {'Cookie': 'proxy_session=abc'},
        onAuthTokenInvalid: (_) => authFailureCount++,
      );

      await _failRequest(
        interceptor,
        RequestOptions(path: '/api/v1/auths/oauth/oidc/token/exchange'),
        403,
      );
      await _failRequest(
        interceptor,
        RequestOptions(path: '/oauth/oidc/login'),
        401,
      );

      expect(authFailureCount, 0);
    });

    test('403 on non-session endpoints does not notify auth failure', () async {
      var authFailureCount = 0;
      final interceptor = ApiAuthInterceptor(
        serverUrl: _serverUrl,
        authToken: 'token',
        onAuthTokenInvalid: (_) {
          authFailureCount++;
        },
      );
      Future<void> forbidden(String path) =>
          _failRequest(interceptor, RequestOptions(path: path), 403);

      await forbidden('/api/v1/audio/config');
      await forbidden('/api/v1/notes');
      expect(authFailureCount, 0);

      await forbidden('/api/v1/auths/');
      expect(authFailureCount, 1);
    });

    test('auth diagnostics never include path or query values', () async {
      const pathSecret = 'opaque-path-secret';
      const querySecret = 'query-secret';
      final logs = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) logs.add(message);
      };
      final interceptor = ApiAuthInterceptor(
        serverUrl: _serverUrl,
        authToken: 'token',
      );
      final requestHandler = _TestRequestInterceptorHandler();
      interceptor.onRequest(
        RequestOptions(path: '/api/v1/notes/$pathSecret?token=$querySecret'),
        requestHandler,
      );
      final dispatched = await requestHandler.forwardedRequest;
      final handler = _TestErrorInterceptorHandler();

      try {
        interceptor.onError(
          DioException(
            requestOptions: dispatched!,
            response: Response<dynamic>(
              requestOptions: dispatched,
              statusCode: 403,
            ),
            type: DioExceptionType.badResponse,
          ),
          handler,
        );
        await handler.done;
      } finally {
        debugPrint = previousDebugPrint;
      }

      final combined = logs.join('\n');
      expect(combined, contains('403 on non-essential endpoint'));
      expect(combined, isNot(contains(pathSecret)));
      expect(combined, isNot(contains(querySecret)));
    });
  });
}

/// Dispatches [options] through [interceptor] as Dio would, then fails the
/// dispatched request with [statusCode]. Going through onRequest matters: only
/// a request stamped for the current session may raise an auth failure.
Future<void> _failRequest(
  ApiAuthInterceptor interceptor,
  RequestOptions options,
  int statusCode,
) async {
  final requestHandler = _TestRequestInterceptorHandler();
  interceptor.onRequest(options, requestHandler);
  final dispatched = (await requestHandler.forwardedRequest)!;
  final handler = _TestErrorInterceptorHandler();
  interceptor.onError(
    DioException(
      requestOptions: dispatched,
      response: Response<dynamic>(
        requestOptions: dispatched,
        statusCode: statusCode,
      ),
      type: DioExceptionType.badResponse,
    ),
    handler,
  );
  await handler.done;
}

class _TestErrorInterceptorHandler extends ErrorInterceptorHandler {
  Future<void> get done async {
    try {
      await future;
    } catch (_) {
      // `handler.next(error)` completes with an error by design.
    }
  }
}

class _TestRequestInterceptorHandler extends RequestInterceptorHandler {
  Future<RequestOptions?> get forwardedRequest async {
    try {
      final state = await future;
      final data = state.data;
      return data is RequestOptions ? data : null;
    } catch (_) {
      return null;
    }
  }

  Future<DioException?> get rejectedError async {
    try {
      await future;
      return null;
    } catch (error) {
      final dynamic state = error;
      final data = state.data;
      if (data is DioException) {
        return data;
      }
      return null;
    }
  }
}
