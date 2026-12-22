import 'package:conduit_core/features/tailscale/services/tailscale_router.dart'
    show TailscaleRouter;
import 'package:conduit_core/models/server_config.dart';

import '../../../platform/tailscale_webview_proxy.dart' show TailscaleWebViewGate;

/// Result of proxy authentication.
class ProxyAuthResult {
  /// Whether authentication was successful.
  final bool success;

  /// Proxy session cookies to be injected into API requests.
  final Map<String, String>? cookies;

  /// JWT token if user is already authenticated via trusted headers.
  /// When oauth2-proxy uses trusted headers, OpenWebUI auto-authenticates
  /// the user after proxy auth, so no separate sign-in is needed.
  final String? jwtToken;

  const ProxyAuthResult({required this.success, this.cookies, this.jwtToken});

  /// Creates a failed result.
  const ProxyAuthResult.failed()
    : success = false,
      cookies = null,
      jwtToken = null;

  /// Creates a successful result with captured cookies.
  const ProxyAuthResult.success({this.cookies, this.jwtToken}) : success = true;

  /// Whether the user is fully authenticated (has JWT token).
  bool get isFullyAuthenticated => jwtToken != null && jwtToken!.isNotEmpty;
}

/// Configuration for the proxy authentication flow.
class ProxyAuthConfig {
  /// The server configuration to authenticate against.
  final ServerConfig serverConfig;

  /// Told once how the page was left: with its result, or with null when
  /// it went without one (back, or its route rebuilt without it). A router
  /// refresh leaves the future of the push that opened this page
  /// unanswered, so a host that needs the result takes it here.
  final void Function(ProxyAuthResult? result)? onFinished;

  /// Start from an empty browser session instead of reusing the proxy
  /// session already in it. Adding another account needs this: the stored
  /// session would sign straight back in as the current user.
  final bool freshSession;

  /// For a saved address being changed: the router as if it were saved
  /// already, which the page's web view follows.
  final TailscaleRouter Function()? routerOnceSaved;

  const ProxyAuthConfig({
    required this.serverConfig,
    this.routerOnceSaved,
    this.onFinished,
    this.freshSession = false,
  });

  TailscaleWebViewGate webViewGate() => TailscaleWebViewGate(
    serverConfig.url,
    serverConfig.tailscaleRouting,
    routerOnceSaved: routerOnceSaved,
  );
}
