import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/flutter_secure_key_value_store.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_connection_profile_store.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart' hide expect;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a connection set to always use Tailscale ends its running answer, and '
      'retires the client that goes the old way', () async {
    final profile = DirectConnectionProfile(
      id: 'profile-one',
      name: 'Provider',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: 'https://provider.test/v1',
    );
    FlutterSecureStorage.setMockInitialValues({
      'direct_connection_profiles_v1': DirectConnectionProfilesDocument([
        profile,
      ]).encode(),
    });
    final container = ProviderContainer(
      overrides: [
        directConnectionProfileStoreProvider.overrideWithValue(
          DirectConnectionProfileStore(
            SecureCredentialStorage(instance: FlutterSecureKeyValueStore()),
          ),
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
