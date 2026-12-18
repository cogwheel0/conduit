/// The daemon's retries leave a read Tailscale refused alone (#1860): it is
/// read again when Tailscale lets it go (the core's `TailscaleRefusedReads`).
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_services/src/settled.dart';
import 'package:test/test.dart';

void main() {
  const refused = TailscaleRouteRefused(
    TailscaleRefusalReason.needsLogin,
    always: true,
  );

  test('a refusal is not retried', () {
    check(daemonProviderRetry(0, refused)).isNull();
    check(daemonProviderRetry(0, StateError('kept'))).isNull();
    check(daemonProviderRetry(0, Exception('offline'))).isNotNull();
  });
}
