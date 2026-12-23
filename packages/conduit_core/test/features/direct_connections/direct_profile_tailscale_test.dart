import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  test('a connection set to always use Tailscale ends its running answer, and '
      'retires the client that goes the old way', () async {
    final profile = DirectConnectionProfile(
      id: 'profile-one',
      name: 'Provider',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: 'https://provider.test/v1',
    );
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(
          InMemorySecureKeyValueStore({
            'direct_connection_profiles_v1': DirectConnectionProfilesDocument([
              profile,
            ]).encode(),
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(directConnectionProfilesProvider.future);
    final pool = container.read(directHttpClientPoolProvider);
    final before = pool.acquire(profile)..release();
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

    await container
        .read(directConnectionProfilesProvider.notifier)
        .upsert(
          profile.copyWith(tailscaleRouting: ServerTailscaleRouting.always),
        );

    check(cancel.isCancelled).isTrue();
    final after = pool.acquire(profile)..release();
    check(identical(after.dio, before.dio)).isFalse();
    done.complete();
  });
}
