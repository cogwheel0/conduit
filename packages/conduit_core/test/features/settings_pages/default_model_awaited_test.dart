import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state.dart' show AuthStatus;
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/models/openwebui_direct_connection.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_cache_store.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/direct_connections/services/direct_provider_adapter.dart';
import 'package:conduit_core/features/settings_pages/settings_page_parts.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:mocktail/mocktail.dart' show Fake;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

final class _Profiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => [
    DirectConnectionProfile(
      id: 'shed',
      name: 'Shed',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: 'https://shed.example/v1',
    ),
  ];
}

/// Says after four seconds that it has [models].
final class _Slow extends Fake implements DirectProviderAdapter {
  _Slow(this.models);

  final List<String> models;

  @override
  String get key => kOpenAiCompatibleAdapterKey;

  @override
  Future<List<DirectRemoteModel>> listModels(DirectConnectionProfile profile) =>
      Future.delayed(
        const Duration(seconds: 4),
        () => [for (final id in models) DirectRemoteModel(id: id)],
      );
}

/// The account's connections, said after two seconds.
final class _Kept extends OpenWebUiDirectConnectionsController {
  _Kept(this.there);

  final bool there;

  @override
  Future<OpenWebUiDirectConnectionsSnapshot?> build() => Future.delayed(
    const Duration(seconds: 2),
    () => OpenWebUiDirectConnectionsSnapshot(
      serverId: 'server',
      accountId: 'user',
      documentRevision: '1',
      ui: const {},
      records: [
        if (there)
          OpenWebUiDirectConnectionRecord(
            index: 0,
            profile: DirectConnectionProfile(
              id: 'pier',
              name: 'Pier',
              adapterKey: kOpenAiCompatibleAdapterKey,
              baseUrl: 'https://pier.example/v1',
              modelIdPrefix: 'pier',
            ),
            revision: '1',
            contentRevision: '1',
            rawConfig: const {},
            authType: 'bearer',
            compatibility: OpenWebUiDirectConnectionCompatibility.compatible,
          ),
      ],
    ),
  );
}

final class _Config extends BackendConfigNotifier {
  @override
  Future<BackendConfig?> build() => Future.delayed(
    const Duration(seconds: 1),
    () =>
        const BackendConfig(serverId: 'server', enableDirectConnections: true),
  );
}

final class _Api extends Fake implements ApiService {
  _Api(String server)
    : serverConfig = ServerConfig(
        id: server,
        name: server,
        url: 'https://$server.example',
      );

  @override
  final ServerConfig serverConfig;
}

final _serverInUse = NotifierProvider<_ServerInUse, String>(_ServerInUse.new);

final class _ServerInUse extends Notifier<String> {
  @override
  String build() => 'quay';

  void use(String server) => state = server;
}

final class _Listed extends Models {
  @override
  bool get openWebUiHasAnswered => true;

  @override
  Future<List<Model>> build() async =>
      ref.watch(directModelDiscoveryProvider).value?.models ?? const [];
}

