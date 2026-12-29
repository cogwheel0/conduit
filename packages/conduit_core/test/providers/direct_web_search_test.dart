import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

final class _Selection extends SelectedModel {
  @override
  Model? build() => null;
  void choose(Model model) => state = model;
}

// Registry-issued Direct models have no defaultFeatureIds today. Override
// just the fallback so the model keeps its trusted registry identity.
final class _DefaultOn extends WebSearchEnabledNotifier {
  @override
  bool get webSearchDefault => true;
}

final class _FailingStore extends InMemoryKeyValueStore {
  String? blocked;
  void Function()? onRemove;
  Completer<void>? removalGate;
  @override
  Future<bool> remove(String key) async {
    onRemove?.call();
    if (removalGate != null) await removalGate!.future;
    if (key == blocked) throw StateError('Removal failed');
    return super.remove(key);
  }

  @override
  Future<bool> setBool(String key, bool value) async {
    if (key == blocked) return false;
    return super.setBool(key, value);
  }
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  test(
    'Direct web search remembers explicit choices per profile and model',
    () async {
      ProviderContainer launch(
        String profile,
        String modelId, {
        bool defaultOn = false,
      }) {
        final registry = DirectModelRegistry();
        final model = registry.replaceProfileModels(
          DirectConnectionProfile(
            id: profile,
            name: 'Test',
            adapterKey: kOllamaAdapterKey,
            baseUrl: 'https://example.test',
          ),
          [
            DirectRemoteModel(
              id: modelId,
              capabilities: const {'ollama_cloud': true, 'web_search': true},
            ),
          ],
        ).single;
        final container = ProviderContainer(
          overrides: [
            if (defaultOn)
              webSearchEnabledProvider.overrideWith(_DefaultOn.new),
            selectedModelProvider.overrideWithValue(model),
            directModelRegistryProvider.overrideWithValue(registry),
          ],
        );
        addTearDown(container.dispose);
        return container;
      }

      final search = webSearchEnabledProvider;
      final store = _FailingStore();
      PreferencesStore.debugOverride(store);
      final first = launch('one', 'a');
      check(first.read(search)).isFalse();
      await first.read(search.notifier).setFromComposer(true);
      check(launch('two', 'a').read(search)).isFalse();
      check(launch('one', 'b').read(search)).isFalse();
      final reopened = launch('one', 'a');
      check(reopened.read(search)).isTrue();
      check(reopened.read(search.notifier).enabledForComparison).isFalse();
      final tools = reopened.read(selectedToolIdsProvider.notifier);
      tools.set(['local_mcp:first', 'local_mcp:second']);
      check(reopened.read(search)).isFalse();
      tools.set(['local_mcp:second']);
      check(reopened.read(search)).isFalse();
      tools.set([]);
      check(reopened.read(search)).isTrue();
      tools.set(['local_mcp:test']);
      check(reopened.read(search)).isFalse();
      reopened.read(search.notifier).set(false);
      tools.set([]);
      check(reopened.read(search)).isFalse();
      check(launch('one', 'a').read(search)).isTrue();
      store.blocked = PreferencesStore.keys().single;
      check(await reopened.read(search.notifier).setFromComposer(false))
          .isFalse();
      check(reopened.read(search)).isFalse();
      check(launch('one', 'a').read(search)).isTrue();
      store.blocked = null;
      check(await reopened.read(search.notifier).setFromComposer(false))
          .isTrue();
      check(launch('one', 'a', defaultOn: true).read(search)).isFalse();
      check(launch('one', 'b', defaultOn: true).read(search)).isTrue();
      check(launch('one', 'a').read(search)).isFalse();
    },
  );

