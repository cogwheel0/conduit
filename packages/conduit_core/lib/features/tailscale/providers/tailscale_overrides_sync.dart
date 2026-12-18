import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directConnectionProfilesProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConnectionsProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatRegistryProvider;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show serverConfigsProvider;

/// Keeps [TailscaleRouter] synchronized with every saved server's per-server
/// [ServerTailscaleRouting] override across Open WebUI, LibreChat, Direct
/// connections, and Hermes. Its value is a new list on every change, so what
/// watches it rebuilds when the overrides do.
final tailscaleServerOverridesSyncProvider =
    Provider<List<({String url, ServerTailscaleRouting routing})>>((ref) {
      final router = ref.watch(tailscaleRouterProvider);
      final entries = <({String url, ServerTailscaleRouting routing})>[];

      final openWebUiSaved = ref.watch(serverConfigsProvider);
      final openWebUi = openWebUiSaved.value ?? const [];
      for (final server in openWebUi) {
        if (server.tailscaleRouting != ServerTailscaleRouting.auto) {
          entries.add((url: server.url, routing: server.tailscaleRouting));
        }
      }

      final libreChatSaved = ref.watch(libreChatRegistryProvider);
      final libreChatRegistry = libreChatSaved.value;
      if (libreChatRegistry != null) {
        for (final account in libreChatRegistry.accounts) {
          if (account.server.tailscaleRouting != ServerTailscaleRouting.auto) {
            entries.add((
              url: account.server.baseUrl,
              routing: account.server.tailscaleRouting,
            ));
          }
        }
      }

      final directSaved = ref.watch(directConnectionProfilesProvider);
      final direct = directSaved.value ?? const [];
      for (final profile in direct) {
        if (profile.tailscaleRouting != ServerTailscaleRouting.auto) {
          entries.add((
            url: profile.baseUrl,
            routing: profile.tailscaleRouting,
          ));
        }
      }

      final hermes = ref.watch(hermesConnectionsProvider);
      for (final conn in hermes) {
        if (conn.tailscaleRouting != ServerTailscaleRouting.auto) {
          entries.add((url: conn.baseUrl, routing: conn.tailscaleRouting));
        }
      }

      // A request that names no routing of its own waits while a list is
      // still being read (#1860). One that failed to read counts as read:
      // its servers' own clients still name their routing, and nothing else
      // would ever let the wait end. One that never finishes leaves such a
      // request to wait out its ten seconds and follow what is known.
      router.setServerOverrides(
        entries,
        complete: [
          openWebUiSaved,
          libreChatSaved,
          directSaved,
        ].every((saved) => saved.hasValue || saved.hasError),
      );
      return entries;
    });
