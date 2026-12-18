import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import 'package:conduit_core/error/api_error.dart';

/// Why a request that must go through inbuilt Tailscale was not sent.
enum TailscaleRefusalReason {
  /// The node is starting or connecting, or the settings that say whether
  /// the request needs it have not been read yet.
  starting,

  /// The node needs its account signed in again.
  needsLogin,

  /// The node stopped on an error.
  error,

  /// Inbuilt Tailscale is turned off.
  off,

  /// This build has no Tailscale library.
  notInBuild,
}

/// A request refused before it opened a connection or looked up its host,
/// because it must go through inbuilt Tailscale and the node is not ready.
/// [pending] says waiting for the node may still let it through.
final class TailscaleRouteRefused implements IOException {
  const TailscaleRouteRefused(this.reason, {this.pending = false});

  final TailscaleRefusalReason reason;
  final bool pending;

  // No address: this is logged.
  @override
  String toString() => 'TailscaleRouteRefused(${reason.name})';
}

/// What a refused request leaves for whoever runs it: a host (the daemon's
/// RPC session) that maps its call's failure runs the call in a zone holding
/// one, keyed [tailscaleRefusalWitnessKey], so a failure a service made of a
/// refusal (a lost connection, say) is still told as one.
final class TailscaleRefusalWitness {
  TailscaleRouteRefused? refusal;
}

/// The zone key a [TailscaleRefusalWitness] is found under.
final Object tailscaleRefusalWitnessKey = Object();

/// [refusal], noted for the zone's witness when it is final: a pending one
/// may still go through once the node is ready.
TailscaleRouteRefused witnessed(TailscaleRouteRefused refusal) {
  final witness = Zone.current[tailscaleRefusalWitnessKey];
  if (!refusal.pending && witness is TailscaleRefusalWitness) {
    witness.refusal ??= refusal;
  }
  return refusal;
}

/// The refusal [error] carries, as the clients that see one wrap it: a
/// `DioException` around it, or around the `ApiError` made from that.
TailscaleRouteRefused? tailscaleRefusalIn(Object? error) {
  Object? current = error;
  for (var depth = 0; depth < 6 && current != null; depth++) {
    switch (current) {
      case TailscaleRouteRefused():
        return current;
      case DioException(:final error):
        current = error;
      case ApiError(:final originalError):
        current = originalError;
      default:
        return null;
    }
  }
  return null;
}
