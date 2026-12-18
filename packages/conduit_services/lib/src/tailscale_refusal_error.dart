import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

/// The wire error for a request refused because its server must go through
/// inbuilt Tailscale and the node is not ready; null for any other error.
RpcError? tailscaleRefusalRpcError(Object? error) {
  final refusal = tailscaleRefusalIn(error);
  if (refusal == null) return null;
  return RpcError(
    code: ConduitErrorCodes.tailscaleNotConnected,
    args: <String, String>{'reason': refusal.reason.name},
    debugMessage: refusal.toString(),
    retryable: true,
  );
}
