import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/ports/browser_auth_port.dart';
import 'package:conduit_core/ports/external_url_port.dart';

/// [systemBrowserUnreachable]: the gateway is reached through inbuilt
/// Tailscale, which the system browser that native sign-in opens does not
/// use; the dashboard signs in from an in-app window that does.
HermesDesktopAuthKind hermesRecommendedDesktopAuth(
  Map<String, dynamic> status, {
  required bool hasAccessHeaders,
  bool systemBrowserUnreachable = false,
}) {
  if (status['auth_required'] == false) {
    return HermesDesktopAuthKind.legacyToken;
  }
  final flows = status['auth_flows'];
  final native =
      flows is List &&
      flows.any(
        (flow) =>
            flow == 'native_pkce' ||
            flow is Map &&
                (flow['id'] == 'native_pkce' || flow['type'] == 'native_pkce'),
      );
  // A deployment gated only by its provisioned session token (Hermes 0.22.6+
  // `session-token` provider) offers no interactive sign-in: its login page
  // is just a note, so the token itself is the credential.
  if (!native && hermesDesktopAcceptsSessionToken(status)) {
    return HermesDesktopAuthKind.legacyToken;
  }
  return native && !hasAccessHeaders && !systemBrowserUnreachable
      ? HermesDesktopAuthKind.nativePkce
      : HermesDesktopAuthKind.dashboardCookie;
}

/// Why a connection editor's profile list is not the gateway's own: the
/// editor keeps the profile it has, and says this under the list.
enum HermesProfileListIssue {
  /// No usable server URL yet.
  noUrl,

  /// Listing would send the draft's credentials unencrypted before the
  /// user agreed to (Test, Save or sign-in asks).
  testFirst,

  /// The gateway listed none.
  empty,

  /// The gateway refused, or could not be reached: sign in first.
  signInFirst,
}

/// What keeps [draft]'s profiles from being listed at all, or null when
/// they can be asked for.
HermesProfileListIssue? hermesProfileListBlocker(HermesConfig draft) {
  if (HermesConfig.connectionOrigin(draft.baseUrl) == null) {
    return HermesProfileListIssue.noUrl;
  }
  if (!draft.mayUsePlainHttp) return HermesProfileListIssue.testFirst;
  return null;
}

/// In-memory comparison only. Contains access headers, never log it.
String hermesAuthDraftIdentity(HermesConfig config, Object salt) {
  final headers = config.accessHeaders.entries.toList()
    ..sort(
      (left, right) =>
          left.key.toLowerCase().compareTo(right.key.toLowerCase()),
    );
  final legacyMarker =
      config.desktopAuthKind == HermesDesktopAuthKind.legacyToken
      ? Object.hash(salt, config.desktopCredentials?.legacyToken)
      : 0;
  return '${HermesConfig.connectionEndpoint(config.baseUrl)}\u0000'
      '${config.desktopAuthKind.name}\u0000'
      '$legacyMarker\u0000'
      '${headers.map((entry) => '${entry.key.toLowerCase()}=${entry.value}').join('\u0000')}';
}

/// A listing from before a route change is no answer for the new route.
String hermesProfileListIdentity(HermesConfig config, Object salt) =>
    '${hermesAuthDraftIdentity(config, salt)}\u0000${config.tailscaleRouting.name}';

Set<String> hermesProfileOptions(String current, List<String> profiles) => {
  current,
  ...profiles,
};

/// The profile an editor shows once the gateway listed [profiles]:
/// [current] while it is listed, else `default`, else the first. An empty
/// list keeps [current].
String hermesProfileAfterRefresh(
  List<String> profiles,
  String current, {
  bool keepProfile = false,
}) {
  if (keepProfile || profiles.isEmpty || profiles.contains(current)) {
    return current;
  }
  return profiles.contains('default') ? 'default' : profiles.first;
}

bool hermesDesktopConnectionMatches(HermesConfig left, HermesConfig right) {
  if (HermesConfig.connectionEndpoint(left.baseUrl) !=
          HermesConfig.connectionEndpoint(right.baseUrl) ||
      left.desktopAuthKind != right.desktopAuthKind ||
      left.desktopProfile != right.desktopProfile ||
      (left.desktopAuthKind == HermesDesktopAuthKind.legacyToken &&
          left.desktopCredentials?.legacyToken !=
              right.desktopCredentials?.legacyToken) ||
      left.accessHeaders.length != right.accessHeaders.length) {
    return false;
  }
  final rightHeaders = {
    for (final entry in right.accessHeaders.entries)
      entry.key.toLowerCase(): entry.value,
  };
  return left.accessHeaders.entries.every(
    (entry) => rightHeaders[entry.key.toLowerCase()] == entry.value,
  );
}

