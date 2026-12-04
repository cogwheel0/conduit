@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_about_info.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

// Synthetic values, recognisable in any record that leaks them.
const _key = 'demo-key-0f9e8d7c6b5a';
const _setupKey = 'DEMOSETUPKEYABCDEFGH';
const _codes = ['demo-recovery-one', 'demo-recovery-two'];
const _code = '864209';

const _mine = AccountChangeRef(accountId: 'account-robin');
const _typed = AccountTwoStepCode(accountId: 'account-robin', code: _code);

const _server = ServerConfig(
  id: 'account-robin',
  name: 'Harbour',
  url: 'https://owui.example.test',
);

/// `profile.security`, `profile.apiKey.*` and `profile.twoStep.*` over a
/// real client and a fake Open WebUI: what the window is told, for which
/// account, and that no secret reaches a log.
void main() {
  late _Owui owui;
  late ApiService api;
  late Object epoch;
  late User user;
  late Map<String, dynamic> permissions;
  late ServerAboutInfo about;
  late _Manager manager;
  late ProviderContainer container;
  late AuthService auth;
  late ProfileService profile;
  late _Records records;

  setUp(() async {
    records = _Records();
    DebugLogger.sink = records;
    addTearDown(() => DebugLogger.sink = const NullLogSink());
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
    about = const ServerAboutInfo(name: 'Open WebUI', version: '0.13.5');
    manager = _Manager();
    container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(() => manager),
        activeServerProvider.overrideWith((ref) async => _server),
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWith((ref) => api),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        currentUserProvider2.overrideWith((ref) => user),
        userPermissionsProvider.overrideWith((ref) async => permissions),
        serverAboutInfoProvider.overrideWith((ref) async => about),
      ],
    );
    addTearDown(container.dispose);
    container.listen(activeServerProvider, (_, _) {});
    await container.read(authStateManagerProvider.future);
    await container.read(activeServerProvider.future);
    auth = AuthService(container);
    profile = ProfileService(container, auth: auth);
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
    owui.answer('GET', '/api/v1/auths/mfa/status', 200, {
      'enabled': false,
      'required': false,
      'recovery_codes_remaining': 0,
    });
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
  });

  test('a key read under one account is never handed to the next', () async {
    final held = owui.hold('GET', '/api/v1/auths/api_key', 200, {
      'api_key': _key,
    });
    final reading = profile.apiKey();
    await held.arrived;
    switchAccount();
    held.release();
    await refused(reading, ConduitErrorCodes.sessionExpired);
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

  test('new recovery codes are shown once by the sign-in, after this '
      'account is signed out', () async {
    owui.answer('POST', '/api/v1/auths/mfa/recovery/codes', 200, {
      'recovery_codes': _codes,
    });
    await profile.regenerateTwoStep(_typed);
    check(manager.ended).equals(1);
    final shown = await auth.status();
    check(shown.isAuthenticated).isFalse();
    check(shown.twoStep?.stage).equals(TwoStepStage.recoveryCodes);
    check(shown.twoStep?.recoveryCodes).isNotNull().deepEquals(_codes);
    // Continue: on to the sign-in form, the codes gone.
    final after = await auth.twoStepFinish();
    check(after.twoStep).isNull();
    check(after.isAuthenticated).isFalse();
  });

  test(
    'recovery codes made for one account are never shown under the next',
    () async {
      final held = owui.hold('POST', '/api/v1/auths/mfa/recovery/codes', 200, {
        'recovery_codes': _codes,
      });
      final making = profile.regenerateTwoStep(_typed);
      await held.arrived;
      switchAccount();
      held.release();
      await refused(making, ConduitErrorCodes.sessionExpired);
      check(manager.ended).equals(0);
      check((await auth.status()).twoStep).isNull();
    },
  );

  test('a new authenticator is confirmed with a code from it, then its '
      'recovery codes are shown by the sign-in', () async {
    owui.answer('POST', '/api/v1/auths/mfa/replace', 200, {
      'next_step': 'enroll',
      'challenge_token': 'replace-challenge',
      'expires_in': 300,
    });
    owui.answer('POST', '/api/v1/auths/mfa/enroll/start', 200, {
      'manual_key': _setupKey,
      'qr_code': '',
    });
    owui.answer('POST', '/api/v1/auths/mfa/enroll/confirm', 200, {
      'recovery_codes': _codes,
    });
    await profile.replaceTwoStep(_typed);
    final setup = await profile.twoStepSetup();
    check(setup.manualKey).equals(_setupKey);
    check(setup.authenticatorUri).contains('robin%40example.test');
    await profile.confirmTwoStep(_typed);
    check(manager.ended).equals(1);
    check((await auth.status()).twoStep?.recoveryCodes)
        .isNotNull()
        .deepEquals(_codes);
    // The step is spent.
    await refused(profile.twoStepSetup(), ConduitErrorCodes.twoStepExpired);
  });

  test("a replacement begun under one account is not the next one's, and "
      'Cancel ends it', () async {
    owui.answer('POST', '/api/v1/auths/mfa/replace', 200, {
      'next_step': 'enroll',
      'challenge_token': 'replace-challenge',
      'expires_in': 300,
    });
    await profile.replaceTwoStep(_typed);
    switchAccount();
    await refused(
      profile.confirmTwoStep(_typed),
      ConduitErrorCodes.twoStepExpired,
    );
    check(owui.asked)
        .not((it) => it.contains('POST /api/v1/auths/mfa/enroll/confirm'));

    await profile.replaceTwoStep(_typed);
    profile.cancelTwoStep(_mine);
    await refused(profile.twoStepSetup(), ConduitErrorCodes.twoStepExpired);
  });

  test('a change from Settings that needs a recent sign-in says so, and '
      'one whose answer was lost is told as not known', () async {
    owui.answer('POST', '/api/v1/auths/mfa/recovery/codes', 403, {
      'detail': 'reauthentication_required',
    });
    await refused(
      profile.regenerateTwoStep(_typed),
      ConduitErrorCodes.twoStepReauthenticate,
    );
    owui.lose('POST', '/api/v1/auths/mfa/recovery/codes');
    await refused(
      profile.regenerateTwoStep(_typed),
      ConduitErrorCodes.connectionFailed,
      'outcomeUnknown',
    );
    check(manager.ended).equals(0);
  });

  test('new recovery codes, a new authenticator and Sign In Again end the '
      'session as the server ends one, never by logging out', () async {
    owui.answer('POST', '/api/v1/auths/mfa/recovery/codes', 200, {
      'recovery_codes': _codes,
    });
    owui.answer('POST', '/api/v1/auths/mfa/replace', 200, {
      'next_step': 'enroll',
      'challenge_token': 'replace-challenge',
      'expires_in': 300,
    });
    owui.answer('POST', '/api/v1/auths/mfa/enroll/confirm', 200, {
      'recovery_codes': _codes,
    });
    var ended = 0;
    for (final change in <Future<Object?> Function()>[
      () => profile.regenerateTwoStep(_typed),
      () async {
        await profile.replaceTwoStep(_typed);
        return profile.confirmTwoStep(_typed);
      },
      () => profile.signInAgain(_mine),
    ]) {
      await change();
      check(manager.ended).equals(++ended);
      check((await auth.status()).isAuthenticated).isFalse();
      manager.signBackIn();
    }
    // What the server-ended path keeps is core's to prove, against the
    // real store; here, only that it is the path taken.
    check(manager.loggedOut).equals(0);
  });

  test("a change asked for one account is refused, with nothing sent, once "
      'another account is in use', () async {
    const theirs = AccountChangeRef(accountId: 'account-blake');
    const theirCode = AccountTwoStepCode(
      accountId: 'account-blake',
      code: _code,
    );
    owui.asked.clear();
    for (final change in <Future<Object?> Function()>[
      () => profile.createApiKey(theirs),
      () => profile.deleteApiKey(theirs),
      () => profile.regenerateTwoStep(theirCode),
      () => profile.replaceTwoStep(theirCode),
      () => profile.confirmTwoStep(theirCode),
      () => profile.signInAgain(theirs),
    ]) {
      await refused(change(), ConduitErrorCodes.sessionExpired);
    }
    check(owui.asked).isEmpty();
    check(manager.ended).equals(0);
  });

  test(
    'a replacement cancelled while its start was out is never kept',
    () async {
      final held = owui.hold('POST', '/api/v1/auths/mfa/replace', 200, {
        'next_step': 'enroll',
        'challenge_token': 'replace-challenge',
        'expires_in': 300,
      });
      final starting = profile.replaceTwoStep(_typed);
      await held.arrived;
      profile.cancelTwoStep(_mine);
      held.release();
      await refused(starting, ConduitErrorCodes.twoStepExpired);
      await refused(profile.twoStepSetup(), ConduitErrorCodes.twoStepExpired);
    },
  );

  test("a proxy's 502, 503 or 504, or any 5xx, after a change is told as not "
      'known; a 4xx is a refusal', () async {
    for (final status in [500, 502, 503, 504]) {
      owui.answer('POST', '/api/v1/auths/api_key', status, {'detail': 'x'});
      await refused(
        profile.createApiKey(_mine),
        ConduitErrorCodes.connectionFailed,
        'outcomeUnknown',
      );
      owui.answer('POST', '/api/v1/auths/mfa/recovery/codes', status, {
        'detail': 'x',
      });
      await refused(
        profile.regenerateTwoStep(_typed),
        ConduitErrorCodes.connectionFailed,
        'outcomeUnknown',
      );
    }
    owui.answer('POST', '/api/v1/auths/api_key', 403, {'detail': 'no'});
    await refused(profile.createApiKey(_mine), ConduitErrorCodes.unsupported);
    check(manager.ended).equals(0);
  });

  test(
    'new codes whose answer this app cannot read still end the session',
    () async {
      owui.answer('POST', '/api/v1/auths/mfa/recovery/codes', 200, 'not json');
      await profile.regenerateTwoStep(_typed);
      check(manager.ended).equals(1);
      check((await auth.status()).twoStep).isNull();
    },
  );

  test('an ended session on the key read is told as the session, after the '
      "account's own sign-in read is asked", () async {
    owui.answer('GET', '/api/v1/auths/api_key', 401, {'detail': 'x'});
    owui.answer('GET', '/api/v1/auths/', 401, {'detail': 'x'});
    await refused(profile.security(), ConduitErrorCodes.sessionExpired);
    check(owui.asked).contains('GET /api/v1/auths/');
  });

  test('a two-step status the server would not give is told, so the window '
      'offers Try Again; a session that cannot manage it shows none', () async {
    owui.answer('GET', '/api/v1/auths/api_key', 404, {'detail': 'none'});
    owui.answer('GET', '/api/v1/auths/mfa/status', 503, {'detail': 'x'});
    await refused(profile.security(), ConduitErrorCodes.serverError);
    owui.answer('GET', '/api/v1/auths/mfa/status', 403, {
      'detail': 'A human session is required.',
    });
    check((await profile.security()).twoStep).isNull();
    owui.answer('GET', '/api/v1/auths/mfa/status', 401, {
      'detail': 'Session expired. Please sign in again.',
    });
    await refused(profile.security(), ConduitErrorCodes.sessionExpired);
  });

  test("Cancel ends the replacement of the account it names, even once "
      'another account is in use', () async {
    owui.answer('POST', '/api/v1/auths/mfa/replace', 200, {
      'next_step': 'enroll',
      'challenge_token': 'replace-challenge',
      'expires_in': 300,
    });
    owui.answer('POST', '/api/v1/auths/mfa/enroll/start', 200, {
      'manual_key': _setupKey,
      'qr_code': '',
    });
    await profile.replaceTwoStep(_typed);
    // Cancel for another account leaves this one's replacement alone.
    profile.cancelTwoStep(const AccountChangeRef(accountId: 'account-blake'));
    check((await profile.twoStepSetup()).manualKey).equals(_setupKey);
    // Another account's client is in use when this one's Cancel arrives.
    final mine = api;
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'account-blake',
        name: 'Other',
        url: 'https://other.example.test',
      ),
      workerManager: WorkerManager(),
    );
    container.invalidate(apiServiceProvider);
    profile.cancelTwoStep(_mine);
    api = mine;
    container.invalidate(apiServiceProvider);
    await refused(profile.twoStepSetup(), ConduitErrorCodes.twoStepExpired);
  });

  test(
    'a blank code for new recovery codes leaves a replacement under way',
    () async {
      owui.answer('POST', '/api/v1/auths/mfa/replace', 200, {
        'next_step': 'enroll',
        'challenge_token': 'replace-challenge',
        'expires_in': 300,
      });
      owui.answer('POST', '/api/v1/auths/mfa/enroll/start', 200, {
        'manual_key': _setupKey,
        'qr_code': '',
      });
      await profile.replaceTwoStep(_typed);
      await refused(
        profile.regenerateTwoStep(
          const AccountTwoStepCode(accountId: 'account-robin', code: ' '),
        ),
        ConduitErrorCodes.twoStepInvalidCode,
      );
      check((await profile.twoStepSetup()).manualKey).equals(_setupKey);
    },
  );

  test('codes handed over after the session ends never replace a sign-in '
      'begun meanwhile', () async {
    owui.answer('POST', '/api/v1/auths/mfa/recovery/codes', 200, {
      'recovery_codes': _codes,
    });
    manager.ending = Completer<void>();
    final making = profile.regenerateTwoStep(_typed);
    await manager.endingAsked.future;
    // The user signs in again while the session is still ending.
    unawaited(
      auth.loginWithPassword(
        const PasswordLogin(username: 'robin', password: 'tide-tables'),
      ),
    );
    manager.ending!.complete();
    await making;
    check((await auth.status()).twoStep).isNull();
  });

  test(
    'no key, setup key, code or recovery code reaches a log or an error',
    () async {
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

      owui.answer('GET', '/api/v1/auths/mfa/status', 200, {
        'enabled': true,
        'required': true,
        'recovery_codes_remaining': 2,
      });
      owui.answer('GET', '/api/v1/auths/api_key', 200, {'api_key': _key});
      owui.answer('POST', '/api/v1/auths/api_key', 200, {'api_key': _key});
      owui.answer('POST', '/api/v1/auths/mfa/replace', 200, {
        'next_step': 'enroll',
        'challenge_token': 'replace-challenge',
        'expires_in': 300,
      });
      owui.answer('POST', '/api/v1/auths/mfa/enroll/start', 200, {
        'manual_key': _setupKey,
        'qr_code': '',
      });
      owui.answer('POST', '/api/v1/auths/mfa/enroll/confirm', 401, {
        'detail': 'Invalid code. Check your authenticator and try again.',
      });
      owui.answer('POST', '/api/v1/auths/mfa/recovery/codes', 200, {
        'recovery_codes': _codes,
      });
      await attempt(profile.security);
      await attempt(profile.apiKey);
      await attempt(() => profile.createApiKey(_mine));
      await attempt(() => profile.replaceTwoStep(_typed));
      await attempt(profile.twoStepSetup);
      await attempt(() => profile.confirmTwoStep(_typed));
      owui.lose('POST', '/api/v1/auths/api_key');
      await attempt(() => profile.createApiKey(_mine));
      await attempt(() => profile.regenerateTwoStep(_typed));
      await attempt(auth.status);

      // Each step went the way it should, setup handing over its key and
      // the codes reaching the sign-in, before the records are read.
      check(outcomes).deepEquals([
        'ok',
        'ok',
        'ok',
        'ok',
        'ok',
        ConduitErrorCodes.twoStepInvalidCode,
        ConduitErrorCodes.connectionFailed,
        'ok',
        'ok',
      ]);
      check(records.lines).isNotEmpty();
      for (final secret in [_key, _setupKey, _code, ..._codes]) {
        check(records.lines).every((it) => it.not((it) => it.contains(secret)));
        check(errors).every((it) => it.not((it) => it.contains(secret)));
      }
    },
  );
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

/// The core's manager, signed in, counting how sessions end: a plain
/// [logout], or a session the server ended ([onTokenInvalidated]).
final class _Manager extends AuthStateManager {
  var ended = 0;
  var loggedOut = 0;

  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated, token: 'session-token');

  @override
  Future<void> logout() async {
    loggedOut++;
    state = const AsyncData(AuthState(status: AuthStatus.unauthenticated));
  }

  /// Holds [onTokenInvalidated] until completed; [endingAsked] completes
  /// as it starts.
  Completer<void>? ending;
  final endingAsked = Completer<void>();

  @override
  Future<void> onTokenInvalidated() async {
    ended++;
    state = const AsyncData(AuthState(status: AuthStatus.tokenExpired));
    if (!endingAsked.isCompleted) endingAsked.complete();
    await ending?.future;
  }

  @override
  Future<bool> login(
    String username,
    String password, {
    bool rememberCredentials = false,
    bool showLoading = true,
    bool publishErrors = true,
  }) async => false;

  /// Signs back in to the same account.
  void signBackIn() => state = const AsyncData(
    AuthState(status: AuthStatus.authenticated, token: 'new-session'),
  );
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
