import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_handoff_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/socket_transport_availability.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _TestAuthState = ({bool authenticated, String? token, Object epoch});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const serverA = ServerConfig(
    id: 'server-a',
    name: 'Server A',
    url: 'https://a.example.test',
  );
  const serverB = ServerConfig(
    id: 'server-b',
    name: 'Server B',
    url: 'https://b.example.test',
  );

  group('SocketServiceManager async ownership', () {
    test('revoked auth cannot install a socket from a pending build', () async {
      final pendingServer = Completer<ServerConfig?>();
      final harness = _SocketManagerHarness(
        initialServer: pendingServer.future,
        initialAuth: (authenticated: true, token: 'token-a', epoch: Object()),
      );
      final container = harness.createContainer();
      addTearDown(container.dispose);
      final subscription = container.listen(
        socketServiceManagerProvider,
        (_, _) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);
      await _flushMicrotasks();

      harness.setAuth(container, (
        authenticated: false,
        token: null,
        epoch: Object(),
      ));
      await _flushMicrotasks();
      check(container.read(socketServiceProvider)).isNull();

      pendingServer.complete(serverA);
      await _flushMicrotasks();

      check(harness.services).isEmpty();
      check(
        container.read(socketServiceManagerProvider.notifier).currentService,
      ).isNull();
      check(container.read(socketServiceProvider)).isNull();
    });

    test('an old build cannot replace a newer server and token', () async {
      final pendingServerA = Completer<ServerConfig?>();
      final harness = _SocketManagerHarness(
        initialServer: pendingServerA.future,
        initialAuth: (authenticated: true, token: 'token-a', epoch: Object()),
      );
      final container = harness.createContainer();
      addTearDown(container.dispose);
      final subscription = container.listen(
        socketServiceManagerProvider,
        (_, _) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);
      await _flushMicrotasks();

      harness.setAuth(container, (
        authenticated: true,
        token: 'token-b',
        epoch: Object(),
      ));
      harness.setServer(container, Future<ServerConfig?>.value(serverB));
      final current = await container.read(socketServiceManagerProvider.future);

      check(current).isA<_TestSocketService>()
        ..has((service) => service.serverConfig, 'serverConfig').equals(serverB)
        ..has((service) => service.authToken, 'authToken').equals('token-b');
      final serviceB = current! as _TestSocketService;
      check(harness.services).deepEquals(<_TestSocketService>[serviceB]);

      pendingServerA.complete(serverA);
      await _flushMicrotasks();

      check(harness.services).deepEquals(<_TestSocketService>[serviceB]);
      check(serviceB.disposeCalls).equals(0);
      check(
        container.read(socketServiceManagerProvider.notifier).currentService,
      ).identicalTo(serviceB);
      check(container.read(socketServiceProvider)).identicalTo(serviceB);
    });

    test('a pending server switch cannot expose the previous socket', () async {
      final harness = _SocketManagerHarness(
        initialServer: Future<ServerConfig?>.value(serverA),
        initialAuth: (authenticated: true, token: 'token-a', epoch: Object()),
      );
      final container = harness.createContainer();
      addTearDown(container.dispose);
      final subscription = container.listen(
        socketServiceManagerProvider,
        (_, _) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);
      final serviceA = await container.read(
        socketServiceManagerProvider.future,
      ) as _TestSocketService;
      final pendingServerB = Completer<ServerConfig?>();

      harness.setServer(container, pendingServerB.future);
      await _flushMicrotasks();

      check(serviceA.disposeCalls).equals(1);
      check(container.read(socketServiceProvider)).isNull();
      check(
        container.read(socketServiceManagerProvider.notifier).currentService,
      ).isNull();

      pendingServerB.complete(serverB);
      final serviceB = await container.read(
        socketServiceManagerProvider.future,
      ) as _TestSocketService;
      check(serviceB.serverConfig).equals(serverB);
      check(serviceB.authToken).equals('token-a');
      check(harness.services).deepEquals([serviceA, serviceB]);
    });

    test(
      'dispose fences a pending rebuild and tears down the live socket',
      () async {
        final harness = _SocketManagerHarness(
          initialServer: Future<ServerConfig?>.value(serverA),
          initialAuth: (authenticated: true, token: 'token-a', epoch: Object()),
        );
        final container = harness.createContainer();
        final subscription = container.listen(
          socketServiceManagerProvider,
          (_, _) {},
          fireImmediately: true,
        );
        final service = await container.read(
          socketServiceManagerProvider.future,
        ) as _TestSocketService;
        final pendingServerB = Completer<ServerConfig?>();

        harness.setServer(container, pendingServerB.future);
        await _flushMicrotasks();
        container.dispose();
        pendingServerB.complete(serverB);
        await _flushMicrotasks();

        subscription.close();
        check(service.disposeCalls).equals(1);
        check(harness.services).deepEquals(<_TestSocketService>[service]);
      },
    );

    test(
      'dispose tears down the socket installed by a rebuilt generation',
      () async {
        final harness = _SocketManagerHarness(
          initialServer: Future<ServerConfig?>.value(serverA),
          initialAuth: (authenticated: true, token: 'token-a', epoch: Object()),
        );
        final container = harness.createContainer();
        final subscription = container.listen(
          socketServiceManagerProvider,
          (_, _) {},
          fireImmediately: true,
        );
        final serviceA = await container.read(
          socketServiceManagerProvider.future,
        ) as _TestSocketService;

        harness.setAuth(container, (
          authenticated: true,
          token: 'token-b',
          epoch: Object(),
        ));
        final serviceB = await container.read(
          socketServiceManagerProvider.future,
        ) as _TestSocketService;

        check(serviceA.disposeCalls).equals(1);
        check(serviceB.disposeCalls).equals(0);

        container.dispose();
        await _flushMicrotasks();
        subscription.close();

        check(serviceB.disposeCalls).equals(1);
        check(harness.services)
            .deepEquals(<_TestSocketService>[serviceA, serviceB]);
      },
    );

    test('another route to the same account replaces the socket', () async {
      final harness = _SocketManagerHarness(
        initialServer: Future<ServerConfig?>.value(serverA),
        initialAuth: (authenticated: true, token: 'token-a', epoch: Object()),
      );
      final container = harness.createContainer();
      addTearDown(container.dispose);
      final subscription = container.listen(
        socketServiceManagerProvider,
        (_, _) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);
      final viaFirstRoute =
          await container.read(socketServiceManagerProvider.future)
              as _TestSocketService;

      // Same account id, reached through another address.
      harness.setServer(
        container,
        Future<ServerConfig?>.value(
          serverA.copyWith(url: 'http://10.0.0.2:3000'),
        ),
      );
      final viaSecondRoute =
          await container.read(socketServiceManagerProvider.future)
              as _TestSocketService;
      await _flushMicrotasks();

      check(viaSecondRoute).not((it) => it.identicalTo(viaFirstRoute));
      check(viaSecondRoute.serverConfig.url).equals('http://10.0.0.2:3000');
      check(viaFirstRoute.disposeCalls).equals(1);
    });

    test('session headers saved for the server replace the socket before the '
        'server is read again', () async {
      const earlier = ServerConfig(
        id: 'server-a',
        name: 'Server A',
        url: 'https://a.example.test',
        customHeaders: {'Cookie': 'proxy_session=old'},
      );
      final harness = _SocketManagerHarness(
        initialServer: Future<ServerConfig?>.value(earlier),
        initialAuth: (authenticated: true, token: 'token-a', epoch: Object()),
      );
      final container = harness.createContainer();
      addTearDown(container.dispose);
      final subscription = container.listen(
        socketServiceManagerProvider,
        (_, _) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);
      final before = await container.read(socketServiceManagerProvider.future)
          as _TestSocketService;
      container
          .read(savedSessionHeadersProvider.notifier)
          .saved(earlier, const {'Cookie': 'proxy_session=renewed'});
      container.read(socketServiceManagerProvider);
      check(before.disposeCalls).equals(1);
      check(container.read(socketServiceProvider)).isNull();
    });

    test('same-context rebuild retains the live socket', () async {
      final harness = _SocketManagerHarness(
        initialServer: Future<ServerConfig?>.value(serverA),
        initialAuth: (authenticated: true, token: 'token-a', epoch: Object()),
      );
      final container = harness.createContainer();
      final subscription = container.listen(
        socketServiceManagerProvider,
        (_, _) {},
        fireImmediately: true,
      );
      final service = await container.read(
        socketServiceManagerProvider.future,
      ) as _TestSocketService;

      container.invalidate(socketServiceManagerProvider);
      final rebuiltService = await container.read(
        socketServiceManagerProvider.future,
      );
      await _flushMicrotasks();

      check(rebuiltService).identicalTo(service);
      check(service.disposeCalls).equals(0);
      check(harness.services).deepEquals(<_TestSocketService>[service]);

      container.dispose();
      await _flushMicrotasks();
      subscription.close();

      check(service.disposeCalls).equals(1);
    });

    test('a token renewed for the session signs the live socket in again; '
        'another session gets a new socket', () async {
      final epoch = Object();
      final harness = _SocketManagerHarness(
        initialServer: Future<ServerConfig?>.value(serverA),
        initialAuth: (
          authenticated: true,
          token: _sessionToken('session-a', 1),
          epoch: epoch,
        ),
      );
      final container = harness.createContainer();
      final subscription = container.listen(
        socketServiceManagerProvider,
        (_, _) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);
      addTearDown(container.dispose);
      final service = await container.read(
        socketServiceManagerProvider.future,
      ) as _TestSocketService;

      final renewed = _sessionToken('session-a', 2);
      harness.setAuth(container, (
        authenticated: true,
        token: renewed,
        epoch: epoch,
      ));
      await container.read(socketServiceManagerProvider.future);

      check(harness.services).deepEquals(<_TestSocketService>[service]);
      check(service.disposeCalls).equals(0);
      check(service.renewedTokens).deepEquals([renewed]);

      harness.setAuth(container, (
        authenticated: true,
        token: _sessionToken('session-b', 2),
        epoch: Object(),
      ));
      await container.read(socketServiceManagerProvider.future);

      check(harness.services).length.equals(2);
      check(service.disposeCalls).equals(1);
    });

    test('a renewal while a build waits for the server reaches the socket '
        'that build makes, and is not rolled back', () async {
      final epoch = Object();
      final pendingServer = Completer<ServerConfig?>();
      final harness = _SocketManagerHarness(
        initialServer: pendingServer.future,
        initialAuth: (
          authenticated: true,
          token: _sessionToken('session-a', 1),
          epoch: epoch,
        ),
      );
      final container = harness.createContainer();
      addTearDown(container.dispose);
      final subscription = container.listen(
        socketServiceManagerProvider,
        (_, _) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);

      // No socket yet: the build that is waiting makes it.
      final renewed = _sessionToken('session-a', 2);
      harness.setAuth(container, (
        authenticated: true,
        token: renewed,
        epoch: epoch,
      ));
      pendingServer.complete(serverA);
      final service = await container.read(
        socketServiceManagerProvider.future,
      ) as _TestSocketService;
      check(service.authToken).equals(renewed);

      // A socket exists: a rebuild that waits while a renewal lands keeps
      // the renewal.
      container.invalidate(socketServiceManagerProvider);
      final rebuilding = container.read(socketServiceManagerProvider.future);
      final again = _sessionToken('session-a', 3);
      harness.setAuth(container, (
        authenticated: true,
        token: again,
        epoch: epoch,
      ));
      check(await rebuilding).identicalTo(service);

      check(harness.services).deepEquals(<_TestSocketService>[service]);
      check(service.renewedTokens).deepEquals([again]);
    });

    test('hands chat handoffs to the coordinator while it owns them', () async {
      final asked = <String>[];
      final harness = _SocketManagerHarness(
        initialServer: Future<ServerConfig?>.value(serverA),
        initialAuth: (authenticated: true, token: 'token-a', epoch: Object()),
      );
      final container = harness.createContainer(
        handoffCoordinator: ChatHandoffCoordinator(
          claimActiveChat: (chatId) => chatId == 'chat-1' ? () => true : null,
          findModel: (modelId) async => openWebUiHandoffModel(const [
            Model(id: 'coder', name: 'Coder'),
          ], modelId),
          confirm: (modelName) async {
            asked.add(modelName);
            return false;
          },
          open: (_, _) {},
        ),
      );
      final subscription = container.listen(
        socketServiceManagerProvider,
        (_, _) {},
        fireImmediately: true,
      );
      final service = await container.read(
        socketServiceManagerProvider.future,
      ) as _TestSocketService;

      final reply = await service.handoffHandler!(
        chatId: 'chat-1',
        messageId: 'message-1',
        data: const {'model_id': 'coder'},
      );
      check(reply).deepEquals({'handled': false, 'reason': 'declined'});
      check(asked).deepEquals(['Coder']);

      container.dispose();
      await _flushMicrotasks();
      subscription.close();

      check(service.handoffHandler).isNull();
    });
  });
}

