@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/tailscale_refusal_error.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A sign-in proxy turning a server's requests away tells the core that the
/// account's proxy session expired, but only for the account the check was
/// made for.
void main() {
  late _Api api;
  late _Manager manager;
  late Object epoch;
  late ProviderContainer container;

  setUp(() async {
    api = _Api();
    manager = _Manager();
    epoch = Object();
    container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        activeServerProvider.overrideWith((ref) async => _server),
        apiServiceProvider.overrideWith((ref) => api),
        authStateManagerProvider.overrideWith(() => manager),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
  });

  test(
    'a proxy refusal for the account in charge is its session expiring',
    () async {
      final status = ServersService(container).status();
      await api.asked.future;
      api.health.complete(HealthCheckResult.proxyAuthRequired);
      await status;
      check(manager.issues).deepEquals([AuthFailureKind.proxySessionExpired]);
    },
  );

  test('a proxy refusal that comes back after another account took over is '
      'not that account\'s', () async {
    final status = ServersService(container).status();
    await api.asked.future;
    // Another account signs in while the check is out.
    epoch = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    api.health.complete(HealthCheckResult.proxyAuthRequired);
    await status;
    check(manager.issues).isEmpty();
  });

  test("a proxy refusal of a connection replaced meanwhile is not the new "
      "one's", () async {
    final replaced = api;
    final status = ServersService(container).status();
    await replaced.asked.future;
    api = _Api();
    container.invalidate(apiServiceProvider);
    replaced.health.complete(HealthCheckResult.proxyAuthRequired);
    await status;
    check(manager.issues).isEmpty();
  });

  // The account changes while the server's address is read.
  for (final (next, answer) in [
    (_other, 'the account that took over'),
    (null, 'no server once the last account is gone'),
  ]) {
    test('the status names $answer', () async {
      final settles = Completer<ServerConfig?>();
      final storage = _Storage();
      final inPlace = next == null
          ? null
          : (_Api(next)..health.complete(HealthCheckResult.unreachable));
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          activeServerProvider.overrideWith((ref) => settles.future),
          apiServiceProvider.overrideWithValue(inPlace),
          authStateManagerProvider.overrideWith(_Manager.new),
          openWebUiAuthSessionEpochProvider.overrideWithValue(epoch),
        ],
      );
      addTearDown(container.dispose);

      final status = ServersService(container).status();
      await storage.asked.future;
      settles.complete(next);

      check(await status)
        ..has((it) => it.activeServerId, 'activeServerId').equals(next?.id)
        ..has((it) => it.reachability, 'reachability').equals(
          next == null
              ? const ServerStatus(maxSupportedVersion: '').reachability
              : ServerReachability.unreachable,
        );
    });
  }

  // #1860: the probe's client refused it before it left the device; the
  // status says so rather than "could not connect".
  test('a server Tailscale refused is told as such in the status', () async {
    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
    api.refuse = () => router.findProxyForUri(
      Uri.parse('${_server.url}/health'),
      explicitOverride: ServerTailscaleRouting.always,
    );
    final status = withTailscaleRefusals(
      () => ServersService(container).status(),
    );
    await api.asked.future;
    api.health.complete(HealthCheckResult.unreachable);
    check(await status)
      ..has(
        (it) => it.errorCode,
        'errorCode',
      ).equals(ConduitErrorCodes.tailscaleNotConnected)
      // So the window says why for a server set to Always.
      ..has(
        (it) => it.errorArgs,
        'errorArgs',
      ).deepEquals({'reason': 'needsLogin', 'routing': 'always'});
  });

  group('the first question held back, and the next one let through', () {
    /// The saved servers are read between the check's two questions.
    Future<ServerStatus> checked({bool again = false}) async {
      final asked = Uri.parse('${_server.url}/api/config');
      var unread = true;
      api.askForConfig = () {
        if (!unread) return witnessedThrough(asked);
        throw witnessed(
          TailscaleRouteRefused(
            TailscaleRefusalReason.savedServersUnread,
            uri: asked,
          ),
        );
      };
      final status = withTailscaleRefusals(
        () => ServersService(container).status(),
      );
      await api.asked.future;
      unread = again;
      api.answered = () => witnessedThrough(asked);
      api.health.complete(HealthCheckResult.healthy);
      return status;
    }

    test('asks again what the server is', () async {
      api.config = const BackendConfig(version: '0.14.3');
      check((await checked()).reachability)
          .equals(ServerReachability.reachable);
      check(api.configsAsked).equals(2);
    });

    test('says why when that one is held back, too', () async {
      check(await checked(again: true))
        ..has(
          (it) => it.reachability,
          'reachability',
        ).equals(ServerReachability.unreachable)
        ..has(
          (it) => it.errorArgs,
          'errorArgs',
        ).deepEquals({'reason': 'savedServersUnread'});
    });

    test('and one that is not Open WebUI is told as such', () async {
      check((await checked()).reachability)
          .equals(ServerReachability.notOpenWebUi);
    });
  });
}

/// An account that takes over.
const _other = ServerConfig(
  id: 'account-wren',
  name: 'Quay',
  url: 'https://quay.example',
);

/// Reached through a sign-in proxy: its cookie rides on every request.
const _server = ServerConfig(
  id: 'account-robin',
  name: 'Harbour',
  url: 'https://harbour.example',
  customHeaders: <String, String>{'Cookie': 'proxy_session=synthetic'},
);

final class _Storage implements OptimizedStorageService {
  final asked = Completer<void>();

  @override
  Future<bool> getReviewerMode() async => false;

  @override
  Future<String?> getActiveServerId() async {
    if (!asked.isCompleted) asked.complete();
    return _server.id;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

/// No Open WebUI config comes back unless the test gives one, and it holds the
/// health check.
final class _Api extends ApiService {
  _Api([ServerConfig server = _server])
    : super(serverConfig: server, workerManager: WorkerManager());

  final asked = Completer<void>();
  final health = Completer<HealthCheckResult>();

  /// Asks the route as the client's own `findProxy` would, if set.
  void Function()? refuse;

  /// Runs in the check's own call once `/health` has answered, if set.
  void Function()? answered;

  /// What `/api/config` answers, once [askForConfig] lets the question go.
  BackendConfig? config;
  void Function()? askForConfig;
  int configsAsked = 0;

  @override
  Future<BackendConfig?> verifyAndGetConfig({bool withAudio = true}) async {
    configsAsked++;
    try {
      askForConfig?.call();
    } on Object {
      return null;
    }
    return config;
  }

  @override
  Future<HealthCheckResult> checkHealthWithProxyDetection({
    bool throwOnConnectionError = false,
  }) async {
    try {
      refuse?.call();
    } on Object {
      // The client reports a refused probe as out of reach.
    }
    asked.complete();
    final result = await health.future;
    answered?.call();
    return result;
  }
}

final class _Manager extends AuthStateManager {
  final issues = <AuthFailureKind?>[];

  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated, token: 'token');

  @override
  void onAuthIssue([AuthFailureKind? kind]) => issues.add(kind);
}
