import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Registry extends LibreChatRegistryController {
  @override
  Future<LibreChatRegistry> build() async =>
      const LibreChatRegistry(accounts: <LibreChatAccount>[]);
}

final class _Profiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

void main() {
  final always = Uri.parse('https://ai.internal.lan/api/models');
  final elsewhere = Uri.parse('https://pictures.example.org/tide.png');

  ({ProviderContainer container, TailscaleRouter router}) start(
    Future<List<ServerConfig>> Function() saved,
  ) {
    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
    final container = ProviderContainer(
      overrides: [
        tailscaleRouterProvider.overrideWithValue(router),
        serverConfigsProvider.overrideWith((ref) => saved()),
        libreChatRegistryProvider.overrideWith(_Registry.new),
        directConnectionProfilesProvider.overrideWith(_Profiles.new),
        hermesConnectionsProvider.overrideWithValue(const []),
      ],
    );
    addTearDown(container.dispose);
    container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
    return (container: container, router: router);
  }

  test('a request naming no routing waits while the saved servers are '
      'read, then takes the route they give', () async {
    final saved = Completer<List<ServerConfig>>();
    final (:container, :router) = start(() => saved.future);
    await container.read(libreChatRegistryProvider.future);
    await container.read(directConnectionProfilesProvider.future);
    container.read(tailscaleServerOverridesSyncProvider);

    check(router.decide(always)).isA<TailscaleRefusedRoute>()
      ..has((it) => it.reason, 'reason').equals(TailscaleRefusalReason.starting)
      ..has((it) => it.pending, 'pending').isTrue();

    saved.complete(const [
      ServerConfig(
        id: 'lab',
        name: 'Lab',
        url: 'https://ai.internal.lan',
        tailscaleRouting: ServerTailscaleRouting.always,
      ),
    ]);
    await container.read(serverConfigsProvider.future);
    container.read(tailscaleServerOverridesSyncProvider);

    check(router.decide(always)).isA<TailscaleRefusedRoute>()
      ..has(
        (it) => it.reason,
        'reason',
      ).equals(TailscaleRefusalReason.needsLogin)
      ..has((it) => it.pending, 'pending').isFalse();
    check(router.decide(elsewhere)).isA<TailscaleDirectRoute>();
  });

  test('a list that fails to read ends the wait', () async {
    final (:container, :router) = start(
      () => Future.error(StateError('the store is unreadable')),
    );
    await check(container.read(serverConfigsProvider.future)).throws<Object>();
    await container.read(libreChatRegistryProvider.future);
    await container.read(directConnectionProfilesProvider.future);
    container.read(tailscaleServerOverridesSyncProvider);

    check(router.decide(elsewhere)).isA<TailscaleDirectRoute>();
  });
}
