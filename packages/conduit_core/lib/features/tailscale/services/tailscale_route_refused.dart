import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart'
    show ServerTailscaleRouting;
import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_node_watch.dart'
    show nothingListens;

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

  /// The node is connected, and the tailnet has no route to the address.
  noRoute,

  /// The device at the address turned this one away: the tailnet's access rules
  /// don't let it in there, or that device lets nobody in. The request got as
  /// far as the node, and nothing of it reached the server.
  notAllowed,

  /// A list of saved servers that may hold one set to Always could not be
  /// read, so an address no list names may be that server's (#1864).
  savedServersUnread,
}

/// A request refused before it opened a connection or looked up its host,
/// because it must go through inbuilt Tailscale and the node is not ready.
/// [pending] says waiting for the node may still let it through; [always]
/// that its server is set to Always use Tailscale, rather than a tailnet
/// address with inbuilt Tailscale on. [uri] and [routing] are the request
/// the router refused, so a read it failed can be read again once the
/// router would let that request go (`TailscaleRefusedReads`).
final class TailscaleRouteRefused implements IOException {
  const TailscaleRouteRefused(
    this.reason, {
    this.pending = false,
    this.always = false,
    this.uri,
    this.routing,
  });

  final TailscaleRefusalReason reason;
  final bool pending;
  final bool always;
  final Uri? uri;
  final ServerTailscaleRouting? routing;

  /// Whether a screen says why, in place of "couldn't connect": its server
  /// is set to Always, its device turned this one away, or the saved servers
  /// could not be read.
  bool get saysWhy =>
      !pending &&
      (always ||
          reason == TailscaleRefusalReason.notAllowed ||
          reason == TailscaleRefusalReason.savedServersUnread);

  // No address: this is logged.
  @override
  String toString() => 'TailscaleRouteRefused(${reason.name})';
}

/// What a refused request leaves for whoever runs it: a host (the daemon's
/// RPC session) that maps its call's failure runs the call in a zone holding
/// one, keyed [tailscaleRefusalWitnessKey], so a failure a service made of a
/// refusal (a lost connection, say) is still told as one.
final class TailscaleRefusalWitness {
  TailscaleRefusalWitness({this.outer});

  /// The witness of the call this one runs in, if any: a request let
  /// through here was let through there too.
  final TailscaleRefusalWitness? outer;

  /// The final refusals no later request to the same address took back, by
  /// address, oldest first. One call's requests can be under way together:
  /// one going out to an address is no answer about another's refusal.
  final Map<String, TailscaleRouteRefused> _standing = {};

  /// The refusal the call reports: a standing one that [saysWhy], else the
  /// oldest still standing.
  TailscaleRouteRefused? get refusal =>
      _standing.values.where((refusal) => refusal.saysWhy).firstOrNull ??
      _standing.values.firstOrNull;
}

/// The address a refusal or a request is held under: its origin as routing
/// compares it, or nothing when it names none.
String _addressOf(Uri? uri) => uri == null
    ? ''
    : '${uri.scheme.toLowerCase()}://${tailscaleHostKey(uri.host)}:${uri.port}';

/// The zone key a [TailscaleRefusalWitness] is found under.
final Object tailscaleRefusalWitnessKey = Object();

/// [refusal], noted for the zone's witness when it is final: a pending one
/// may still go through once the node is ready. A request let through
/// after it ([witnessedThrough]) takes the note back.
TailscaleRouteRefused witnessed(TailscaleRouteRefused refusal) {
  final witness = Zone.current[tailscaleRefusalWitnessKey];
  if (!refusal.pending && witness is TailscaleRefusalWitness) {
    final address = _addressOf(refusal.uri);
    final held = witness._standing[address];
    if (held == null || (refusal.saysWhy && !held.saysWhy)) {
      witness._standing[address] = refusal;
    }
  }
  return refusal;
}

/// The final refusal the zone's witness holds: the last request this call
/// made was refused. Null outside a witnessed call.
TailscaleRouteRefused? witnessedRefusal() {
  final witness = Zone.current[tailscaleRefusalWitnessKey];
  return witness is TailscaleRefusalWitness ? witness.refusal : null;
}

