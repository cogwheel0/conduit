import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

ServerConfig _account(String url) =>
    ServerConfig(id: 'account', name: 'Home', url: url);

/// The storage of an account whose configuration a test hands out.
final class _Storage implements OptimizedStorageService {
  @override
  bool isUncommittedServerConfigCandidate(ServerConfig config) => false;

  @override
  Future<String?> getActiveServerId() async => 'account';

  @override
  bool get isOpenWebUiParked => false;

  @override
  Future<bool> getReviewerMode() async => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Future<List<ServerConfig>> configs;
  late String token;
  late ProviderContainer container;
  late List<String> sentTo;

  setUp(() {
    configs = Future.value([_account('https://home.test')]);
    token = 'first';
    sentTo = [];
    final workers = WorkerManager(maxConcurrentTasks: 1);
    addTearDown(workers.dispose);
    container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        workerManagerProvider.overrideWithValue(workers),
        serverConfigsProvider.overrideWith((ref) => configs),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWith((ref) => token),
        currentUserProvider2.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> signedIn() => container.read(activeServerProvider.future);
  Object session() => container.read(openWebUiAuthSessionEpochProvider);

  /// As a route change does once the route is chosen: [next] is read.
  void changeRoute(Future<List<ServerConfig>> next) {
    configs = next;
    container.invalidate(serverConfigsProvider);
  }

  Future<void> send(Object session) =>
      sendInOpenWebUiSession(container, session, (api) async {
        sentTo.add(api.baseUrl);
      });

  test('a request made while a route change reads the configuration waits '
      'for the new client', () async {
    await signedIn();
    final asked = session();
    final read = Completer<List<ServerConfig>>();
    changeRoute(read.future);
    // The moment itself: no client, in the same session.
    expect(container.read(apiServiceProvider), isNull);
    expect(session(), same(asked));

    final sending = send(asked);
    await pumpEventQueue();
    expect(sentTo, isEmpty);
    read.complete([_account('https://away.test')]);
    await sending;

    expect(sentTo, ['https://away.test']);
  });

  // A cookie renewal asks for the active account again by name, which a route
  // change does not: Riverpod then keeps the configuration it had, and with
  // it a client with the old cookies.
  group('while a renewal reads the configuration again', () {
    late Object asked;
    late Completer<List<ServerConfig>> read;

    Future<void> renew() async {
      // Made here, in the zone of a test with its own clock.
      configs = Future.value([_account('https://home.test')]);
      await signedIn();
      asked = session();
      read = Completer<List<ServerConfig>>();
      changeRoute(read.future);
      container.invalidate(activeServerProvider);
      expect(container.read(apiServiceProvider)?.baseUrl, 'https://home.test');
    }

    test('a request waits for the client it brings', () async {
      await renew();

      final sending = send(asked);
      await pumpEventQueue();
      expect(sentTo, isEmpty);
      read.complete([_account('https://away.test')]);
      await sending;

      expect(sentTo, ['https://away.test']);
    });

    test('a request goes through the client there when none comes', () {
      fakeAsync((time) {
        unawaited(renew());
        time.flushMicrotasks();
        unawaited(send(asked));
        time.flushMicrotasks();
        expect(sentTo, isEmpty);

        time.elapse(const Duration(seconds: 6));
        expect(sentTo, isEmpty);
        time.elapse(const Duration(seconds: 5));

        expect(sentTo, ['https://home.test']);
      });
    });
  });

  test(
    'a request whose session changes during that wait is not sent',
    () async {
      await signedIn();
      final asked = session();
      final read = Completer<List<ServerConfig>>();
      changeRoute(read.future);
      final refused = expectLater(
        send(asked),
        throwsA(isA<OpenWebUiAccountChangedException>()),
      );

      token = 'second';
      container.invalidate(authTokenProvider3);
      read.complete([_account('https://away.test')]);
      await refused;

      expect(sentTo, isEmpty);
    },
  );

  test('a request for an account that lost its server is refused', () async {
    await signedIn();
    final asked = session();
    changeRoute(Future.value(const []));

    await expectLater(
      send(asked),
      throwsA(isA<OpenWebUiAccountChangedException>()),
    );
    expect(sentTo, isEmpty);
  });

  test('a request is refused when the configuration is never read', () {
    fakeAsync((time) {
      unawaited(signedIn());
      time.flushMicrotasks();
      changeRoute(Completer<List<ServerConfig>>().future);
      Object? refused;
      send(session()).catchError((Object error) {
        refused = error;
      });

      time.elapse(const Duration(seconds: 6));
      expect(refused, isNull);
      time.elapse(const Duration(seconds: 5));

      expect(refused, isA<OpenWebUiAccountChangedException>());
      expect(sentTo, isEmpty);
    });
  });
}
