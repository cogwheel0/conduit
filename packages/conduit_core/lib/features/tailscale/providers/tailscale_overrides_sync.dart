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
      // Every saved server, Automatic ones too: a saved origin keeps its
      // own setting beside a server set to Always on its host.
      for (final server in openWebUi) {
        entries.add((url: server.url, routing: server.tailscaleRouting));
      }

      final libreChatSaved = ref.watch(libreChatRegistryProvider);
      final libreChatRegistry = libreChatSaved.value;
      if (libreChatRegistry != null) {
        for (final account in libreChatRegistry.accounts) {
          entries.add((
            url: account.server.baseUrl,
            routing: account.server.tailscaleRouting,
          ));
        }
      }

      final directSaved = ref.watch(directConnectionProfilesProvider);
      final direct = directSaved.value ?? const [];
      for (final profile in direct) {
        entries.add((url: profile.baseUrl, routing: profile.tailscaleRouting));
      }

      final hermes = ref.watch(hermesConnectionsProvider);
      for (final conn in hermes) {
        entries.add((url: conn.baseUrl, routing: conn.tailscaleRouting));
      }

      // A list still loading (a re-read included) may hold a server set
      // to Always that a request naming no routing must follow, so the
      // router holds such a request for it; see [TailscaleRouter.decide].
      // A list that failed holds what it last read, or nothing: Riverpod's
      // retries of a failed read, and the waits between them, count as
      // failed, not loading.
      router.setServerOverrides(
        entries,
        complete: ![
          openWebUiSaved,
          libreChatSaved,
          directSaved,
        ].any((saved) => saved.isLoading && !saved.retrying),
      );
      return entries;
    });
