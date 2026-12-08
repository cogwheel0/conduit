import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Synchronizes Conduit's inbuilt Tailscale loopback proxy with in-app
/// WebViews (`WKWebsiteDataStore.proxyConfigurations` on iOS 17+ and
/// `androidx.webkit.ProxyController` on Android) so OAuth / reverse-proxy
/// browser sign-in works against Tailscale-only servers.
final tailscaleWebViewProxyProvider = Provider<void>((ref) {
  final snapshot = ref.watch(tailscaleControllerProvider);
  final router = ref.watch(tailscaleRouterProvider);
  // The router holds the saved servers' overrides; a change to them changes
  // the rules without a new snapshot.
  ref.watch(tailscaleServerOverridesSyncProvider);
  _webViewProxySync.request((snapshot: snapshot, router: router));
});

final _webViewProxySync =
    WebViewProxySync<({TailscaleSnapshot snapshot, TailscaleRouter router})>(
      (state) => _syncWebViewProxy(state.snapshot, state.router),
    );

/// Runs one sync at a time. The platform calls of an older sync can finish
/// after a newer one starts, so a request made while one runs waits for it,
/// and only the newest of those runs next.
@visibleForTesting
final class WebViewProxySync<T> {
  WebViewProxySync(this._apply);

  final Future<void> Function(T state) _apply;
  T? _next;
  bool _hasNext = false;
  bool _running = false;

  void request(T state) {
    _next = state;
    _hasNext = true;
    if (_running) return;
    _running = true;
    unawaited(_drain());
  }

  Future<void> _drain() async {
    try {
      while (_hasNext) {
        final state = _next as T;
        _hasNext = false;
        _next = null;
        await _apply(state);
      }
    } finally {
      _running = false;
    }
  }
}

Future<void> _syncWebViewProxy(
  TailscaleSnapshot snapshot,
  TailscaleRouter router,
) async {
  if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) return;
  try {
    final controller = ProxyController.instance();
    final status = snapshot.status;
    final config = snapshot.config;
    if (!config.enabled || !status.hasProxyReady) {
      await controller.clearProxyOverride();
      return;
    }

    final proxyUrl = 'http://127.0.0.1:${status.proxyPort}';
    final matchDomains = router.webViewMatchDomains();
    final excludedDomains = router.webViewExcludedDomains();

    if (Platform.isIOS) {
      await controller.setProxyOverride(
        settings: ProxySettings(
          proxyRules: <ProxyRule>[
            ProxyRule(
              url: proxyUrl,
              username: status.proxyUsername,
              password: status.proxyPassword,
              matchDomains: matchDomains,
              excludedDomains: excludedDomains,
              allowFailover: true,
            ),
          ],
        ),
      );
      return;
    }

    if (Platform.isAndroid) {
      final supportsOverride = await WebViewFeature.isFeatureSupported(
        WebViewFeature.PROXY_OVERRIDE,
      );
      if (!supportsOverride) return;
      final supportsReverseBypass = await WebViewFeature.isFeatureSupported(
        WebViewFeature.PROXY_OVERRIDE_REVERSE_BYPASS,
      );

      // Without reverse bypass the whole web view goes through the node,
      // whose dialer reaches hosts outside the tailnet directly.
      await controller.setProxyOverride(
        settings: ProxySettings(
          proxyRules: <ProxyRule>[ProxyRule(url: proxyUrl)],
          bypassRules: supportsReverseBypass
              ? router.webViewProxiedDomains()
              : excludedDomains,
          reverseBypassEnabled: supportsReverseBypass,
        ),
      );
    }
  } catch (error) {
    DebugLogger.warning(
      'webview-proxy-sync-failed',
      scope: 'tailscale/webview',
      data: {'error': error.toString()},
    );
  }
}

/// Answers HTTP 407 proxy authentication challenges from Android/iOS WebViews
/// targeting Conduit's authenticated loopback `tsnet` proxy.
///
/// Returns null when [challenge] is not for Conduit's active loopback proxy.
HttpAuthResponse? handleTailscaleWebViewProxyAuth(
  URLAuthenticationChallenge challenge, {
  TailscaleRouter? router,
}) {
  final space = challenge.protectionSpace;
  final ourRealm = space.realm == 'conduit-tailscale';
  if (space.proxyType == null && !ourRealm) return null;
  // Android gives the page's port, not the proxy's; the loopback host the
  // router still requires is what no page's own server can claim.
  final port = defaultTargetPlatform == TargetPlatform.android && ourRealm
      ? null
      : space.port;
  if (port == null && !ourRealm) return null;
  final activeRouter = router ?? TailscaleRouter.instance;
  final creds = activeRouter.credentialsForProxy(space.host, port);
  if (creds == null) return null;
  return HttpAuthResponse(
    username: creds.username,
    password: creds.password,
    action: HttpAuthResponseAction.PROCEED,
  );
}
