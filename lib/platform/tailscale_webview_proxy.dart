import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math';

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
  ref.watch(tailscaleControllerProvider);
  final router = ref.watch(tailscaleRouterProvider);
  ref.watch(tailscaleServerOverridesSyncProvider);
  // The router holds the saved servers and the sign-in pages' servers
  // ([TailscaleWebViewGate]); a change to them changes the rules without a
  // new snapshot.
  final changes = router.changes.listen(
    (_) => _webViewProxySync.request(router),
  );
  ref.onDispose(changes.cancel);
  _webViewProxySync.request(router);
});

final _webViewProxySync = WebViewProxySync<TailscaleRouter>(_syncWebViewProxy);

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
  Completer<void>? _idle;

  void request(T state) {
    _next = state;
    _hasNext = true;
    if (_running) return;
    _running = true;
    unawaited(_drain());
  }

  /// Completes once the newest state requested so far has been applied.
  Future<void> get applied =>
      _running ? (_idle ??= Completer<void>()).future : Future.value();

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
      final idle = _idle;
      _idle = null;
      idle?.complete();
    }
  }
}

/// Holds a sign-in page's first load until the web views' rule counts its
/// server, saved or not yet: the server is held as saved with [routing]
/// until [dispose], the saved servers are read (or the node wait passes, and
/// what is known is all there is), and that rule is applied.
final class TailscaleWebViewGate {
  TailscaleWebViewGate(
    String url,
    ServerTailscaleRouting routing, {
    TailscaleRouter? router,
    WebViewProxySync<TailscaleRouter>? sync,
  }) {
    final proxy = sync ?? _platformSync;
    if (proxy == null) {
      ready = Future.value();
      return;
    }
    final active = router ?? TailscaleRouter.instance;
    _release = active.holdDraft(url, routing);
    ready = () async {
      await active.waitForServers();
      proxy.request(active);
      await proxy.applied;
    }();
  }

  /// Web views take a rule only on iOS and Android.
  static WebViewProxySync<TailscaleRouter>? get _platformSync =>
      kIsWeb || (!Platform.isAndroid && !Platform.isIOS)
      ? null
      : _webViewProxySync;

  late final Future<void> ready;
  void Function()? _release;

  void dispose() {
    final release = _release;
    _release = null;
    release?.call();
  }
}

Future<void> _syncWebViewProxy(TailscaleRouter router) async {
  if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) return;
  try {
    final controller = ProxyController.instance();
    final status = router.status;
    final config = router.config;
    if (!config.enabled || !status.hasProxyReady) {
      // A server set to Always, and the tailnet while inbuilt Tailscale is
      // on, must not be reached on the ordinary network (#1860): send them
      // to a loopback port nothing listens on, so their pages fail to load.
      final refused = router.webViewRefusedDomains();
      if (refused.isEmpty) {
        await controller.clearProxyOverride();
        return;
      }
      await _setProxy(
        controller,
        proxyUrl:
            'http://${Platform.isAndroid ? androidProxyHost : '127.0.0.1'}'
            ':$kRefusingLoopbackPort',
        matchDomains: refused,
        androidProxiedDomains: router.webViewRefusedProxiedDomains(),
        excludedDomains: router.webViewExcludedDomains(),
        refusing: true,
      );
      return;
    }

    await _setProxy(
      controller,
      proxyUrl:
          'http://${Platform.isAndroid ? androidProxyHost : '127.0.0.1'}'
          ':${status.proxyPort}',
      username: status.proxyUsername,
      password: status.proxyPassword,
      matchDomains: router.webViewMatchDomains(),
      androidProxiedDomains: router.webViewProxiedDomains(),
      excludedDomains: router.webViewExcludedDomains(),
    );
  } catch (error) {
    DebugLogger.warning(
      'webview-proxy-sync-failed',
      scope: 'tailscale/webview',
      data: {'error': error.toString()},
    );
  }
}

