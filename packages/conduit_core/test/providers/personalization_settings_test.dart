import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        OpenWebUiGlobalSettings,
        keepOpenWebUiUserSettings,
        openWebUiSettingsOwnerKey,
        openWebUiUserSettingsCacheProvider;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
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

final class _Proxy implements HttpClientAdapter {
  _Proxy(this.status, this.body);

  final int status;
  final String body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    body,
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
    },
  );

  @override
  void close({bool force = false}) {}
}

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

  // What a message sent offline, or while the server is slow, is sent with:
  // [kept] before the save, [readBack] once the settings in effect are read
  // again, and until then, or if that fails, nothing made up from the save.
  const prompt = 'Answer briefly.';
  const house = 'Reply in one paragraph.';
  const cool = {'temperature': 0.3};
  for (final (what, :own, :kept, :saved, :readBack) in [
    (
      'a new prompt',
      own: prompt,
      kept: (params: cool, systemPrompt: prompt),
      saved: ' Answer at length. ',
      readBack: (params: cool, systemPrompt: 'Answer at length.'),
    ),
    (
      'a new prompt, with nothing kept',
      own: prompt,
      kept: null,
      saved: 'Answer at length.',
      readBack: (params: cool, systemPrompt: 'Answer at length.'),
    ),
    // Whether the server has one of its own shows once it is read.
    (
      'a prompt taken away',
      own: prompt,
      kept: (params: cool, systemPrompt: prompt),
      saved: null,
      readBack: (params: cool, systemPrompt: house),
    ),
    (
      'a prompt taken away, with nothing kept',
      own: prompt,
      kept: null,
      saved: null,
      readBack: (params: cool, systemPrompt: house),
    ),
    (
      "no prompt where the server's was in effect",
      own: null,
      kept: (params: cool, systemPrompt: house),
      saved: '',
      readBack: (params: cool, systemPrompt: house),
    ),
  ]) {
    for (final fails in [false, true]) {
      test('$what is what later messages go by'
          '${fails ? ', though it could not be read back' : ''}', () async {
        PreferencesStore.debugOverride(
          InMemoryKeyValueStore({
            PreferenceKeys.activeServerId: _serverConfig.id,
          }),
        );
        addTearDown(PreferencesStore.debugReset);
        final server =
            FakeUserSettingsServer({
                'ui': {'system': ?own, 'params': cool},
                // Older, and outranked by those in `ui`.
                'params': {'temperature': 0.9},
              })
              ..interfaceDefaults = const {'system': house}
              ..failGetsAfterPost = fails;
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
        keepOpenWebUiUserSettings(container, api);
        final cache = container.read(openWebUiUserSettingsCacheProvider);
        final owner = openWebUiSettingsOwnerKey(container, api)!;
        if (kept != null) {
          cache.remember(owner, {
            'ui': {'params': kept.params, 'system': kept.systemPrompt},
          });
        }
        void goesBy(
          OpenWebUiGlobalSettings? now,
          OpenWebUiGlobalSettings? expected,
        ) {
          check(now?.systemPrompt).equals(expected?.systemPrompt);
          if (expected == null) {
            check(now).isNull();
          } else {
            check(now?.params).isNotNull().deepEquals(expected.params);
          }
        }

        // A message can be sent while the settings are read back.
        var stored = false;
        OpenWebUiGlobalSettings? meanwhile;
        api.dio.interceptors.add(
          InterceptorsWrapper(
            onRequest: (request, handler) {
              if (stored) meanwhile = cache.recall(owner);
              if (request.method == 'POST') stored = true;
              handler.next(request);
            },
          ),
        );
        await container
            .read(personalizationSettingsProvider.notifier)
            .setSystemPrompt(saved);
        check(stored).isTrue();
        goesBy(meanwhile, null);
        goesBy(cache.recall(owner), fails ? null : readBack);
      });
    }
  }

  for (final (what, status, body, none) in [
    (
      "a proxy's error with a 200",
      200,
      '{"success":false,"error":"upstream unavailable"}',
      false,
    ),
    ("a proxy's empty 204", 204, '', false),
    ('null, from an account that saved nothing,', 200, 'null', true),
  ]) {
    test('$what is ${none ? 'an' : 'no'} answer to a read of the settings',
        () async {
      final api = ApiService(
        serverConfig: _serverConfig,
        workerManager: WorkerManager(),
        authToken: 'account-a',
      )..dio.httpClientAdapter = _Proxy(status, body);
      addTearDown(api.dispose);
      Map<String, dynamic>? told;
      api.onUserSettingsRead = (_) =>
          (settings) => told = settings;
      if (none) {
        check(await api.getUserSettings()).isEmpty();
        check(told).isNotNull().isEmpty();
      } else {
        await check(api.getUserSettings()).throws<DioException>();
        check(told).isNull();
      }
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

    test('a pin the server has is there, though the device refuses its copy',
        () async {
      final server = FakeUserSettingsServer(<String, dynamic>{
        'ui': <String, dynamic>{},
      });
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
        keepsPins: false,
      );
      addTearDown(container.dispose);
      await container.read(personalizationSettingsProvider.future);
      await container
          .read(personalizationSettingsProvider.notifier)
          .togglePinnedModel('oak');
      check(container.read(effectivePinnedModelIdsProvider)).deepEquals(['oak']);
      check(server.settings['ui'] as Map<String, dynamic>)
          .deepEquals({'pinnedModels': ['oak']});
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

    group('shown at once', () {
      late FakeUserSettingsServer server;
      late ProviderContainer container;
      late PersonalizationSettings settings;

      ServerUserSettings shown() =>
          container.read(personalizationSettingsProvider).requireValue;

      setUp(() async {
        server = FakeUserSettingsServer(<String, dynamic>{
          'ui': <String, dynamic>{
            'memory': true,
            'pinnedModels': <String>['model-a'],
          },
        });
        final api = ApiService(
          serverConfig: _serverConfig,
          workerManager: WorkerManager(),
          authToken: 'account-a',
        )..dio.httpClientAdapter = server;
        addTearDown(api.dispose);
        container = _container(
          api: api,
          appSettings: const AppSettings(),
          activeServer: _serverConfig,
        );
        addTearDown(container.dispose);
        await container.read(personalizationSettingsProvider.future);
        settings = container.read(personalizationSettingsProvider.notifier);
      });

      test('Memory moves before its server has answered, and a read from '
          'meanwhile leaves it', () async {
        server.gateFirstPost();
        final pressed = settings.setMemoryEnabled(false);
        check(shown().memoryEnabled).isFalse();
        await server.postEntered.future;
        (server.settings['ui'] as Map<String, dynamic>)['memory'] = true;
        await settings.refresh();
        check(shown().memoryEnabled).isFalse();
        (server.settings['ui'] as Map<String, dynamic>)['memory'] = false;
        server.releasePost.complete();
        await pressed;
        check(shown().memoryEnabled).isFalse();
      });

      test('Memory that is refused goes back, and the rest stays', () async {
        server.refusePosts = 1;
        await check(settings.setMemoryEnabled(false)).throws<Object>();
        check(shown().memoryEnabled).isTrue();
        check(shown().pinnedModelIds).deepEquals(['model-a']);
      });

      for (final refused in [0, 1]) {
        test('Memory pressed twice ends as pressed last'
            '${refused == 0 ? '' : ', the first one refused'}', () async {
          server
            ..refusePosts = refused
            ..gateFirstPost();
          final first = settings.setMemoryEnabled(false)..ignore();
          final last = settings.setMemoryEnabled(true);
          check(shown().memoryEnabled).isTrue();
          await server.postEntered.future;
          server.releasePost.complete();
          await first.then<void>((_) {}, onError: (_) {});
          check(shown().memoryEnabled).isTrue();
          await last;
          check(shown().memoryEnabled).isTrue();
          check((server.settings['ui'] as Map<String, dynamic>)['memory'])
              .equals(true);
        });
      }

      test('a pin that is refused goes back, on the device too, and is told',
          () async {
        server.refusePosts = 1;
        final pinned = settings.togglePinnedModel('model-b');
        check(shown().pinnedModelIds).deepEquals(['model-a', 'model-b']);
        await check(pinned).throws<Object>();
        check(shown().pinnedModelIds).deepEquals(['model-a']);
        await pumpEventQueue();
        check(container.read(appSettingsProvider).pinnedModels)
            .deepEquals(['model-a']);
      });
    });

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

    test("the account's notification switches are taken from its server, but "
        'not over one flipped here while they were read', () async {
      PreferencesStore.debugOverride(
        InMemoryKeyValueStore({
          PreferenceKeys.activeServerId: _serverConfig.id,
        }),
      );
      addTearDown(PreferencesStore.debugReset);
      final server = FakeUserSettingsServer({
        'ui': {'notificationEnabled': false, 'notificationSound': false},
      })..gateFirstGet();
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

      final loaded = container.read(personalizationSettingsProvider.future);
      await server.firstGetEntered.future;
      await container
          .read(appSettingsProvider.notifier)
          .setNotificationsEnabled(true);
      server.releaseFirstGet.complete();
      await loaded;
      await pumpEventQueue();

      check(container.read(appSettingsProvider))
        ..has((s) => s.notificationsEnabled, 'enabled').isTrue()
        ..has((s) => s.notificationSound, 'sound').isFalse();
    });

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
  bool keepsPins = true,
}) => ProviderContainer(
  overrides: _overrides(
    api: api,
    appSettings: appSettings,
    activeServer: activeServer,
    keepsPins: keepsPins,
  ),
);

List<Override> _overrides({
  required ApiService api,
  required AppSettings appSettings,
  required ServerConfig activeServer,
  bool keepsPins = true,
}) => [
  apiServiceProvider.overrideWithValue(api),
  appSettingsProvider.overrideWith(() => _TestAppSettingsNotifier(appSettings, keepsPins)),
  activeServerProvider.overrideWith((ref) => activeServer),
];

class _TestAppSettingsNotifier extends AppSettingsNotifier {
  _TestAppSettingsNotifier(this._initial, [this._keepsPins = true]);

  final AppSettings _initial;
  final bool _keepsPins;

  @override
  AppSettings build() => _initial;

  @override
  Future<void> setPinnedModels(List<String> modelIds) async {
    if (!_keepsPins) throw StateError('full');
    state = state.copyWith(
      pinnedModels: SettingsService.sanitizePinnedModels(modelIds),
    );
  }
}
