import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:json_rpc_2/error_code.dart' as json_rpc_codes;
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;

part 'rpc_error.freezed.dart';
part 'rpc_error.g.dart';

/// The single JSON-RPC error code Conduit uses for application failures.
///
/// JSON-RPC 2.0 reserves -32768..-32000 for implementation-defined server
/// errors. Every Conduit failure rides on this one code and carries the real,
/// stable identifier in [RpcError.code] so the UI can localize it.
const int kConduitRpcErrorCode = -32000;

/// A failure crossing the daemon/UI boundary.
///
/// Errors travel as `{code, args}` rather than as prose. The daemon has no
/// locale and no access to the ARB catalog; the UI looks [code] up in its
/// localizations and interpolates [args]. This is what lets `api_service.dart`
/// drop its `current_localizations` import.
///
/// One exception: the Settings pages the core describes (`settingsPages.*`)
/// carry their text as prose, from a table generated out of the ARB files.
/// Only a host that knows the app's language serves them, and nothing else
/// may follow them (`docs/internals/settings-pages.md`).
/// Implements [Exception] so a handler can `throw RpcError(...)` directly;
/// [registerTypedMethod] converts it to the wire form on the way out.
@freezed
abstract class RpcError with _$RpcError implements Exception {
  const factory RpcError({
    /// Stable machine identifier, e.g. `auth.invalidCredentials`.
    ///
    /// Use the constants in [ConduitErrorCodes]; a literal here is a bug
    /// waiting for a typo.
    required String code,

    /// Placeholder values for the localized message, e.g. `{'status': '503'}`.
    ///
    /// Stringly-typed on purpose: these are interpolated into ARB placeholders,
    /// and keeping them strings means the daemon never has to guess how a
    /// locale wants a number or date formatted.
    @Default(<String, String>{}) Map<String, String> args,

    /// Developer-facing detail for the diagnostics log. Never rendered to the
    /// user, never localized, and safe to omit in release builds.
    String? debugMessage,

    /// Whether retrying the same request could plausibly succeed. Drives the
    /// "Retry" affordance without the UI having to pattern-match on [code].
    @Default(false) bool retryable,
  }) = _RpcError;

  const RpcError._();

  /// Note: `RpcException.serialize` injects a `request` key into `data` when
  /// the payload is a map that lacks one, so the decoded JSON carries one more
  /// field than [toJson] wrote. Unrecognized keys are ignored by design —
  /// never turn on `disallowUnrecognizedKeys` here.
  factory RpcError.fromJson(Map<String, dynamic> json) =>
      _$RpcErrorFromJson(json);

  /// Rebuilds an [RpcError] from a `json_rpc_2` exception thrown by a peer.
  ///
  /// Anything that did not originate from [toException] — a transport fault, a
  /// malformed frame, a method the peer does not implement — is mapped to a
  /// generic code so callers never have to handle a null.
  factory RpcError.fromException(Object error) {
    if (error is json_rpc.RpcException) {
      final data = error.data;
      if (error.code == kConduitRpcErrorCode && data is Map) {
        try {
          return RpcError.fromJson(Map<String, dynamic>.from(data));
        } catch (_) {
          // Conduit's code with a payload that is not an RpcError: fall
          // through to the generic mapping below.
        }
      }
      return RpcError(
        code: switch (error.code) {
          json_rpc_codes.METHOD_NOT_FOUND => ConduitErrorCodes.methodNotFound,
          json_rpc_codes.INVALID_PARAMS => ConduitErrorCodes.invalidParams,
          json_rpc_codes.PARSE_ERROR ||
          json_rpc_codes.INVALID_REQUEST => ConduitErrorCodes.protocolViolation,
          _ => ConduitErrorCodes.internal,
        },
        debugMessage: error.message,
      );
    }
    return RpcError(
      code: ConduitErrorCodes.internal,
      debugMessage: error.toString(),
    );
  }

  /// Wraps this error for the wire. The payload lands in the JSON-RPC `data`
  /// field, which is the only part of the envelope we control.
  json_rpc.RpcException toException() => json_rpc.RpcException(
    kConduitRpcErrorCode,
    // `message` is required by the spec and shows up in raw transport logs.
    // The UI ignores it; it reads `code` out of `data`.
    debugMessage ?? code,
    // json_rpc_2 copies the whole request into `data.request` unless the
    // key is there already: a refused call would send its params back, a
    // password or a code among them. Said here, it never carries them.
    data: <String, Object?>{...toJson(), 'request': null},
  );
}

