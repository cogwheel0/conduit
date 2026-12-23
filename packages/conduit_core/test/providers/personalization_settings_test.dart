import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show openWebUiSettingsOwnerKey, openWebUiUserSettingsCacheProvider;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _serverConfig = ServerConfig(
  id: 'test-server',
  name: 'Test Server',
  url: 'https://example.com',
  isActive: true,
);

/// PersonalizationSettings over a server with Interface defaults: what each
/// write stores, and what the provider shows after it.
void main() {
  test('a first local pin can be undone before opening settings', () async {
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) => null),
        appSettingsProvider.overrideWith(
          () => _TestAppSettingsNotifier(
            const AppSettings(pinnedModels: ['oak']),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final pins = container.read(personalizationSettingsProvider.notifier);
    await pins.togglePinnedModel('elm');
    check(container.read(effectivePinnedModelIdsProvider))
        .deepEquals(['oak', 'elm']);
    await pins.togglePinnedModel('elm');
    check(container.read(effectivePinnedModelIdsProvider)).deepEquals(['oak']);
  });

  // What a message sent offline, or while the server is slow, is sent with.
  for (final (:readBack, :kept) in const [
    (readBack: true, kept: true),
    (readBack: true, kept: false),
    (readBack: false, kept: true),
    (readBack: false, kept: false),
  ]) {
    test('a new system prompt is in the settings kept for later messages'
        '${kept ? '' : ', with none kept yet'}'
        '${readBack ? '' : ', though it could not be read back'}', () async {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({
          PreferenceKeys.activeServerId: _serverConfig.id,
        }),
      );
      addTearDown(PreferencesStore.debugReset);
      final before = <String, dynamic>{
        'ui': <String, dynamic>{
          'system': 'Answer briefly.',
          'params': <String, dynamic>{'temperature': 0.3},
        },
      };
      final server = FakeUserSettingsServer(before);
      final api = ApiService(
        serverConfig: _serverConfig,
        workerManager: WorkerManager(),
        authToken: 'account-a',
      )..dio.httpClientAdapter = server;
      addTearDown(api.dispose);
      final container = ProviderContainer(
        overrides: [
          ..._overrides(
            api: api,
            appSettings: const AppSettings(),
            activeServer: _serverConfig,
          ),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'ada',
              username: 'ada',
              email: 'ada@example.com',
              role: 'user',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(personalizationSettingsProvider.future);
      final notifier = container.read(personalizationSettingsProvider.notifier);
      final cache = container.read(openWebUiUserSettingsCacheProvider);
      final owner = openWebUiSettingsOwnerKey(container, api)!;
      if (kept) cache.remember(owner, before);
      server.failGetsAfterPost = !readBack;

      await notifier.setSystemPrompt(' Answer at length. ');
      check(cache.recall(owner)).isNotNull()
        ..has((c) => c.systemPrompt, 'prompt').equals('Answer at length.')
        ..has((c) => c.params, 'params').deepEquals({'temperature': 0.3});

      server.failGetsAfterPost = false;
      await notifier.setSystemPrompt(null);
      check(cache.recall(owner)).isNotNull()
        ..has((c) => c.systemPrompt, 'prompt').isNull()
        ..has((c) => c.params, 'params').deepEquals({'temperature': 0.3});
    });
  }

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

    for (final (own, shown) in [(null, true), (false, false)]) {
      test('Memory set to $own shows $shown after a config read turns the '
          "server's default on", () async {
        final config = <String, dynamic>{
          'version': '0.13.5',
          'features': <String, dynamic>{'enable_memories': false},
        };
        final server = FakeUserSettingsServer(<String, dynamic>{
          'ui': <String, dynamic>{'memory': ?own},
        });
        final api = ApiService(
          serverConfig: _serverConfig,
          workerManager: WorkerManager(),
          authToken: 'account-a',
        )..dio.httpClientAdapter = _ConfigRoute(config, server);
        addTearDown(api.dispose);
        final container = _container(
          api: api,
          appSettings: const AppSettings(),
          activeServer: _serverConfig,
        );
        addTearDown(container.dispose);
        await container.read(personalizationSettingsProvider.future);

        (config['features'] as Map<String, dynamic>)['enable_memories'] = true;
        await api.getBackendConfig();

        check(container.read(personalizationSettingsProvider).requireValue)
            .has((s) => s.memoryEnabled, 'memoryEnabled')
            .equals(shown);
      });
    }

    test('a load that finishes after a new client took over shows that '
        "client's memory default", () async {
      ApiService client(bool memoryDefault, FakeUserSettingsServer server) =>
          ApiService(
              serverConfig: _serverConfig,
              workerManager: WorkerManager(),
              authToken: 'account-a',
            )
            ..dio.httpClientAdapter = _ConfigRoute(<String, dynamic>{
              'version': '0.13.5',
              'features': <String, dynamic>{'enable_memories': memoryDefault},
            }, server);
      final first = FakeUserSettingsServer(<String, dynamic>{});
      final a = client(false, first);
      addTearDown(a.dispose);
      final b = client(true, FakeUserSettingsServer(<String, dynamic>{}));
      addTearDown(b.dispose);
      await b.getBackendConfig();
      final container = _container(
        api: a,
        appSettings: const AppSettings(),
        activeServer: _serverConfig,
      );
      addTearDown(container.dispose);
      await container.read(personalizationSettingsProvider.future);

      first.gateFirstGet();
      final refreshing = container
          .read(personalizationSettingsProvider.notifier)
          .refresh();
      await first.firstGetEntered.future;
      container.updateOverrides(
        _overrides(
          api: b,
          appSettings: const AppSettings(),
          activeServer: _serverConfig,
        ),
      );
      check(container.read(apiServiceProvider)).identicalTo(b);
      first.releaseFirstGet.complete();
      await refreshing;

      check(container.read(personalizationSettingsProvider).requireValue)
          .has((s) => s.memoryEnabled, 'memoryEnabled')
          .isTrue();
    });
  });
}

/// Answers `/api/config` with [config] as it stands at each read, and
/// everything else from [settings].
final class _ConfigRoute implements HttpClientAdapter {
  _ConfigRoute(this.config, this.settings);

  final Map<String, dynamic> config;
  final FakeUserSettingsServer settings;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.path != '/api/config') {
      return settings.fetch(options, requestStream, cancelFuture);
    }
    return ResponseBody.fromString(
      jsonEncode(config),
      200,
      headers: <String, List<String>>{
        Headers.contentTypeHeader: <String>[Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

ProviderContainer _container({
  required ApiService api,
  required AppSettings appSettings,
  required ServerConfig activeServer,
}) => ProviderContainer(
  overrides: _overrides(
    api: api,
    appSettings: appSettings,
    activeServer: activeServer,
  ),
);

List<Override> _overrides({
  required ApiService api,
  required AppSettings appSettings,
  required ServerConfig activeServer,
}) => [
  apiServiceProvider.overrideWithValue(api),
  appSettingsProvider.overrideWith(() => _TestAppSettingsNotifier(appSettings)),
  activeServerProvider.overrideWith((ref) => activeServer),
];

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
