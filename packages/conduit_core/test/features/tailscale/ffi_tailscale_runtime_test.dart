import 'package:checks/checks.dart';
import 'package:test/test.dart';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/ffi_tailscale_runtime.dart';

void main() {
  test('FfiTailscaleRuntime gracefully reports unavailable for invalid path', () {
    final runtime = FfiTailscaleRuntime(
      libraryPath: '/nonexistent/libconduit_tailscale.dylib',
    );
    addTearDown(runtime.dispose);
    check(runtime.isAvailable).isFalse();
  });

  test('a sign-in link from the node is kept only when it is a web page', () {
    String? link(String raw) =>
        TailscaleStatus.fromNativeJson({'authUrl': raw}).authUrl;

    check(link('https://login.example.com/a/1f2e3d')).equals(
      'https://login.example.com/a/1f2e3d',
    );
    check(link('http://headscale.example.org/register/abc')).equals(
      'http://headscale.example.org/register/abc',
    );
    for (final hostile in [
      'javascript:alert(1)',
      'file:///etc/hosts',
      'conduit://settings',
      'https://',
      'not a url',
    ]) {
      check(link(hostile)).isNull();
    }
  });
}
