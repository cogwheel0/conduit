import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/socket_transport_availability.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'account',
  name: 'Home',
  url: 'https://owui.example',
);

const _cached = BackendConfig(serverId: 'account');

final class _Storage implements OptimizedStorageService {
  _Storage([this.saved = _cached]);

  final BackendConfig saved;
  SocketTransportAvailability? transports;

  @override
  Future<BackendConfig?> getLocalBackendConfig() async => saved;

  @override
  SocketTransportAvailability? getLocalTransportOptionsSync() => transports;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

/// The backend config as a test sets it: its answers, and the reload an auth
/// change starts.
final class _Config extends BackendConfigNotifier {
  @override
  Future<BackendConfig?> build() async =>
      const BackendConfig(serverId: 'account', enableWebsocket: false);

  void put(AsyncValue<BackendConfig?> value) => state = value;
}

void main() {
  // #1794: a late refresh's answer, then an auth change's reload of the
  // backend config, can land in one frame. The transports the socket is
  // offered read the same through it, in every state.
  test('the socket transports keep their answer through a refresh and a '
      'reload that do not change it', () async {
    const polling = SocketTransportAvailability(
      allowPolling: true,
      allowWebsocketOnly: false,
    );
    final storage = _Storage()..transports = polling;
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        backendConfigProvider.overrideWith(_Config.new),
      ],
    );
    addTearDown(container.dispose);
    container.listen(socketTransportOptionsProvider, (_, _) {});
    await container.read(backendConfigProvider.future);
    final config = container.read(backendConfigProvider.notifier) as _Config;
    SocketTransportAvailability now() =>
        container.read(socketTransportOptionsProvider);
    check(now()).equals(polling);

    // A late refresh with the same answer, the auth change's reload, then
    // the reload's answer.
    for (final step in <AsyncValue<BackendConfig?>>[
      const AsyncData(
        BackendConfig(
          serverId: 'account',
          enableWebsocket: false,
          version: '0.14.0',
        ),
      ),
      const AsyncLoading(),
      const AsyncData(
        BackendConfig(serverId: 'account', enableWebsocket: false),
      ),
    ]) {
      config.put(step);
      check(now()).equals(polling);
    }

    // A change of answer still reaches it; with nothing cached, a reload
    // offers both transports, as it did.
    config.put(
      const AsyncData(
        BackendConfig(serverId: 'account', enableWebsocket: true),
      ),
    );
    check(now()).equals(
      const SocketTransportAvailability(
        allowPolling: false,
        allowWebsocketOnly: true,
      ),
    );
    storage.transports = null;
    config.put(const AsyncLoading());
    check(now()).equals(
      const SocketTransportAvailability(
        allowPolling: true,
        allowWebsocketOnly: true,
      ),
    );
  });

  test('a refresh behind the cached config that fails raises nothing outside '
      'the provider', () async {
    final workerManager = WorkerManager();
    final api = ApiService(serverConfig: _server, workerManager: workerManager);
    final escaped = <Object>[];
    late ProviderContainer container;
    // The container reports to the zone it was made in, as a host's does.
    runZonedGuarded(() {
      container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(_Storage()),
          apiServiceProvider.overrideWithValue(api),
          // The stored server list cannot be read: the refresh's first
          // step fails, with nobody waiting on it.
          activeServerProvider.overrideWith(
            (ref) => Future<ServerConfig?>.error(StateError('unreadable')),
          ),
        ],
        retry: (_, _) => null,
      );
    }, (error, _) => escaped.add(error));
    addTearDown(() {
      container.dispose();
      api.dispose();
      workerManager.dispose();
    });
    container.listen(backendConfigProvider, (_, _) {});

    final config = await container.read(backendConfigProvider.future);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    check(config)
        .isNotNull()
        .has((c) => c.serverId, 'serverId')
        .equals('account');
    check(escaped).isEmpty();
  });

  // The saved config answers at once while its refresh runs behind it, so a
  // send right after launch must not depend on that refresh.
  for (final refresh in ['still under way', 'failed']) {
    test('a send while the refresh is $refresh follows the saved memory '
        'default, with no config read of its own', () async {
      final workerManager = WorkerManager();
      final server = _Server(failConfig: refresh == 'failed');
      final api =
          ApiService(serverConfig: _server, workerManager: workerManager)
            ..dio.httpClientAdapter = server
            ..dio.interceptors.clear();
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(
            _Storage(
              const BackendConfig(
                serverId: 'account',
                version: '0.13.5',
                enableMemories: true,
              ),
            ),
          ),
          apiServiceProvider.overrideWithValue(api),
          activeServerProvider.overrideWith((ref) => _server),
        ],
        retry: (_, _) => null,
      );
      addTearDown(() {
        server.releaseConfig.complete();
        container.dispose();
        api.dispose();
        workerManager.dispose();
      });
      container.listen(backendConfigProvider, (_, _) {});

      await container.read(backendConfigProvider.future);
      await server.configAsked.future;
      final configReads = server.configReads;
      await api.sendMessageSession(
        messages: const [
          {'role': 'user', 'content': 'When is high tide?'},
        ],
        model: 'tide-model',
        conversationId: 'chat-1',
        responseMessageId: 'assistant-1',
        userSettings: const <String, dynamic>{},
      );

      check(server.completions.single['features'])
          .isA<Map<String, dynamic>>()
          .has((f) => f['memory'], 'memory')
          .equals(true);
      check(server.configReads).equals(configReads);
    });
  }
}

/// `/api/config` as the background refresh finds it: held until
/// [releaseConfig], or failing; a chat completion is accepted and kept.
final class _Server implements HttpClientAdapter {
  _Server({required this.failConfig});

  final bool failConfig;
  final configAsked = Completer<void>();
  final releaseConfig = Completer<void>();
  final paths = <String>[];
  final completions = <Map<String, dynamic>>[];

  int get configReads => paths.where((path) => path == '/api/config').length;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    paths.add(options.path);
    Object body = const <String, dynamic>{};
    var status = 200;
    switch (options.path) {
      case '/api/config':
        if (!configAsked.isCompleted) configAsked.complete();
        if (failConfig) {
          status = 500;
        } else {
          await releaseConfig.future;
        }
      case '/api/chat/completions':
        completions.add(Map<String, dynamic>.from(options.data as Map));
        body = const <String, dynamic>{'task_id': 'task-1', 'status': true};
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: <String, List<String>>{
        Headers.contentTypeHeader: <String>[Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
