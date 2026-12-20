import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:fake_async/fake_async.dart';
import 'package:conduit_core/auth/openwebui_native_session.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';

void main() {
  test('the session is listed under the kind of device, never its own name',
      () {
    check(openWebUiSessionNameFor('ios')).equals('Conduit on iPhone');
    check(openWebUiSessionNameFor('ios', tablet: true))
        .equals('Conduit on iPad');
    check(openWebUiSessionNameFor('android')).equals('Conduit on Android');
    check(openWebUiSessionNameFor('android', tablet: true))
        .equals('Conduit on Android');
    check(openWebUiSessionNameFor('macos')).equals('Conduit on Mac');
  });

  test('a session route\'s refusal ends the session only when the server '
      'said so', () {
    OpenWebUiSessionEndReason? endedBy(
      int? status, {
      Object? detail,
      String contentType = 'application/json',
    }) {
      final options = RequestOptions(path: '/api/v1/auths/sessions/refresh');
      return openWebUiSessionEndedBy(
        DioException(
          requestOptions: options,
          response: status == null
              ? null
              : Response(
                  requestOptions: options,
                  statusCode: status,
                  data: detail == null ? null : {'detail': detail},
                  headers: Headers.fromMap({
                    Headers.contentTypeHeader: [contentType],
                  }),
                ),
        ),
      )?.reason;
    }

    check(endedBy(401, detail: 'Session expired or revoked.'))
        .equals(OpenWebUiSessionEndReason.ended);
    check(endedBy(401, detail: 'Invalid refresh token. Sign in again.'))
        .equals(OpenWebUiSessionEndReason.ended);
    check(endedBy(403, detail: 'Bearer sessions are disabled.'))
        .equals(OpenWebUiSessionEndReason.disabled);
    check(endedBy(403, detail: 'Use the browser session endpoints.'))
        .equals(OpenWebUiSessionEndReason.takenForBrowser);
    check(endedBy(404)).equals(OpenWebUiSessionEndReason.unsupported);
    // A later try may be answered: nothing ends.
    check(endedBy(null)).isNull();
    check(endedBy(429, detail: 'Too many login attempts. Try again shortly.'))
        .isNull();
    check(endedBy(502)).isNull();
    // A sign-in proxy's page in front of the server is not its refusal.
    check(endedBy(401, contentType: 'text/html')).isNull();
  });

  test('a renewal asked for while a hold waits is not what a later hold '
      'waits for: the later hold is taken as the first is let go, and the '
      'renewal runs after both', () {
    fakeAsync((async) {
      final server = FakeOpenWebUiSessions();
      final api = ApiService(
        serverConfig: const ServerConfig(
          id: 'a',
          name: 'A',
          url: 'https://a.example',
        ),
        workerManager: WorkerManager(),
      )..dio.httpClientAdapter = server;
      final renewer = OpenWebUiSessionRenewer(
        OpenWebUiSessionRequests(
          SecureCredentialStorage(instance: InMemorySecureKeyValueStore()),
        ),
      );
      void Function()? first;
      void Function()? second;
      var renewalSettled = false;
      renewer.holdRenewalsOf(['a']).then((release) => first = release);
      async.flushMicrotasks();
      // A refusal asks for a renewal while the first hold is taken.
      renewer
          .renew(
            accountId: 'a',
            api: api,
            session: const OpenWebUiNativeSession(
              refreshToken: 'refresh-a',
              sessionId: 'session-a',
              userId: 'user-a',
            ),
          )
          .then((_) {}, onError: (Object _) {})
          .whenComplete(() => renewalSettled = true);
      renewer.holdRenewalsOf(['a']).then((release) => second = release);
      async.flushMicrotasks();
      check(second).isNull();

      first!();
      async.flushMicrotasks();
      check(because: 'the later hold waits for nothing else', second)
          .isNotNull();
      check(renewalSettled).isFalse();

      second!();
      async.elapse(const Duration(seconds: 1));
      check(renewalSettled).isTrue();
      check(server.requests).deepEquals([
        'POST /api/v1/auths/sessions/refresh',
      ]);
    });
  });
}