/// Whether a client built from [client] can answer for [draft]: the same
/// connection, reached the same way. Token writes judge by
/// [hermesDesktopConnectionMatches] alone, since another route reaches the
/// same gateway, whose tokens they are.
bool hermesDesktopClientServes(HermesConfig client, HermesConfig draft) =>
    client.tailscaleRouting == draft.tailscaleRouting &&
    hermesDesktopConnectionMatches(client, draft);

final class HermesDesktopConnectionCoordinator {
  const HermesDesktopConnectionCoordinator({
    this.openExternalUrl,
    this.browserAuth,
    this.dashboardBridgeFactory,
  });

  final OpenExternalUrlPort? openExternalUrl;
  final BrowserAuthPort? browserAuth;
  final HermesDashboardBridgeFactory? dashboardBridgeFactory;

  /// [config]'s profiles, through [service] when given, else a client of
  /// its own. Such a client renewing a saved connection's tokens takes
  /// [readStoredTokens] and [guardTokens] from that connection (the config
  /// controller's `tokenAccessFor`), so it takes turns with the live client
  /// rather than spend a refresh token the live one is spending.
  Future<List<String>> profiles(
    HermesConfig config, {
    HermesDesktopApiService? service,
    HermesDesktopCredentialsWriter? onCredentialsChanged,
    HermesDesktopTokensReader? readStoredTokens,
    HermesDesktopTokenGuard? guardTokens,
  }) {
    if (service != null) return service.listProfiles();
    if (config.desktopCredentials?.nativeTokens != null &&
        onCredentialsChanged == null) {
      throw StateError('Save the Hermes server before loading profiles.');
    }
    return _using(
      config,
      (temporary) => temporary.listProfiles(),
      onCredentialsChanged: onCredentialsChanged,
      readStoredTokens: readStoredTokens,
      guardTokens: guardTokens,
    );
  }

  /// Whether the user signed in: false when they closed the browser.
  Future<bool> signInNative(
    HermesConfig config, {
    required HermesDesktopCredentialsWriter onCredentialsChanged,
    HermesDesktopApiService? service,
  }) async {
    final tokens =
        await (service?.signInNative() ??
            _using(
              config,
              (temporary) => temporary.signInNative(),
              onCredentialsChanged: onCredentialsChanged,
            ));
    return tokens != null;
  }

  Future<HermesDesktopAuthKind> recommendedAuth(HermesConfig config) =>
      _using(config, (service) async {
        final status = await service.statusProbe(refresh: true);
        final gateway = Uri.tryParse(config.baseUrl);
        return hermesRecommendedDesktopAuth(
          status,
          hasAccessHeaders: config.accessHeaders.isNotEmpty,
          // Through the node, or refused until it is ready: either way not
          // a route the system browser has.
          systemBrowserUnreachable:
              gateway != null &&
              TailscaleRouter.instance.decide(
                gateway,
                explicitOverride: config.tailscaleRouting,
              ) is! TailscaleDirectRoute,
        );
      });

  Future<T> _using<T>(
    HermesConfig config,
    Future<T> Function(HermesDesktopApiService service) operation, {
    HermesDesktopCredentialsWriter? onCredentialsChanged,
    HermesDesktopTokensReader? readStoredTokens,
    HermesDesktopTokenGuard? guardTokens,
  }) async {
    // Every request from a draft sends its credentials (access headers at
    // least): never unencrypted unasked.
    if (!config.mayUsePlainHttp) throw const HermesPlainHttpConsentRequired();
    final service = HermesDesktopApiService(
      config: config,
      openExternalUrl: openExternalUrl,
      browserAuth: browserAuth,
      dashboardBridgeFactory: dashboardBridgeFactory,
      onCredentialsChanged: onCredentialsChanged,
      readStoredTokens: readStoredTokens,
      guardTokens: guardTokens,
    );
    try {
      return await operation(service);
    } finally {
      service.close();
    }
  }
}
