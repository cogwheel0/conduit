import 'dart:async';

import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
