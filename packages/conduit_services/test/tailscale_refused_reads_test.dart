/// The daemon's retries leave a read Tailscale refused alone (#1860): it is
/// read again when the router would let its request go (the core's
/// `TailscaleRefusedReads`, which the daemon's container watches with).
@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/model_list_unreadable.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/settled.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

void main() {
  const refused = TailscaleRouteRefused(
    TailscaleRefusalReason.needsLogin,
    always: true,
  );

  test('a refusal is not retried', () {
    check(daemonProviderRetry(0, refused)).isNull();
    check(daemonProviderRetry(0, StateError('kept'))).isNull();
    check(
      daemonProviderRetry(0, const ModelListUnreadable('a page')),
    ).isNull();
    check(daemonProviderRetry(0, const FormatException('a page')))
        .isNotNull();
    check(daemonProviderRetry(0, Exception('offline'))).isNotNull();
  });

  test('a refused read is read again when its server stops being set to '
      'Always', () async {
    final temporary = Directory.systemTemp.createTempSync('refused-reads');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final router = TailscaleRouter.instance
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      )
      ..setServerOverrides([
        (
          url: 'https://ai.internal.lan',
          routing: ServerTailscaleRouting.always,
        ),
      ]);
    addTearDown(router.reset);

    var builds = 0;
    final models = FutureProvider<String>((ref) async {
      builds++;
      router.findProxyForUri(Uri.parse('https://ai.internal.lan/api/models'));
      return 'read';
    });
    runtime.container.listen(models, (_, _) {});
    await pumpEventQueue();
    check(runtime.container.read(models).hasError).isTrue();

    router.setServerOverrides([
      (url: 'https://ai.internal.lan', routing: ServerTailscaleRouting.auto),
    ]);
    await pumpEventQueue();

    check(builds).equals(2);
    check(runtime.container.read(models).value).equals('read');
  });
}
