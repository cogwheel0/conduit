@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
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
  late _Manager manager;
  late AuthService auth;
  ServerConfig? active;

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
    active = _server;
    manager = _Manager();
    container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(() => manager),
        activeServerProvider.overrideWith((ref) async => active),
        reviewerModeProvider.overrideWithValue(false),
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
    active = const ServerConfig(
      id: 'account-blake',
      name: 'Harbour',
      url: 'https://owui.example.test',
    );
    container
      ..invalidate(openWebUiAuthSessionEpochProvider)
      ..invalidate(currentUserProvider2)
      ..invalidate(activeServerProvider);
  }

  Future<void> refused(Future<Object?> call, String code, [String? reason]) =>
      check(call).throws<RpcError>((e) {
        e.has((e) => e.code, 'code').equals(code);
        if (reason != null) {
          e.has((e) => e.args['reason'], 'reason').equals(reason);
        }
      });

  test('a password not sent, as http leads to https, was refused', () async {
    final server = _LeadsToHttps();
    api = ApiService(
      serverConfig: _server.copyWith(url: 'http://owui.example.test'),
      workerManager: WorkerManager(),
    )..dio.httpClientAdapter = server;
    container.invalidate(apiServiceProvider);
    final change = await profile.changePassword(
      const PasswordChange(currentPassword: 'old', newPassword: 'new'),
    );
    check(change.failure).equals('refused');
    check(server.methods).deepEquals(['GET']);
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

  test('a server that shows a key once answers a read with a hint, told as '
      'one, and its new key is told as shown once; an older one answers the '
      'key; one whose version cannot be read is told by what it '
      'answers', () async {
    owui.answer('POST', '/api/v1/auths/api_key', 200, {'api_key': _key});
    const hint = 'sk-…demo';
    for (final (version, answer, once, isHint, madeOnce) in [
      ('0.13.5', _key, false, false, false),
      ('0.14.0', hint, true, true, true),
      // No version: a key reads as a key and a hint as a hint, for the
      // section and the value alike, and a key just made is told to be
      // copied now.
      ('', _key, false, false, true),
      ('', hint, true, true, true),
    ]) {
      owui.answer('GET', '/api/v1/auths/api_key', 200, {'api_key': answer});
      about = ServerAboutInfo(name: 'Open WebUI', version: version);
      container.invalidate(serverAboutInfoProvider);
      check((await profile.security()).apiKeyShownOnce).equals(once);
      final read = await profile.apiKey();
      check(read.key).equals(answer);
      check(read.hint).equals(isHint);
      final made = await profile.createApiKey(_mine);
      check(made.key).equals(_key);
      check(made.shownOnce).equals(madeOnce);
    }
  });

  test('a key or two-step status read, or a key made, under one account is '
      'never handed to the next', () async {
    final held = owui.hold('GET', '/api/v1/auths/api_key', 200, {
      'api_key': _key,
    });
    final reading = profile.apiKey();
    await held.arrived;
    switchAccount();
    held.release();
    await refused(reading, ConduitErrorCodes.sessionExpired);

    final heldMade = owui.hold('POST', '/api/v1/auths/api_key', 200, {
      'api_key': _key,
    });
    final making = profile.createApiKey(_mine);
    await heldMade.arrived;
    switchAccount();
    heldMade.release();
    // Made all the same, and told so.
    check((await making).key).isNull();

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

  test('Create and Delete are made whatever their answer body says: a key '
      'made with none in its answer is left for the window to read', () async {
    owui.answer('POST', '/api/v1/auths/api_key', 200, 'not json');
    owui.answer('DELETE', '/api/v1/auths/api_key', 200, true);
    check((await profile.createApiKey(_mine)).key).isNull();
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

  group('new recovery codes', () {
    const path = '/api/v1/auths/mfa/recovery/codes';
    const typed = '424242';
    const made = ['demo-made-aaaa1111', 'demo-made-bbbb2222'];
    AccountTwoStepCode asked([String code = typed]) =>
        AccountTwoStepCode(accountId: _mine.accountId, code: code);

    test('made: the session ends as signing out does, then the sign-in shows '
        'the codes once; an answer that cannot be read, or none, ends it '
        'too and says they may have been replaced; nothing else ends it, '
        'and no code reaches a log or an error', () async {
      final errors = <String>[];
      Future<void> attempt(Future<Object?> call, String? code) async {
        try {
          await call;
          check(code).isNull();
        } on RpcError catch (error) {
          errors.add('$error ${error.debugMessage}');
          check(error.code).equals(code!);
        }
      }

      owui.answer('POST', path, 200, {'recovery_codes': made});
      await attempt(profile.regenerateTwoStep(asked()), null);
      check(manager.logouts).equals(1);
      var shown = await auth.status();
      check(shown.twoStep?.stage).equals(TwoStepStage.recoveryCodes);
      check(shown.twoStep?.recoveryCodes).isNotNull().deepEquals(made);
      check(shown.notice).isNull();
      check(owui.sent['POST $path'])
          .isA<Map<String, dynamic>>()
          .deepEquals({'code': typed, 'recovery': false});
      // Continue: on to the sign-in form, and the codes are gone.
      shown = await auth.twoStepFinish();
      check(shown.twoStep).isNull();

      for (final lose in [false, true]) {
        manager.signBackIn();
        if (lose) {
          owui.lose('POST', path);
        } else {
          owui.answer('POST', path, 200, '<html>proxy</html>');
        }
        await attempt(
          profile.regenerateTwoStep(asked()),
          lose ? ConduitErrorCodes.connectionFailed : null,
        );
        shown = await auth.status();
        check(
          because: 'lost: $lose',
          shown.notice,
        ).equals('twoStepCodesNotShown');
        check(shown.twoStep).isNull();
      }
      check(manager.logouts).equals(3);

      manager.signBackIn();
      for (final (status, detail, code) in [
        (
          401,
          'Invalid or already used code.',
          ConduitErrorCodes.twoStepInvalidCode,
        ),
        (
          403,
          'reauthentication_required',
          ConduitErrorCodes.twoStepSignInFirst,
        ),
        (429, 'Too many attempts.', ConduitErrorCodes.twoStepTooManyAttempts),
        (409, 'Authentication is busy.', ConduitErrorCodes.unsupported),
      ]) {
        owui.answer('POST', path, status, {'detail': detail});
        await attempt(profile.regenerateTwoStep(asked()), code);
      }
      // A blank code, or one for another account, is refused unsent.
      owui.asked.clear();
      await attempt(
        profile.regenerateTwoStep(asked('  ')),
        ConduitErrorCodes.twoStepInvalidCode,
      );
      await attempt(
        profile.regenerateTwoStep(
          const AccountTwoStepCode(accountId: 'account-blake', code: typed),
        ),
        ConduitErrorCodes.sessionExpired,
      );
      check(owui.asked).isEmpty();
      check(manager.logouts).equals(3);

      check(records.lines).isNotEmpty();
      for (final secret in [typed, ...made]) {
        check(records.lines).every((it) => it.not((it) => it.contains(secret)));
        check(errors).every((it) => it.not((it) => it.contains(secret)));
      }
    });

    test('an answer that lands once another account, or the same one after '
        'it, owns the session ends nothing and replaces nothing, made or not '
        'known', () async {
      Future<void> backToRobin() async {
        active = _server;
        container.invalidate(activeServerProvider);
        await container.read(activeServerProvider.future);
      }

      // Back to A, with or without a sign-in begun there: the session in
      // use is no longer the one the change was asked from.
      for (final (lose, back, signIn) in [
        (false, false, false),
        (true, false, false),
        (false, true, false),
        (false, true, true),
        (true, true, true),
      ]) {
        final held = owui.hold('POST', path, 200, {'recovery_codes': made});
        if (lose) owui.lose('POST', path);
        final making = profile.regenerateTwoStep(asked());
        await held.arrived;
        switchAccount();
        await container.read(activeServerProvider.future);
        TwoStepStage? newer;
        if (back) await backToRobin();
        if (signIn) {
          // A → B → A, signed out there, and a sign-in to A begun: its step
          // is the newer one.
          manager.signedOutElsewhere();
          newer = (await auth.loginWithPassword(
            const PasswordLogin(username: 'robin', password: 'tide-tables'),
          )).twoStep?.stage;
          check(newer).equals(TwoStepStage.verify);
        }
        held.release();
        // Told that codes may have been made, never which.
        await refused(
          making,
          ConduitErrorCodes.sessionExpired,
          'codesNotShown',
        );
        check(
          because: 'lose $lose back $back sign-in $signIn',
          manager.logouts,
        ).equals(0);
        final shown = await auth.status();
        check(shown.twoStep?.stage).equals(newer);
        check(shown.twoStep?.recoveryCodes ?? const <String>[]).isEmpty();
        check(shown.notice).isNull();
        await auth.twoStepCancel();
        await backToRobin();
        manager.signBackIn();
      }
    });

    test('a second Generate asked while the first is still at the server '
        '(its window timed out) waits for it, and once that one has ended '
        'the session is refused with nothing sent: one request, one sign-out, '
        "the first's codes shown", () async {
      // Signing out moves the session on, as the core's epoch does.
      manager.onLogout = () {
        epoch = Object();
        container.invalidate(openWebUiAuthSessionEpochProvider);
      };
      final held = owui.hold('POST', path, 200, {'recovery_codes': made});
      final first = profile.regenerateTwoStep(asked());
      await held.arrived;
      final second = profile.regenerateTwoStep(asked('535353'));
      held.release();
      check((await first).ok).isTrue();
      await refused(second, ConduitErrorCodes.sessionExpired);
      check(owui.asked.where((r) => r == 'POST $path')).length.equals(1);
      check(manager.logouts).equals(1);
      check((await auth.status()).twoStep?.recoveryCodes)
          .isNotNull()
          .deepEquals(made);
    });

    test('while the session ends, a sign-in begun, or another account and '
        'back, takes over: the codes never replace its step, and the call '
        'says they may have been made', () async {
      Future<void> backToRobin() async {
        active = _server;
        container.invalidate(activeServerProvider);
        await container.read(activeServerProvider.future);
      }

      for (final kind in ['password', 'switch']) {
        final signIn = kind == 'password';
        owui.answer('POST', path, 200, {'recovery_codes': made});
        manager
          ..signBackIn()
          ..loggingOut = Completer<void>()
          ..holdLogout = Completer<void>();
        final making = profile.regenerateTwoStep(asked());
        await manager.loggingOut.future;
        if (signIn) {
          final signingIn = await auth.loginWithPassword(
            const PasswordLogin(username: 'robin', password: 'tide-tables'),
          );
          check(signingIn.twoStep?.stage).equals(TwoStepStage.verify);
        } else {
          switchAccount();
          await container.read(activeServerProvider.future);
          await backToRobin();
        }
        manager.holdLogout!.complete();
        manager.holdLogout = null;
        await refused(
          making,
          ConduitErrorCodes.sessionExpired,
          'codesNotShown',
        );
        final shown = await auth.status();
        check(
          because: kind,
          shown.twoStep?.stage,
        ).equals(signIn ? TwoStepStage.verify : null);
        check(shown.twoStep?.recoveryCodes ?? const <String>[]).isEmpty();
        check(shown.notice).isNull();
        await auth.twoStepCancel();
      }
    });

    test('a web sign-in refused (an account not in use) takes nothing over: '
        'the codes a Settings change made while it was asked are shown, and '
        'codes already waiting stay', () async {
      Future<void> refusedWebSignIn() => check(
        auth.beginWebSignIn(const WebSignInStart(account: 'someone-else')),
      ).throws<RpcError>();

      owui.answer('POST', path, 200, {'recovery_codes': made});
      manager
        ..signBackIn()
        ..loggingOut = Completer<void>()
        ..holdLogout = Completer<void>();
      final making = profile.regenerateTwoStep(asked());
      await manager.loggingOut.future;
      await refusedWebSignIn();
      manager.holdLogout!.complete();
      manager.holdLogout = null;
      check((await making).ok).isTrue();
      check((await auth.status()).twoStep?.recoveryCodes)
          .isNotNull()
          .deepEquals(made);

      await refusedWebSignIn();
      check((await auth.status()).twoStep?.recoveryCodes)
          .isNotNull()
          .deepEquals(made);
    });

    test('codes, or the notice, end in the same step another account comes '
        'into use and never come back, whether or not anything was read '
        'there; a Continue in that gap finds no step; Continue, or a sign-in '
        'beginning, ends them too', () async {
      Future<void> backToRobin() async {
        active = _server;
        container.invalidate(activeServerProvider);
        await container.read(activeServerProvider.future);
      }

      Future<void> generate(Object body) async {
        manager.signBackIn();
        owui.answer('POST', path, 200, body);
        check((await profile.regenerateTwoStep(asked())).ok).isTrue();
      }

      for (final (body, readThere) in <(Object, bool)>[
        ({'recovery_codes': made}, true),
        ({'recovery_codes': made}, false),
        ('<html>proxy</html>', true),
        ('<html>proxy</html>', false),
      ]) {
        await generate(body);
        switchAccount();
        await container.read(activeServerProvider.future);
        if (readThere) {
          final there = await auth.status();
          check(there.twoStep).isNull();
          check(there.notice).isNull();
          await check(auth.twoStepFinish()).throws<RpcError>(
            (e) => e
                .has((e) => e.code, 'code')
                .equals(ConduitErrorCodes.twoStepExpired),
          );
        }
        await backToRobin();
        final back = await auth.status();
        check(because: '$body read there $readThere', back.twoStep).isNull();
        check(back.notice).isNull();
      }

      await generate({'recovery_codes': made});
      check((await auth.twoStepFinish()).twoStep).isNull();
      check((await auth.status()).twoStep).isNull();

      await generate({'recovery_codes': made});
      final signingIn = await auth.loginWithPassword(
        const PasswordLogin(username: 'robin', password: 'tide-tables'),
      );
      check(signingIn.twoStep?.stage).equals(TwoStepStage.verify);
      await auth.twoStepCancel();
      check((await auth.status()).twoStep).isNull();

    });

    test('a new session for the account by any path (here a browser '
        'sign-in) deals with its codes and the notice, and a Generate still '
        'out when it comes ends nothing', () async {
      var sessions = 0;
      String newSession() => 'browser-session-${sessions++}';

      for (final body in <Object>[
        {'recovery_codes': made},
        '<html>proxy</html>',
      ]) {
        manager.signBackIn();
        owui.answer('POST', path, 200, body);
        check((await profile.regenerateTwoStep(asked())).ok).isTrue();
        // Nothing is read while signed in: the new session alone ends them.
        manager
          ..signInWith(newSession())
          ..signedOutElsewhere();
        final later = await auth.status();
        check(because: '$body', later.twoStep).isNull();
        check(later.notice).isNull();
      }

      // Generate out; the session is lost, and a browser sign-in to the
      // same account completes before the answer lands.
      manager.signBackIn();
      final logouts = manager.logouts;
      final held = owui.hold('POST', path, 200, {'recovery_codes': made});
      final making = profile.regenerateTwoStep(asked());
      await held.arrived;
      manager
        ..signedOutElsewhere()
        ..signInWith(newSession());
      held.release();
      await refused(making, ConduitErrorCodes.sessionExpired, 'codesNotShown');
      check(manager.logouts).equals(logouts);
      manager.signedOutElsewhere();
      final after = await auth.status();
      check(after.twoStep).isNull();
      check(after.notice).isNull();

      // The same session lost and restored while Generate is out (as the
      // server's own disconnect can): not a new one, so the answer still
      // ends it and the sign-in shows the codes.
      manager.signBackIn();
      final restored = owui.hold('POST', path, 200, {'recovery_codes': made});
      final again = profile.regenerateTwoStep(asked());
      await restored.arrived;
      manager
        ..signedOutElsewhere()
        ..signBackIn();
      restored.release();
      check((await again).ok).isTrue();
      check((await auth.status()).twoStep?.recoveryCodes)
          .isNotNull()
          .deepEquals(made);
    });

    test('Sign In Again ends the session as signing out does, only for the '
        'account it was asked for; each hand-off names its account, and '
        'signs out nobody else', () async {
      await refused(
        profile.signInAgain(const AccountChangeRef(accountId: 'account-blake')),
        ConduitErrorCodes.sessionExpired,
      );
      // Asked for one account while another is in use, with the owner
      // unchanged: nothing ends, nothing is handed to the sign-in.
      check(
        await auth.endSessionShowingRecoveryCodes(
          made,
          owner: auth.owner,
          accountId: 'account-blake',
        ),
      ).isFalse();
      check(await auth.endSessionToSignInAgain('account-blake')).isFalse();
      check((await auth.status()).twoStep).isNull();
      check(manager.logouts).equals(0);
      check((await profile.signInAgain(_mine)).ok).isTrue();
      check(manager.logouts).equals(1);
      check(owui.asked).isEmpty();
    });
  });

  group('replacing the authenticator', () {
    const start = '/api/v1/auths/mfa/replace';
    const enroll = '/api/v1/auths/mfa/enroll/start';
    const confirm = '/api/v1/auths/mfa/enroll/confirm';
    const typed = '424242';
    const fresh = '535353';
    const step = 'demo-step-replace-1';
    const key = 'DEMOKEYAAAABBBBCCCC';
    const made = ['demo-new-aaaa1111', 'demo-new-bbbb2222'];
    const other = AccountChangeRef(accountId: 'account-blake');
    AccountTwoStepCode asked([String code = typed]) =>
        AccountTwoStepCode(accountId: _mine.accountId, code: code);

    void serve() {
      owui.answer('POST', start, 200, {
        'challenge_token': step,
        'next_step': 'enroll',
        'expires_in': 300,
      });
      owui.answer('POST', enroll, 200, {'manual_key': key, 'qr_code': ''});
      owui.answer('POST', confirm, 200, {'recovery_codes': made});
    }

    test('made: a start changes nothing, the key is for that start, and a '
        'confirm ends the session as signing out does, then the sign-in '
        'shows the new codes once; one not known ends it too and says they '
        'may have been replaced; no key or code reaches a log or an error',
        () async {
      final errors = <String>[];
      serve();
      check((await profile.replaceTwoStep(asked())).ok).isTrue();
      check(manager.logouts).equals(0);
      final setup = await profile.twoStepSetup(_mine);
      check(setup.manualKey).equals(key);
      check(setup.authenticatorUri).contains('robin%40example.test');
      check(owui.sent['POST $enroll'])
          .isA<Map<String, dynamic>>()
          .deepEquals({'challenge_token': step});
      check((await profile.confirmTwoStep(asked(fresh))).ok).isTrue();
      check(owui.sent['POST $confirm'])
          .isA<Map<String, dynamic>>()
          .deepEquals({'challenge_token': step, 'code': fresh});
      check(manager.logouts).equals(1);
      var shown = await auth.status();
      check(shown.twoStep?.stage).equals(TwoStepStage.recoveryCodes);
      check(shown.twoStep?.recoveryCodes).isNotNull().deepEquals(made);
      // Spent: nothing more to confirm.
      await refused(
        profile.confirmTwoStep(asked(fresh)),
        ConduitErrorCodes.twoStepExpired,
      );
      // Continue: on to the sign-in form, and the codes are gone.
      check((await auth.twoStepFinish()).twoStep).isNull();

      manager.signBackIn();
      check((await profile.replaceTwoStep(asked())).ok).isTrue();
      owui.lose('POST', confirm);
      try {
        await profile.confirmTwoStep(asked(fresh));
        fail('a lost confirm is not known');
      } on RpcError catch (error) {
        errors.add('$error ${error.debugMessage}');
        check(error.code).equals(ConduitErrorCodes.connectionFailed);
      }
      check(manager.logouts).equals(2);
      shown = await auth.status();
      check(shown.notice).equals('twoStepCodesNotShown');

      final written = [...records.lines, ...errors].join('\n');
      for (final secret in [key, typed, fresh, step, ...made]) {
        check(because: secret, written).not((it) => it.contains(secret));
      }
    });

    test('a start not known, or answered with no step, is told as failed and '
        'ends nothing; a refusal is told as the web tells it', () async {
      owui.lose('POST', start);
      await refused(
        profile.replaceTwoStep(asked()),
        ConduitErrorCodes.twoStepFailed,
      );
      owui.answer('POST', start, 200, '<html>proxy</html>');
      await refused(
        profile.replaceTwoStep(asked()),
        ConduitErrorCodes.twoStepFailed,
      );
      for (final (status, detail, code) in [
        (403, 'reauthentication_required', ConduitErrorCodes.twoStepSignInFirst),
        (401, 'Invalid or already used code.', ConduitErrorCodes.twoStepInvalidCode),
        (429, 'Too many attempts.', ConduitErrorCodes.twoStepTooManyAttempts),
      ]) {
        owui.answer('POST', start, status, {'detail': detail});
        await refused(profile.replaceTwoStep(asked()), code);
      }
      check(manager.logouts).equals(0);
      // No step was kept from any of them.
      await refused(profile.twoStepSetup(_mine), ConduitErrorCodes.twoStepExpired);
      check(owui.asked).not((it) => it.contains('POST $enroll'));
    });

    test('a start still out when its Cancel comes (the pane went) keeps '
        'nothing; a Cancel for another account leaves it alone', () async {
      serve();
      var held = owui.hold('POST', start, 200, {
        'challenge_token': step,
        'next_step': 'enroll',
      });
      var starting = profile.replaceTwoStep(asked());
      await held.arrived;
      profile.cancelTwoStep(_mine);
      held.release();
      await refused(starting, ConduitErrorCodes.twoStepExpired);
      await refused(profile.twoStepSetup(_mine), ConduitErrorCodes.twoStepExpired);

      held = owui.hold('POST', start, 200, {
        'challenge_token': step,
        'next_step': 'enroll',
      });
      starting = profile.replaceTwoStep(asked());
      await held.arrived;
      profile.cancelTwoStep(other);
      held.release();
      check((await starting).ok).isTrue();
      profile.cancelTwoStep(other);
      check((await profile.twoStepSetup(_mine)).manualKey).equals(key);
      // Its own account's Cancel ends it.
      profile.cancelTwoStep(_mine);
      await refused(profile.twoStepSetup(_mine), ConduitErrorCodes.twoStepExpired);
      await refused(
        profile.confirmTwoStep(asked(fresh)),
        ConduitErrorCodes.twoStepExpired,
      );
      check(manager.logouts).equals(0);
    });

    test('a confirm with a wrong code keeps the step for another try; an '
        'expired step is gone, back to a current code', () async {
      serve();
      check((await profile.replaceTwoStep(asked())).ok).isTrue();
      owui.answer('POST', confirm, 401, {
        'detail': 'Invalid code. Check your authenticator and try again.',
      });
      await refused(
        profile.confirmTwoStep(asked(fresh)),
        ConduitErrorCodes.twoStepInvalidCode,
      );
      check((await profile.twoStepSetup(_mine)).manualKey).equals(key);
      owui.answer('POST', confirm, 401, {
        'detail': 'This authentication step expired. Please start again.',
      });
      await refused(
        profile.confirmTwoStep(asked(fresh)),
        ConduitErrorCodes.twoStepExpired,
      );
      await refused(profile.twoStepSetup(_mine), ConduitErrorCodes.twoStepExpired);
      check(manager.logouts).equals(0);
      // A 409 (changed in another request, or busy) ends the step too, told
      // as expired so the window drops the key.
      serve();
      check((await profile.replaceTwoStep(asked())).ok).isTrue();
      owui.answer('POST', confirm, 409, {
        'detail': 'Authentication changed in another request. Please start again.',
      });
      await refused(
        profile.confirmTwoStep(asked(fresh)),
        ConduitErrorCodes.twoStepExpired,
      );
      await refused(profile.twoStepSetup(_mine), ConduitErrorCodes.twoStepExpired);
      // A current code starts it again.
      serve();
      check((await profile.replaceTwoStep(asked())).ok).isTrue();
      check((await profile.twoStepSetup(_mine)).manualKey).equals(key);
    });

    test('a confirm asked once a newer start was asked expires instead of '
        'running against that newer step', () async {
      serve();
      check((await profile.replaceTwoStep(asked())).ok).isTrue();
      final held = owui.hold('POST', start, 200, {
        'challenge_token': 'demo-step-replace-2',
        'next_step': 'enroll',
      });
      final second = profile.replaceTwoStep(asked());
      await held.arrived;
      final confirming = profile.confirmTwoStep(asked(fresh));
      held.release();
      check((await second).ok).isTrue();
      await refused(confirming, ConduitErrorCodes.twoStepExpired);
      check(owui.asked).not((it) => it.contains('POST $confirm'));
    });

    test('a request named for an account no longer in use drops nothing of '
        'the replacement under way', () async {
      serve();
      check((await profile.replaceTwoStep(asked())).ok).isTrue();
      const stale = 'account-avery';
      await refused(
        profile.regenerateTwoStep(
          const AccountTwoStepCode(accountId: stale, code: typed),
        ),
        ConduitErrorCodes.sessionExpired,
      );
      await refused(
        profile.replaceTwoStep(
          const AccountTwoStepCode(accountId: stale, code: typed),
        ),
        ConduitErrorCodes.sessionExpired,
      );
      await refused(
        profile.signInAgain(const AccountChangeRef(accountId: stale)),
        ConduitErrorCodes.sessionExpired,
      );
      check((await profile.twoStepSetup(_mine)).manualKey).equals(key);
      check(manager.logouts).equals(0);
    });

    test('a replacement started under one account is never confirmed or read '
        'under another', () async {
      serve();
      check((await profile.replaceTwoStep(asked())).ok).isTrue();
      switchAccount();
      await refused(
        profile.twoStepSetup(_mine),
        ConduitErrorCodes.twoStepExpired,
      );
      await refused(
        profile.confirmTwoStep(asked(fresh)),
        ConduitErrorCodes.twoStepExpired,
      );
      check(owui.asked).not((it) => it.contains('POST $confirm'));
    });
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
final class _LeadsToHttps implements HttpClientAdapter {
  final methods = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    methods.add(options.method);
    return ResponseBody.fromString(
      '',
      301,
      headers: {
        'location': ['${options.uri.replace(scheme: 'https', port: 443)}'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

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

/// The core's sign-in state: signed in, and each sign-out counted (the
/// account and its data stay, as `logout()` keeps them).
final class _Manager extends AuthStateManager {
  var logouts = 0;
  var loggingOut = Completer<void>();

  /// While set, a sign-out waits for it.
  Completer<void>? holdLogout;

  static const _signedIn = AuthState(
    status: AuthStatus.authenticated,
    token: 'session-token',
  );

  @override
  Future<AuthState> build() async => _signedIn;

  void signBackIn() => state = const AsyncData(_signedIn);

  /// A new session (a sign-in by any path), with its own token.
  void signInWith(String token) => state = AsyncData(
    AuthState(status: AuthStatus.authenticated, token: token),
  );

  /// Signed out by something other than [logout] (not counted).
  void signedOutElsewhere() =>
      state = const AsyncData(AuthState(status: AuthStatus.unauthenticated));

  /// What else signing out moves, as the real one does.
  void Function()? onLogout;

  @override
  Future<void> logout() async {
    logouts++;
    state = const AsyncData(AuthState(status: AuthStatus.unauthenticated));
    onLogout?.call();
    if (!loggingOut.isCompleted) loggingOut.complete();
    final hold = holdLogout;
    if (hold != null) await hold.future;
  }

  @override
  Future<bool> login(
    String username,
    String password, {
    bool rememberCredentials = false,
    bool showLoading = true,
    bool publishErrors = true,
  }) async {
    throw const OpenWebUiTwoStepRequired(
      OpenWebUiTwoStepChallenge(
        kind: OpenWebUiTwoStepKind.verify,
        challengeToken: 'challenge-1',
        expiresIn: Duration(minutes: 5),
      ),
    );
  }
}
