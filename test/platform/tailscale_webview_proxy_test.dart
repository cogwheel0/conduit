import 'dart:async';

import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Android answers only a challenge from the name it gave the proxy', () {
    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.connected,
          proxyPort: 54321,
          proxyUsername: 'u-session',
          proxyPassword: 'p-secret',
        ),
      );
    URLAuthenticationChallenge challenge(String host) =>
        URLAuthenticationChallenge(
          protectionSpace: URLProtectionSpace(
            host: host,
            port: 443,
            protocol: 'https',
            realm: 'conduit-tailscale',
          ),
        );

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    // The challenge carries the page's port, not the proxy's.
    final answer = handleTailscaleWebViewProxyAuth(
      challenge(androidProxyHost),
      router: router,
    );
    expect(answer?.username, 'u-session');
    expect(answer?.password, 'p-secret');
    // The realm alone is not enough: any server a page reaches can name it,
    // another app's on loopback too, whatever page sent the web view there.
    for (final host in ['127.0.0.1', 'localhost', 'chat.example.com']) {
      expect(
        handleTailscaleWebViewProxyAuth(challenge(host), router: router),
        isNull,
        reason: host,
      );
    }
  });

  test('a sync still running is followed only by the newest request', () async {
    final applied = <String>[];
    final gates = <String, Completer<void>>{};
    final sync = WebViewProxySync<String>((state) {
      applied.add(state);
      return (gates[state] = Completer<void>()).future;
    });

    sync.request('enabled');
    sync.request('stale');
    sync.request('disabled');
    expect(applied, ['enabled']);

    gates['enabled']!.complete();
    await pumpEventQueue();
    expect(applied, ['enabled', 'disabled']);

    gates['disabled']!.complete();
    await pumpEventQueue();
    sync.request('again');
    expect(applied, ['enabled', 'disabled', 'again']);
    gates['again']!.complete();
  });
}
