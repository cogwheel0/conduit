import 'package:conduit_core/models/server_config.dart';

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
  /// The server configuration to authenticate against. Its id is the account's
  /// the sign-in is for: the page keeps the proxy session already in the web
  /// views only if that account was the last to sign in there. A new
  /// connection's id is nobody's yet, so it starts from an empty one.
  final ServerConfig serverConfig;

  /// Told once how the page was left: with its result, or with null when
  /// it went without one (back, or its route rebuilt without it). A router
  /// refresh leaves the future of the push that opened this page
  /// unanswered, so a host that needs the result takes it here.
  final void Function(ProxyAuthResult? result)? onFinished;

  /// The page that opened this one owns the web views' store: it emptied and
  /// marked it before, and wipes it after, whatever this page left there.
  final bool storeIsOpeners;

  const ProxyAuthConfig({
    required this.serverConfig,
    this.onFinished,
    this.storeIsOpeners = false,
  });
}
