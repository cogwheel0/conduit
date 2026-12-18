/// A read a host's providers made while Tailscale refused it (#1860): not
/// retried, since nothing changes until Tailscale lets it go, and read again
/// then. The phone's container takes [retryUnlessTailscaleRefused]; the
/// daemon's has a rule of its own.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_refused_reads.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Releases extends TailscaleReleases {
  @override
  int build() => 0;

  void release() => state++;
}

void main() {
  const refused = TailscaleRouteRefused(
    TailscaleRefusalReason.needsLogin,
    always: true,
  );

  test('a refusal is not retried; anything else is as Riverpod retries it', () {
    check(retryUnlessTailscaleRefused(0, refused)).isNull();
    check(retryUnlessTailscaleRefused(0, StateError('kept'))).isNull();
    check(retryUnlessTailscaleRefused(0, Exception('offline')))
        .equals(ProviderContainer.defaultRetry(0, Exception('offline')));
  });

  test('a read Tailscale refused is read again when it lets requests go, '
      'and one that did not fail is left alone', () async {
    final reads = TailscaleRefusedReads();
    final container = ProviderContainer(
      observers: [reads],
      retry: retryUnlessTailscaleRefused,
      overrides: [tailscaleReleasesProvider.overrideWith(_Releases.new)],
    );
    addTearDown(container.dispose);
    readAgainOnTailscaleRelease(container, reads);

    var models = 0;
    var notes = 0;
    final modelsProvider = FutureProvider<int>((ref) async {
      models++;
      if (models == 1) throw refused;
      return models;
    });
    final notesProvider = FutureProvider<int>((ref) async => ++notes);
    container
      ..listen(modelsProvider, (_, _) {})
      ..listen(notesProvider, (_, _) {});

    await check(container.read(modelsProvider.future)).throws<Object>();
    await container.read(notesProvider.future);
    check(models).equals(1);

    (container.read(tailscaleReleasesProvider.notifier) as _Releases).release();
    await pumpEventQueue();

    check(await container.read(modelsProvider.future)).equals(2);
    check(notes).equals(1);

    // Read once more: nothing failed since, nothing more to read.
    (container.read(tailscaleReleasesProvider.notifier) as _Releases).release();
    await pumpEventQueue();
    check(models).equals(2);
  });
}
