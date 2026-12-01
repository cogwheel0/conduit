import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _serverConfig = ServerConfig(
  id: 'test-server',
  name: 'Test Server',
  url: 'https://example.com',
  isActive: true,
);

const _secondServerConfig = ServerConfig(
  id: 'second-server',
  name: 'Second Server',
  url: 'https://second.example.com',
  isActive: true,
);

void main() {
  group('PersonalizationSettings pinned models', () {
    // Settings land under the stored active account, as in the app.
    setUp(() {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({PreferenceKeys.activeServerId: _serverConfig.id}),
      );
    });
    tearDown(PreferencesStore.debugReset);

    // Storage can count the only account active with no id stored for it.
    test('a settings read keeps its pins with no active account stored',
        () async {
      await PreferencesStore.put(PreferenceKeys.activeServerId, null);
      final api = _PinnedModelsApiService(delaySettingsReads: true);
      addTearDown(api.dispose);
      final container = _container(
        api: api,
        appSettings: const AppSettings(),
        activeServer: _serverConfig,
      );
      addTearDown(container.dispose);
      await container.read(activeServerProvider.future);

      final read = container.read(personalizationSettingsProvider.future);
      await api.waitForSettingsReadCount(1);
      api.completeSettingsRead(0, ['server-a-pin']);
      await read;
      await _flushMicrotasks();

      check(container.read(appSettingsProvider).pinnedModels)
          .deepEquals(['server-a-pin']);
    });

    // A switch stores the next account before the API client is rebuilt.
    test('a settings read finishing as the account changes keeps its pins '
        'with its account', () async {
      final api = _PinnedModelsApiService(delaySettingsReads: true);
      addTearDown(api.dispose);
      final container = _container(
        api: api,
        appSettings: const AppSettings(),
        activeServer: _serverConfig,
      );
      addTearDown(container.dispose);

      final read = container.read(personalizationSettingsProvider.future);
      await api.waitForSettingsReadCount(1);
      await PreferencesStore.put(
        PreferenceKeys.activeServerId,
        _secondServerConfig.id,
      );
      api.completeSettingsRead(0, ['server-a-pin']);
      await read;
      await _flushMicrotasks();

      check(container.read(appSettingsProvider).pinnedModels).isEmpty();
    });

    test('no-API toggle preserves existing local pins', () async {
      final container = _container(
        api: null,
        appSettings: const AppSettings(pinnedModels: ['local-a']),
        activeServer: null,
      );
      addTearDown(container.dispose);

      final initial = await container.read(
        personalizationSettingsProvider.future,
      );
      check(initial.pinnedModelIds).deepEquals(['local-a']);

      await container
          .read(personalizationSettingsProvider.notifier)
          .togglePinnedModel('local-b');

      check(
        container
            .read(personalizationSettingsProvider)
            .requireValue
            .pinnedModelIds,
      ).deepEquals(['local-a', 'local-b']);
      check(container.read(appSettingsProvider).pinnedModels)
          .deepEquals(['local-a', 'local-b']);
    });

    test('stale server response cannot overwrite latest pin intent', () async {
      final api = _PinnedModelsApiService();
      addTearDown(api.dispose);
      final container = _container(
        api: api,
        appSettings: const AppSettings(),
        activeServer: _serverConfig,
      );
      addTearDown(container.dispose);

      await container.read(personalizationSettingsProvider.future);
      final notifier = container.read(personalizationSettingsProvider.notifier);

      final firstWrite = notifier.setPinnedModels(['first']);
      await api.waitForRequestCount(1);

      final secondWrite = notifier.setPinnedModels(['second']);
      await api.waitForRequestCount(2);

      api.completeRequest(1, ['second']);
      await secondWrite;

      api.completeRequest(0, ['first']);
      await firstWrite;

      check(
        container
            .read(personalizationSettingsProvider)
            .requireValue
            .pinnedModelIds,
      ).deepEquals(['second']);
      check(container.read(appSettingsProvider).pinnedModels)
          .deepEquals(['second']);
    });

    test(
      'stale settings read cannot overwrite optimistic pin intent',
      () async {
        final api = _PinnedModelsApiService(delaySettingsReads: true);
        addTearDown(api.dispose);
        final container = _container(
          api: api,
          appSettings: const AppSettings(),
          activeServer: _serverConfig,
        );
        addTearDown(container.dispose);

        final initialRead = container.read(
          personalizationSettingsProvider.future,
        );
        await api.waitForSettingsReadCount(1);

        final pinWrite = container
            .read(personalizationSettingsProvider.notifier)
            .setPinnedModels(['new-pin']);
        await api.waitForRequestCount(1);

        check(
          container
              .read(personalizationSettingsProvider)
              .requireValue
              .pinnedModelIds,
        ).deepEquals(['new-pin']);
        check(container.read(effectivePinnedModelIdsProvider))
            .deepEquals(['new-pin']);

        api.completeSettingsRead(0, ['old-pin']);
        final loaded = await initialRead;

        check(loaded.pinnedModelIds).deepEquals(['new-pin']);
        check(
          container
              .read(personalizationSettingsProvider)
              .requireValue
              .pinnedModelIds,
        ).deepEquals(['new-pin']);
        check(container.read(appSettingsProvider).pinnedModels)
            .deepEquals(['new-pin']);

        api.completeRequest(0, ['new-pin']);
        await pinWrite;
      },
    );

    test(
      'server toggle while loading does not post pins from previous server',
      () async {
        final firstApi = _PinnedModelsApiService(
          delaySettingsReads: true,
          serverConfig: _serverConfig,
        );
        final secondApi = _PinnedModelsApiService(
          delaySettingsReads: true,
          serverConfig: _secondServerConfig,
        );
        addTearDown(firstApi.dispose);
        addTearDown(secondApi.dispose);
        final activeServer =
            NotifierProvider<_ActiveServerNotifier, ServerConfig?>(
              () => _ActiveServerNotifier(_serverConfig),
            );
        final container = _container(
          api: null,
          apiOverride: (ref) {
            final server = ref.watch(activeServer);
            return switch (server?.id) {
              'test-server' => firstApi,
              'second-server' => secondApi,
              _ => null,
            };
          },
          appSettings: const AppSettings(pinnedModels: ['previous-pin']),
          activeServer: _serverConfig,
          activeServerOverride: activeServer,
        );
        addTearDown(container.dispose);

        final initialRead = container.read(
          personalizationSettingsProvider.future,
        );
        await firstApi.waitForSettingsReadCount(1);
        firstApi.completeSettingsRead(0, ['previous-pin']);
        await initialRead;

        container.read(activeServer.notifier).set(_secondServerConfig);
        final switchedRead = container.read(
          personalizationSettingsProvider.future,
        );
        await secondApi.waitForSettingsReadCount(1);

        check(container.read(canTogglePinnedModelsProvider)).isFalse();
        check(container.read(effectivePinnedModelIdsProvider))
            .deepEquals(['previous-pin']);

        final pinResult = await container
            .read(personalizationSettingsProvider.notifier)
            .togglePinnedModel('second-pin');
        await _flushMicrotasks();

        check(pinResult.pinnedModelIds).isEmpty();
        check(secondApi.requestCount).equals(0);
        check(container.read(appSettingsProvider).pinnedModels)
            .deepEquals(['previous-pin']);

        secondApi.completeSettingsRead(0, ['server-b-pin']);
        final loaded = await switchedRead;

        check(loaded.pinnedModelIds).deepEquals(['server-b-pin']);
        check(
          container
              .read(personalizationSettingsProvider)
              .requireValue
              .pinnedModelIds,
        ).deepEquals(['server-b-pin']);
        await _flushMicrotasks();
        check(container.read(appSettingsProvider).pinnedModels)
            .deepEquals(['server-b-pin']);
        check(container.read(canTogglePinnedModelsProvider)).isTrue();
      },
    );

    test(
      'API loading with local pinned cache disables toggle writes',
      () async {
        final api = _PinnedModelsApiService(
          delaySettingsReads: true,
          serverConfig: _serverConfig,
        );
        addTearDown(api.dispose);
        final container = _container(
          api: api,
          appSettings: const AppSettings(pinnedModels: ['cached-pin']),
          activeServer: _serverConfig,
        );
        addTearDown(container.dispose);

        final initialRead = container.read(
          personalizationSettingsProvider.future,
        );
        await api.waitForSettingsReadCount(1);

        check(container.read(effectivePinnedModelIdsProvider))
            .deepEquals(['cached-pin']);
        check(container.read(canTogglePinnedModelsProvider)).isFalse();

        final unpinResult = await container
            .read(personalizationSettingsProvider.notifier)
            .togglePinnedModel('cached-pin');
        await _flushMicrotasks();

        check(unpinResult.pinnedModelIds).isEmpty();
        check(api.requestCount).equals(0);
        check(container.read(appSettingsProvider).pinnedModels)
            .deepEquals(['cached-pin']);

        api.completeSettingsRead(0, ['server-pin']);
        final loaded = await initialRead;

        check(loaded.pinnedModelIds).deepEquals(['server-pin']);
        await _flushMicrotasks();
        check(container.read(appSettingsProvider).pinnedModels)
            .deepEquals(['server-pin']);
        check(container.read(canTogglePinnedModelsProvider)).isTrue();
      },
    );

    test('write response after server switch does not overwrite active server pins', () async {
      final firstApi = _PinnedModelsApiService(serverConfig: _serverConfig);
      final secondApi = _PinnedModelsApiService(
        delaySettingsReads: true,
        serverConfig: _secondServerConfig,
      );
      addTearDown(firstApi.dispose);
      addTearDown(secondApi.dispose);
      final activeServer =
          NotifierProvider<_ActiveServerNotifier, ServerConfig?>(
            () => _ActiveServerNotifier(_serverConfig),
          );
      final container = _container(
        api: null,
        apiOverride: (ref) {
          final server = ref.watch(activeServer);
          return switch (server?.id) {
            'test-server' => firstApi,
            'second-server' => secondApi,
            _ => null,
          };
        },
        appSettings: const AppSettings(),
        activeServer: _serverConfig,
        activeServerOverride: activeServer,
      );
      addTearDown(container.dispose);

      await container.read(personalizationSettingsProvider.future);

      final writeOnFirstServer = container
          .read(personalizationSettingsProvider.notifier)
          .setPinnedModels(['server-a-pin']);
      await firstApi.waitForRequestCount(1);
      check(firstApi.requestModelIds(0)).deepEquals(['server-a-pin']);

      container.read(activeServer.notifier).set(_secondServerConfig);
      final switchedRead = container.read(
        personalizationSettingsProvider.future,
      );
      await secondApi.waitForSettingsReadCount(1);
      secondApi.completeSettingsRead(0, ['server-b-pin']);
      final loaded = await switchedRead;

      check(loaded.pinnedModelIds).deepEquals(['server-b-pin']);
      await _flushMicrotasks();
      check(container.read(appSettingsProvider).pinnedModels)
          .deepEquals(['server-b-pin']);

      firstApi.completeRequest(0, ['server-a-pin']);
      final staleWriteResult = await writeOnFirstServer;

      check(staleWriteResult.pinnedModelIds).deepEquals(['server-b-pin']);
      check(
        container
            .read(personalizationSettingsProvider)
            .requireValue
            .pinnedModelIds,
      ).deepEquals(['server-b-pin']);
      await _flushMicrotasks();
      check(container.read(appSettingsProvider).pinnedModels)
          .deepEquals(['server-b-pin']);
    });

    test(
      'settings read after server switch does not overwrite active server pins',
      () async {
        final firstApi = _PinnedModelsApiService(
          delaySettingsReads: true,
          serverConfig: _serverConfig,
        );
        final secondApi = _PinnedModelsApiService(
          delaySettingsReads: true,
          serverConfig: _secondServerConfig,
        );
        addTearDown(firstApi.dispose);
        addTearDown(secondApi.dispose);
        final activeServer =
            NotifierProvider<_ActiveServerNotifier, ServerConfig?>(
              () => _ActiveServerNotifier(_serverConfig),
            );
        final container = _container(
          api: null,
          apiOverride: (ref) {
            final server = ref.watch(activeServer);
            return switch (server?.id) {
              'test-server' => firstApi,
              'second-server' => secondApi,
              _ => null,
            };
          },
          appSettings: const AppSettings(),
          activeServer: _serverConfig,
          activeServerOverride: activeServer,
        );
        addTearDown(container.dispose);

        final readOnFirstServer = container.read(
          personalizationSettingsProvider.future,
        );
        await firstApi.waitForSettingsReadCount(1);

        container.read(activeServer.notifier).set(_secondServerConfig);
        final switchedRead = container.read(
          personalizationSettingsProvider.future,
        );
        await secondApi.waitForSettingsReadCount(1);

        secondApi.completeSettingsRead(0, ['server-b-pin']);
        final loaded = await switchedRead;

        check(loaded.pinnedModelIds).deepEquals(['server-b-pin']);
        await _flushMicrotasks();
        check(container.read(appSettingsProvider).pinnedModels)
            .deepEquals(['server-b-pin']);

        firstApi.completeSettingsRead(0, ['server-a-pin']);
        final staleReadResult = await readOnFirstServer;

        check(staleReadResult.pinnedModelIds).deepEquals(['server-b-pin']);
        check(
          container
              .read(personalizationSettingsProvider)
              .requireValue
              .pinnedModelIds,
        ).deepEquals(['server-b-pin']);
        await _flushMicrotasks();
        check(container.read(appSettingsProvider).pinnedModels)
            .deepEquals(['server-b-pin']);
      },
    );
  });

  group('PersonalizationSettings with server Interface defaults', () {
    setUp(() {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({
          PreferenceKeys.activeServerId: _serverConfig.id,
        }),
      );
    });
    tearDown(PreferencesStore.debugReset);

    test('a write stores only its own setting, and the defaults the account '
        'has not set still show as in effect', () async {
      final server =
          FakeUserSettingsServer(<String, dynamic>{
              'ui': <String, dynamic>{'theme': 'dark'},
            })
            ..interfaceDefaults = const <String, dynamic>{
              'system': 'Reply in one paragraph.',
              'pinnedModels': <String>['model-house'],
              'memory': true,
            };
      final api = ApiService(
        serverConfig: _serverConfig,
        workerManager: WorkerManager(),
        authToken: 'account-a',
      )..dio.httpClientAdapter = server;
      addTearDown(api.dispose);
      final container = _container(
        api: api,
        appSettings: const AppSettings(),
        activeServer: _serverConfig,
      );
      addTearDown(container.dispose);
      await container.read(personalizationSettingsProvider.future);
      final notifier = container.read(personalizationSettingsProvider.notifier);

      await notifier.setMemoryEnabled(false);
      await notifier.setSystemPrompt(null);

      check(server.settings['ui'] as Map<String, dynamic>)
          .deepEquals({'theme': 'dark', 'memory': false});
      final shown = container
          .read(personalizationSettingsProvider)
          .requireValue;
      check(shown.memoryEnabled).isFalse();
      check(shown.systemPrompt).equals('Reply in one paragraph.');
      check(shown.pinnedModelIds).deepEquals(['model-house']);
    });

    test('a write whose read back fails keeps the defaults shown', () async {
      final server =
          FakeUserSettingsServer(<String, dynamic>{
              'ui': <String, dynamic>{'theme': 'dark'},
            })
            ..interfaceDefaults = const <String, dynamic>{
              'pinnedModels': <String>['model-house'],
            };
      final api = ApiService(
        serverConfig: _serverConfig,
        workerManager: WorkerManager(),
        authToken: 'account-a',
      )..dio.httpClientAdapter = server;
      addTearDown(api.dispose);
      final container = _container(
        api: api,
        appSettings: const AppSettings(),
        activeServer: _serverConfig,
      );
      addTearDown(container.dispose);
      await container.read(personalizationSettingsProvider.future);
      server.failGetsAfterPost = true;

      final notifier = container.read(personalizationSettingsProvider.notifier);
      await notifier.setMemoryEnabled(true);
      await notifier.setSystemPrompt('   ');
      await notifier.setReasoningEffort(' high ');

      final shown = container
          .read(personalizationSettingsProvider)
          .requireValue;
      check(shown.memoryEnabled).isTrue();
      check(shown.pinnedModelIds).deepEquals(['model-house']);
      // What was stored, as the server keeps it.
      check(shown.systemPrompt).isNull();
      check(shown.reasoningEffort).equals('high');
    });

    test(
      'pins saved but not read back keep a change shown meanwhile',
      () async {
        final server = FakeUserSettingsServer(<String, dynamic>{
          'ui': <String, dynamic>{'memory': true},
        })..gateFirstPost();
        final api = ApiService(
          serverConfig: _serverConfig,
          workerManager: WorkerManager(),
          authToken: 'account-a',
        )..dio.httpClientAdapter = server;
        addTearDown(api.dispose);
        final container = _container(
          api: api,
          appSettings: const AppSettings(),
          activeServer: _serverConfig,
        );
        addTearDown(container.dispose);
        await container.read(personalizationSettingsProvider.future);
        final notifier = container.read(
          personalizationSettingsProvider.notifier,
        );

        final pins = notifier.setPinnedModels(['model-b']);
        await server.postEntered.future;
        // Memory is turned off elsewhere, and a refresh shows it.
        (server.settings['ui'] as Map<String, dynamic>)['memory'] = false;
        await notifier.refresh();
        server.failGetsAfterPost = true;
        server.releasePost.complete();
        await pins;

        final shown = container
            .read(personalizationSettingsProvider)
            .requireValue;
        check(shown.pinnedModelIds).deepEquals(['model-b']);
        check(shown.memoryEnabled).isFalse();
      },
    );
  });
}

