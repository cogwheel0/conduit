import 'package:meta/meta.dart';

import '../models/openwebui_registry.dart';
import '../models/server_names.dart';

/// Why an address, or something typed into its editor, cannot be used, or
/// why it was not saved.
enum ServerAddressProblem {
  /// No address was typed.
  addressEmpty,

  /// The address is not a URL.
  invalidAddress,

  /// The address names a scheme other than http or https.
  unsupportedScheme,

  /// The address has no host.
  missingHost,

  /// The address's port is outside 1-65535.
  portOutOfRange,

  /// The address's host looks like an IPv4 address and is not one.
  invalidIpAddress,

  /// A header is being added without its name or its value.
  headerFieldMissing,

  /// A header's name is longer than 64 characters.
  headerNameTooLong,

  /// A header's name has a character a header name cannot.
  headerNameInvalidCharacters,

  /// A header's name is one the app sets itself; the name is the header's.
  headerNameReserved,

  /// A header's value is longer than 1024 characters.
  headerValueTooLong,

  /// A header's value has a character other than printable ASCII or tab.
  headerValueInvalidCharacters,

  /// A header's value looks like markup or script.
  headerValueUnsafe,

  /// A header of that name is already there; the name is the header's.
  headerAlreadyAdded,

  /// The address already carries [maxServerAddressHeaders] headers.
  tooManyHeaders,

  /// A client certificate without its key, a key without its certificate,
  /// or a key password with neither.
  mutualTlsIncomplete,

  /// A file picked as the client certificate is not a PEM certificate.
  certificatePemRequired,

  /// A file picked as the client key is not a PEM private key.
  privateKeyPemRequired,

  /// A picked certificate or key file is empty or not text.
  pemFileUnreadable,

  /// The TLS handshake failed with a client certificate configured.
  mutualTlsRefused,

  /// An HTTPS connection with a client certificate configured was closed
  /// before its first response header, as a server refusing it under
  /// TLS 1.3 closes it.
  mutualTlsConnectionClosed,

  /// The server could not be reached.
  unreachable,

  /// Not tried: the server is set to Always use Tailscale, and Tailscale
  /// isn't connected.
  tailscaleAlwaysNotConnected,

  /// Not tried: the server is set to Always use Tailscale, which this build
  /// lacks.
  tailscaleAlwaysNotInBuild,

  /// Not tried: the server is set to Always use Tailscale, which has no route
  /// to its address.
  tailscaleAlwaysNoRoute,

  /// The server's device turned this one away on the tailnet: its access rules
  /// don't let it in there, or that device lets nobody in.
  tailscaleNotAllowed,

  /// Not tried: a list of saved servers could not be read.
  savedServersUnread,

  /// The server does not answer as an Open WebUI server.
  notOpenWebUi,

  /// The server answered, but says it is not healthy.
  serverUnavailable,

  /// The server failed while answering.
  serverError,

  /// The server's certificate was not trusted.
  certificateRejected,

  /// The saved server whose address it is is gone.
  serverMissing,

  /// The address reaches another server than the one it is saved for.
  differentServer,

  /// Another saved server is reached there exactly so; its name goes with this.
  savedOnAnotherServer,

  /// None of the server's accounts can prove the address without a fresh
  /// sign-in.
  needsSignIn,

  /// The proxy sign-in that lets requests through was revoked by a
  /// sign-out while the address was checked.
  proxySessionRevoked,
}

/// Why connecting to an address failed: a [ServerAddressProblem] for the
/// app to word, or the text of the error itself, its secrets kept out.
sealed class ServerAddressFailure {
  const ServerAddressFailure();
}

/// It failed for [problem].
final class ServerAddressProblemFailure extends ServerAddressFailure {
  const ServerAddressProblemFailure(this.problem, {this.savedAs});

  final ServerAddressProblem problem;

  /// With [ServerAddressProblem.savedOnAnotherServer], what Accounts calls that
  /// server.
  final String? savedAs;

  @override
  bool operator ==(Object other) =>
      other is ServerAddressProblemFailure &&
      other.problem == problem &&
      other.savedAs == savedAs;

  @override
  int get hashCode => Object.hash(problem, savedAs);

  @override
  String toString() => 'ServerAddressProblemFailure(${problem.name})';
}

/// It failed with an error best shown as it reads: [text], sanitized and
/// bounded (`sanitizeServerConnectionProviderText`).
final class ServerAddressErrorText extends ServerAddressFailure {
  const ServerAddressErrorText(this.text);

  final String text;

  @override
  bool operator ==(Object other) =>
      other is ServerAddressErrorText && other.text == text;

  @override
  int get hashCode => text.hashCode;

  @override
  String toString() => 'ServerAddressErrorText($text)';
}

/// Why something typed into, or picked for, an address editor cannot be
/// used.
@immutable
final class ServerAddressInputException implements Exception {
  const ServerAddressInputException(this.problem, {this.savedAs});

  final ServerAddressProblem problem;

  /// As [ServerAddressProblemFailure.savedAs].
  final String? savedAs;

  @override
  String toString() => 'ServerAddressInputException: ${problem.name}';
}

/// What saving a checked address came to.
sealed class ServerAddressSave {
  const ServerAddressSave();
}

/// Saved, and the server's accounts reach it now.
final class ServerAddressSaved extends ServerAddressSave {
  const ServerAddressSaved();
}

/// Thrown by `saveVerifiedServerAddress` when, as its write runs, a reply
/// arrives through the address in use that the edit would move: nothing was
/// saved, and the caller asks about the reply again.
final class ServerAddressReplyArriving implements Exception {
  const ServerAddressReplyArriving();
}

/// Not saved, for [problem]; with none, the user chose not to go on.
final class ServerAddressNotSaved extends ServerAddressSave {
  const ServerAddressNotSaved([this.problem, this.savedAs]);

  /// The address is that of [serverId], another server in [registry].
  factory ServerAddressNotSaved.savedOn(
    OpenWebUiRegistry registry,
    String serverId,
  ) {
    final other = registry.server(serverId);
    return ServerAddressNotSaved(
      ServerAddressProblem.savedOnAnotherServer,
      other == null
          ? null
          : serverDisplayName(other, others: registry.servers),
    );
  }

  final ServerAddressProblem? problem;

  /// As [ServerAddressProblemFailure.savedAs].
  final String? savedAs;
}
