import 'dart:async';

import 'package:riverpod/misc.dart' show ProviderBase;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';

/// Riverpod's default retries for a host's container, except a read
/// Tailscale refused (#1860): nothing changes until the router would let it
/// go, and then [TailscaleRefusedReads] reads it again, so a retry would
/// only hold back the refusal (about 42 s of them).
Duration? retryUnlessTailscaleRefused(int retryCount, Object error) {
  if (tailscaleRefusalIn(error) != null) return null;
  return ProviderContainer.defaultRetry(retryCount, error);
}

/// A host's providers whose last build Tailscale refused (#1860). They are
/// not retried ([retryUnlessTailscaleRefused], and the daemon's own rule).
/// Each is read again as soon as the router would let its refused request
/// go, whatever let it: the node ready, the built-in switch off, the
/// server's routing changed or the server removed, the saved servers read.
/// The router announces every such change ([TailscaleRouter.changes]).
/// A provider's state in the container that owns it: a child container's
/// scoped provider is reported here too, and read again there.
typedef _Read = ({ProviderContainer container, ProviderBase<Object?> provider});

final class TailscaleRefusedReads extends ProviderObserver {
  TailscaleRefusedReads({TailscaleRouter? router})
    : _router = router ?? TailscaleRouter.instance;

  final TailscaleRouter _router;
  final Map<_Read, TailscaleRouteRefused> _refused = {};
  ProviderContainer? _container;
  StreamSubscription<void>? _changes;

  /// Reads [container]'s refused providers again as they may go.
  void readAgainIn(ProviderContainer container) {
    _container = container;
    _changes = _router.changes.listen((_) => _readAgain());
  }

  @override
  void didUpdateProvider(
    ProviderObserverContext context,
    Object? previousValue,
    Object? newValue,
  ) {
    // An error is told to providerDidFail next. A read that went, or a new
    // one under way (a dependency moved it on, or a Retry, which keeps the
    // error while it loads), is not the refused one.
    if (newValue is AsyncError && !newValue.isLoading) return;
    _refused.remove(_read(context));
  }

  @override
  void providerDidFail(
    ProviderObserverContext context,
    Object error,
    StackTrace stackTrace,
  ) {
    final refusal = tailscaleRefusalIn(error);
    if (refusal == null) {
      _refused.remove(_read(context));
      return;
    }
    _refused[_read(context)] = refusal;
    // What lets it go may have come while the refused read was on its way.
    if (refusal.uri != null && _goes(refusal, asMade: true)) {
      scheduleMicrotask(_readAgain);
    }
  }

  @override
  void didUnmountProvider(ProviderObserverContext context) =>
      _refused.remove(_read(context));

  @override
  void didDisposeProviderContainer(ProviderContainer container) {
    _refused.removeWhere((read, _) => identical(read.container, container));
    if (!identical(container, _container)) return;
    unawaited(_changes?.cancel());
    _refused.clear();
  }

  static _Read _read(ProviderObserverContext context) =>
      (container: context.container, provider: context.provider);

  /// Whether the router would now let [refusal]'s request go; a pending
  /// refusal is decided as not having waited for the node, as it hadn't.
  ///
  /// A saved server's request is decided by its saved routing as it is now,
  /// not by the routing its client named when it was made: an edit to the
  /// server reaches a read through its next client. Only [asMade], for a
  /// refusal that may have crossed a change on its way, is the routing the
  /// request named kept, so a read whose client still names the old one is
  /// not read again at once, over and over.
  bool _goes(TailscaleRouteRefused refusal, {bool asMade = false}) {
    final uri = refusal.uri;
    if (uri == null) return true;
    final saved = !asMade && _router.isSavedServer(uri);
    return _router.decide(
      uri,
      explicitOverride: saved ? null : refusal.routing,
      waited: !refusal.pending,
    ) is! TailscaleRefusedRoute;
  }

  void _readAgain() {
    if (_container == null) return;
    final going = [
      for (final MapEntry(key: read, value: refusal) in _refused.entries)
        if (_goes(refusal)) read,
    ];
    for (final read in going) {
      _refused.remove(read);
      read.container.invalidate(read.provider);
    }
  }
}