ProviderContainer _container({
  required ApiService? api,
  ApiService? Function(Ref ref)? apiOverride,
  required AppSettings appSettings,
  required ServerConfig? activeServer,
  NotifierProvider<_ActiveServerNotifier, ServerConfig?>? activeServerOverride,
}) {
  return ProviderContainer(
    overrides: [
      if (apiOverride == null)
        apiServiceProvider.overrideWithValue(api)
      else
        apiServiceProvider.overrideWith(apiOverride),
      appSettingsProvider.overrideWith(
        () => _TestAppSettingsNotifier(appSettings),
      ),
      activeServerProvider.overrideWith((ref) {
        final override = activeServerOverride;
        if (override != null) {
          return ref.watch(override);
        }
        return activeServer;
      }),
    ],
  );
}

class _TestAppSettingsNotifier extends AppSettingsNotifier {
  _TestAppSettingsNotifier(this._initial);

  final AppSettings _initial;

  @override
  AppSettings build() => _initial;

  @override
  Future<void> setPinnedModels(List<String> modelIds) async {
    state = state.copyWith(
      pinnedModels: SettingsService.sanitizePinnedModels(modelIds),
    );
  }
}

class _ActiveServerNotifier extends Notifier<ServerConfig?> {
  _ActiveServerNotifier(this._initial);

