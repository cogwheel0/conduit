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
