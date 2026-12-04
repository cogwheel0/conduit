import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_account_security.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// The account's API key and two-step management, as Open WebUI's
/// Settings › Account offers them and its server answers.
void main() {
  group('the API key is offered', () {
    bool offered({
      bool? enable,
      String role = 'user',
      Map<String, dynamic>? permissions,
    }) => openWebUiApiKeysOffered(
      enableApiKeys: enable,
      role: role,
      permissions: permissions,
    );

    test('to an admin unless the server turned API keys off', () {
      check(offered(role: 'admin')).isTrue();
      check(offered(enable: true, role: 'admin')).isTrue();
      check(offered(enable: false, role: 'admin')).isFalse();
    });

    test('to anyone else only with the API keys permission', () {
      const granted = {
        'features': {'api_keys': true},
      };
      const withheld = {
        'features': {'api_keys': false},
      };
      check(offered(permissions: granted)).isTrue();
      check(offered(enable: false, permissions: granted)).isFalse();
      check(offered(permissions: withheld)).isFalse();
      // Unlike most features, a permission not given is withheld.
      check(offered(permissions: const {'features': {}})).isFalse();
      check(offered()).isFalse();
    });
  });

  test('a change is made, refused or not known by one rule', () {
    for (final (status, outcome) in [
      (200, OpenWebUiChangeOutcome.made),
      (204, OpenWebUiChangeOutcome.made),
      (400, OpenWebUiChangeOutcome.refused),
      (403, OpenWebUiChangeOutcome.refused),
      (null, OpenWebUiChangeOutcome.unknown),
      (500, OpenWebUiChangeOutcome.unknown),
      (502, OpenWebUiChangeOutcome.unknown),
      (503, OpenWebUiChangeOutcome.unknown),
      (504, OpenWebUiChangeOutcome.unknown),
    ]) {
      check(because: '$status', openWebUiChangeOutcome(status)).equals(outcome);
    }
    // The session, not a permission, on a read or a change.
    for (final changes in [true, false]) {
      check(classifyOpenWebUiAccountSecurityError(401, changes: changes))
          .equals(OpenWebUiAccountSecurityFailure.sessionExpired);
    }
    check(classifyOpenWebUiAccountSecurityError(503, changes: false))
        .equals(OpenWebUiAccountSecurityFailure.failed);
  });

  group('over the server', () {
    late ApiService api;
    late _Server server;

    setUp(() {
      api = ApiService(
        serverConfig: const ServerConfig(
          id: 'demo',
          name: 'Demo',
          url: 'https://owui.example.test',
        ),
        workerManager: WorkerManager(),
      );
      server = _Server();
      api.dio.httpClientAdapter = server;
      api.updateAuthToken('session-token');
    });

    test(
      'an account with no key has none, and a refusal is told apart',
      () async {
        server.answer('GET', '/api/v1/auths/api_key', 404, {
          'detail': 'API key not found',
        });
        check(await api.getApiKey()).isNull();

        server.answer('GET', '/api/v1/auths/api_key', 403, {
          'detail': 'API key creation is not allowed',
        });
        await check(api.getApiKey()).throws<OpenWebUiAccountSecurityException>(
          (e) => e
              .has((e) => e.failure, 'failure')
              .equals(OpenWebUiAccountSecurityFailure.refused),
        );
      },
    );

    test('an answer without a key this app can read is a failure, not '
        '"no key"', () async {
      server.answer('GET', '/api/v1/auths/api_key', 200, '<html>proxy</html>');
      await check(api.getApiKey()).throws<OpenWebUiAccountSecurityException>(
        (e) => e
            .has((e) => e.failure, 'failure')
            .equals(OpenWebUiAccountSecurityFailure.failed),
      );
    });

    test('a key made whose answer was lost is not known to be made', () async {
      server.lose('POST', '/api/v1/auths/api_key');
      await check(api.createApiKey()).throws<OpenWebUiAccountSecurityException>(
        (e) => e
            .has((e) => e.failure, 'failure')
            .equals(OpenWebUiAccountSecurityFailure.outcomeUnknown),
      );
      // Asked once: never sent again by itself.
      check(server.asked).deepEquals(['POST /api/v1/auths/api_key']);
    });

    test('a change whose answer body cannot be used was still made', () async {
      server.answer('POST', '/api/v1/auths/mfa/recovery/codes', 200, 'x');
      check(await api.regenerateTwoStepRecoveryCodes('123456')).isEmpty();
      server.answer('POST', '/api/v1/auths/mfa/enroll/confirm', 200, {});
      check(await api.confirmTwoStepReplacement('c', '123456')).isEmpty();
      server.answer('POST', '/api/v1/auths/api_key', 200, 'x');
      await api.createApiKey();
    });

    test("a proxy's 502 after a two-step change is not known", () async {
      server.answer('POST', '/api/v1/auths/mfa/recovery/codes', 502, {});
      await check(api.regenerateTwoStepRecoveryCodes('123456'))
          .throws<OpenWebUiTwoStepException>(
            (e) => e
                .has((e) => e.failure, 'failure')
                .equals(OpenWebUiTwoStepFailure.outcomeUnknown),
          );
    });

    test('two-step status reads what Settings shows', () async {
      server.answer('GET', '/api/v1/auths/mfa/status', 200, {
        'enabled': true,
        'required': true,
        'recovery_codes_remaining': 7,
      });
      final status = await api.getTwoStepStatus();
      check(status.manageable).isTrue();
      check(status.recoveryCodesRemaining).equals(7);
    });

    test('a change from Settings asks for a recent sign-in when the server '
        'says so, the session itself ended included', () async {
      for (final (status, detail) in [
        (403, 'reauthentication_required'),
        (401, 'Session expired. Please sign in again.'),
      ]) {
        server.answer('POST', '/api/v1/auths/mfa/recovery/codes', status, {
          'detail': detail,
        });
        await check(api.regenerateTwoStepRecoveryCodes('123456'))
            .throws<OpenWebUiTwoStepException>(
              (e) => e
                  .has((e) => e.failure, 'failure')
                  .equals(OpenWebUiTwoStepFailure.reauthenticationRequired),
            );
      }
      server.answer('POST', '/api/v1/auths/mfa/recovery/codes', 401, {
        'detail': 'Invalid or already used code.',
      });
      await check(api.regenerateTwoStepRecoveryCodes('123456'))
          .throws<OpenWebUiTwoStepException>(
            (e) => e
                .has((e) => e.failure, 'failure')
                .equals(OpenWebUiTwoStepFailure.invalidCode),
          );
    });

    test('new recovery codes or a new authenticator whose answer was lost '
        'are not known to be made', () async {
      server.lose('POST', '/api/v1/auths/mfa/recovery/codes');
      await check(api.regenerateTwoStepRecoveryCodes('123456'))
          .throws<OpenWebUiTwoStepException>(
            (e) => e
                .has((e) => e.failure, 'failure')
                .equals(OpenWebUiTwoStepFailure.outcomeUnknown),
          );
      server.lose('POST', '/api/v1/auths/mfa/enroll/confirm');
      await check(api.confirmTwoStepReplacement('challenge', '123456'))
          .throws<OpenWebUiTwoStepException>(
            (e) => e
                .has((e) => e.failure, 'failure')
                .equals(OpenWebUiTwoStepFailure.outcomeUnknown),
          );
      // A replacement only starts: nothing is changed until confirmed.
      server.lose('POST', '/api/v1/auths/mfa/replace');
      await check(api.startTwoStepReplacement('123456'))
          .throws<OpenWebUiTwoStepException>(
            (e) => e
                .has((e) => e.failure, 'failure')
                .equals(OpenWebUiTwoStepFailure.failed),
          );
    });
  });
}

/// Open WebUI's answers by method and path; a path set to [lose] fails as a
/// request whose answer never came back.
final class _Server implements HttpClientAdapter {
  final _answers = <String, (int, Object)>{};
  final _lost = <String>{};
  final asked = <String>[];

  void answer(String method, String path, int status, Object body) {
    _lost.remove('$method $path');
    _answers['$method $path'] = (status, body);
  }

  void lose(String method, String path) => _lost.add('$method $path');

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    final key = '${options.method} ${options.uri.path}';
    asked.add(key);
    if (_lost.contains(key)) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'connection closed before the answer',
      );
    }
    final (status, body) = _answers[key] ?? (404, {'detail': 'Not Found'});
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
