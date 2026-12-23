import 'dart:async';

import 'package:riverpod/misc.dart' show ProviderListenable, ProviderOrFamily;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directConnectionProfilesProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConnectionsProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatRegistryProvider;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/saved_servers_always_marker.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart'
    show TailscaleRouter;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/storage_providers.dart'
    show optimizedStorageServiceProvider;
import 'package:conduit_core/services/optimized_storage_service.dart'
    show OptimizedStorageRereads, OptimizedStorageService;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show serverConfigsProvider;

/// Every address of every saved Open WebUI server, with its routing: those
/// not in use too, which no account's configuration names. Read again with
/// the accounts, and after an edit of any address, which leaves the clients
/// in use alone when it is not theirs.
final openWebUiSavedAddressesProvider = FutureProvider<List<SavedAddress>>((
  ref,
) async {
  ref.watch(serverConfigsProvider);
  return readOpenWebUiSavedAddresses(
    ref.watch(optimizedStorageServiceProvider),
  );
});

/// [openWebUiSavedAddressesProvider]'s list, read from [storage] now.
Future<List<SavedAddress>> readOpenWebUiSavedAddresses(
  OptimizedStorageService storage,
) async => [
  for (final server in (await storage.getOpenWebUiRegistryStrict()).servers)
    for (final endpoint in server.endpoints)
      (
        serverId: server.id,
        endpointId: endpoint.id,
        url: endpoint.url,
        routing: endpoint.tailscaleRouting,
      ),
];

typedef SavedAddress = ({
  String serverId,
  String endpointId,
  String url,
  ServerTailscaleRouting routing,
});

/// Keeps [TailscaleRouter] synchronized with every saved server's per-server
/// [ServerTailscaleRouting] override across Open WebUI, LibreChat, Direct
/// connections, and Hermes. Its value is a new list on every change, so what
/// watches it rebuilds when the overrides do.
final tailscaleServerOverridesSyncProvider =
    Provider<List<({String url, ServerTailscaleRouting routing})>>((ref) {
      final router = ref.watch(tailscaleRouterProvider);
      final accounts = ref.watch(serverConfigsProvider);
      final addresses = ref.watch(openWebUiSavedAddressesProvider);
      // Read once its addresses are, those not in use included.
      final openWebUiSaved =
          accounts.hasValue && !accounts.isLoading && !accounts.hasError
          ? addresses
          : accounts;
      final libreChatSaved = ref.watch(libreChatRegistryProvider);
      final directSaved = ref.watch(directConnectionProfilesProvider);
      final entries = _savedRoutes(ref.watch);

      // A list still loading (a re-read included) may hold a server set
      // to Always that a request naming no routing must follow, so the
      // router holds such a request for it; see [TailscaleRouter.decide].
      // Riverpod's retries of a failed read, and the waits between them,
      // count as failed, not loading. A list read only in part counts as
      // unread too. A list unread any of these ways whose marker
      // says it may hold such a server keeps holding it after the wait, and
      // a failed one is read again ([_SavedListRetries]).
      final lists = {
        SavedServerList.openWebUi: openWebUiSaved,
        SavedServerList.libreChat: libreChatSaved,
        SavedServerList.direct: directSaved,
      };
      final retries = ref.watch(_savedListRetriesProvider);
      var heldBack = false;
      for (final MapEntry(key: list, value: saved) in lists.entries) {
        if (retries.unreadMayHoldAlways(list, saved)) heldBack = true;
      }
      final markers = SavedServersAlwaysMarker.changes.listen(
        (_) => ref.invalidateSelf(),
      );
      ref.onDispose(markers.cancel);
      router.setServerOverrides(
        entries,
        complete: !lists.values.any(
          (saved) => saved.isLoading && !saved.retrying,
        ),
        heldBack: heldBack,
      );
      return entries;
    });

typedef _Read = T Function<T>(ProviderListenable<T> provider);

/// Every saved server's route, Automatic ones too: a saved origin keeps its
/// own setting beside a server set to Always on its host. [leaveOut] says
/// which Open WebUI address to leave out. [addresses] are the addresses just
/// read from storage, which count while the provider reads them again or
/// could not.
List<({String url, ServerTailscaleRouting routing})> _savedRoutes(
  _Read read, {
  List<SavedAddress>? addresses,
  bool Function(SavedAddress address)? leaveOut,
}) {
  final known = read(openWebUiSavedAddressesProvider);
  final listed = known.isLoading || known.hasError
      ? addresses ?? known.value
      : known.value ?? addresses;
  final libreChat = read(libreChatRegistryProvider).value;
  return [
    for (final address in listed ?? const <SavedAddress>[])
      if (!(leaveOut?.call(address) ?? false))
        (url: address.url, routing: address.routing),
    // Until the addresses are read, those the accounts use.
    if (listed == null || (known.hasError && addresses == null))
      for (final account
          in read(serverConfigsProvider).value ?? const <ServerConfig>[])
        (url: account.url, routing: account.tailscaleRouting),
    if (libreChat != null) ...[
      for (final account in libreChat.accounts)
        (
          url: account.server.baseUrl,
          routing: account.server.tailscaleRouting,
        ),
      // Read in part: what it could not decode, named set to Always.
      for (final url
          in SavedServersAlwaysMarker.alwaysUrlsReadInPart(libreChat) ??
              const <String>[])
        (url: url, routing: ServerTailscaleRouting.always),
    ],
    for (final profile
        in read(directConnectionProfilesProvider).value ??
            const <DirectConnectionProfile>[])
      (url: profile.baseUrl, routing: profile.tailscaleRouting),
    for (final connection in read(hermesConnectionsProvider))
      (url: connection.baseUrl, routing: connection.tailscaleRouting),
  ];
}

