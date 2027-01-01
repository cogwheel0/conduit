@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show
        kSavedServersUnreadMessage,
        kTailscaleNoRouteMessage,
        kTailscaleNotAllowedMessage,
        kTailscaleNotConnectedMessage,
        kTailscaleNotInBuildMessage;
import 'package:conduit_protocol/conduit_protocol.dart' hide ReviewerMode;
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/tailscale_refusal_error.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// `auth.*` over a manager whose server answers are held by the test.
///
/// A two-step sign-in is one attempt: an answer that comes back after the
/// attempt was cancelled, replaced by another sign-in or moved on to
/// another step finishes nothing. The connection issue's Retry signs back in
/// only once the server takes the kept session.
void main() {
  late _Manager manager;
  late ProviderContainer container;
  late AuthService auth;

  setUp(() async {
    manager = _Manager();
    container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(() => manager),
        activeServerProvider.overrideWith((ref) async => null),
        reviewerModeProvider.overrideWith(_Demo.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    auth = AuthService(container);
  });

  final traces = jsonDecode(
    File('test/fixtures/account_events.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  for (final name in ['restore', 'handover', 'signOut']) {
    test('auth.changed count during $name', () {
      final trace = traces[name] as Map<String, dynamic>;
      fakeAsync((clock) {
        final initial = AuthStatus.values.byName(
          trace['initialAuth'] as String,
        );
        manager.publish(
          AuthState(
            status: initial,
            token: initial == AuthStatus.authenticated ? 'initial' : null,
          ),
        );
        final bus = EventBus();
        final seen = <String>[];
        bus.attach('trace', (e) => seen.add(e.event));
        final observer = AuthService(container, events: bus);
        for (final step
            in (trace['auth'] as List).cast<Map<String, dynamic>>()) {
          clock.elapse(Duration(milliseconds: step['afterMs'] as int));
          if (step['status'] case final String status) {
            manager.publish(
              AuthState(
                status: AuthStatus.values.byName(status),
                token: step['token'] as String?,
              ),
            );
          }
          expect(
            seen,
            List.filled(step['count'] as int, ConduitEvents.authChanged),
            reason: '$step',
          );
        }
        observer.dispose();
      });
    });
  }

  test('auth.changed combines a burst in a fixed 150 ms window', () {
    fakeAsync((clock) {
      final events = EventBus();
      final seen = <String>[];
      events.attach('window', (event) => seen.add(event.event));
      final observed = AuthService(container, events: events);
      manager.publish(const AuthState(status: AuthStatus.loading));
      clock.elapse(const Duration(milliseconds: 149));
      manager.publish(
        const AuthState(status: AuthStatus.authenticated, token: 'one'),
      );
      expect(seen, isEmpty);
      clock.elapse(const Duration(milliseconds: 1));
      expect(seen, [ConduitEvents.authChanged]);
      manager.publish(
        const AuthState(status: AuthStatus.authenticated, token: 'two'),
      );
      clock.elapse(const Duration(milliseconds: 150));
      expect(seen, hasLength(1));
      manager.publish(const AuthState(status: AuthStatus.unauthenticated));
      observed.dispose();
      clock.elapse(const Duration(milliseconds: 150));
      expect(seen, hasLength(1));
    });
  });

  test('auth.changed when the demo ends', () {
    fakeAsync((clock) {
      final demo = container.read(reviewerModeProvider.notifier);
      unawaited(demo.setEnabled(true));
      clock.flushMicrotasks();
      final events = EventBus();
      final seen = <String>[];
      events.attach('window', (event) => seen.add(event.event));
      final observed = AuthService(container, events: events);
      addTearDown(observed.dispose);
      unawaited(demo.setEnabled(false));
      clock.elapse(const Duration(milliseconds: 150));
      expect(seen, [ConduitEvents.authChanged]);
    });
  });

  // A kept session whose Retry is answered in another window: what its
  // connection issue says changes, though its status does not.
  test('auth.changed when only what the issue says changes', () {
    fakeAsync((clock) {
      final events = EventBus();
      final seen = <String>[];
      events.attach('window', (event) => seen.add(event.event));
      final observed = AuthService(container, events: events);
      addTearDown(observed.dispose);
      void issue(String error) {
        manager.publish(
          AuthState(status: AuthStatus.error, token: 'kept', error: error),
        );
        clock.elapse(const Duration(milliseconds: 150));
      }

      issue(kTailscaleNotConnectedMessage);
      expect(seen, hasLength(1));
      issue(kTailscaleNotInBuildMessage);
      expect(seen, hasLength(2));
      issue('The server answered 500.');
      expect(seen, hasLength(3));
      // Other words for the same issue are not announced.
      issue('The server answered 502.');
      expect(seen, hasLength(3));
    });
  });

  Future<void> signIn(OpenWebUiTwoStepKind kind) async {
    manager.next = kind;
    final snapshot = await auth.loginWithPassword(
      const PasswordLogin(username: 'robin', password: 'tide-tables'),
    );
    check(snapshot.twoStep).isNotNull();
  }

  // The sign-in's refusal says why as any refused call does: its reason
  // and `routing: always`.
  test(
    'a sign-in refused for a server set to Always carries its reason',
    () async {
      final router = TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: const TailscaleStatus(
            state: TailscaleConnectionState.needsLogin,
          ),
        );
      manager.signIn = () async {
        try {
          router.findProxyForUri(
            Uri.parse('https://harbour.example/api/v1/auths/signin'),
            explicitOverride: ServerTailscaleRouting.always,
          );
        } on TailscaleRouteRefused {
          // The core words it, as its sign-in does.
        }
        throw Exception(kTailscaleNotConnectedMessage);
      };

      await check(
        withTailscaleRefusals(
          () => auth.loginWithPassword(
            const PasswordLogin(username: 'robin', password: 'tide-tables'),
          ),
        ),
      ).throws<RpcError>(
        (it) => it
          ..has(
            (it) => it.code,
            'code',
          ).equals(ConduitErrorCodes.tailscaleNotConnected)
          ..has(
            (it) => it.args,
            'args',
          ).deepEquals({'reason': 'needsLogin', 'routing': 'always'}),
      );
    },
  );

  for (final failure in OpenWebUiTwoStepFailure.values) {
    test(
      'a refused verification keeps only retryable steps: ${failure.name}',
      () async {
        await signIn(OpenWebUiTwoStepKind.verify);
        final attempt = auth.twoStepVerify(const TwoStepCode(code: '246802'));
        await manager.asked.future;
        manager.answer.completeError(OpenWebUiTwoStepException(failure));
        await expectLater(attempt, throwsA(isA<RpcError>()));
        final retry =
            failure == OpenWebUiTwoStepFailure.invalidCode ||
            failure == OpenWebUiTwoStepFailure.failed;
        expect(
          (await auth.status()).twoStep?.stage,
          retry ? TwoStepStage.verify : null,
        );
      },
    );
  }

  test(
    'a new session permanently invalidates an outstanding verification',
    () async {
      await signIn(OpenWebUiTwoStepKind.verify);
      final attempt = auth.twoStepVerify(const TwoStepCode(code: '246802'));
      await manager.asked.future;
      manager.publish(
        const AuthState(status: AuthStatus.authenticated, token: 'replacement'),
      );
      manager.publish(const AuthState(status: AuthStatus.unauthenticated));
      manager.answer.complete(const OpenWebUiTwoStepSession(token: 'previous'));
      await expectLater(
        attempt,
        throwsA(
          isA<RpcError>().having(
            (e) => e.args['reason'],
            'reason',
            'superseded',
          ),
        ),
      );
      expect(manager.finished, isEmpty);
      expect((await auth.status()).twoStep, isNull);
    },
  );

  test(
    'recovery moves to enrollment and codes gate the session once',
    () async {
      await signIn(OpenWebUiTwoStepKind.recover);
      await expectLater(
        auth.twoStepVerify(const TwoStepCode(code: '246802')),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.invalidParams,
          ),
        ),
      );
      final next = await auth.twoStepRedeem(
        const TwoStepResetToken(resetToken: 'sample-reset'),
      );
      expect(next.twoStep?.stage, TwoStepStage.enroll);
      manager.answer.complete(
        const OpenWebUiTwoStepSession(
          token: 'sample-session',
          recoveryCodes: ['sample-code'],
        ),
      );
      final issued = await auth.twoStepVerify(
        const TwoStepCode(code: '246802', recovery: true),
      );
      expect(manager.recovery, isFalse);
      expect(issued.twoStep?.stage, TwoStepStage.recoveryCodes);
      expect(issued.twoStep?.recoveryCodes, ['sample-code']);
      expect(manager.finished, isEmpty);
      final finishing = auth.twoStepFinish();
      await expectLater(auth.twoStepFinish(), throwsA(isA<RpcError>()));
      await finishing;
      expect(manager.finished, ['sample-session']);
      await expectLater(auth.twoStepFinish(), throwsA(isA<RpcError>()));
    },
  );

  test('a rejected issued session releases the recovery codes', () async {
    await signIn(OpenWebUiTwoStepKind.enroll);
    manager.answer.complete(
      const OpenWebUiTwoStepSession(
        token: 'sample-session',
        recoveryCodes: ['sample-code'],
      ),
    );
    await auth.twoStepVerify(const TwoStepCode(code: '246802'));
    manager.rejectSession = true;
    await expectLater(
      auth.twoStepFinish(),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.twoStepExpired,
        ),
      ),
    );
    expect((await auth.status()).twoStep, isNull);
  });

  test('a code checked after Cancel signs nobody in', () async {
    await signIn(OpenWebUiTwoStepKind.verify);
    final verifying = auth.twoStepVerify(const TwoStepCode(code: '123456'));
    await manager.asked.future;
    await auth.twoStepCancel();
    manager.answer.complete(const OpenWebUiTwoStepSession(token: 'late'));
    await check(verifying).throws<RpcError>(
      (e) =>
          e.has((e) => e.code, 'code').equals(ConduitErrorCodes.twoStepExpired),
    );
    check(manager.finished).isEmpty();
  });

  test('a code checked for an attempt another sign-in replaced signs nobody '
      'in', () async {
    await signIn(OpenWebUiTwoStepKind.verify);
    final verifying = auth.twoStepVerify(const TwoStepCode(code: '123456'));
    await manager.asked.future;
    await signIn(OpenWebUiTwoStepKind.verify);
    manager.answer.complete(const OpenWebUiTwoStepSession(token: 'late'));
    await check(verifying).throws<RpcError>(
      (e) =>
          e.has((e) => e.code, 'code').equals(ConduitErrorCodes.twoStepExpired),
    );
    check(manager.finished).isEmpty();
  });

  test('an authenticator key asked for a cancelled enrolment is not '
      'handed over', () async {
    await signIn(OpenWebUiTwoStepKind.enroll);
    final loading = auth.twoStepSetup();
    await manager.setupAsked.future;
    await auth.twoStepCancel();
    await signIn(OpenWebUiTwoStepKind.enroll);
    manager.setup.complete(
      const OpenWebUiTwoStepSetup(manualKey: 'OLDKEY', qrCode: ''),
    );
    await check(loading).throws<RpcError>(
      (e) =>
          e.has((e) => e.code, 'code').equals(ConduitErrorCodes.twoStepExpired),
    );
  });

  test('Retry on a connection issue signs back in only once the server takes '
      'the kept session', () async {
    manager.kept = true;
    container.invalidate(authStateManagerProvider);
    await container.read(authStateManagerProvider.future);
    // The proxy still turns the session away.
    final snapshot = await auth.retry();
    check(snapshot.isAuthenticated).isFalse();
    check(snapshot.phase).equals(AuthPhase.error);
  });

  test('a sign-in started while the server is still read keeps its second '
      'step', () async {
    // Startup: the active server is still being read when the sign-in goes.
    final read = Completer<ServerConfig?>();
    final starter = _Manager();
    final starting = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(() => starter),
        activeServerProvider.overrideWith((ref) => read.future),
        reviewerModeProvider.overrideWithValue(false),
      ],
    );
    addTearDown(starting.dispose);
    await starting.read(authStateManagerProvider.future);
    final early = AuthService(starting);
    starter.next = OpenWebUiTwoStepKind.verify;
    final signingIn = early.loginWithPassword(
      const PasswordLogin(username: 'robin', password: 'tide-tables'),
    );
    read.complete(
      const ServerConfig(
        id: 'account-robin',
        name: 'Harbour',
        url: 'https://harbour.example',
      ),
    );
    check((await signingIn).twoStep).isNotNull();
    final verifying = early.twoStepVerify(const TwoStepCode(code: '123456'));
    await starter.asked.future;
    starter.answer.complete(const OpenWebUiTwoStepSession(token: 'fresh'));
    await verifying;
    check(starter.finished).deepEquals(<String>['fresh']);
  });

  // A credential error is a refused sign-in, but a browser sign-in whose
  // renewal ended is signed in to again, and a saved session the server no
  // longer lets an app keep says so, with its reason.
  for (final (error, code, args) in [
    ('Invalid credentials', ConduitErrorCodes.invalidCredentials, const {}),
    ('browserSignInSessionExpired', ConduitErrorCodes.sessionExpired, const {}),
    (
      openWebUiAppSessionsDisabledMessage,
      ConduitErrorCodes.signInDisabled,
      const {'reason': 'openWebUiAppSessionsDisabled'},
    ),
    (openWebUiSignInTooOldMessage, ConduitErrorCodes.signInTooOld, const {}),
    // A saved password that alone no longer signs in, though it is right.
    (
      'twoStepVerificationRequired',
      ConduitErrorCodes.twoStepRequired,
      const {},
    ),
    ('accountPendingApproval', ConduitErrorCodes.pendingApproval, const {}),
    // Saved credentials an archived account can no longer sign in with.
    (
      openWebUiAccountArchivedMessage,
      ConduitErrorCodes.accountArchived,
      const {},
    ),
  ]) {
    test('a credential error "$error" is told as $code', () async {
      manager.built = AuthState(
        status: AuthStatus.credentialError,
        error: error,
      );
      container.invalidate(authStateManagerProvider);
      await container.read(authStateManagerProvider.future);
      check(await auth.status())
        ..has((it) => it.errorCode, 'errorCode').equals(code)
        ..has((it) => it.errorArgs, 'errorArgs').deepEquals(args);
    });
  }

  // A sign-in refused for a server set to Always says which refusal, so a
  // build without the Tailscale library is told as one; one refused for the
  // saved servers unread says that.
  for (final (error, args) in [
    (kTailscaleNotConnectedMessage, {'routing': 'always'}),
    (
      kTailscaleNotInBuildMessage,
      {'routing': 'always', 'reason': 'notInBuild'},
    ),
    (kTailscaleNoRouteMessage, {'routing': 'always', 'reason': 'noRoute'}),
    (kTailscaleNotAllowedMessage, {'reason': 'notAllowed'}),
    (kSavedServersUnreadMessage, {'reason': 'savedServersUnread'}),
  ]) {
    test('a sign-in refused with "$error" carries $args', () async {
      manager.built = AuthState(status: AuthStatus.error, error: error);
      container.invalidate(authStateManagerProvider);
      await container.read(authStateManagerProvider.future);
      check(await auth.status())
        ..has(
          (it) => it.errorCode,
          'errorCode',
        ).equals(ConduitErrorCodes.tailscaleNotConnected)
        ..has((it) => it.errorArgs, 'errorArgs').deepEquals(args);
    });
  }

  // Open WebUI 0.14.2 and later: refusals the window's words are chosen by.
  for (final (error, code) in [
    (openWebUiAppSessionsDisabledMessage, ConduitErrorCodes.signInDisabled),
    (openWebUiSignInTooOldMessage, ConduitErrorCodes.signInTooOld),
    (openWebUiAccountArchivedMessage, ConduitErrorCodes.accountArchived),
  ]) {
    test('a sign-in refused with "$error" is told as $code', () async {
      manager.built = AuthState(status: AuthStatus.error, error: error);
      container.invalidate(authStateManagerProvider);
      await container.read(authStateManagerProvider.future);
      check((await auth.status()).errorCode).equals(code);
    });
  }

  test('a web sign-in callback with no sign-in waiting signs nobody in, '
      'and says it did not finish', () async {
    await check(
      auth.completeWebSignIn(
        const WebSignInCallback(
          callbackUrl: 'http://127.0.0.1:50123/?code=c&state=s',
        ),
      ),
    ).throws<RpcError>(
      (e) => e
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.signInFailed)
        ..has((e) => e.args, 'args').deepEquals({'reason': 'expired'}),
    );
    check((await auth.status()).isAuthenticated).isFalse();
  });

  for (final (status, location) in [
    (401, null),
    (302, 'https://proxy.example/'),
  ]) {
    test('a proxy that answers a web sign-in with $status is told as the '
        'proxy asking for its sign-in, never as wrong credentials', () async {
      final container = ProviderContainer(
        overrides: [
          authStateManagerProvider.overrideWith(() => manager = _Manager()),
          activeServerProvider.overrideWith((ref) async => null),
          reviewerModeProvider.overrideWithValue(false),
          optimizedStorageServiceProvider.overrideWithValue(_Storage()),
          savedCredentialAuthApiFactoryProvider.overrideWithValue(
            ({required serverConfig, required workerManager}) =>
                _BehindProxy(status, location),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authStateManagerProvider.future);
      await check(
        AuthService(container).beginWebSignIn(const WebSignInStart()),
      ).throws<RpcError>(
        (e) => e
          ..has((e) => e.code, 'code').equals(ConduitErrorCodes.signInFailed)
          ..has((e) => e.args['reason'], 'reason').equals('proxySignInRequired')
          ..has((e) => e.args['refusal'], 'refusal').isNotNull(),
      );
    });
  }

  test('a code checked for the attempt still in charge signs in', () async {
    await signIn(OpenWebUiTwoStepKind.verify);
    final verifying = auth.twoStepVerify(const TwoStepCode(code: '123456'));
    await manager.asked.future;
    manager.answer.complete(const OpenWebUiTwoStepSession(token: 'fresh'));
    await verifying;
    check(manager.finished).deepEquals(<String>['fresh']);
  });
}

final class _Storage implements OptimizedStorageService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<String?> getEffectiveActiveServerId() async => 'a';

  @override
  Future<List<ServerConfig>> getServerConfigsStrict() async => const [
    ServerConfig(id: 'a', name: 'A', url: 'https://a.example'),
  ];

  @override
  Future<BackendConfig?> getLocalBackendConfig() async => null;
}

