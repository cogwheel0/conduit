import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_cache_store.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/direct_connections/services/direct_provider_adapter.dart';
import 'package:conduit_core/features/settings_pages/settings_page_parts.dart';
import 'package:conduit_core/providers/app_providers.dart';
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

void main() {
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