/// The name Android's web views reach the loopback proxy by. Android tells
/// a challenge's host and realm and nothing else, not its port nor whether
/// a proxy asked, and any server on loopback can name the realm (the proxy
/// tells anyone who connects). Chromium resolves every `*.localhost` name
/// to loopback, so the proxy goes by one only this process knows, and only
/// a challenge from that name is the proxy's.
/// Points in-app web views at [proxyUrl] for [matchDomains] only. Every
/// domain matched must go through the node, so none falls back to the
/// ordinary network when the proxy cannot be reached. An Android web view
/// without reverse bypass cannot proxy only some domains: while [refusing],
/// it is left without a proxy rather than refuse every site.
Future<void> _setProxy(
  ProxyController controller, {
  required String proxyUrl,
  bool refusing = false,
  String? username,
  String? password,
  required List<String> matchDomains,
  required List<String> androidProxiedDomains,
  required List<String> excludedDomains,
}) async {
  if (Platform.isIOS) {
    await controller.setProxyOverride(
      settings: ProxySettings(
        proxyRules: <ProxyRule>[
          ProxyRule(
            url: proxyUrl,
            username: username,
            password: password,
            matchDomains: matchDomains,
            excludedDomains: excludedDomains,
            allowFailover: false,
          ),
        ],
      ),
    );
    return;
  }
  if (!Platform.isAndroid) return;
  final supportsOverride = await WebViewFeature.isFeatureSupported(
    WebViewFeature.PROXY_OVERRIDE,
  );
  if (!supportsOverride) return;
  final supportsReverseBypass = await WebViewFeature.isFeatureSupported(
    WebViewFeature.PROXY_OVERRIDE_REVERSE_BYPASS,
  );
  if (!supportsReverseBypass && refusing) {
    await controller.clearProxyOverride();
    return;
  }
  await controller.setProxyOverride(
    settings: ProxySettings(
      proxyRules: <ProxyRule>[ProxyRule(url: proxyUrl)],
      bypassRules: supportsReverseBypass
          ? androidProxiedDomains
          : excludedDomains,
      reverseBypassEnabled: supportsReverseBypass,
    ),
  );
}

@visibleForTesting
final String androidProxyHost = () {
  final random = Random.secure();
  final label = [
    for (var i = 0; i < 16; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
  return 'ts-$label.localhost';
}();

/// Answers a web view's authentication challenge with the loopback proxy's
/// credentials when the challenge is the proxy's own.
Future<HttpAuthResponse?> answerTailscaleProxyChallenge(
  InAppWebViewController controller,
  URLAuthenticationChallenge challenge,
) async => handleTailscaleWebViewProxyAuth(challenge);

/// Answers HTTP 407 proxy authentication challenges from Android/iOS WebViews
/// targeting Conduit's authenticated loopback `tsnet` proxy.
///
/// Returns null when [challenge] is not for Conduit's active loopback proxy.
@visibleForTesting
HttpAuthResponse? handleTailscaleWebViewProxyAuth(
  URLAuthenticationChallenge challenge, {
  TailscaleRouter? router,
}) {
  final space = challenge.protectionSpace;
  final ourRealm = space.realm == 'conduit-tailscale';
  final activeRouter = router ?? TailscaleRouter.instance;
  final ({String username, String password})? creds;
  if (defaultTargetPlatform == TargetPlatform.android) {
    if (!ourRealm || space.host.toLowerCase() != androidProxyHost) return null;
    creds = activeRouter.credentialsForProxy('127.0.0.1', null);
  } else {
    if (space.proxyType == null && !ourRealm) return null;
    if (space.port == null && !ourRealm) return null;
    creds = activeRouter.credentialsForProxy(space.host, space.port);
  }
  if (creds == null) return null;
  return HttpAuthResponse(
    username: creds.username,
    password: creds.password,
    action: HttpAuthResponseAction.PROCEED,
  );
}
