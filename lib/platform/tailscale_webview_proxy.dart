import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Synchronizes Conduit's inbuilt Tailscale loopback proxy with in-app
/// WebViews (`WKWebsiteDataStore.proxyConfigurations` on iOS 17+ and
/// `androidx.webkit.ProxyController` on Android) so OAuth / reverse-proxy
/// browser sign-in works against Tailscale-only servers.
final tailscaleWebViewProxyProvider = Provider<void>((ref) {
  final snapshot = ref.watch(tailscaleControllerProvider);
  final router = ref.watch(tailscaleRouterProvider);
  unawaited(_syncWebViewProxy(snapshot, router));
});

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
    final isSmart = config.routingMode == TailscaleRoutingMode.smartAuto;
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
              matchDomains: isSmart ? matchDomains : null,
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

      final useReverseBypass = isSmart && supportsReverseBypass;
      await controller.setProxyOverride(
        settings: ProxySettings(
          proxyRules: <ProxyRule>[ProxyRule(url: proxyUrl)],
          bypassRules: useReverseBypass
              ? router.webViewProxiedDomains()
              : excludedDomains,
          reverseBypassEnabled: useReverseBypass,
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
  final port = space.port;
  if (port == null) return null;
  final isProxyChallenge =
      space.proxyType != null || space.realm == 'conduit-tailscale';
  if (!isProxyChallenge) return null;
  final activeRouter = router ?? TailscaleRouter.instance;
  final creds = activeRouter.credentialsForProxy(space.host, port);
  if (creds == null) return null;
  return HttpAuthResponse(
    username: creds.username,
    password: creds.password,
    action: HttpAuthResponseAction.PROCEED,
  );
}
