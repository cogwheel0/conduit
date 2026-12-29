import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_error_surface.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_errors.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_http_session.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_rest_session.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_json_guard.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

const _chunkSize = 64 * 1024;

/// A gateway answering every request with [status] and a body of [chunks]
/// 64 KiB chunks, counting the chunks it was asked for.
final class _ChunkedGateway implements HttpClientAdapter {
  _ChunkedGateway({
    this.status = 200,
    required this.chunks,
    this.text,
    this.chunkGap = Duration.zero,
    this.chunkSize = _chunkSize,
  });

  final int status;
  final int chunks;
  final String? text;
  final Duration chunkGap;
  final int chunkSize;
  int sent = 0;

  /// Whether the client cancelled the request.
  bool cancelled = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.path == '/api/status') {
      return ResponseBody.fromString(jsonEncode({'auth_required': false}), 200);
    }
    if (text != null) return ResponseBody.fromString(text!, status);
    unawaited(cancelFuture?.then((_) => cancelled = true));
    Stream<Uint8List> body() async* {
      // Like a socket, it stops sending once the request is cancelled.
      for (var i = 0; i < chunks && !cancelled; i++) {
        // As a network would: a chunk at a time, so a reader that stops
        // stops the rest.
        await Future<void>.delayed(chunkGap);
        sent++;
        yield Uint8List(chunkSize)..fillRange(0, chunkSize, 0x61);
      }
    }

    return ResponseBody(body(), status);
  }

  @override
  void close({bool force = false}) {}
}

/// A dashboard reached through its own sign-in, answering [reply].
final class _Bridge implements HermesDashboardBridge {
  _Bridge(this.reply);

  final String reply;

  @override
  Future<({int status, String body})> request(
    String method,
    Uri url, {
    String? body,
    bool urgent = false,
    bool Function()? beforeSend,
  }) async => (status: 200, body: reply);

  @override
  Future<void> reload() async {}

  @override
  Future<void> close() async {}
}

/// A dashboard that refuses every request, [until] it was loaded again so often.
final class _Refusing implements HermesDashboardBridge {
  _Refusing(this.status, this.body, {this.until});

  final int status;
  final String body;
  final int? until;
  int reloads = 0;

  @override
  Future<({int status, String body})> request(
    String method,
    Uri url, {
    String? body,
    bool urgent = false,
    bool Function()? beforeSend,
  }) async => until == reloads
      ? (status: 200, body: '{"sessions":[]}')
      : (status: status, body: this.body);

  @override
  Future<void> reload() async => reloads += 1;

  @override
  Future<void> close() async {}
}

/// What a gated Hermes says without a sign-in.
final class _Gated implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(jsonEncode({'auth_required': true}), 200);

  @override
  void close({bool force = false}) {}
}

/// A gateway on the native sign-in that refuses the first token, and renews
/// it. [onRequest] runs as each request reaches it.
final class _RenewingGateway implements HttpClientAdapter {
  _RenewingGateway(this.onRequest);

  final void Function(String path) onRequest;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    onRequest(path);
    final (status, body) = switch (path) {
      '/api/status' => (200, {'auth_required': true}),
      '/auth/native/refresh' => (
        200,
        {
          'access_token': 'second',
          'refresh_token': 'second-refresh',
          'expires_at': 4102444800,
        },
      ),
      _ => (401, {'detail': 'expired'}),
    };
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// The phone's hidden page, answering every request with a 401.
final class _RefusingPage implements HermesDashboardPage {
  _RefusingPage(this.root, this.onRequest);

  final Uri root;
  final void Function(String path) onRequest;

  @override
  Future<void> get loaded async {}

  @override
  Future<Uri?> currentUrl() async => root;

  @override
  Future<Object?> callAsyncJavaScript(
    String functionBody,
    Map<String, Object?> arguments,
  ) async {
    onRequest(Uri.parse(arguments['url']! as String).path);
    return {'status': 401, 'body': '{}'};
  }

  @override
  Future<Object?> evaluateJavaScript(String source) async => 'complete';

  @override
  Future<void> reload() async {}

  @override
  Future<void> dispose() async {}
}

HermesDesktopApiService _tokenService(_ChunkedGateway gateway) {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopAuthKind: HermesDesktopAuthKind.legacyToken,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    ),
    dio: Dio()..httpClientAdapter = gateway,
  );
  addTearDown(service.close);
  return service;
}

