import 'package:meta/meta.dart';

import 'generated/wire_entries.dart';

/// The wire contract's fingerprint, shared by a host and its client.
///
/// The handshake requires *strict equality*: the two are built and shipped
/// from the same commit, so a mismatch means a stale binary is running and
/// the only safe move is to refuse the connection. It has no order: two
/// values are the same contract or they are not.
///
/// The sum of [wireEntries], which the package's tools write from the wire
/// schema, one entry per line: every DTO's keys, types and defaults, the
/// enums' values, the methods and events, and the names and routes. So two
/// changes to different entries merge, and their sum is right.
final String kConduitProtocolVersion = protocolVersionOf(wireEntries.values);

/// The version [entries] add up to: `wire-` and the sum's low 48 bits as
/// twelve hex digits. Rust (`version.rs`) and Swift (`ProtocolVersion.swift`)
/// add up theirs the same way.
@visibleForTesting
String protocolVersionOf(Iterable<int> entries) {
  // Reduced at each step, and by division: JavaScript's integers are exact
  // to 53 bits and its bitwise operators cut to 32.
  final sum = entries.fold(0, (sum, entry) => (sum + entry) % 0x1000000000000);
  return 'wire-${sum.toRadixString(16).padLeft(12, '0')}';
}

/// The WebSocket subprotocol token that identifies a Conduit RPC client.
///
/// Sent alongside the session token so the daemon can reject sockets from any
/// other local page before the JSON-RPC peer is ever created.
const String kConduitSubprotocol = 'conduit.v1';

/// The desktop app's origin: the only [Uri] origin the daemon accepts
/// WebSocket upgrades from.
///
/// No web page can claim it, since browsers set `Origin` themselves, so
/// requiring it blocks cross-site WebSocket hijacking from any page the user
/// happens to have open. Native clients send it as a plain header (see
/// [isAllowedOrigin]).
const String kConduitAppOrigin = 'app://conduit';