  test('switching models restores each explicit choice', () async {
    final store = _FailingStore();
    PreferencesStore.debugOverride(store);
    final registry = DirectModelRegistry();
    final profile = DirectConnectionProfile(
      id: 'one',
      name: 'Test',
      adapterKey: kOllamaAdapterKey,
      baseUrl: 'https://example.test',
    );
    final remote = [
      for (final id in ['a', 'b'])
        DirectRemoteModel(
          id: id,
          capabilities: const {'ollama_cloud': true, 'web_search': true},
        ),
    ];
    final models = registry.replaceProfileModels(profile, remote);
    String preference(Model model) =>
        '${PreferenceKeys.directWebSearchPrefix}${registry.deviceModelPreferenceId(model)!}';
    final container = ProviderContainer(
      overrides: [
        selectedModelProvider.overrideWith(_Selection.new),
        directModelRegistryProvider.overrideWithValue(registry),
      ],
    );
    addTearDown(container.dispose);
    final selection =
        container.read(selectedModelProvider.notifier) as _Selection;
    final search = webSearchEnabledProvider;
    const server = Model(
      id: 'server',
      name: 'Server',
      metadata: {
        'defaultFeatureIds': ['web_search'],
      },
    );
    selection.choose(server);
    check(container.read(search)).isTrue();
    await container.read(search.notifier).setFromComposer(false);
    selection.choose(models.last);
    await container.read(search.notifier).setFromComposer(false);
    final key = preference(models.last);
    check(PreferencesStore.getBool(key)).equals(false);
    selection.choose(models.first);
    check(container.read(search)).isFalse();
    await container.read(search.notifier).setFromComposer(true);
    final notifier = container.read(search.notifier);
    check(notifier.enabledForModel(models.last)).isFalse();
    check(notifier.enabledForModel(server)).isFalse();
    selection.choose(models.last);
    check(container.read(search)).isFalse();
    check(notifier.enabledForModel(models.first)).isTrue();
    selection.choose(models.first);
    check(container.read(search)).isTrue();
    selection.choose(server);
    check(container.read(search)).isFalse();
    check(container.read(composerWebSearchProvider)).isFalse();
    selection.choose(models.first);
    check(container.read(search)).isTrue();

    // Disk still says on, but the failed off pick belongs to this chat.
    store.blocked = preference(models.first);
    check(await container.read(search.notifier).setFromComposer(false))
        .isFalse();
    selection.choose(models.last);
    await container.read(search.notifier).setFromComposer(true);
    selection.choose(models.first);
    check(container.read(search)).isFalse();
    selection.choose(server);
    check(container.read(search)).isFalse();
    final refreshed = registry.replaceProfileModels(
      profile.copyWith(apiKey: 'synthetic-rotation'),
      remote,
    );
    selection.choose(refreshed.first);
    check(container.read(search)).isFalse();
    selection.choose(refreshed.last);
    check(container.read(search)).isTrue();
    final replacement = registry.replaceProfileModels(
      profile.copyWith(baseUrl: 'https://replacement.test'),
      remote,
    );
    selection.choose(replacement.last);
    check(container.read(search)).isFalse();
    check(PreferencesStore.getBool(store.blocked!)).equals(true);
  });

