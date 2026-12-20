import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_account_security.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/auth/openwebui_user_variables.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// The account's API key, as Open WebUI's Settings › Account offers it and
/// its server answers.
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
    // Every answered request leaves a mark in the process-wide traffic
    // signals.
    tearDown(ConnectivityService.debugResetTrafficSignals);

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

    test('two-step status: read, refused for a session that cannot manage '
        'it, the session itself, or not read', () async {
      server.answer('GET', '/api/v1/auths/mfa/status', 200, {
        'enabled': true,
        'required': true,
        'recovery_codes_remaining': 7,
      });
      final status = await api.getTwoStepStatus();
      check(status.enabled).isTrue();
      check(status.required).isTrue();
      check(status.recoveryCodesRemaining).equals(7);
      for (final (code, body, failure) in [
        (
          403,
          {'detail': 'A human session is required.'},
          OpenWebUiAccountSecurityFailure.refused,
        ),
        (401, {'detail': 'x'}, OpenWebUiAccountSecurityFailure.sessionExpired),
        (503, {'detail': 'x'}, OpenWebUiAccountSecurityFailure.failed),
        (200, '<html>proxy</html>', OpenWebUiAccountSecurityFailure.failed),
      ]) {
        server.answer('GET', '/api/v1/auths/mfa/status', code, body);
        await check(
          because: '$code',
          api.getTwoStepStatus(),
        ).throws<OpenWebUiAccountSecurityException>(
          (e) => e.has((e) => e.failure, 'failure').equals(failure),
        );
      }
    });

    test(
      'new recovery codes: made (with a body this app cannot read too), '
      'or refused, the session ended, or not known, as the server answers',
      () async {
        const path = '/api/v1/auths/mfa/recovery/codes';
        server.answer('POST', path, 200, {
          'recovery_codes': ['demo-aaaa-1111', 'demo-bbbb-2222'],
        });
        check(await api.regenerateTwoStepRecoveryCodes('123456'))
            .deepEquals(['demo-aaaa-1111', 'demo-bbbb-2222']);
        server.answer('POST', path, 200, '<html>proxy</html>');
        check(await api.regenerateTwoStepRecoveryCodes('123456')).isEmpty();
        // Not JSON at all, under a JSON content type: answered, so made.
        server.answerRaw('POST', path, 200, '{"recovery_codes": ');
        check(await api.regenerateTwoStepRecoveryCodes('123456')).isEmpty();
        // Codes that are not all non-empty strings: none shown, never one
        // that could not sign in.
        for (final codes in <List<Object?>>[
          [null],
          [12345678],
          [''],
          ['demo-aaaa-1111', null, 'demo-bbbb-2222'],
        ]) {
          server.answer('POST', path, 200, {'recovery_codes': codes});
          check(
            because: '$codes',
            await api.regenerateTwoStepRecoveryCodes('123456'),
          ).isEmpty();
        }
        for (final (code, body, failure) in [
          (
            401,
            {'detail': 'Invalid or already used code.'},
            OpenWebUiTwoStepChangeFailure.invalidCode,
          ),
          (
            401,
            {'detail': 'Session expired. Please sign in again.'},
            OpenWebUiTwoStepChangeFailure.sessionExpired,
          ),
          (
            403,
            {'detail': 'reauthentication_required'},
            OpenWebUiTwoStepChangeFailure.signInFirst,
          ),
          (
            403,
            {'detail': 'A human session is required.'},
            OpenWebUiTwoStepChangeFailure.refused,
          ),
          (
            409,
            {'detail': 'Authentication is busy. Please try again.'},
            OpenWebUiTwoStepChangeFailure.refused,
          ),
          (
            429,
            {'detail': 'Too many attempts. Please try again later.'},
            OpenWebUiTwoStepChangeFailure.tooManyAttempts,
          ),
          (
            502,
            '<html>bad gateway</html>',
            OpenWebUiTwoStepChangeFailure.outcomeUnknown,
          ),
        ]) {
          server.answer('POST', path, code, body);
          await check(
            because: '$code $body',
            api.regenerateTwoStepRecoveryCodes('123456'),
          ).throws<OpenWebUiTwoStepChangeException>(
            (e) => e.has((e) => e.failure, 'failure').equals(failure),
          );
        }
        server.asked.clear();
        server.lose('POST', path);
        await check(api.regenerateTwoStepRecoveryCodes('123456'))
            .throws<OpenWebUiTwoStepChangeException>(
              (e) => e
                  .has((e) => e.failure, 'failure')
                  .equals(OpenWebUiTwoStepChangeFailure.outcomeUnknown),
            );
        // Asked once: never sent again by itself.
        check(server.asked).deepEquals(['POST $path']);
      },
    );

    test(
      'replacing the authenticator: a start gives the new step; a confirm '
      'gives the codes, and an expired step is told apart from the session',
      () async {
        const start = '/api/v1/auths/mfa/replace';
        const confirm = '/api/v1/auths/mfa/enroll/confirm';
        server.answer('POST', start, 200, {
          'challenge_token': 'demo-step',
          'next_step': 'enroll',
          'expires_in': 300,
        });
        final step = await api.startTwoStepReplacement('123456');
        check(step.kind).equals(OpenWebUiTwoStepKind.enroll);
        check(step.challengeToken).equals('demo-step');
        // No enrol step to go on with: not known whether one was made.
        for (final body in <Object>[
          '<html>proxy</html>',
          {'next_step': 'verify', 'challenge_token': 'demo-step'},
          {'next_step': 'enroll'},
        ]) {
          server.answer('POST', start, 200, body);
          await check(
            because: '$body',
            api.startTwoStepReplacement('123456'),
          ).throws<OpenWebUiTwoStepChangeException>(
            (e) => e
                .has((e) => e.failure, 'failure')
                .equals(OpenWebUiTwoStepChangeFailure.outcomeUnknown),
          );
        }
        server.answer('POST', start, 403, {
          'detail': 'reauthentication_required',
        });
        await check(api.startTwoStepReplacement('123456'))
            .throws<OpenWebUiTwoStepChangeException>(
              (e) => e
                  .has((e) => e.failure, 'failure')
                  .equals(OpenWebUiTwoStepChangeFailure.signInFirst),
            );

        server.answer('POST', confirm, 200, {
          'recovery_codes': ['demo-cccc-3333'],
        });
        check(await api.confirmTwoStepReplacement('demo-step', '654321'))
            .deepEquals(['demo-cccc-3333']);
        server.answer('POST', confirm, 200, '<html>proxy</html>');
        check(await api.confirmTwoStepReplacement('demo-step', '654321'))
            .isEmpty();
        for (final (body, failure) in [
          (
            {'detail': 'This authentication step expired. Please start again.'},
            OpenWebUiTwoStepChangeFailure.expired,
          ),
          (
            {'detail': 'Invalid code. Check your authenticator and try again.'},
            OpenWebUiTwoStepChangeFailure.invalidCode,
          ),
          (
            {'detail': 'Session expired. Please sign in again.'},
            OpenWebUiTwoStepChangeFailure.sessionExpired,
          ),
        ]) {
          server.answer('POST', confirm, 401, body);
          await check(
            because: '$body',
            api.confirmTwoStepReplacement('demo-step', '654321'),
          ).throws<OpenWebUiTwoStepChangeException>(
            (e) => e.has((e) => e.failure, 'failure').equals(failure),
          );
        }
        server.asked.clear();
        server.lose('POST', confirm);
        await check(api.confirmTwoStepReplacement('demo-step', '654321'))
            .throws<OpenWebUiTwoStepChangeException>(
              (e) => e
                  .has((e) => e.failure, 'failure')
                  .equals(OpenWebUiTwoStepChangeFailure.outcomeUnknown),
            );
        check(server.asked).deepEquals(['POST $confirm']);
      },
    );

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

    test('a key made is handed over from its own answer; a change whose '
        'answer body cannot be used was still made, with no key', () async {
      server.answer('POST', '/api/v1/auths/api_key', 200, {
        'api_key': 'sk-demo-made',
      });
      check(await api.createApiKey()).equals('sk-demo-made');
      for (final body in <Object>[
        'x',
        <String, Object?>{},
        {'api_key': ''},
      ]) {
        server.answer('POST', '/api/v1/auths/api_key', 200, body);
        check(await api.createApiKey()).isNull();
      }
      server.answer('DELETE', '/api/v1/auths/api_key', 200, '<html></html>');
      await api.deleteApiKey();
      // Not JSON at all, under a JSON content type.
      server.answerRaw('POST', '/api/v1/auths/api_key', 200, '{"api_key": ');
      check(await api.createApiKey()).isNull();
      server.answerRaw('DELETE', '/api/v1/auths/api_key', 200, '<html>');
      await api.deleteApiKey();
    });

    test('a key refused for a sign-in older than the server allows says '
        'so, and any other refusal stays a refusal', () async {
      // Open WebUI 0.14.2 and later (`require_recent_auth`).
      server.answer('POST', '/api/v1/auths/api_key', 403, {
        'detail': 'reauthentication_required',
      });
      await check(api.createApiKey()).throws<OpenWebUiAccountSecurityException>(
        (e) => e
            .has((e) => e.failure, 'failure')
            .equals(OpenWebUiAccountSecurityFailure.signInTooOld),
      );
      server.answerRaw(
        'POST',
        '/api/v1/auths/api_key',
        403,
        '{"detail": "reauthentication_required"}',
      );
      await check(api.createApiKey()).throws<OpenWebUiAccountSecurityException>(
        (e) => e
            .has((e) => e.failure, 'failure')
            .equals(OpenWebUiAccountSecurityFailure.signInTooOld),
      );
      server.answer('POST', '/api/v1/auths/api_key', 403, {
        'detail': 'Access prohibited',
      });
      await check(api.createApiKey()).throws<OpenWebUiAccountSecurityException>(
        (e) => e
            .has((e) => e.failure, 'failure')
            .equals(OpenWebUiAccountSecurityFailure.refused),
      );
    });

    test("a proxy's 502, 503 or 504 after a key change is not known", () async {
      for (final status in [502, 503, 504]) {
        server.answer('POST', '/api/v1/auths/api_key', status, {});
        await check(api.createApiKey())
            .throws<OpenWebUiAccountSecurityException>(
              (e) => e
                  .has((e) => e.failure, 'failure')
                  .equals(OpenWebUiAccountSecurityFailure.outcomeUnknown),
            );
        server.answer('DELETE', '/api/v1/auths/api_key', status, {});
        await check(api.deleteApiKey())
            .throws<OpenWebUiAccountSecurityException>(
              (e) => e
                  .has((e) => e.failure, 'failure')
                  .equals(OpenWebUiAccountSecurityFailure.outcomeUnknown),
            );
      }
    });

    const variablesPath = '/api/v1/users/user/variables';
    const updatePath = '/api/v1/users/user/variables/update';

    void failsAs(
      Subject<OpenWebUiAccountSecurityException> e,
      OpenWebUiAccountSecurityFailure failure,
    ) => e.has((e) => e.failure, 'failure').equals(failure);

    test("user variables come in the server's order, and an answer without "
        'them is a failed read, never "none"', () async {
      server.answer('GET', variablesPath, 200, {
        'variables': {'zeta': 'last letter', 'alpha': 'first\nletter'},
      });
      check(await api.getUserVariables()).deepEquals(const [
        OpenWebUiUserVariable('zeta', 'last letter'),
        OpenWebUiUserVariable('alpha', 'first\nletter'),
      ]);

      // An entry that is not text fails the whole read: the next save
      // replaces the set, and would erase what was never shown.
      for (final body in <Object>[
        '<html>proxy</html>',
        {},
        true,
        {
          'variables': {'shown': 'text', 'hidden': null},
        },
        {
          'variables': {'shown': 'text', 'hidden': 7},
        },
        {
          'variables': {
            'shown': 'text',
            'hidden': ['a'],
          },
        },
      ]) {
        server.answer('GET', variablesPath, 200, body);
        await check(api.getUserVariables())
            .throws<OpenWebUiAccountSecurityException>(
              (e) => failsAs(e, OpenWebUiAccountSecurityFailure.failed),
            );
      }
    });

    test('user variables saved are made, refused or not known by the one '
        'rule, and sent once', () async {
      const variables = {'team_name': 'Lighthouse'};
      server.answerRaw('POST', updatePath, 200, '<html>');
      await api.updateUserVariables(variables);
      check(server.sent['POST $updatePath'])
          .isA<Map<Object?, Object?>>()
          .deepEquals(const {'variables': variables});

      server.answer('POST', updatePath, 400, {'detail': 'x'});
      await check(api.updateUserVariables(variables))
          .throws<OpenWebUiAccountSecurityException>(
            (e) => failsAs(e, OpenWebUiAccountSecurityFailure.refused),
          );
      for (final status in [500, 502, 503, 504]) {
        server.answer('POST', updatePath, status, {});
        await check(api.updateUserVariables(variables))
            .throws<OpenWebUiAccountSecurityException>(
              (e) => failsAs(e, OpenWebUiAccountSecurityFailure.outcomeUnknown),
            );
      }
      server.asked.clear();
      server.lose('POST', updatePath);
      await check(api.updateUserVariables(variables))
          .throws<OpenWebUiAccountSecurityException>(
            (e) => failsAs(e, OpenWebUiAccountSecurityFailure.outcomeUnknown),
          );
      check(server.asked).deepEquals(['POST $updatePath']);
    });

    test('the time zone is sent by name, once, and a failure is only '
        'logged', () async {
      const path = '/api/v1/auths/update/timezone';
      server.answer('POST', path, 200, {'status': true});
      await api.updateTimezone('Pacific/Auckland');
      check(server.sent['POST $path'])
          .isA<Map<Object?, Object?>>()
          .deepEquals({'timezone': 'Pacific/Auckland'});

      server.asked.clear();
      server.lose('POST', path);
      await api.updateTimezone('Pacific/Auckland');
      server.answer('POST', path, 500, {});
      await api.updateTimezone('Pacific/Auckland');
      check(server.asked).deepEquals(['POST $path', 'POST $path']);
    });
  });

  group('user variables are checked as the web checks them', () {
    OpenWebUiUserVariablesProblem? problem(List<(String, String)> rows) {
      try {
        openWebUiUserVariablesPayload([
          for (final (name, value) in rows) OpenWebUiUserVariable(name, value),
        ]);
        return null;
      } on OpenWebUiUserVariablesProblem catch (e) {
        return e;
      }
    }

    void fails(
      List<(String, String)> rows,
      OpenWebUiUserVariablesProblemKind kind,
      int? row,
    ) {
      check(because: '$rows', problem(rows)).isNotNull()
        ..has((p) => p.kind, 'kind').equals(kind)
        ..has((p) => p.row, 'row').equals(row);
    }

    test('names trimmed, empty rows left out, the order kept', () {
      check(
        openWebUiUserVariablesPayload(const [
          OpenWebUiUserVariable(' team_name ', 'Lighthouse'),
          OpenWebUiUserVariable('', ''),
          OpenWebUiUserVariable('city2', ''),
          OpenWebUiUserVariable('a', ' spaced value '),
        ]).entries.map((e) => (e.key, e.value)),
      ).deepEquals([
        ('team_name', 'Lighthouse'),
        ('city2', ''),
        ('a', ' spaced value '),
      ]);
    });

    test('the first row at fault is named', () {
      const name = OpenWebUiUserVariablesProblemKind.name;
      fails([('ok', '1'), ('Team', '2')], name, 1);
      fails([('2fa', 'x')], name, 0);
      fails([('team-name', 'x')], name, 0);
      fails([('', 'a value without a name')], name, 0);
      fails([('', ' ')], name, 0);
      fails(
        [('team', '1'), ('city', '2'), (' team', '3')],
        OpenWebUiUserVariablesProblemKind.duplicate,
        2,
      );
    });

    test('a value of at most 20,000 characters, CRLF counted as one', () {
      final longest = 'é' * openWebUiUserVariableMaxValueLength;
      check(problem([('a', longest)])).isNull();
      check(problem([('a', '${'x' * 19999}\r\n')])).isNull();
      fails(
        [('ok', ''), ('a', '${longest}x')],
        OpenWebUiUserVariablesProblemKind.tooLong,
        1,
      );
    });

    test("at most 100,000 characters together, as the server's JSON", () {
      // Python's json.dumps: {"v0": "x…", "v1": "x…"}.
      List<(String, String)> filling(int last) => [
        for (var i = 0; i < 4; i++) ('v$i', 'x' * 20000),
        ('v4', 'x' * last),
      ];
      // Braces; per row "vN" (4), ": " (2) and the value's quotes (2);
      // ", " (2) between rows.
      const overhead = 2 + 5 * 8 + 4 * 2;
      const fits = 100000 - overhead - 4 * 20000;
      check(problem(filling(fits))).isNull();
      fails(
        filling(fits + 1),
        OpenWebUiUserVariablesProblemKind.tooLarge,
        null,
      );
      // A newline goes as two characters, `\n`.
      fails(
        [...filling(0).take(4), ('v4', '${'x' * (fits - 1)}\n')],
        OpenWebUiUserVariablesProblemKind.tooLarge,
        null,
      );
    });

    test('the line separators orjson escapes count as six characters', () {
      // Open WebUI measures with orjson by default (`ENABLE_ORJSON`):
      // compact, with U+2028, U+2029 and U+0085 written as `\u2028`.
      // {"a":"…"} is 8 characters around the value.
      check(problem([('a', '\u2028' * 16000)])).isNull();
      fails(
        [('a', '\u2028' * 17000)],
        OpenWebUiUserVariablesProblemKind.tooLarge,
        null,
      );
      fails(
        [('a', '\u0085' * 8000), ('b', '\u2029' * 9000)],
        OpenWebUiUserVariablesProblemKind.tooLarge,
        null,
      );
      // Other characters beyond ASCII go as they are: one each.
      List<(String, String)> filling(String c) => [
        for (var i = 0; i < 4; i++) ('v$i', c * 20000),
        ('v4', c * 19950),
      ];
      check(problem(filling('é'))).isNull();
    });

    test('rows that save the set already saved change nothing', () {
      List<OpenWebUiUserVariable> vars(List<(String, String)> rows) => [
        for (final (n, v) in rows) OpenWebUiUserVariable(n, v),
      ];
      final saved = vars([('team', 'one'), ('city', 'Oslo')]);
      check(
        openWebUiUserVariablesUnchanged(
          vars([(' team ', 'one'), ('', ''), ('city', 'Oslo')]),
          saved,
        ),
      ).isTrue();
      for (final rows in [
        [('team', 'two'), ('city', 'Oslo')],
        [('city', 'Oslo'), ('team', 'one')],
        [('team', 'one')],
        [('team', 'one'), ('city', 'Oslo'), ('zone', '')],
      ]) {
        check(
          because: '$rows',
          openWebUiUserVariablesUnchanged(vars(rows), saved),
        ).isFalse();
      }
      // The server keeps CRLF as LF: a value equal once that is done is
      // unchanged; a real difference is still a change.
      final lf = vars([('note', 'one\ntwo')]);
      check(openWebUiUserVariablesUnchanged(vars([('note', 'one\r\ntwo')]), lf))
          .isTrue();
      check(
        openWebUiUserVariablesUnchanged(vars([('note', 'one\r\nthree')]), lf),
      ).isFalse();
      // A value without a name is still a row at fault, named.
      check(
        () => openWebUiUserVariablesUnchanged(
          vars([('team', 'one'), ('', 'a value')]),
          saved,
        ),
      ).throws<OpenWebUiUserVariablesProblem>();
    });

    test('a problem says nothing of the values', () {
      const secret = 'demo-secret-4f1a';
      check('${problem([('Bad', secret)])}').not((it) => it.contains(secret));
      check('${const OpenWebUiUserVariable('a', secret)}')
          .not((it) => it.contains(secret));
    });
  });
}

/// Open WebUI's answers by method and path; a path set to [lose] fails as a
/// request whose answer never came back.
final class _Server implements HttpClientAdapter {
  final _answers = <String, (int, Object)>{};
  final _lost = <String>{};
  final asked = <String>[];

  /// Each request's body, decoded, by method and path.
  final sent = <String, Object?>{};

  void answer(String method, String path, int status, Object body) {
    _lost.remove('$method $path');
    _answers['$method $path'] = (status, body);
  }

  /// An answer whose body is sent as written, not encoded as JSON.
  void answerRaw(String method, String path, int status, String body) =>
      answer(method, path, status, _Raw(body));

  void lose(String method, String path) => _lost.add('$method $path');

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    final key = '${options.method} ${options.uri.path}';
    asked.add(key);
    if (requestStream != null) {
      final bytes = await requestStream.expand((chunk) => chunk).toList();
      sent[key] = jsonDecode(utf8.decode(bytes));
    }
    if (_lost.contains(key)) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'connection closed before the answer',
      );
    }
    final (status, body) = _answers[key] ?? (404, {'detail': 'Not Found'});
    return ResponseBody.fromString(
      body is _Raw ? body.text : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// A body sent as written.
final class _Raw {
  const _Raw(this.text);

  final String text;
}