void main() {
  test('a dashboard answer of any status comes back whole', () async {
    final service = _tokenService(
      _ChunkedGateway(status: 404, chunks: 0, text: '{"detail":"Not Found"}'),
    );
    final response = await service.dashboardRequest('GET', '/api/x');
    check(response.status).equals(404);
    check(response.body).equals('{"detail":"Not Found"}');
  });

  test('a body past the limit is refused before it is all read', () async {
    // 16 MiB on offer, four times the limit.
    final gateway = _ChunkedGateway(
      chunks: 4 * kMaxHermesDesktopFrameBytes ~/ _chunkSize,
    );
    final service = _tokenService(gateway);
    await check(
      service.dashboardRequest('GET', '/api/x'),
    ).throws<HermesResponseTooLargeException>();
    // Stopped at the limit, not after holding the whole body, and the
    // download itself is cancelled rather than read to its end unseen.
    check(gateway.cancelled).isTrue();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    check(gateway.sent).isLessThan(gateway.chunks);
  });

  test('a body that trickles in is given up and its download cancelled', () {
    onFakeTime(() async {
      final gateway = _ChunkedGateway(
        chunks: 1 << 30,
        chunkGap: const Duration(seconds: 1),
        chunkSize: 1,
      );
      final service = _tokenService(gateway);
      await check(
        service.dashboardRequest('GET', '/api/x'),
      ).throws<DioException>();
      await pumpEventQueue();
      check(gateway.cancelled).isTrue();
    });
  });

  test('a body through the dashboard sign-in has the limit too', () async {
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
      ),
      dashboardBridgeFactory: ({required root, required accessHeaders}) =>
          _Bridge(jsonEncode('a' * kMaxHermesDesktopFrameCharacters)),
    );
    addTearDown(service.close);
    await check(
      service.dashboardRequest('GET', '/api/x'),
    ).throws<HermesResponseTooLargeException>();
  });

  // Hermes' own gate, which has tried to renew the session by then, a proxy in
  // front of it, and a refusal of this one request.
  final gate = jsonEncode({
    'error': 'session_expired',
    'detail': 'Unauthorized',
    'reason': 'no_session',
    'login_url': '/login?next=%2F',
  });
  for (final (what, status, body, reloads, signedOut) in [
    ('the gate of Hermes', 401, gate, 1, true),
    ('one that never saw a session', 401, gate.replaceAll('session_expired', 'unauthenticated'), 1, true),
    ('a proxy', 401, '<html>Sign in</html>', 2, false),
    ('a proxy that speaks JSON', 401, '{"error":"unauthorized"}', 2, false),
    ('another refusal', 403, '{"detail":"Not this page"}', 2, false),
  ]) {
    test('$what refuses with $status: ${signedOut ? '' : 'not '}signed out, '
        'after $reloads reloads', () async {
      final bridge = _Refusing(status, body);
      final service = HermesDesktopApiService(
        config: HermesConfig(
          enabled: true,
          name: 'Gate pier',
          baseUrl: 'https://hermes.example',
          mode: HermesBackendMode.desktopGateway,
          desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
        ),
        dio: Dio()..httpClientAdapter = _Gated(),
        dashboardBridgeFactory: ({required root, required accessHeaders}) =>
            bridge,
      );
      addTearDown(service.close);
      final Object error;
      try {
        await service.listSessions();
        fail('read');
      } on HermesDashboardSignInExpired catch (refused) {
        error = refused;
      }
      check(bridge.reloads).equals(reloads);
      check(hermesSignedOut(error)).equals(signedOut);
      final answer = hermesTurnError(
        error,
        AnswerSource('Hermes', name: 'Gate pier'),
      );
      final card = hermesApiErrorSurface(error);
      if (signedOut) {
        check(answer.failure?.code).equals(AnswerErrorCode.signedOut.name);
        check(answer.failure?.name).equals('Gate pier');
        check(card).isNotNull().has((it) => it.kind, 'kind')
            .equals(HermesErrorKind.gatewaySignIn);
      } else {
        check(answer.failure?.code)
            .not((it) => it.equals(AnswerErrorCode.signedOut.name));
        check(card).isNull();
      }
    });
  }

  test('a page that signs in by itself as it is loaded again goes on', () async {
    final bridge = _Refusing(401, gate, until: 1);
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
      ),
      dio: Dio()..httpClientAdapter = _Gated(),
      dashboardBridgeFactory: ({required root, required accessHeaders}) =>
          bridge,
    );
    addTearDown(service.close);
    check(await service.listSessions()).isEmpty();
    check(bridge.reloads).equals(1);
  });

  // A 401 renews the sign-in and sends the request again: each send asks.
  for (final transport in ['native sign-in', 'WebView page', 'cookies']) {
    test('over the $transport, a request is asked for before each send, and '
        'a retry can be withdrawn', () async {
      final sent = <String>[];
      var allowed = true;
      void onRequest(String path) {
        if (path != '/api/x') return;
        sent.add(path);
        allowed = false;
      }

      var baseUrl = 'https://hermes.example';
      if (transport == 'cookies') {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          onRequest(request.uri.path);
          request.response.statusCode = 401;
          await request.response.close();
        });
        baseUrl = 'http://127.0.0.1:${server.port}';
      }
      final native = transport == 'native sign-in';
      final service = HermesDesktopApiService(
        config: HermesConfig(
          enabled: true,
          baseUrl: baseUrl,
          mode: HermesBackendMode.desktopGateway,
          desktopAuthKind: native
              ? HermesDesktopAuthKind.nativePkce
              : HermesDesktopAuthKind.dashboardCookie,
          desktopCredentials: native
              ? HermesDesktopCredentials(
                  nativeTokens: HermesDesktopTokenSet(
                    accessToken: 'first',
                    refreshToken: 'first-refresh',
                    expiresAt: DateTime.utc(2100),
                  ),
                )
              : null,
        ),
        dio: native
            ? (Dio()..httpClientAdapter = _RenewingGateway(onRequest))
            : null,
        dashboardBridgeFactory: ({required root, required accessHeaders}) =>
            transport == 'cookies'
            ? HermesDashboardHttpSession(
                root: root,
                accessHeaders: accessHeaders,
                jar: HermesDashboardCookieJar(),
              )
            : HermesDashboardRestSession(
                root: root,
                accessHeaders: accessHeaders,
                openPage: (root, _) => _RefusingPage(root, onRequest),
              ),
      );
      addTearDown(service.close);

      Future<Object?> send() => service.dashboardRequest(
        'POST',
        '/api/x',
        body: const {'a': 1},
        beforeSend: () => allowed,
      );
      await check(send()).throws<HermesDashboardRequestWithdrawn>();
      check(sent).length.equals(1);
      // Withdrawn from the start, nothing goes out at all.
      await check(send()).throws<HermesDashboardRequestWithdrawn>();
      check(sent).length.equals(1);
    });
  }
}