  Future<void> retireWhileDisablingAnotherProfile() async {
    final store = _FailingStore();
    PreferencesStore.debugOverride(store);
    final registry = DirectModelRegistry();
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        selectedModelProvider.overrideWith(_Selection.new),
        directModelRegistryProvider.overrideWithValue(registry),
      ],
    );
    addTearDown(container.dispose);
    await container.read(directConnectionProfilesProvider.future);
    final profiles = container.read(directConnectionProfilesProvider.notifier);
    DirectConnectionProfile profile(String id) => DirectConnectionProfile(
      id: id,
      name: 'Test',
      adapterKey: kOllamaAdapterKey,
      baseUrl: 'https://example.test',
    );
    final original = profile('one');
    await profiles.upsert(original);
    await profiles.upsert(profile('two'));
    final remote = [
      DirectRemoteModel(
        id: 'a',
        capabilities: const {'ollama_cloud': true, 'web_search': true},
      ),
    ];
    final selection =
        container.read(selectedModelProvider.notifier) as _Selection;
    selection.choose(registry.replaceProfileModels(original, remote).single);
    final search = webSearchEnabledProvider;
    await container.read(search.notifier).setFromComposer(true);
    final oldKey = PreferencesStore.keys().singleWhere(
      (k) => k.startsWith(PreferenceKeys.directWebSearchPrefix),
    );
    store.blocked = oldKey;
    final started = Completer<void>();
    store.onRemove = started.complete;
    final gate = store.removalGate = Completer<void>();
    final edit = profiles.upsert(
      original.copyWith(baseUrl: 'https://replacement.test'),
    );
    await started.future;
    try {
      await profiles.setEnabled('two', false);
      final profilesNow = container
          .read(directConnectionProfilesProvider)
          .requireValue;
      check(profilesNow.singleWhere((p) => p.id == 'two').enabled).isFalse();
    } finally {
      gate.complete();
    }
    await edit;
    store.onRemove = null;
    await profiles.upsert(original);
    final returned = (await container.read(
      directConnectionProfilesProvider.future,
    )).firstWhere((p) => p.id == 'one');
    selection.choose(const Model(id: 'server', name: 'Server'));
    container.read(search);
    final restored = registry.replaceProfileModels(returned, remote).single;
    selection.choose(restored);
    check(PreferencesStore.getBool(oldKey)).equals(true);
    check(container.read(search)).isFalse();
    check(
      PreferencesStore.getBool(
        '${PreferenceKeys.directWebSearchPrefix}${registry.deviceModelPreferenceId(restored)}',
      ),
    ).isNull();
  }

  test(
    'retired search cannot return and cleanup does not block another profile',
    () => onFakeTime(retireWhileDisablingAnotherProfile),
  );

  test('endpoint replacement and deletion clear only the affected choices', () async {
    final store = _FailingStore();
    PreferencesStore.debugOverride(store);
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
      ],
    );
    addTearDown(container.dispose);
    await container.read(directConnectionProfilesProvider.future);
    final profiles = container.read(directConnectionProfilesProvider.notifier);
    final profile = DirectConnectionProfile(
      id: 'one',
      name: 'Test',
      adapterKey: kOllamaAdapterKey,
      baseUrl: 'https://example.test',
    );
    await profiles.upsert(profile);
    final replacement = profile.copyWith(baseUrl: 'https://replacement.test');
    String key(String id, String model, {DirectConnectionProfile? endpoint}) =>
        '${PreferenceKeys.directWebSearchPrefix}${DirectModelId.encode(id, model)}:'
        '${DirectModelRegistry.endpointScope(endpoint ?? profile)}';
    await PreferencesStore.put(key('one', 'a'), true);
    await PreferencesStore.put(key('one', 'b'), false);
    await PreferencesStore.put(key('one2', 'a'), true);
    await profiles.upsert(profile.copyWith(name: 'Renamed'));
    check(PreferencesStore.getBool(key('one', 'a'))).equals(true);
    final registry = container.read(directRunRegistryProvider);
    final cancel = CancelToken();
    final done = Completer<void>();
    registry.register(
      registry.reserve((
        ownerConversationId: 'chat',
        assistantMessageId: 'answer',
      ), profile.id),
      DirectCompletionRun(
        id: 'run',
        profileId: profile.id,
        remoteModelId: 'model',
        events: const Stream<DirectStreamEvent>.empty(),
        cancelToken: cancel,
        done: done.future,
      ),
    );

    // Seed the published revision before cleanup snapshots the keys, so
    // deleting every key for this profile would also delete the new choice.
    late String nextKey;
    late Future<bool> seeded;
    final subscription = container.listen(directConnectionProfilesProvider, (
      _,
      value,
    ) {
      final published = value.requireValue.single;
      if (published.baseUrl != replacement.baseUrl) return;
      nextKey = key('one', 'a', endpoint: published);
      seeded = store.setBool(nextKey, false);
    });
    final started = Completer<void>();
    final gate = store.removalGate = Completer<void>();
    store.onRemove = started.complete;
    final edit = profiles.upsert(replacement);
    try {
      await started.future;
      store.onRemove = null;
      final published = container
          .read(directConnectionProfilesProvider)
          .requireValue
          .single;
      check(published.baseUrl).equals(replacement.baseUrl);
      check(published.endpointRevision).isNotNull();
      check(cancel.isCancelled).isTrue();
      check(await seeded).isTrue();
    } finally {
      subscription.close();
      done.complete();
      gate.complete();
    }
    await edit;
    check(PreferencesStore.getBool(nextKey)).equals(false);
    check(PreferencesStore.getBool(key('one', 'a'))).isNull();
    check(PreferencesStore.getBool(key('one', 'b'))).isNull();
    await PreferencesStore.put(key('one', 'a'), true);
    await PreferencesStore.put(key('one', 'b'), false);
    store.blocked = key('one', 'a');
    await profiles.remove('one');
    check(PreferencesStore.getBool(nextKey)).isNull();
    check(await container.read(directConnectionProfilesProvider.future))
        .isEmpty();
    check(PreferencesStore.getBool(key('one', 'a'))).equals(true);
    check(PreferencesStore.getBool(key('one', 'b'))).isNull();
    store.blocked = null;
    await profiles.remove('one');
    check(PreferencesStore.getBool(key('one', 'a'))).isNull();
    check(PreferencesStore.getBool(key('one', 'b'))).isNull();
    check(PreferencesStore.getBool(key('one2', 'a'))).equals(true);
  });
}
