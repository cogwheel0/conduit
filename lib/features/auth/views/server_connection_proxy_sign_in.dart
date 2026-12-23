part of 'server_connection_page.dart';

/// The sign-in proxy's part of the connection page: the cookie an address
/// being edited keeps, and the proxy's own sign-in page.
extension _ProxySignIn on _ServerConnectionPageState {
  Future<AddressCheckRoute Function(String url)> _checkRoutes(
    ProviderContainer container,
    ServerTailscaleRouting routing,
  ) => addressCheckRoutes(
    container,
    serverId: widget.routesOfServerId,
    endpointId: widget.endpointId,
    editedFrom: _editedFrom,
    routing: routing,
  );

  /// The typed address as it is checked, and how its check goes out.
  Future<(String, AddressCheckRoute)> _addressToCheck(
    ProviderContainer container,
  ) async {
    final routeAt = await _checkRoutes(container, _tailscaleRouting);
    final url = await resolveServerAddressInput(
      _urlController.text.trim(),
      routeAt: routeAt,
    );
    return (url, routeAt(url));
  }

  /// The client that checks [config] with what its proxy's sign-in
  /// captured, going out as the check before it did.
  Future<ApiService> _apiWithProxySession(
    ServerConfig config,
    WorkerManager workerManager,
    String? token,
  ) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final routeAt = await _checkRoutes(container, config.tailscaleRouting);
    final route = routeAt(config.url);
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
          serverConfig: tempConfig,
          freshSession: widget.addingAccount,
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
