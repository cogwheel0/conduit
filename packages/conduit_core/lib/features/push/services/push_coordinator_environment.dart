part of 'push_coordinator.dart';

/// What a setup needs of the device, for every target.
final class _Environment {
  const _Environment({
    this.transport,
    this.token,
    this.relayInfo,
    this.distributor,
    this.status,
    this.failure,
  });

  final PushTransport? transport;
  final PushDeviceToken? token;
  final PushRelayInfo? relayInfo;
  final String? distributor;

  /// Set when no target can get past the transport step.
  final PushStatus? status;
  final PushFailure? failure;
}

/// Accounts that somebody else has now.
extension _TakenOver on PushCoordinator {
  void _forgetTakenOver(
    Map<String, PushTarget> previous,
    List<PushTarget> next,
  ) {
    for (final target in next) {
      if (previous[target.scope] case final OpenWebUiPushTarget before
          when target is OpenWebUiPushTarget && target.tookOver(before)) {
        unawaited(_forgetChoices(target.scope));
      }
    }
  }

  /// Whoever has [scope]'s account now has chosen nothing yet.
  Future<void> _forgetChoices(String scope) async {
    final record = _record(scope);
    if (!record.hasChoices) return;
    const none = PushSubscriptionRecord();
    _setTarget(
      scope,
      (t) => t.copyWith(optedOut: none.optedOut, origin: none.origin),
    );
    await _saveRecord(scope, record.withChoicesOf(none), choices: true);
  }
}
