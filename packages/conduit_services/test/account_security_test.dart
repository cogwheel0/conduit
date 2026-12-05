@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_about_info.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

// Synthetic values, recognisable in any record that leaks them.
const _key = 'demo-key-0f9e8d7c6b5a';
const _secret = 'demo-variable-7c2e19ab';

const _mine = AccountChangeRef(accountId: 'account-robin');

const _mfaStatus = '/api/v1/auths/mfa/status';
const _twoStep = {
  'enabled': true,
  'required': true,
  'recovery_codes_remaining': 7,
};

const _server = ServerConfig(
  id: 'account-robin',
  name: 'Harbour',
  url: 'https://owui.example.test',
);

/// `profile.security`, `profile.apiKey.*` and `profile.variables*` over a
/// real client and a fake Open WebUI: what the window is told, for which
/// account, and that no secret reaches a log.
void main() {
  late _Owui owui;
  late ApiService api;
  late Object epoch;
  late User user;
  late Map<String, dynamic> permissions;

  /// While set, the read of the permissions fails with it.
  Object? permissionsError;
  late ServerAboutInfo about;
  late ProviderContainer container;
  late ProfileService profile;
  late _Records records;

  setUp(() async {
    records = _Records();
    DebugLogger.sink = records;
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    // Every answered request leaves a mark in the process-wide traffic
    // signals.
    addTearDown(ConnectivityService.debugResetTrafficSignals);
    owui = _Owui();
    api = ApiService(serverConfig: _server, workerManager: WorkerManager());
    api.dio.httpClientAdapter = owui;
    api.updateAuthToken('session-token');
    epoch = Object();
    user = const User(
      id: 'u1',
      username: 'robin',
      email: 'robin@example.test',
      role: 'user',
    );
    permissions = const {
      'features': {'api_keys': true},
    };
    permissionsError = null;
    about = const ServerAboutInfo(name: 'Open WebUI', version: '0.13.5');
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        currentUserProvider2.overrideWith((ref) => user),
        userPermissionsProvider.overrideWith((ref) async {
          final error = permissionsError;
          if (error != null) throw error;
          return permissions;
        }),
        serverAboutInfoProvider.overrideWith((ref) async => about),
      ],
    );
    addTearDown(container.dispose);
    profile = ProfileService(container);
  });

  /// Another account signs in on this computer.
  void switchAccount() {
    epoch = Object();
    user = const User(
      id: 'u2',
      username: 'blake',
      email: 'blake@example.test',
      role: 'user',
    );
    container
      ..invalidate(openWebUiAuthSessionEpochProvider)
      ..invalidate(currentUserProvider2);
  }

  Future<void> refused(Future<Object?> call, String code, [String? reason]) =>
      check(call).throws<RpcError>((e) {
        e.has((e) => e.code, 'code').equals(code);
        if (reason != null) {
          e.has((e) => e.args['reason'], 'reason').equals(reason);
        }
      });

  test('the API key is offered, and its calls answered, by one rule', () async {
    owui.answer('GET', '/api/v1/auths/api_key', 200, {'api_key': _key});
    final security = await profile.security();
    check(security.apiKeyOffered).isTrue();
    check(security.hasApiKey).isTrue();
    check((await profile.apiKey()).key).equals(_key);

    // The permission withdrawn: not offered, and refused before the server
    // is asked.
    permissions = const {
      'features': {'api_keys': false},
    };
    container.invalidate(userPermissionsProvider);
    owui.asked.clear();
    check((await profile.security()).apiKeyOffered).isFalse();
    await refused(profile.apiKey(), ConduitErrorCodes.unsupported);
    await refused(profile.createApiKey(_mine), ConduitErrorCodes.unsupported);
    check(owui.asked.where((r) => r.contains('/api_key'))).isEmpty();

    // The permissions could not be read: a failed read, with nothing asked
    // about the key, never "not offered". The next read asks for them again.
    permissions = const {
      'features': {'api_keys': true},
    };
    permissionsError = DioException(
      requestOptions: RequestOptions(path: '/api/v1/users/permissions'),
      type: DioExceptionType.connectionError,
    );
    container.invalidate(userPermissionsProvider);
    await refused(profile.security(), ConduitErrorCodes.serverError);
    await refused(profile.createApiKey(_mine), ConduitErrorCodes.serverError);
    check(owui.asked.where((r) => r.contains('/api_key'))).isEmpty();
    permissionsError = null;
    check((await profile.security()).apiKeyOffered).isTrue();
  });

  test('a key or two-step status read under one account is never handed to '
      'the next', () async {
    final held = owui.hold('GET', '/api/v1/auths/api_key', 200, {
      'api_key': _key,
    });
    final reading = profile.apiKey();
    await held.arrived;
    switchAccount();
    held.release();
    await refused(reading, ConduitErrorCodes.sessionExpired);

    for (final status in [200, 503]) {
      final heldStatus = owui.hold('GET', _mfaStatus, status, _twoStep);
      final securing = profile.security();
      await heldStatus.arrived;
      switchAccount();
      heldStatus.release();
      await refused(securing, ConduitErrorCodes.sessionExpired);
    }
  });

  test('two-step status: read as the server says; none for a session that '
      'cannot manage it; an ended session is the session; any other failure '
      'is told beside the key, which is still read', () async {
    owui.answer('GET', '/api/v1/auths/api_key', 200, {'api_key': _key});
    owui.answer('GET', _mfaStatus, 200, _twoStep);
    final read = (await profile.security()).twoStep;
    check(read).isNotNull()
      ..has((it) => it.enabled, 'enabled').isTrue()
      ..has((it) => it.required, 'required').isTrue()
      ..has((it) => it.recoveryCodesRemaining, 'codes').equals(7);

    // Signed in with an API key: Open WebUI asks for a human session.
    owui.answer('GET', _mfaStatus, 403, {
      'detail': 'A human session is required.',
    });
    final keyed = await profile.security();
    check(keyed.twoStep).isNull();
    check(keyed.twoStepUnread).isFalse();

    for (final status in [500, 503]) {
      owui.answer('GET', _mfaStatus, status, {'detail': 'x'});
      final failed = await profile.security();
      check(failed.twoStep).isNull();
      check(failed.twoStepUnread).isTrue();
      check(failed.hasApiKey).isTrue();
    }

    // A server older than two-step verification answers its route with the
    // web app's page: no row, and the status is not asked for. Its first
    // release reads it.
    owui.answer('GET', _mfaStatus, 200, '<html>Open WebUI</html>');
    for (final (version, asked) in [('0.11.4', false), ('0.12.0', true)]) {
      about = ServerAboutInfo(name: 'Open WebUI', version: version);
      container.invalidate(serverAboutInfoProvider);
      owui.asked.clear();
      final older = await profile.security();
      check(owui.asked.contains('GET $_mfaStatus')).equals(asked);
      check(older.twoStepUnread).equals(asked);
      check(older.hasApiKey).isTrue();
    }

    owui.answer('GET', _mfaStatus, 401, {'detail': 'x'});
    owui.answer('GET', '/api/v1/auths/', 401, {'detail': 'x'});
    await refused(profile.security(), ConduitErrorCodes.sessionExpired);
  });

  test('a key made whose answer was lost is told as not known, and never '
      'made again by itself', () async {
    owui.lose('POST', '/api/v1/auths/api_key');
    await refused(
      profile.createApiKey(_mine),
      ConduitErrorCodes.connectionFailed,
      'outcomeUnknown',
    );
    check(owui.asked.where((r) => r == 'POST /api/v1/auths/api_key')).length
        .equals(1);
  });

  test('Create and Delete are made whatever their answer body says, and '
      'the window reads the key back', () async {
    owui.answer('POST', '/api/v1/auths/api_key', 200, 'not json');
    owui.answer('DELETE', '/api/v1/auths/api_key', 200, true);
    check((await profile.createApiKey(_mine)).ok).isTrue();
    check((await profile.deleteApiKey(_mine)).ok).isTrue();
  });

  test("a change asked for one account is refused, with nothing sent, once "
      'another account is in use', () async {
    const theirs = AccountChangeRef(accountId: 'account-blake');
    owui.asked.clear();
    for (final change in <Future<Object?> Function()>[
      () => profile.createApiKey(theirs),
      () => profile.deleteApiKey(theirs),
    ]) {
      await refused(change(), ConduitErrorCodes.sessionExpired);
    }
    check(owui.asked).isEmpty();
  });

  test("a proxy's 502, 503 or 504, or any 5xx, after a change is told as not "
      'known; a 4xx is a refusal', () async {
    for (final status in [500, 502, 503, 504]) {
      owui.answer('POST', '/api/v1/auths/api_key', status, {'detail': 'x'});
      await refused(
        profile.createApiKey(_mine),
        ConduitErrorCodes.connectionFailed,
        'outcomeUnknown',
      );
      owui.answer('DELETE', '/api/v1/auths/api_key', status, {'detail': 'x'});
      await refused(
        profile.deleteApiKey(_mine),
        ConduitErrorCodes.connectionFailed,
        'outcomeUnknown',
      );
    }
    owui.answer('POST', '/api/v1/auths/api_key', 403, {'detail': 'no'});
    await refused(profile.createApiKey(_mine), ConduitErrorCodes.unsupported);
  });

  test('an ended session on the key read is told as the session, after the '
      "account's own sign-in read is asked", () async {
    owui.answer('GET', '/api/v1/auths/api_key', 401, {'detail': 'x'});
    owui.answer('GET', '/api/v1/auths/', 401, {'detail': 'x'});
    await refused(profile.security(), ConduitErrorCodes.sessionExpired);
    check(owui.asked).contains('GET /api/v1/auths/');
  });

  group('user variables', () {
    const path = '/api/v1/users/user/variables';
    const update = '/api/v1/users/user/variables/update';
    UserVariablesEdit edit(
      List<(String, String)> rows, {
      String accountId = 'account-robin',
    }) => UserVariablesEdit(
      accountId: accountId,
      variables: [
        for (final (name, value) in rows)
          UserVariableDto(name: name, value: value),
      ],
    );

    test(
      'are read in the server\'s order, never for the next account',
      () async {
        owui.answer('GET', path, 200, {
          'variables': {'zone_b': 'two', 'zone_a': 'one'},
        });
        check(
          (await profile.variables()).variables.map((v) => (v.name, v.value)),
        ).deepEquals([('zone_b', 'two'), ('zone_a', 'one')]);

        final held = owui.hold('GET', path, 200, {
          'variables': {'team': _secret},
        });
        final reading = profile.variables();
        await held.arrived;
        switchAccount();
        held.release();
        await refused(reading, ConduitErrorCodes.sessionExpired);

        owui.answer('GET', path, 200, '<html>proxy</html>');
        await refused(profile.variables(), ConduitErrorCodes.serverError);
      },
    );

    test('rows the web would refuse are refused, the row named, with nothing '
        'sent', () async {
      owui.asked.clear();
      for (final (rows, reason, row) in [
        ([('team', '1'), ('Team', '2')], 'name', '1'),
        ([('team', '1'), ('team', '2')], 'duplicate', '1'),
        ([('team', 'x' * 20001)], 'tooLong', '0'),
        ([for (var i = 0; i < 6; i++) ('v$i', 'x' * 20000)], 'tooLarge', null),
      ]) {
        await check(profile.updateVariables(edit(rows))).throws<RpcError>((e) {
          e.has((e) => e.code, 'code').equals(ConduitErrorCodes.invalidParams);
          e.has((e) => e.args['reason'], 'reason').equals(reason);
          e.has((e) => e.args['row'], 'row').equals(row);
        });
      }
      check(owui.asked).isEmpty();
    });

    test('a save asked for one account is refused, with nothing sent, once '
        'another is in use', () async {
      owui.asked.clear();
      await refused(
        profile.updateVariables(
          edit([('team', 'x')], accountId: 'account-blake'),
        ),
        ConduitErrorCodes.sessionExpired,
      );
      check(owui.asked).isEmpty();
    });

    test('a save is made, refused or not known by the one rule, and sent '
        'once', () async {
      owui.answer('POST', update, 200, 'not json');
      check(
        (await profile.updateVariables(
          edit([(' team ', 'Lighthouse'), ('', '')]),
        )).ok,
      ).isTrue();
      check(owui.sent['POST $update'])
          .isA<Map<Object?, Object?>>()
          .deepEquals(const {
            'variables': {'team': 'Lighthouse'},
          });

      owui.answer('POST', update, 400, {'detail': 'x'});
      await refused(
        profile.updateVariables(edit([('team', 'x')])),
        ConduitErrorCodes.unsupported,
      );
      for (final status in [500, 502, 503, 504]) {
        owui.answer('POST', update, status, {'detail': 'x'});
        await refused(
          profile.updateVariables(edit([('team', 'x')])),
          ConduitErrorCodes.connectionFailed,
          'outcomeUnknown',
        );
      }
      owui.asked.clear();
      owui.lose('POST', update);
      await refused(
        profile.updateVariables(edit([('team', 'x')])),
        ConduitErrorCodes.connectionFailed,
        'outcomeUnknown',
      );
      check(owui.asked).deepEquals(['POST $update']);
    });

    test('another account taking charge while a save waits for its answer: '
        'the save is refused, and the details are not saved for it', () async {
      final blakeServer = _Owui();
      final blake = ApiService(
        serverConfig: const ServerConfig(
          id: 'account-blake',
          name: 'Cove',
          url: 'https://cove.example.test',
        ),
        workerManager: WorkerManager(),
      );
      blake.dio.httpClientAdapter = blakeServer;
      blake.updateAuthToken('blake-token');
      void blakeTakesCharge() {
        api = blake;
        container.invalidate(apiServiceProvider);
        switchAccount();
      }

      for (final status in [200, 503]) {
        api = ApiService(serverConfig: _server, workerManager: WorkerManager())
          ..dio.httpClientAdapter = owui
          ..updateAuthToken('session-token');
        epoch = Object();
        container
          ..invalidate(apiServiceProvider)
          ..invalidate(openWebUiAuthSessionEpochProvider);
        final held = owui.hold('POST', update, status, {'variables': {}});
        final saving = profile.updateVariables(edit([('team', 'x')]));
        await held.arrived;
        blakeTakesCharge();
        held.release();
        await refused(saving, ConduitErrorCodes.sessionExpired);
        // The window's details save after it names the account it was for.
        await refused(
          profile.update(
            const ProfileEdit(accountId: 'account-robin', name: 'Robin Q'),
          ),
          ConduitErrorCodes.sessionExpired,
        );
        check(blakeServer.asked).isEmpty();
      }
    });

    test('rows that save the set already read are not sent; a value without '
        'a name is still named', () async {
      const saved = [UserVariableDto(name: 'team', value: 'one')];
      owui.asked.clear();
      final same = UserVariablesEdit(
        accountId: 'account-robin',
        variables: const [
          UserVariableDto(name: ' team ', value: 'one'),
          UserVariableDto(name: ''),
        ],
        saved: saved,
      );
      check((await profile.updateVariables(same)).ok).isTrue();
      check(owui.asked).isEmpty();
      await check(
        profile.updateVariables(
          same.copyWith(
            variables: const [
              UserVariableDto(name: 'team', value: 'one'),
              UserVariableDto(name: '', value: 'a value'),
            ],
          ),
        ),
      ).throws<RpcError>(
        (e) => e.has((e) => e.args['reason'], 'reason').equals('name'),
      );
      owui.answer('POST', update, 200, {});
      await profile.updateVariables(
        same.copyWith(
          variables: const [UserVariableDto(name: 'team', value: 'two')],
        ),
      );
      check(owui.asked).deepEquals(['POST $update']);
    });

    test('a read asked while a save is out waits for it: it never answers '
        'with the set from before a save that can still commit', () async {
      owui.answer('GET', path, 200, {'variables': {}});
      final held = owui.hold('POST', update, 200, {'variables': {}});
      final saving = profile.updateVariables(edit([('team', 'x')]));
      await held.arrived;
      final reading = profile.variables();
      // A request made after the read, through the same client: once it has
      // reached the server, so would the read have, were it not waiting.
      final marker = owui.hold('GET', '/api/v1/marker', 200, {});
      final marked = api.dio.get<Object?>('/api/v1/marker');
      await marker.arrived;
      held.release();
      await saving;
      await reading;
      marker.release();
      await marked;
      owui.events.removeWhere((e) => e.contains('/api/v1/marker'));
      check(owui.events).deepEquals([
        'ask POST $update',
        'answer POST $update',
        'ask GET $path',
        'answer GET $path',
      ]);
    });

    test('a read queued behind a save answers when only the session moved '
        'on for the same account (a details save refreshes the sign-in), and '
        'is refused when another account is in charge', () async {
      owui.answer('GET', path, 200, {
        'variables': {'team': 'one'},
      });
      // A change ahead of the read in the queue, ending in a refreshed
      // sign-in for the same account (a new session), as a details save
      // does.
      final ahead = owui.hold('POST', '/api/v1/auths/api_key', 200, {});
      final changing = profile.createApiKey(_mine);
      await ahead.arrived;
      var reading = profile.variables();
      epoch = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      ahead.release();
      await changing;
      check((await reading).variables).length.equals(1);

      final held = owui.hold('POST', update, 200, {'variables': {}});
      final saving = profile.updateVariables(edit([('team', 'y')]));
      await held.arrived;
      reading = profile.variables();
      switchAccount();
      held.release();
      await refused(saving, ConduitErrorCodes.sessionExpired);
      await refused(reading, ConduitErrorCodes.sessionExpired);
    });

    test('no value reaches a log or an error', () async {
      final errors = <String>[];
      final outcomes = <String>[];
      Future<void> attempt(Future<Object?> Function() call) async {
        try {
          final result = await call();
          outcomes.add('ok');
          errors.add('$result');
        } on RpcError catch (error) {
          outcomes.add(error.code);
          errors.add('$error ${error.debugMessage} ${error.args}');
        }
      }

      owui.answer('GET', path, 200, {
        'variables': {'team': _secret},
      });
      owui.answer('POST', update, 200, {
        'variables': {'team': _secret},
      });
      await attempt(profile.variables);
      await attempt(() => profile.updateVariables(edit([('team', _secret)])));
      await attempt(() => profile.updateVariables(edit([('Bad', _secret)])));
      await attempt(
        () =>
            profile.updateVariables(edit([('team', '$_secret${'x' * 20000}')])),
      );
      owui.answer('POST', update, 400, {
        'detail': 'User variable is too long: team',
      });
      await attempt(() => profile.updateVariables(edit([('team', _secret)])));
      owui.lose('POST', update);
      await attempt(() => profile.updateVariables(edit([('team', _secret)])));
      owui.answer('GET', path, 200, '<html>$_secret</html>');
      await attempt(profile.variables);

      check(outcomes).deepEquals([
        'ok',
        'ok',
        ConduitErrorCodes.invalidParams,
        ConduitErrorCodes.invalidParams,
        ConduitErrorCodes.unsupported,
        ConduitErrorCodes.connectionFailed,
        ConduitErrorCodes.serverError,
      ]);
      check(records.lines).isNotEmpty();
      check(records.lines).every((it) => it.not((it) => it.contains(_secret)));
      check(errors).every((it) => it.not((it) => it.contains(_secret)));
    });
  });

  test('no API key reaches a log or an error', () async {
    final errors = <String>[];
    final outcomes = <String>[];
    Future<void> attempt(Future<Object?> Function() call) async {
      try {
        await call();
        outcomes.add('ok');
      } on RpcError catch (error) {
        outcomes.add(error.code);
        errors.add('$error ${error.debugMessage}');
      }
    }

    owui.answer('GET', '/api/v1/auths/api_key', 200, {'api_key': _key});
    owui.answer('POST', '/api/v1/auths/api_key', 200, {'api_key': _key});
    owui.answer('DELETE', '/api/v1/auths/api_key', 200, true);
    owui.answer('GET', _mfaStatus, 200, _twoStep);
    await attempt(profile.security);
    await attempt(profile.apiKey);
    await attempt(() => profile.createApiKey(_mine));
    await attempt(() => profile.deleteApiKey(_mine));
    owui.lose('POST', '/api/v1/auths/api_key');
    await attempt(() => profile.createApiKey(_mine));
    owui.answer('GET', '/api/v1/auths/api_key', 200, '<html>$_key</html>');
    await attempt(profile.apiKey);

    // Each step went the way it should, the key read handing over its
    // value, before the records are read.
    check(outcomes).deepEquals([
      'ok',
      'ok',
      'ok',
      'ok',
      ConduitErrorCodes.connectionFailed,
      ConduitErrorCodes.serverError,
    ]);
    check(records.lines).isNotEmpty();
    check(records.lines).every((it) => it.not((it) => it.contains(_key)));
    check(errors).every((it) => it.not((it) => it.contains(_key)));
  });
}