/// The router as it will be once an address of the Open WebUI server
/// [serverId] is saved with [routing] at [url], in place of its address
/// [endpointId] or as a new one: every other connection as saved now
/// ([TailscaleRouter.withSaved]). For checking that address; nothing else is
/// routed by it, no web view either.
/// [addresses] as in [_savedRoutes].
TailscaleRouter routerOnceSaved(
  T Function<T>(ProviderListenable<T> provider) read, {
  required String serverId,
  required String? endpointId,
  required String url,
  required ServerTailscaleRouting routing,
  List<SavedAddress>? addresses,
}) => read(tailscaleRouterProvider).withSaved([
  ..._savedRoutes(
    read,
    addresses: addresses,
    leaveOut: (address) =>
        address.serverId == serverId && address.endpointId == endpointId,
  ),
  (url: url, routing: routing),
]);

final _savedListRetriesProvider = Provider<_SavedListRetries>((ref) {
  final retries = _SavedListRetries(ref);
  final router = ref.read(tailscaleRouterProvider);
  ref.onDispose(() {
    retries.dispose();
    // The lists this reads go with it: nothing would let go of its hold.
    router.stopWaitingForServers();
  });
  return retries;
});

/// Reads a failed saved-server list again while its marker says it may hold
/// a server set to Always: [first] after it fails, then twice as long each
/// time it fails again, up to every [longest], for as long as it fails.
/// Riverpod's own retries of a read, where it makes them, come first.
final class _SavedListRetries {
  _SavedListRetries(this._ref);

  final Ref _ref;
  final Map<SavedServerList, int> _failures = {};
  final Map<SavedServerList, Timer> _timers = {};

  static const Duration first = Duration(seconds: 5);
  static const Duration longest = Duration(minutes: 5);

  /// Whether [list], read as [saved], is unread (loading, failed, read
  /// only in part without its servers set to Always named, or found empty
  /// while its marker says yes) and its marker
  /// says it may hold a server set to Always. A list read in part is not
  /// read again: its stored document reads the same until a write
  /// replaces it.
  bool unreadMayHoldAlways(SavedServerList list, AsyncValue<Object?> saved) {
    final read = saved.hasValue && !saved.isLoading && !saved.hasError;
    final named =
        !SavedServersAlwaysMarker.wasReadInPart(saved.value) ||
        SavedServersAlwaysMarker.alwaysUrlsReadInPart(saved.value) != null;
    final foundNothing = SavedServersAlwaysMarker.foundNothingWhileMarked(list);
    // A read under way decides the next retry, not one asked for before it.
    if (saved.isLoading) _timers.remove(list)?.cancel();
    if ((read && named && !foundNothing) ||
        !SavedServersAlwaysMarker.mayHoldAlways(list)) {
      _failures.remove(list);
      _timers.remove(list)?.cancel();
      return false;
    }
    // Failed, or found nothing where an Always server was stored: either
    // may read again.
    if ((saved.hasError && !saved.isLoading) || (read && foundNothing)) {
      _readAgainLater(list);
    }
    return true;
  }

  void _readAgainLater(SavedServerList list) {
    if (_timers.containsKey(list)) return;
    final failures = _failures[list] ?? 0;
    final wait = first * (1 << (failures < 6 ? failures : 6));
    _timers[list] = Timer(wait > longest ? longest : wait, () {
      _timers.remove(list);
      _failures[list] = failures + 1;
      unawaited(_readAgain(list));
    });
  }

  /// Reads [list] again from its store: Open WebUI's storage would answer
  /// from what its last read cached.
  Future<void> _readAgain(SavedServerList list) async {
    if (list == SavedServerList.openWebUi) {
      try {
        await _ref
            .read(optimizedStorageServiceProvider)
            .forgetCachedServerConfigs();
      } catch (error) {
        // Read again as it is: a cache that cannot be dropped holds no
        // more back than before.
        DebugLogger.warning(
          'cache-not-dropped',
          scope: 'tailscale/always-marker',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
      if (_disposed) return;
    }
    _ref.invalidate(_providerOf(list));
  }

  static ProviderOrFamily _providerOf(SavedServerList list) => switch (list) {
    SavedServerList.openWebUi => serverConfigsProvider,
    SavedServerList.libreChat => libreChatRegistryProvider,
    SavedServerList.direct => directConnectionProfilesProvider,
  };

  bool _disposed = false;

  void dispose() {
    _disposed = true;
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
  }
}
