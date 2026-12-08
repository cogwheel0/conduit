import 'dart:async';

import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Android answers its proxy challenge, which carries the page port', () {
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

    final answer = handleTailscaleWebViewProxyAuth(
      challenge('127.0.0.1'),
      router: router,
      pageUrl: Uri.parse('https://sso.tail1234.ts.net/login'),
    );
    expect(answer?.username, 'u-session');
    expect(answer?.password, 'p-secret');
    // A page served from loopback (another app on the phone, reached by a
    // redirect) can name the realm too: it gets nothing.
    expect(
      handleTailscaleWebViewProxyAuth(
        challenge('127.0.0.1'),
        router: router,
        pageUrl: Uri.parse('http://127.0.0.1:8080/'),
      ),
      isNull,
    );
    // The realm alone is not enough: a page's own server can name it.
    expect(
      handleTailscaleWebViewProxyAuth(
        challenge('chat.example.com'),
        router: router,
      ),
      isNull,
    );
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
