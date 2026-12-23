part of 'optimized_storage_service.dart';

/// [account] with [from]'s session headers in place of its own; as it is
/// when null.
ServerConfig _withSessionHeaders(
  ServerConfig account,
  Map<String, String>? from,
) => from == null
    ? account
    : account.copyWith(
        customHeaders: {
          for (final entry in account.customHeaders.entries)
            if (!isCapturedSessionHeader(entry.key)) entry.key: entry.value,
          for (final entry in from.entries)
            if (isCapturedSessionHeader(entry.key)) entry.key: entry.value,
        },
      );

/// [configs] with account [id] the active one, holding [sessionHeaders] when
/// given, and whether that differs from what is saved.
(List<ServerConfig>, {bool needWrite}) _madeActive(
  List<ServerConfig> configs,
  String id,
  Map<String, String>? sessionHeaders,
) => (
  [
    for (final config in configs)
      config.id == id
          ? _withSessionHeaders(config, sessionHeaders).copyWith(isActive: true)
          : config.copyWith(isActive: false),
  ],
  needWrite:
      sessionHeaders != null ||
      configs.any((config) => config.isActive != (config.id == id)),
);

/// A route's captured session headers, replaced only by whoever last saw
/// them: a proxy renewal's every write is one of these.
extension RouteSessionHeaderSwap on OptimizedStorageService {
  /// The route [account], a projection of the registry, was read from; null
  /// once no route carries it.
  Future<OpenWebUiEndpoint?> routeCarrying(ServerConfig account) async {
    final registry = await getOpenWebUiRegistryStrict();
    final saved = registry.account(account.id);
    final server = saved == null ? null : registry.server(saved.serverId);
    final route = server?.routeForConnection(
      account,
      selectedEndpointId: endpointSelection[server.id],
    );
    return route != null && route.carries(account) ? route : null;
  }

  /// Replaces the session headers [accountId] captured on [route] with
  /// those of [headers], and returns true, only while every one of these
  /// still holds when the write runs, under storage's locks:
  /// - they are [expected] (both read as their session headers only; none
  ///   stored reads as none);
  /// - the route stored under [route]'s id reaches the origin and client
  ///   identity [route] does;
  /// - no sign-out has revoked cookies since [sessionRevision] was read.
  ///
  /// Otherwise it writes nothing: a newer sign-in, an edit or a sign-out
  /// owns that route's cookies now.
  Future<bool> replaceEndpointSessionHeaders({
    required String accountId,
    required OpenWebUiEndpoint route,
    required Map<String, String> expected,
    required Map<String, String> headers,
    required int sessionRevision,
  }) {
    Map<String, String> session(Map<String, String>? all) => {
      for (final entry in (all ?? const <String, String>{}).entries)
        if (isCapturedSessionHeader(entry.key)) entry.key: entry.value,
    };
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        if (sessionRevision != _sessionRevocationRevision) return false;
        final registry = await _registryForWriteUnlocked();
        final account = registry.account(accountId);
        final stored = account == null
            ? null
            : registry.server(account.serverId)?.endpoint(route.id);
        if (account == null ||
            stored == null ||
            !stored.sameSessionOwner(route) ||
            !const MapEquality<String, String>().equals(
              session(account.capturedHeaders[route.id]),
              session(expected),
            )) {
          return false;
        }
        await _saveRegistryUnlocked(
          registry.withAccount(
            account.copyWith(
              capturedHeaders: {
                ...account.capturedHeaders,
                route.id: session(headers),
              },
            ),
          ),
        );
        return true;
      }),
    );
  }
}
