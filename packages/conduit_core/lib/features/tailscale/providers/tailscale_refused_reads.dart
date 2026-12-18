import 'package:riverpod/misc.dart' show ProviderBase;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleReleasesProvider;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';

/// Riverpod's default retries for a host's container, except a read
/// Tailscale refused (#1860): nothing changes until Tailscale lets it go,
/// and then [readAgainOnTailscaleRelease] reads it again, so a retry would
/// only hold back the refusal (about 42 s of them).
Duration? retryUnlessTailscaleRefused(int retryCount, Object error) {
  if (tailscaleRefusalIn(error) != null) return null;
  return ProviderContainer.defaultRetry(retryCount, error);
}

/// A host's providers whose last build Tailscale refused (#1860). They are
/// not retried ([retryUnlessTailscaleRefused], and the daemon's own rule);
/// [readAgainOnTailscaleRelease] reads them again when the refusal lifts.
final class TailscaleRefusedReads extends ProviderObserver {
  final Set<ProviderBase<Object?>> _refused = {};

  @override
  void providerDidFail(
    ProviderObserverContext context,
    Object error,
    StackTrace stackTrace,
  ) {
    if (tailscaleRefusalIn(error) != null) _refused.add(context.provider);
  }

  @override
  void didUnmountProvider(ProviderObserverContext context) =>
      _refused.remove(context.provider);
}

/// Reads [reads]' refused providers again each time Tailscale lets refused
/// requests go: the node ready, or the built-in switch turned off.
void readAgainOnTailscaleRelease(
  ProviderContainer container,
  TailscaleRefusedReads reads,
) {
  container.listen<int>(tailscaleReleasesProvider, (previous, next) {
    if (previous == null || next <= previous) return;
    final refused = reads._refused.toList();
    reads._refused.clear();
    refused.forEach(container.invalidate);
  });
}