  final ServerConfig? _initial;

  @override
  ServerConfig? build() => _initial;

  void set(ServerConfig? server) {
    // Stored first, as a switch does; the write applies in memory at once.
    unawaited(PreferencesStore.put(PreferenceKeys.activeServerId, server?.id));
    state = server;
  }
}

class _PinnedModelsApiService extends ApiService {
  _PinnedModelsApiService._(
    this._workerManager, {
    required this.delaySettingsReads,
    required super.serverConfig,
  }) : super(workerManager: _workerManager);

  factory _PinnedModelsApiService({
    bool delaySettingsReads = false,
    ServerConfig serverConfig = _serverConfig,
  }) => _PinnedModelsApiService._(
    WorkerManager(maxConcurrentTasks: 1),
    delaySettingsReads: delaySettingsReads,
    serverConfig: serverConfig,
  );

  final WorkerManager _workerManager;
  final bool delaySettingsReads;
  final List<_SettingsReadRequest> _settingsReadRequests = [];
  final List<void Function()> _settingsReadWaiters = [];
  final List<_PinnedModelsRequest> _requests = [];
  final List<void Function()> _requestWaiters = [];

  @override
  void dispose() {
    super.dispose();
    _workerManager.dispose();
  }

  @override
  Future<ServerUserSettings> getServerUserSettingsModel() {
    if (!delaySettingsReads) {
      return Future.value(const ServerUserSettings());
    }
    final request = _SettingsReadRequest();
    _settingsReadRequests.add(request);
    for (final notify in _settingsReadWaiters.toList(growable: false)) {
      notify();
    }
    return request.completer.future;
  }

