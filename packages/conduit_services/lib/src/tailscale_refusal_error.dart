import 'dart:async';

import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

/// The wire error for a request refused because its server must go through
/// inbuilt Tailscale and the node is not ready; null for any other error.
RpcError? tailscaleRefusalRpcError(Object? error) {
  final refusal = tailscaleRefusalIn(error);
  return refusal == null ? null : _wire(refusal);
}

/// `routing: always` says the refused server is set to Always use Tailscale,
/// which is when a window says so, as it does for `reason:
/// savedServersUnread` and `reason: notAllowed`; a tailnet address set to Automatic, or a refusal
/// that may still go through, keep the usual connection wording.
RpcError _wire(TailscaleRouteRefused refusal) => RpcError(
  code: ConduitErrorCodes.tailscaleNotConnected,
  args: <String, String>{
    'reason': refusal.reason.name,
    if (refusal.always && !refusal.pending) 'routing': 'always',
  },
  debugMessage: refusal.toString(),
  retryable: true,
);

/// The code a value reports for a request that failed with [error] (null
/// when it failed without one): `net.tailscaleNotConnected` when this call's
/// request was refused for Tailscale, else [error]'s own code, else [other].
String failureCodeOf(Object? error, {required String other}) {
  if (tailscaleRefusalIn(error) != null || witnessedRefusal() != null) {
    return ConduitErrorCodes.tailscaleNotConnected;
  }
  return error is RpcError ? error.code : other;
}

/// [failureCodeOf]'s arguments: a refusal's, as its wire error carries them,
/// so a value can say so for a server set to Always; none otherwise.
Map<String, String> failureArgsOf(Object? error) {
  final refusal = tailscaleRefusalIn(error) ?? witnessedRefusal();
  return refusal == null ? const <String, String>{} : _wire(refusal).args;
}

/// Sends an answer to a card with [answer]; what it told, or, when it was held
/// back for a server set to Always use Tailscale, why: the arguments of the
/// refusal's wire error, which a card put again carries (`detail.heldBack`).
Future<({T? told, Map<String, String>? heldBack})> sentOrHeldBack<T>(
  Future<T> Function() answer,
) async {
  try {
    return (told: await refusingAlways(answer), heldBack: null);
  } catch (error) {
    if (alwaysRefusalIn(error) == null) rethrow;
    return (told: null, heldBack: failureArgsOf(error));
  }
}

/// The codes a service gives a failure it does not tell apart: a request
/// that never reached its server, or anything it did not expect (most
/// services answer that `net.serverError`). A refusal is told as either.
const Set<String> _unreachedCodes = {
  ConduitErrorCodes.connectionFailed,
  ConduitErrorCodes.offline,
  ConduitErrorCodes.internal,
  ConduitErrorCodes.signInFailed,
  ConduitErrorCodes.serverError,
};

/// Runs one RPC's [handler] so a request it made that was refused because
/// its server must go through inbuilt Tailscale (#1860) fails the call as
/// `net.tailscaleNotConnected`, however its service maps errors: a refusal
/// it lets through, bare or wrapped (`DioException`, `ApiError`), or a
/// request that never reached its server, told by the service's own code,
/// when this call saw a refusal.
Future<R> withTailscaleRefusals<R>(FutureOr<R> Function() handler) async {
  final witness = TailscaleRefusalWitness();
  try {
    return await runZoned(
      () => Future<R>.sync(handler),
      zoneValues: {tailscaleRefusalWitnessKey: witness},
    );
  } on RpcError catch (error) {
    final refusal = witness.refusal;
    if (refusal != null && _unreachedCodes.contains(error.code)) {
      throw _wire(refusal);
    }
    rethrow;
  } catch (error) {
    if (tailscaleRefusalRpcError(error) case final refused?) throw refused;
    rethrow;
  }
}