/// What [RpcError.args] says beside the placeholders of a message.
abstract final class RpcErrorArgs {
  /// `true` where what was asked for was sent, and nothing says whether it arrived:
  /// the very same may be asked once more, as the server takes it once.
  static const String unconfirmed = 'unconfirmed';
}

/// Stable error identifiers. The UI maps each to an ARB key.
///
/// Codes are namespaced by the RPC family that raises them so a new family can
/// add codes without coordinating with anyone.
abstract final class ConduitErrorCodes {
  // Transport / protocol.
  static const String internal = 'rpc.internal';
  static const String methodNotFound = 'rpc.methodNotFound';
  static const String invalidParams = 'rpc.invalidParams';
  static const String protocolViolation = 'rpc.protocolViolation';
  static const String protocolVersionMismatch = 'rpc.protocolVersionMismatch';
  static const String unauthorized = 'rpc.unauthorized';
  static const String timeout = 'rpc.timeout';
  static const String cancelled = 'rpc.cancelled';
  static const String daemonUnavailable = 'rpc.daemonUnavailable';
  static const String shuttingDown = 'rpc.shuttingDown';

  // Network / server.
  static const String offline = 'net.offline';
  static const String connectionFailed = 'net.connectionFailed';
  static const String tlsUntrusted = 'net.tlsUntrusted';
  static const String serverError = 'net.serverError';
  static const String serverRedirect = 'net.serverRedirect';

  /// The server must go through inbuilt Tailscale (set to Always, or a
  /// tailnet address while inbuilt Tailscale is on) and the node is not
  /// ready, or has no route to a server set to Always, so the request was not
  /// sent. `args.reason` says why: starting, needsLogin, error, off,
  /// notInBuild or noRoute; notAllowed, when the server's device turned this
  /// one away on the tailnet; or savedServersUnread, when a list of saved
  /// servers that may hold a server set to Always could not be read.
  static const String tailscaleNotConnected = 'net.tailscaleNotConnected';

  // Auth.
  static const String unauthenticated = 'auth.unauthenticated';
  static const String invalidCredentials = 'auth.invalidCredentials';
  static const String sessionExpired = 'auth.sessionExpired';
  static const String signInFailed = 'auth.signInFailed';

  /// Open WebUI lets no app keep a session (`ENABLE_BEARER_SESSIONS=false`,
  /// 0.14.2 and later): no sign-in from an app can work.
  static const String signInDisabled = 'auth.signInDisabled';

  /// Open WebUI wants a sign-in from the last few minutes for this (a new
  /// session, an API key), and the one it has is older: sign in again.
  static const String signInTooOld = 'auth.signInTooOld';
  static const String pendingApproval = 'auth.pendingApproval';

  /// An administrator archived the account (Open WebUI 0.14.1 and later): it
  /// cannot sign in until it is restored.
  static const String accountArchived = 'auth.accountArchived';
  static const String apiKeyNotSupported = 'auth.apiKeyNotSupported';
  static const String apiKeyNoLongerSupported = 'auth.apiKeyNoLongerSupported';
  static const String tokenTooShort = 'auth.tokenTooShort';
  static const String ldapNotEnabled = 'auth.ldapNotEnabled';
  static const String twoStepRequired = 'auth.twoStepRequired';
  static const String twoStepInvalidCode = 'auth.twoStepInvalidCode';
  static const String twoStepExpired = 'auth.twoStepExpired';
  static const String twoStepTooManyAttempts = 'auth.twoStepTooManyAttempts';
  static const String twoStepFailed = 'auth.twoStepFailed';

  /// A two-step change from Settings needs a sign-in less than five minutes
  /// old: sign in again first (`profile.signInAgain`).
  static const String twoStepSignInFirst = 'auth.twoStepSignInFirst';

  // Shared families, which handlers are written against.
  static const String notFound = 'resource.notFound';
  static const String conflict = 'resource.conflict';
  static const String unsupported = 'capability.unsupported';
}