  @override
  Future<ServerUserSettings> updateUserPinnedModels(List<String> modelIds) {
    final request = _PinnedModelsRequest(modelIds);
    _requests.add(request);
    for (final notify in _requestWaiters.toList(growable: false)) {
      notify();
    }
    return request.completer.future;
  }

  Future<void> waitForRequestCount(int count) async {
    await _waitForCount(
      count: count,
      currentCount: () => _requests.length,
      waiters: _requestWaiters,
    );
  }

  Future<void> waitForSettingsReadCount(int count) async {
    await _waitForCount(
      count: count,
      currentCount: () => _settingsReadRequests.length,
      waiters: _settingsReadWaiters,
    );
  }

  int get requestCount => _requests.length;

  void completeRequest(int index, List<String> pinnedModelIds) {
    _requests[index].completer.complete(
      ServerUserSettings(pinnedModelIds: pinnedModelIds),
    );
  }

  List<String> requestModelIds(int index) {
    return _requests[index].modelIds;
  }

  void completeSettingsRead(int index, List<String> pinnedModelIds) {
    _settingsReadRequests[index].completer.complete(
      ServerUserSettings(pinnedModelIds: pinnedModelIds),
    );
  }
}

Future<void> _waitForCount({
  required int count,
  required int Function() currentCount,
  required List<void Function()> waiters,
}) async {
  while (currentCount() < count) {
    final completer = Completer<void>();
    void notify() {
      if (!completer.isCompleted) {
        completer.complete();
      }
    }

    waiters.add(notify);
    await completer.future;
    waiters.remove(notify);
  }
}

class _SettingsReadRequest {
  _SettingsReadRequest();

  final Completer<ServerUserSettings> completer =
      Completer<ServerUserSettings>();
}

class _PinnedModelsRequest {
  _PinnedModelsRequest(List<String> modelIds)
    : modelIds = List.unmodifiable(modelIds);

  final List<String> modelIds;
  final Completer<ServerUserSettings> completer =
      Completer<ServerUserSettings>();
}

Future<void> _flushMicrotasks() async {
  await Future<void>.delayed(Duration.zero);
}