final class _SocketManagerHarness {
  _SocketManagerHarness({
    required Future<ServerConfig?> initialServer,
    required _TestAuthState initialAuth,
  }) : authProvider = NotifierProvider<_AuthNotifier, _TestAuthState>(
         () => _AuthNotifier(initialAuth),
       ),
       serverProvider =
           NotifierProvider<_ServerFutureNotifier, Future<ServerConfig?>>(
             () => _ServerFutureNotifier(initialServer),
           );

  final NotifierProvider<_AuthNotifier, _TestAuthState> authProvider;
  final NotifierProvider<_ServerFutureNotifier, Future<ServerConfig?>>
  serverProvider;
  final List<_TestSocketService> services = <_TestSocketService>[];

  ProviderContainer createContainer({
    ChatHandoffCoordinator? handoffCoordinator,
  }) {
    return ProviderContainer(
      overrides: [
        if (handoffCoordinator != null)
          chatHandoffCoordinatorProvider.overrideWithValue(handoffCoordinator),
        reviewerModeProvider.overrideWithValue(false),
        isAuthenticatedProvider2.overrideWith(
          (ref) => ref.watch(authProvider).authenticated,
        ),
        authTokenProvider3.overrideWith((ref) => ref.watch(authProvider).token),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(authProvider).epoch,
        ),
        activeServerProvider.overrideWith((ref) => ref.watch(serverProvider)),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        socketTransportOptionsProvider.overrideWithValue(
          const SocketTransportAvailability(
            allowPolling: true,
            allowWebsocketOnly: true,
          ),
        ),
        connectivityStatusProvider.overrideWithValue(ConnectivityStatus.online),
        socketServiceFactoryProvider.overrideWithValue(({
          required serverConfig,
          required authToken,
          required websocketOnly,
          required allowWebsocketUpgrade,
          required allowPolling,
        }) {
          final service = _TestSocketService(
            serverConfig: serverConfig,
            authToken: authToken,
            websocketOnly: websocketOnly,
            allowWebsocketUpgrade: allowWebsocketUpgrade,
            allowPolling: allowPolling,
          );
          services.add(service);
          return service;
        }),
      ],
    );
  }

  void setAuth(ProviderContainer container, _TestAuthState auth) {
    container.read(authProvider.notifier).set(auth);
  }

  void setServer(ProviderContainer container, Future<ServerConfig?> server) {
    container.read(serverProvider.notifier).set(server);
  }
}

