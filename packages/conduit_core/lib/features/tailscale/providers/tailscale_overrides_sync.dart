import 'dart:async';
import 'dart:math' as math;

import 'package:riverpod/misc.dart' show ProviderOrFamily;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directConnectionProfilesProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConnectionsProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatRegistryProvider;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/always_servers_flag.dart';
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

      // A request that names no routing of its own is refused, after its
      // wait, while a list that may hold a server set to Always is unread:
      // still loading, or failed (#1860). One that has never held such a
      // server holds nothing back. A failed one that may is read again.
      final retries = ref.watch(_savedListRetriesProvider);
      final read = [
        retries.settled(SavedServerList.openWebUi, openWebUiSaved),
        retries.settled(SavedServerList.libreChat, libreChatSaved),
        retries.settled(SavedServerList.direct, directSaved),
      ];
      router.setServerOverrides(entries, complete: read.every((it) => it));
      return entries;
    });

final _savedListRetriesProvider = Provider<_SavedListRetries>((ref) {
  final retries = _SavedListRetries(ref);
  ref.onDispose(retries.dispose);
  return retries;
});

/// Reads a failed saved-server list again, while it may hold a server set
/// to Always: 5 s after it fails, then twice as long each time it fails
/// again, up to every 5 minutes, for as long as it fails. Riverpod's own
/// retries of a failing read, where it makes them, come first.
final class _SavedListRetries {
  _SavedListRetries(this._ref);

  final Ref _ref;
  final Map<SavedServerList, int> _failures = <SavedServerList, int>{};
  final Map<SavedServerList, Timer> _timers = <SavedServerList, Timer>{};

  static const Duration _first = Duration(seconds: 5);
  static const Duration _longest = Duration(minutes: 5);

  /// Whether [saved], [list]'s read, lets requests that name no routing go:
  /// it is read and settled, or has never held a server set to Always. A
  /// list being read again, or whose new read failed, keeps its last value,
  /// which may lack a server set to Always just saved.
  bool settled(SavedServerList list, AsyncValue<Object?> saved) {
    if (saved.hasValue && !saved.isLoading && !saved.hasError) {
      _failures.remove(list);
      _timers.remove(list)?.cancel();
      return true;
    }
    if (!AlwaysServersFlag(list).mayHoldAlways) return true;
    if (saved.hasError && !saved.isLoading) _readAgainLater(list);
    return false;
  }

  void _readAgainLater(SavedServerList list) {
    if (_timers.containsKey(list)) return;
    final failures = _failures[list] ?? 0;
    final wait = _first * math.pow(2, math.min(failures, 6)).toInt();
    _timers[list] = Timer(wait > _longest ? _longest : wait, () {
      _timers.remove(list);
      _failures[list] = failures + 1;
      _ref.invalidate(_providerOf(list));
    });
  }

  static ProviderOrFamily _providerOf(SavedServerList list) => switch (list) {
    SavedServerList.openWebUi => serverConfigsProvider,
    SavedServerList.libreChat => libreChatRegistryProvider,
    SavedServerList.direct => directConnectionProfilesProvider,
  };

  void dispose() {
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
  }
}
