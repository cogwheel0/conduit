import 'dart:convert';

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
    check(endedBy(404, detail: 'Not Found'))
        .equals(OpenWebUiSessionEndReason.unsupported);
    // A later try may be answered: nothing ends.
    check(endedBy(null)).isNull();
    check(endedBy(429, detail: 'Too many login attempts. Try again shortly.'))
        .isNull();
    check(endedBy(502)).isNull();
    // A sign-in proxy's page in front of the server is not its refusal.
    check(endedBy(401, contentType: 'text/html')).isNull();
    // Nor is one without the words Open WebUI gives with each of its own.
    for (final status in [401, 403, 404, 405]) {
      check(because: '$status', endedBy(status)).isNull();
    }
  });

  group('a refresh token\'s renewal', () {
    late FakeOpenWebUiSessions server;
    late ApiService api;
    late OpenWebUiSessionRenewer renewer;

    setUp(() {
      server = FakeOpenWebUiSessions()
        ..users['a@example.test'] = (id: 'user-a', password: 'invented-a');
      api = ApiService(
        serverConfig: const ServerConfig(
          id: 'a',
          name: 'A',
          url: 'https://a.example',
        ),
        workerManager: WorkerManager(),
      )..dio.httpClientAdapter = server;
      renewer = OpenWebUiSessionRenewer(
        OpenWebUiSessionRequests(
          SecureCredentialStorage(instance: InMemorySecureKeyValueStore()),
        ),
      );
    });

    Future<OpenWebUiNativeSession> opened() async {
      final signIn = await api.login('a@example.test', 'invented-a');
      final renewal = await openOpenWebUiNativeSession(
        api,
        signIn['token'] as String,
        name: 'Conduit on Mac',
      );
      return renewal!.session;
    }

    Future<void> lostAnswer(String accountId, OpenWebUiNativeSession s) async {
      server
        ..expireAccessTokens()
        ..dropNextRefreshAnswer = true;
      await check(
        renewer.renew(accountId: accountId, api: api, session: s),
      ).throws<Object>();
    }

    test('whose answer was lost is sent again with its request by whichever '
        'account holds its refresh token now, as after a merge of two '
        'accounts', () async {
      final session = await opened();
      await lostAnswer('a', session);

      await renewer.renew(accountId: 'merged', api: api, session: session);

      check(server.refreshes).length.equals(2);
      check(server.refreshes[1].requestId)
          .isNotNull()
          .equals(server.refreshes[0].requestId!);
      check(server.sessionLive(session.sessionId)).isTrue();
    });

    test('whose answer was lost keeps its request when an earlier refresh '
        'token of the account is done with meanwhile', () async {
      final earlier = await opened();
      final session = await opened();
      await lostAnswer('a', session);

      await renewer.saved('a', spent: earlier.refreshToken);
      await renewer.renew(accountId: 'a', api: api, session: session);

      check(server.refreshes[1].requestId)
          .isNotNull()
          .equals(server.refreshes[0].requestId!);
      check(server.sessionLive(session.sessionId)).isTrue();
    });

    test('not yet saved by its caller is what a second asker of its spent '
        'token gets, even once its request is cleared: never a second '
        'spend, which the server takes for a replay', () async {
      final session = await opened();
      server.expireAccessTokens();
      final first = await renewer.renew(
        accountId: 'a',
        api: api,
        session: session,
      );
      // The first caller saved it; its commit is not finished.
      await renewer.saved('a', spent: session.refreshToken);

      final second = await renewer.renew(
        accountId: 'a',
        api: api,
        session: session,
      );

      check(second.token).equals(first.token);
      check(server.refreshes).length.equals(1);
      check(server.sessionLive(session.sessionId)).isTrue();
    });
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

  test('two holds of one account overlapping: the later one let go after '
      'its wait ran out, a renewal still waits for the earlier one', () {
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
      renewer.holdRenewalsOf(['a']).then((release) => second = release);
      async.elapse(OpenWebUiSessionRenewer.holdWaitLimit);
      check(because: 'its wait for the first ran out', second).isNotNull();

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
      second!();
      async.elapse(const Duration(seconds: 1));
      check(server.requests).isEmpty();
      check(renewalSettled).isFalse();

      first!();
      async.elapse(const Duration(seconds: 1));
      check(renewalSettled).isTrue();
      check(server.requests).deepEquals([
        'POST /api/v1/auths/sessions/refresh',
      ]);
    });
  });

  test(
    'a request record goes once no saved sign-in holds its refresh '
    'token: the live sign-in\'s and an account\'s vaulted one stay',
    () async {
      final store = InMemorySecureKeyValueStore();
      String saved(String refresh) => jsonEncode({
        'serverId': 's',
        'username': 'a@example.test',
        'password': OpenWebUiNativeSession(
          refreshToken: refresh,
          sessionId: 'session-$refresh',
          userId: 'user-a',
        ).encode(),
        'authType': 'openwebui_session',
      });
      String record(String refresh) =>
          'openwebui_session_request_v2:${openWebUiSessionRequestKey(refresh)}';
      await store.write(key: 'user_credentials_v2', value: saved('live'));
      await store.write(
        key: 'user_credentials_server_v1:other',
        value: saved('vaulted'),
      );
      await store.write(
        key: 'user_credentials_server_v1:password',
        value: jsonEncode({'username': 'b@example.test', 'password': 'pw-b'}),
      );
      for (final refresh in ['live', 'vaulted', 'removed']) {
        await store.write(key: record(refresh), value: 'request-$refresh');
      }

      await SecureCredentialStorage(instance: store)
          .sweepOpenWebUiSessionRequests((password) {
            final session = OpenWebUiNativeSession.tryDecode(password);
            return session == null
                ? null
                : openWebUiSessionRequestKey(session.refreshToken);
          });

      final left = await store.readAll();
      check(
        left.keys.where((k) => k.startsWith('openwebui_session_request_v2:')),
      ).unorderedEquals([record('live'), record('vaulted')]);
      check(left).containsKey('user_credentials_server_v1:password');
    },
  );
}
