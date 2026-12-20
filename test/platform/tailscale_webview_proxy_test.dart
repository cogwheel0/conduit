import 'dart:async';

import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:fake_async/fake_async.dart';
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

  test('applied waits until the newest request has been applied', () async {
    final gates = <String, Completer<void>>{};
    final sync = WebViewProxySync<String>(
      (state) => (gates[state] = Completer<void>()).future,
    );
    var applied = false;

    sync.request('first');
    sync.request('newest');
    unawaited(sync.applied.then((_) => applied = true));
    gates['first']!.complete();
    await pumpEventQueue();
    expect(applied, isFalse);

    gates['newest']!.complete();
    await pumpEventQueue();
    expect(applied, isTrue);

    var idle = false;
    unawaited(sync.applied.then((_) => idle = true));
    await pumpEventQueue();
    expect(idle, isTrue);
  });

  group('a sign-in page gate', () {
    const draft = 'https://draft.internal.lan';
    TailscaleRouter loading() => TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      )
      ..setServerOverrides(const [], complete: false);

    test('holds its server, waits for the saved servers, then for the rule '
        'made with both, and lets its server go when closed', () {
      fakeAsync((time) {
        final router = loading();
        final rules = <List<String>>[];
        final applying = <Completer<void>>[];
        final sync = WebViewProxySync<TailscaleRouter>((router) {
          rules.add(router.webViewRefusedDomains());
          return (applying..add(Completer<void>())).last.future;
        });
        final gate = TailscaleWebViewGate(
          draft,
          ServerTailscaleRouting.always,
          router: router,
          sync: sync,
        );
        var ready = false;
        unawaited(gate.ready.then((_) => ready = true));

        expect(router.webViewRefusedDomains(), contains('draft.internal.lan'));
        time.elapse(const Duration(seconds: 1));
        expect(rules, isEmpty);
        expect(ready, isFalse);

        router.setServerOverrides([
          (
            url: 'https://ai.internal.lan',
            routing: ServerTailscaleRouting.always,
          ),
        ]);
        time.flushMicrotasks();
        expect(rules, hasLength(1));
        expect(
          rules.single,
          containsAll(['draft.internal.lan', 'ai.internal.lan']),
        );
        expect(ready, isFalse);

        applying.single.complete();
        time.flushMicrotasks();
        expect(ready, isTrue);

        gate.dispose();
        expect(
          router.webViewRefusedDomains(),
          isNot(contains('draft.internal.lan')),
        );
      });
    });

    test('opens on the servers known once the node wait has passed', () {
      fakeAsync((time) {
        final router = loading();
        var applied = 0;
        final sync = WebViewProxySync<TailscaleRouter>((_) async => applied++);
        final gate = TailscaleWebViewGate(
          draft,
          ServerTailscaleRouting.always,
          router: router,
          sync: sync,
        );
        var ready = false;
        unawaited(gate.ready.then((_) => ready = true));

        time.elapse(kTailscaleNodeWait - const Duration(milliseconds: 1));
        expect(ready, isFalse);
        time.elapse(const Duration(milliseconds: 1));
        expect(applied, 1);
        expect(ready, isTrue);
        gate.dispose();
      });
    });

    test('where web views have no proxy, opens at once and holds nothing', () {
      fakeAsync((time) {
        final router = loading();
        final gate = TailscaleWebViewGate(
          draft,
          ServerTailscaleRouting.always,
          router: router,
        );
        var ready = false;
        unawaited(gate.ready.then((_) => ready = true));
        time.flushMicrotasks();

        expect(ready, isTrue);
        expect(
          router.webViewRefusedDomains(),
          isNot(contains('draft.internal.lan')),
        );
        gate.dispose();
      });
    });
  });
}
