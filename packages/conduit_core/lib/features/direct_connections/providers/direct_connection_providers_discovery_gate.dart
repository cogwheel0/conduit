part of 'direct_connection_providers.dart';

/// Caps profile-level discovery across overlapping generations. A cancelled
/// caller returns immediately, but its permit remains occupied until an
/// adapter that ignores cancellation actually settles; this keeps the cap
/// truthful even for runtime/third-party adapters.
final class _DirectDiscoveryGate {
  _DirectDiscoveryGate(this.maxConcurrent) {
    if (maxConcurrent <= 0) {
      throw RangeError.value(maxConcurrent, 'maxConcurrent');
    }
  }

  final int maxConcurrent;
  final Queue<_DirectDiscoveryGateWaiter> _waiters =
      Queue<_DirectDiscoveryGateWaiter>();
  int _active = 0;

  Future<T> run<T>(
    DirectDiscoveryCancellation cancellation,
    Future<T> Function() operation,
  ) async {
    await _acquire(cancellation);
    try {
      cancellation.throwIfCancelled();
    } catch (_) {
      _release();
      rethrow;
    }

    final operationFuture = Future<T>.sync(operation);
    var released = false;
    void releaseWhenSettled() {
      if (released) return;
      released = true;
      _release();
    }

    unawaited(
      operationFuture.then<void>(
        (_) => releaseWhenSettled(),
        onError: (Object _, StackTrace _) => releaseWhenSettled(),
      ),
    );
    return Future.any<T>([
      operationFuture,
      cancellation.whenCancelled.then<T>(
        (_) => throw DirectDiscoveryCancelled(cancellation.generation),
      ),
    ]);
  }

  Future<void> _acquire(DirectDiscoveryCancellation cancellation) {
    cancellation.throwIfCancelled();
    if (_active < maxConcurrent) {
      _active++;
      return Future<void>.value();
    }

    final waiter = _DirectDiscoveryGateWaiter(cancellation);
    _waiters.addLast(waiter);
    unawaited(
      cancellation.whenCancelled.then<void>((_) {
        if (_waiters.remove(waiter) && !waiter.completer.isCompleted) {
          waiter.completer.completeError(
            DirectDiscoveryCancelled(cancellation.generation),
          );
        }
      }),
    );
    return waiter.completer.future;
  }

  void _release() {
    assert(_active > 0);
    _active--;
    while (_waiters.isNotEmpty) {
      final waiter = _waiters.removeFirst();
      if (waiter.cancellation.isCancelled) {
        if (!waiter.completer.isCompleted) {
          waiter.completer.completeError(
            DirectDiscoveryCancelled(waiter.cancellation.generation),
          );
        }
        continue;
      }
      _active++;
      waiter.completer.complete();
      return;
    }
  }
}

final class _DirectDiscoveryGateWaiter {
  _DirectDiscoveryGateWaiter(this.cancellation);

  final DirectDiscoveryCancellation cancellation;
  final Completer<void> completer = Completer<void>();
}
