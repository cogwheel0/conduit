part of 'server_connection_page.dart';

/// The sign-in proxy's part of the connection page: the cookie an address
/// being edited keeps, and the proxy's own sign-in page.
extension _ProxySignIn on _ServerConnectionPageState {
  /// Finishes a sign-out this device couldn't, as a new sign-in begins: the
  /// form may remember the cookie it left. What can't be cleared leaves the
  /// sign-in to go on without a cookie; storage that never answers stops it:
  /// that is thrown.
  ///
  /// Returns whether the sign-in is still the page's.
  Future<bool> _finishEarlierSignOut() async {
    final auth = ref.read(authStateManagerProvider.notifier);
    if (_editingRoutes || !auth.signOutUnfinished) return true;
    _filledFrom = null;
    final isCurrent = _attempts.begin();
    await auth.finishUnfinishedSignOut(wanted: isCurrent);
    return isCurrent();
  }

  /// How the check at [url], to be saved with [routing], goes out.
  AddressCheckRoute _checkRoute(String url, ServerTailscaleRouting routing) =>
      addressCheckRoute(
        ProviderScope.containerOf(context, listen: false),
        url,
        serverId: widget.routesOfServerId,
        endpointId: widget.endpointId,
        editedFrom: _editedFrom,
        routing: routing,
      );

  /// The client that checks [config] with what its proxy's sign-in
  /// captured, going out as the check before it did.
  ApiService _apiWithProxySession(
    ServerConfig config,
    WorkerManager workerManager,
    String? token,
  ) {
    final route = _checkRoute(config.url, config.tailscaleRouting);
    return ApiService(
      serverConfig: config.copyWith(tailscaleRouting: route.routing),
      workerManager: workerManager,
      authToken: token,
      routerFor: route.routerFor,
    );
  }

  /// [draft] with the proxy cookie kept on the address being edited, the
  /// active account's when it is on the server, else another account's.
  /// Unchanged while adding an address, or once [draft] reaches somewhere
  /// else ([keptAddressSessionHeaders]).
  Future<ServerConfig> _withKeptAddressCookie(ServerConfig draft) async {
    final serverId = widget.routesOfServerId;
    if (serverId == null || widget.endpointId == null) return draft;
    final storage = ref.read(optimizedStorageServiceProvider);
    final registry = await storage.getOpenWebUiRegistryStrict();
    // As storage counts it, as the check of the address does.
    final activeId = await storage.getEffectiveActiveServerId();
    return withKeptAddressCookie(
      draft,
      registry: registry,
      serverId: serverId,
      endpointId: widget.endpointId,
      accountIds: addressCheckAccountIds(
        registry,
        serverId: serverId,
        activeAccountId: activeId,
      ),
    );
  }

  /// The account a proxy sign-in is for: an edited address's is the account
  /// in use, when it is on that server; a connection's is its own, new one.
  String _proxySessionOf(ServerConfig config) {
    final accounts = ref.read(openWebUiAccountsProvider).asData?.value ?? [];
    final inUse = accounts.where(
      (it) => it.isActive && it.server.id == widget.routesOfServerId,
    );
    return inUse.firstOrNull?.id ?? config.id;
  }

  /// Handles proxy authentication flow.
  ///
  /// Opens the proxy auth page in a WebView where the user authenticates
  /// through the proxy (oauth2-proxy, Pangolin, etc.).
  ///
  /// After proxy auth completes, the cookies are captured and added to
  /// the server config. Then the normal authentication flow proceeds.
  void _handleProxyAuth(
    ServerConfig tempConfig,
    WorkerManager workerManager,
    int sessionRevision,
  ) {
    if (!mounted) return;
    if (_editingRoutes) {
      refuseSignInPageOfAlways(
        ProviderScope.containerOf(context, listen: false),
        tempConfig.url,
      );
    }

    // Addresses are edited signed in, and the router keeps a signed-in user
    // off sign-in screens; the editor lets the proxy sign-in through while it
    // waits on it.
    final routeEditing = _editingRoutes
        ? ref.read(proxySignInForRouteEditingProvider.notifier)
        : null;
    routeEditing?.begin();
    // Opened, not awaited: a router refresh leaves a push's future
    // unanswered, which left this page connecting after the proxy page went.
    // The page answers here instead, once, however it is left.
    unawaited(
      context.pushNamed<ProxyAuthResult>(
        RouteNames.proxyAuth,
        extra: ProxyAuthConfig(
          serverConfig: tempConfig.copyWith(id: _proxySessionOf(tempConfig)),
          onFinished: (result) {
            routeEditing?.end();
            unawaited(
              _continueAfterProxyAuth(
                result,
                tempConfig,
                workerManager,
                sessionRevision,
              ),
            );
          },
        ),
      ),
    );
  }
}