final class _AuthNotifier extends Notifier<_TestAuthState> {
  _AuthNotifier(this.initial);

  final _TestAuthState initial;

  @override
  _TestAuthState build() => initial;

  void set(_TestAuthState next) => state = next;
}

final class _ServerFutureNotifier extends Notifier<Future<ServerConfig?>> {
  _ServerFutureNotifier(this.initial);

  final Future<ServerConfig?> initial;

  @override
  Future<ServerConfig?> build() => initial;

  void set(Future<ServerConfig?> next) => state = next;
}

final class _TestSocketService implements SocketService {
  _TestSocketService({
    required this.serverConfig,
    required this.authToken,
    required this.websocketOnly,
    required this.allowWebsocketUpgrade,
    required this.allowPolling,
  });

  @override
  final ServerConfig serverConfig;
  @override
  final String authToken;
  @override
  final bool websocketOnly;
  @override
  final bool allowWebsocketUpgrade;
  @override
  bool allowPolling;

  int connectCalls = 0;
  int disposeCalls = 0;
  final renewedTokens = <String?>[];

  @override
  void updateAuthToken(String? token) => renewedTokens.add(token);
  SocketChatHandoffHandler? handoffHandler;

  @override
  set chatHandoffHandler(SocketChatHandoffHandler? handler) =>
      handoffHandler = handler;

  @override
  Future<void> connect({bool force = false}) async {
    connectCalls += 1;
  }

  @override
  void connectBestEffort({bool force = false, required String reason}) {
    connectCalls += 1;
  }

  @override
  void dispose() {
    disposeCalls += 1;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// An Open WebUI 0.14.2 access token for [session], unsigned.
String _sessionToken(String session, int exp) {
  String segment(Object json) =>
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
  return '${segment({'alg': 'HS256'})}.'
      '${segment({'id': 'user-1', 'sid': session, 'typ': 'session', 'exp': exp})}'
      '.signature';
}

Future<void> _flushMicrotasks() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}