/// A client whose sign-in request the proxy turns away.
final class _BehindProxy implements ApiService {
  _BehindProxy(this.status, this.location);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  final int status;
  final String? location;

  @override
  Future<BackendConfig?> verifyAndGetConfig({bool withAudio = true}) async =>
      null;

  @override
  Future<String> requestWebSignIn({
    required String name,
    required String redirectUri,
    required String state,
    required String codeChallenge,
  }) async {
    final request = RequestOptions(path: '/api/v1/auths/sessions/requests');
    throw DioException.badResponse(
      statusCode: status,
      requestOptions: request,
      response: Response<String>(
        requestOptions: request,
        statusCode: status,
        headers: Headers.fromMap({
          'location': [?location],
        }),
      ),
    );
  }

  @override
  void dispose() {}
}

/// The core's manager, with each second step's answer held by the test.
final class _Demo extends ReviewerMode {
  @override
  bool build() => false;

  @override
  Future<void> setEnabled(bool enabled) async => state = enabled;
}

final class _Manager extends AuthStateManager {
  OpenWebUiTwoStepKind next = OpenWebUiTwoStepKind.verify;
  var asked = Completer<void>();
  var answer = Completer<OpenWebUiTwoStepSession>();
  var setupAsked = Completer<void>();
  var setup = Completer<OpenWebUiTwoStepSetup>();
  final finished = <String>[];
  var _challenges = 0;
  bool? recovery;
  bool rejectSession = false;

