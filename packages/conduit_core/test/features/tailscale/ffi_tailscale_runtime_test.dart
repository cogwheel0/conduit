import 'dart:io';

import 'package:checks/checks.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:conduit_core/features/tailscale/services/ffi_tailscale_runtime.dart';

void main() {
  test('FfiTailscaleRuntime gracefully reports unavailable for invalid path', () {
    final runtime = FfiTailscaleRuntime(
      libraryPath: '/nonexistent/libconduit_tailscale.dylib',
    );
    addTearDown(runtime.dispose);
    check(runtime.isAvailable).isFalse();
  });

  test('FfiTailscaleRuntime loads built macOS dylib when present', () {
    if (!Platform.isMacOS) return;
    final repoRoot = p.normalize(p.join(Directory.current.path, '..', '..'));
    final candidate = p.join(
      repoRoot,
      'apps',
      'daemon',
      'build',
      'tailscale',
      'libconduit_tailscale.dylib',
    );
    if (!File(candidate).existsSync()) return;

    final runtime = FfiTailscaleRuntime(libraryPath: candidate);
    addTearDown(runtime.dispose);
    check(runtime.isAvailable).isTrue();
  });
}