void main() {
  for (final (how, saved) in [
    ('by its own id', DirectModelId.encode('pier', 'cove')),
    ('by the id Open WebUI knows it by', 'pier.cove'),
  ]) {
    for (final there in [true, false]) {
      fakeTimeTest('a default of a connection kept in the account, saved $how, '
          'is awaited until ${there ? 'that one has answered' : 'the account '
                    'has said that it keeps none'}', () async {
        final container = ProviderContainer(
          retry: (_, _) => null,
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            isAuthenticatedProvider2.overrideWithValue(true),
            isAuthLoadingProvider2.overrideWithValue(false),
            authStatusProvider.overrideWithValue(AuthStatus.authenticated),
            primaryAccountKindProvider.overrideWithValue(
              PrimaryAccountKind.openWebUi,
            ),
            modelsProvider.overrideWith(_Listed.new),
            backendConfigProvider.overrideWith(_Config.new),
            openWebUiDirectConnectionsAvailableProvider.overrideWith(
              (ref) => ref.watch(backendConfigProvider).value != null,
            ),
            openWebUiDirectConnectionsProvider.overrideWith(() => _Kept(there)),
            appSettingsProvider.overrideWithValue(
              AppSettings(defaultModel: saved),
            ),
            directConnectionProfilesProvider.overrideWith(_Profiles.new),
            directDeviceTrustKeyProvider.overrideWith(
              (ref) async => List.filled(32, 7),
            ),
            directProviderAdapterRegistryProvider.overrideWithValue(
              DirectProviderAdapterRegistry([
                _Slow(const ['cove']),
              ]),
            ),
            directModelCacheStoreProvider.overrideWithValue(
              DirectModelCacheStore(
                read: () async => null,
                write: (_) async {},
                delete: () async {},
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        final said = <bool>[];
        container
          ..listen(
            defaultModelAwaitedProvider,
            (_, awaited) => said.add(awaited),
            fireImmediately: true,
          )
          ..listen(listedDefaultModelIdProvider, (_, _) {});
        bool awaited() => container.read(defaultModelAwaitedProvider);
        check(awaited()).isTrue();
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        check(awaited()).isTrue();
        await Future<void>.delayed(const Duration(seconds: 2));
        check(awaited()).equals(there);
        await Future<void>.delayed(const Duration(seconds: 10));
        check(awaited()).isFalse();
        // It was told once: no word came and went meanwhile.
        check(said).deepEquals([true, false]);
        check(container.read(listedDefaultModelIdProvider))
            .equals(there ? DirectModelId.encode('pier', 'cove') : saved);
      });
    }
  }

  fakeTimeTest('a default that is gone is awaited only until the configuration '
      'is there, where that says nothing of Direct connections, and again with '
      'another server until its own is', () async {
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        isAuthenticatedProvider2.overrideWithValue(true),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(AuthStatus.authenticated),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        modelsProvider.overrideWith(_Listed.new),
        apiServiceProvider.overrideWith((ref) => _Api(ref.watch(_serverInUse))),
        backendConfigProvider.overrideWithBuild((ref, _) {
          final server = ref.watch(_serverInUse);
          return Future.delayed(
            const Duration(seconds: 1),
            // As Open WebUI 0.14.3 has it, which keeps none.
            () => BackendConfig.fromJson(const {
              'version': '0.14.3',
              'features': {'tether': true, 'enable_folders': true},
            }).copyWith(serverId: server),
          );
        }),
        openWebUiDirectConnectionsAvailableProvider.overrideWithValue(false),
        appSettingsProvider.overrideWithValue(
          const AppSettings(defaultModel: 'harbour-desk'),
        ),
        directModelDiscoveryProvider.overrideWithBuild(
          (_, _) async => DirectModelDiscoveryState(),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(defaultModelAwaitedProvider, (_, _) {});
    bool awaited() => container.read(defaultModelAwaitedProvider);
    for (final server in ['quay', 'lock']) {
      container.read(_serverInUse.notifier).use(server);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (server == 'lock') {
        check(container.read(backendConfigProvider).value?.serverId)
            .equals('quay');
      }
      check(awaited()).isTrue();
      await Future<void>.delayed(const Duration(seconds: 1));
      check(awaited()).isFalse();
    }
  });

  final cove = DirectModelId.encode('shed', 'cove');
  for (final (what, before, refreshed) in [
    ('as its first list is asked for again', null, true),
    ('over the kept list of before, without the model', ['reef'], false),
  ]) {
    for (final (answer, listed) in [
      (['reef', 'cove'], true),
      (['reef'], false),
    ]) {
      fakeTimeTest('a Direct default is awaited until its connection answers '
          '${listed ? 'with' : 'without'} it, $what', () async {
        final kept = <String>[];
        Future<ProviderContainer> start(List<String> models) async {
          final container = ProviderContainer(
            retry: (_, _) => null,
            overrides: [
              reviewerModeProvider.overrideWithValue(false),
              modelsProvider.overrideWithBuild((_, _) async => const []),
              openWebUiDirectConnectionsAvailableProvider.overrideWithValue(
                false,
              ),
              appSettingsProvider.overrideWithValue(
                AppSettings(defaultModel: cove),
              ),
              directConnectionProfilesProvider.overrideWith(_Profiles.new),
              directDeviceTrustKeyProvider.overrideWith(
                (ref) async => List.filled(32, 7),
              ),
              directProviderAdapterRegistryProvider.overrideWithValue(
                DirectProviderAdapterRegistry([_Slow(models)]),
              ),
              directModelCacheStoreProvider.overrideWithValue(
                DirectModelCacheStore(
                  read: () => Future.delayed(
                    const Duration(seconds: 1),
                    () => kept.lastOrNull,
                  ),
                  write: (value) async => kept.add(value),
                  delete: () async => kept.clear(),
                ),
              ),
            ],
          );
          addTearDown(container.dispose);
          container.listen(defaultModelAwaitedProvider, (_, _) {});
          await Future<void>.delayed(const Duration(milliseconds: 100));
          return container;
        }

        if (before != null) {
          await start(before);
          await Future<void>.delayed(const Duration(seconds: 6));
          check(kept).isNotEmpty();
        }
        final container = await start(answer);
        bool awaited() => container.read(defaultModelAwaitedProvider);
        List<String> names() => [
          for (final model
              in container.read(directModelDiscoveryProvider).value?.models ??
                  const [])
            model.name,
        ];

        check(awaited()).isTrue();
        if (refreshed) {
          unawaited(
            container.read(directModelDiscoveryProvider.notifier).refresh(),
          );
        }
        for (var second = 0; second < 3; second++) {
          await Future<void>.delayed(const Duration(seconds: 1));
          check(names()).deepEquals(before ?? const []);
          check(awaited()).isTrue();
        }
        await Future<void>.delayed(const Duration(seconds: 6));
        check(names()).deepEquals(answer);
        check(awaited()).isFalse();
      });
    }
  }
}