/// Every record the core logs, verbose included.
final class _Records implements LogSink {
  final lines = <String>[];

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => lines.add('$level $scope $message $error $stackTrace');
}

/// An answer held until [release].
final class _Held {
  final _arrived = Completer<void>();
  final _gate = Completer<void>();

  Future<void> get arrived => _arrived.future;
  void release() => _gate.complete();
}

/// Open WebUI's answers by method and path; a path set to [lose] fails as a
/// request whose answer never came back, and one set to [hold] waits.
final class _Owui implements HttpClientAdapter {
  final _answers = <String, (int, Object)>{};
  final _lost = <String>{};
  final _held = <String, _Held>{};
  final asked = <String>[];

  /// Each request's body, decoded, by method and path.
  final sent = <String, Object?>{};

  /// `ask` and `answer` for each request, in the order they happened.
  final events = <String>[];

  void answer(String method, String path, int status, Object body) {
    _lost.remove('$method $path');
    _answers['$method $path'] = (status, body);
  }

  void lose(String method, String path) => _lost.add('$method $path');

  _Held hold(String method, String path, int status, Object body) {
    answer(method, path, status, body);
    return _held['$method $path'] = _Held();
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    final key = '${options.method} ${options.uri.path}';
    asked.add(key);
    events.add('ask $key');
    if (requestStream != null) {
      final bytes = await requestStream.expand((chunk) => chunk).toList();
      sent[key] = jsonDecode(utf8.decode(bytes));
    }
    final held = _held.remove(key);
    if (held != null) {
      held._arrived.complete();
      await held._gate.future;
    }
    if (_lost.contains(key)) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'connection closed before the answer',
      );
    }
    final (status, body) = _answers[key] ?? (404, {'detail': 'Not Found'});
    events.add('answer $key');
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
