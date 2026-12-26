part of 'optimized_storage_service.dart';

typedef _RouteSession = ({
  String accountId,
  String routeId,
  Map<String, String> headers,
});

/// A saved server's address as an operation on it began: what it asks about
/// and checks meanwhile is about this one.
final class AddressAtStart {
  const AddressAtStart({
    required this.serverId,
    required this.endpoint,
    required this.inUse,
    this.accountId,
  });

  final String serverId;

  /// The address, with the settings it is reached with.
  final OpenWebUiEndpoint endpoint;

  /// Whether it was the server's address in use.
  final bool inUse;

  /// The account the operation is for; null for one not saved yet.
  final String? accountId;

  /// Whether all of it is still so in [registry], with [selection] the
  /// addresses in use.
  bool holdsIn(OpenWebUiRegistry registry, Map<String, String> selection) {
    final server = registry.server(serverId);
    final account = accountId;
    return server != null &&
        (server.endpoint(endpoint.id)?.sameConnection(endpoint) ?? false) &&
        (account == null || registry.account(account)?.serverId == serverId) &&
        (!inUse ||
            server.selectedEndpoint(selection[serverId]).id == endpoint.id);
  }

  /// Whether [other] is of the same address, account and settings.
  bool sameAs(AddressAtStart other) =>
      other.serverId == serverId &&
      other.endpoint.id == endpoint.id &&
      other.endpoint.sameConnection(endpoint) &&
      other.inUse == inUse &&
      other.accountId == accountId;
}

/// What [SavedAddressMove.moveServerAddress] came to.
enum AddressMoveOutcome {
  moved,

  /// Nothing was written: it is no longer as the operation began with it.
  changed,

  /// Nothing was written: a sign-out revoked the session to keep, or its
  /// account is no longer on the server.
  sessionRevoked,
}

/// Session headers a proxy sign-in captured, to be kept with an address: see
/// [OptimizedStorageService.editServerEndpointsWithSession].
typedef AddressSession = ({
  String accountId,
  String routeId,
  Map<String, String> headers,
  int revision,
});

extension SavedAddressMove on OptimizedStorageService {
  /// Writes a server's addresses as [edit] leaves them, in their order, and
  /// with [use], which [edit] puts first, the one in use from then on: all in
  /// one write, and only while the server is as the operation began with it
  /// ([start]) and [use] is reached as given. Else, and when the write fails or
  /// [atWrite] or [edit] throws, nothing has changed.
  Future<AddressMoveOutcome> moveServerAddress(
    AddressAtStart start, {
    required List<OpenWebUiEndpoint> Function(List<OpenWebUiEndpoint> endpoints)
    edit,
    OpenWebUiEndpoint? use,
    AddressSession? session,
    StoredAtWrite? atWrite,
  }) => _authStateLock.synchronized(
    () => _serverConfigsLock.synchronized(() async {
      final serverId = start.serverId;
      final registry = await _registryForWriteUnlocked();
      final selection = _endpointSelection();
      if (!start.holdsIn(registry, selection) ||
          use != null &&
              !(registry
                      .server(serverId)
                      ?.endpoint(use.id)
                      ?.sameConnection(use) ??
                  false)) {
        return AddressMoveOutcome.changed;
      }
      if (session != null &&
          (session.revision != _sessionRevocationRevision ||
              registry.account(session.accountId)?.serverId != serverId)) {
        return AddressMoveOutcome.sessionRevoked;
      }
      final before = selection[serverId];
      // The write keeps the address in use, so it is chosen first, and only
      // stays so with it.
      if (use != null) selection[serverId] = use.id;
      try {
        // The choice is kept beside the addresses, not with them. Without one
        // the first is used, so a start after only one of the two was written
        // is on the address the addresses put first.
        if (use != null) {
          await PreferencesStore.putChecked(
            PreferenceKeys.openWebUiEndpointHint,
            jsonEncode({...selection}..remove(serverId)),
          );
        }
        await _editServerEndpointsUnlocked(
          serverId,
          edit,
          atWrite: atWrite,
          session: session == null
              ? null
              : (
                  accountId: session.accountId,
                  routeId: session.routeId,
                  headers: {
                    for (final entry in session.headers.entries)
                      if (isCapturedSessionHeader(entry.key))
                        entry.key: entry.value,
                  },
                ),
        );
      } catch (_) {
        if (before == null) {
          selection.remove(serverId);
        } else {
          selection[serverId] = before;
        }
        if (use != null) await _writeEndpointHint();
        rethrow;
      }
      if (use != null) {
        if (before != use.id) {
          // As for a choice alone: addresses already in this order wrote
          // nothing.
          _serverOwnershipRevision++;
          _stagedServerConfigCandidate = null;
          _cacheManager.invalidate(OptimizedStorageService._activeServerIdKey);
          _cacheRegistry(await _registryForWriteUnlocked());
        }
        await _writeEndpointHint();
      }
      return AddressMoveOutcome.moved;
    }),
  );
}