/// Notes for the zone's witness, and those of the calls it runs in, that a
/// request to [uri] went out: a failure after it is that request's, not an
/// earlier refusal of the same address. With no [uri], every refusal is
/// taken back.
void witnessedThrough([Uri? uri]) {
  var witness = Zone.current[tailscaleRefusalWitnessKey];
  while (witness is TailscaleRefusalWitness) {
    if (uri == null) {
      witness._standing.clear();
    } else {
      witness._standing.remove(_addressOf(uri));
    }
    witness = witness.outer;
  }
}

/// An error that keeps the one it was made from, so what looks for a
/// refusal ([tailscaleRefusalIn]) can find it through a backend's own error.
abstract interface class KeepsCause {
  Object? get cause;
}

/// The refusal [error] carries, as the clients that see one wrap it: a
/// `DioException` around it, the `ApiError` made from that, or a backend's
/// own error that [KeepsCause].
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
      case KeepsCause(:final cause):
        current = cause;
      default:
        return null;
    }
  }
  return null;
}

/// What kept a request from its server, for a log: a kind of failure, never an
/// address. Null where [error] tells none.
String? connectionFailureKind(Object? error) {
  if (tailscaleRefusalIn(error) case final refusal?) {
    return 'tailscale-${refusal.reason.name}';
  }
  Object? current = error;
  for (var depth = 0; depth < 6 && current != null; depth++) {
    switch (current) {
      case SocketException():
        return nothingListens(current) ? 'refused' : 'socket';
      case TimeoutException():
        return 'timeout';
      case DioException(error: null, :final type):
        return type.name;
      case DioException(:final error):
        current = error;
      case ApiError(:final originalError):
        current = originalError;
      case KeepsCause(:final cause):
        current = cause;
      default:
        return null;
    }
  }
  return null;
}

/// The refusal [error] carries when a screen says why
/// ([TailscaleRouteRefused.saysWhy]) instead of "couldn't connect": its
/// server is set to Always use Tailscale, or the saved servers could not be
/// read. Null for anything else, a tailnet address set to Automatic included.
TailscaleRouteRefused? alwaysRefusalIn(Object? error) =>
    switch (tailscaleRefusalIn(error)) {
      final refusal? when refusal.saysWhy => refusal,
      _ => null,
    };

/// [notConnected], [notInBuild] for a build without the Tailscale library,
/// [noRoute] for an address the tailnet does not reach, [notAllowed] for one
/// whose device turned this one away, or [listUnread] when
/// the saved servers could not be read, when [error] carries a refusal that
/// says why ([alwaysRefusalIn]): how a check picks its words. Null for
/// anything else.
T? whenAlwaysRefused<T>(
  Object? error, {
  required T notConnected,
  required T notInBuild,
  required T noRoute,
  required T notAllowed,
  required T listUnread,
}) => switch (alwaysRefusalIn(error)?.reason) {
  null => null,
  TailscaleRefusalReason.notInBuild => notInBuild,
  TailscaleRefusalReason.noRoute => noRoute,
  TailscaleRefusalReason.notAllowed => notAllowed,
  TailscaleRefusalReason.savedServersUnread => listUnread,
  _ => notConnected,
};

/// Runs [check], which tells its own failures in its answer (reachable or
/// not), so that a refusal that says why ([TailscaleRouteRefused.saysWhy])
/// and that no later request to its address took back fails it with that
/// refusal instead, for whoever runs it to say why. An outer witness hears of
/// it as of any refusal.
Future<T> refusingAlways<T>(Future<T> Function() check) async {
  final outer = Zone.current[tailscaleRefusalWitnessKey];
  final witness = TailscaleRefusalWitness(
    outer: outer is TailscaleRefusalWitness ? outer : null,
  );
  TailscaleRouteRefused? saying() => switch (witness.refusal) {
    final refusal? when refusal.saysWhy => witnessed(refusal),
    _ => null,
  };
  final T answer;
  try {
    answer = await runZoned(
      check,
      zoneValues: {tailscaleRefusalWitnessKey: witness},
    );
  } catch (_) {
    if (saying() case final refusal?) throw refusal;
    rethrow;
  }
  if (saying() case final refusal?) throw refusal;
  return answer;
}
