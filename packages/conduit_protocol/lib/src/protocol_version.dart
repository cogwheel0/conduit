/// The wire contract's fingerprint, shared by a host and its client.
///
/// The handshake requires *strict equality*: the two are built and shipped
/// from the same commit, so a mismatch means a stale binary is running and
/// the only safe move is to refuse the connection. It has no order: two
/// values are the same contract or they are not.
///
/// Never edited by hand. The package's tools (`tool/dump_goldens.dart`,
/// `tool/generate_rust.dart`, `tool/generate_swift.dart`) each write it from
/// the wire schema: every DTO's keys, types and defaults, the enums' values,
/// the method and event tables, and the names and routes. A test compares it
/// with the source, so neither side of a merge conflict on it is right: take
/// either and run them again.
const String kConduitProtocolVersion = 'wire-bb8e4588c6ab';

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