  /// Run by the next sign-in before it is answered, when set: a refused
  /// request, say.
  Future<bool> Function()? signIn;

  @override
  Future<OpenWebUiTwoStepChallenge> redeemTwoStepResetToken(
    OpenWebUiTwoStepChallenge challenge,
    String resetToken,
  ) async => const OpenWebUiTwoStepChallenge(
    kind: OpenWebUiTwoStepKind.enroll,
    challengeToken: 'sample-next',
    expiresIn: Duration(minutes: 5),
  );

  /// A session kept on a connection issue, which the server (behind its
  /// sign-in proxy) still refuses.
  var kept = false;

  static const _issue = AuthState(
    status: AuthStatus.error,
    token: 'kept-token',
    error: 'connection issue',
  );

  /// What the next build publishes, when not [kept].
  AuthState? built;

  void publish(AuthState next) => state = AsyncData(next);

  @override
  Future<AuthState> build() async => kept
      ? _issue
      : built ?? const AuthState(status: AuthStatus.unauthenticated);

  /// Trusts the kept token at once, as the core's refresh does.
  @override
  Future<void> refresh() async {
    state = const AsyncData(
      AuthState(status: AuthStatus.authenticated, token: 'kept-token'),
    );
  }

  /// Asks the server first: refused, the issue stays.
  @override
  Future<void> retryConnectionIssue() async {}

  @override
  Future<bool> login(
    String username,
    String password, {
    bool rememberCredentials = false,
    bool showLoading = true,
    bool publishErrors = true,
  }) async {
    if (signIn case final run?) return run();
    _challenges++;
    throw OpenWebUiTwoStepRequired(
      OpenWebUiTwoStepChallenge(
        kind: next,
        challengeToken: 'challenge-$_challenges',
        expiresIn: const Duration(minutes: 5),
      ),
    );
  }

  @override
  Future<OpenWebUiTwoStepSession> submitTwoStepCode(
    OpenWebUiTwoStepChallenge challenge,
    String code, {
    bool recovery = false,
  }) {
    this.recovery = recovery;
    asked.complete();
    return answer.future;
  }

  @override
  Future<OpenWebUiTwoStepSetup> startTwoStepEnrollment(
    OpenWebUiTwoStepChallenge challenge,
  ) {
    setupAsked.complete();
    return setup.future;
  }

  @override
  Future<bool> finishTwoStepSignIn(OpenWebUiTwoStepSession session) async {
    if (rejectSession) throw Exception('twoStepSessionRejected');
    finished.add(session.token);
    return true;
  }
}
