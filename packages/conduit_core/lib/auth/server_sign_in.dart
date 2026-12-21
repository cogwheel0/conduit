import 'package:collection/collection.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';

/// Authentication mode options
enum AuthMode {
  credentials, // Email/password
  token, // JWT token
  sso, // OAuth/OIDC in the system browser or the in-app WebView
  ldap, // LDAP username/password
}

String normalizeAuthenticationServerUrl(String value) {
  final trimmed = value.trim();
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null || !parsed.hasScheme || parsed.host.isEmpty) {
    return trimmed;
  }

  var path = parsed.path;
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  if (path == '/') path = '';
  return parsed
      .replace(
        scheme: parsed.scheme.toLowerCase(),
        host: parsed.host.toLowerCase(),
        path: path,
      )
      .toString();
}

bool authenticationServerMatchesSelection(
  ServerConfig? actual,
  ServerConfig expected,
) {
  return actual != null &&
      actual.id == expected.id &&
      actual.apiKey == null &&
      normalizeAuthenticationServerUrl(actual.url) ==
          normalizeAuthenticationServerUrl(expected.url) &&
      const MapEquality<String, String>().equals(
        actual.customHeaders,
        expected.customHeaders,
      ) &&
      actual.allowSelfSignedCertificates ==
          expected.allowSelfSignedCertificates &&
      actual.mtlsCertificateChainPem == expected.mtlsCertificateChainPem &&
      actual.mtlsPrivateKeyPem == expected.mtlsPrivateKeyPem &&
      actual.mtlsPrivateKeyPassword == expected.mtlsPrivateKeyPassword &&
      actual.tailscaleRouting == expected.tailscaleRouting;
}

/// Whether the selected server's newly-created API client is safe for sign-in.
///
/// Selection deliberately strips legacy [ServerConfig.apiKey] values, and the
/// replacement client must not inherit a bearer from the prior session.
bool authenticationApiMatchesSelection(
  ApiService? actual,
  ServerConfig expected,
) {
  return actual != null &&
      actual.authToken == null &&
      authenticationServerMatchesSelection(actual.serverConfig, expected);
}

enum SsoRoute { unavailable, webView, browserSetup, browser }

/// Display order and initial choice differ. A configured browser wins,
/// followed by a single usable SSO provider (or a trusted header signed in
/// through the server's page), password, LDAP, then token.
///
/// Open WebUI 0.14.2 and later take no pasted token: one lasts 15 minutes
/// with nothing to renew, and the web UI gives none to copy. A trusted
/// header signs in through the server's own page in the web view there.
final class ServerSignIn {
  ServerSignIn({
    required BackendConfig? config,
    required bool webViewSupported,
    required BrowserSignInAvailability browser,
    required bool browserConfigured,
  }) {
    tokenRetired = config?.hasAppSessions ?? false;
    final trustedHeader = tokenRetired && (config?.authTrustedHeader ?? false);
    webViewSso =
        webViewSupported && ((config?.hasSsoEnabled ?? true) || trustedHeader);
    route = browser.browserSupported && browserConfigured
        ? SsoRoute.browser
        : webViewSso
        ? SsoRoute.webView
        : browser.browserSupported &&
              browser.serverSupported &&
              browser.providers.isNotEmpty
        ? SsoRoute.browserSetup
        : SsoRoute.unavailable;
    modes = List.unmodifiable([
      if (config?.enableLoginForm ?? true) AuthMode.credentials,
      if (route != SsoRoute.unavailable) AuthMode.sso,
      if (config?.enableLdap ?? false) AuthMode.ldap,
      if (!tokenRetired) AuthMode.token,
    ]);
    initial =
        route == SsoRoute.browser ||
            (route != SsoRoute.unavailable &&
                (config?.oauthProviders.enabledProviders.length == 1 ||
                    trustedHeader))
        ? AuthMode.sso
        // SSO alone (0.14.2 and later take no pasted token) is first too. A
        // device that can show none of the methods keeps the password form.
        : modes.firstWhere(
            (mode) => mode != AuthMode.sso,
            orElse: () => modes.firstOrNull ?? AuthMode.credentials,
          );
  }

  /// The server takes no pasted token (0.14.2 and later).
  late final bool tokenRetired;
  late final bool webViewSso;
  late final SsoRoute route;
  late final List<AuthMode> modes;
  late final AuthMode initial;
}

/// What a sign-in page opened without the server's config learns from it:
/// the config (`/api/config`, which also records the version the server
/// gives), or, when it gives none this app can read, whether the server is
/// there at all (`/health`). Reached but unread, the page offers today's
/// methods; out of reach, it says so.
Future<({BackendConfig? config, bool reachable})> askSignInServer(
  ApiService api,
) async {
  final config = await api.verifyAndGetConfig();
  if (config != null) return (config: config, reachable: true);
  final health = await api.checkHealthWithProxyDetection();
  return (config: null, reachable: health != HealthCheckResult.unreachable);
}

enum ServerDiscoveryStep {
  verifyConfig,
  handOffProxy,
  signInToProxy,
  proxyUnsupported,
  unreachable,
  notOpenWebUI,
  unhealthy,
}

/// An embedded editor hands proxy sign-in back to its host before any
/// browser is opened. Only a healthy server proceeds to config discovery.
ServerDiscoveryStep serverDiscoveryStep(
  HealthCheckResult health, {
  required bool embedded,
  required bool webViewSupported,
}) => switch (health) {
  HealthCheckResult.healthy => ServerDiscoveryStep.verifyConfig,
  HealthCheckResult.proxyAuthRequired when embedded =>
    ServerDiscoveryStep.handOffProxy,
  HealthCheckResult.proxyAuthRequired =>
    webViewSupported
        ? ServerDiscoveryStep.signInToProxy
        : ServerDiscoveryStep.proxyUnsupported,
  HealthCheckResult.unreachable => ServerDiscoveryStep.unreachable,
  HealthCheckResult.notOpenWebUI => ServerDiscoveryStep.notOpenWebUI,
  HealthCheckResult.unhealthy => ServerDiscoveryStep.unhealthy,
};
