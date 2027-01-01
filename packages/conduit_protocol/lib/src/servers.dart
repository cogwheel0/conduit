import 'package:freezed_annotation/freezed_annotation.dart';

import 'auth.dart';
import 'capabilities.dart';

part 'servers.freezed.dart';
part 'servers.g.dart';

/// A configured server, as the renderer is allowed to see it.
///
/// Deliberately *not* the core's `ServerConfig`, which also holds an API key,
/// a PEM private key and its passphrase. Those never cross this boundary:
/// the daemon attaches credentials to outbound requests itself, which is the
/// same reason `/files/{serverId}/{fileId}` is proxied rather than handed to
/// the renderer as a signed URL. What the UI needs is whether a credential
/// exists, so it can render "configured" next to a field and offer to
/// replace it -- never the value.
@freezed
abstract class ServerSummary with _$ServerSummary {
  const factory ServerSummary({
    required String id,
    required String name,
    required String url,

    /// Exactly one server is active at a time; it is the one every other
    /// namespace implicitly addresses.
    @Default(false) bool isActive,

    /// UTC milliseconds, or null if this server has never connected.
    int? lastConnectedMs,
    @Default(false) bool allowSelfSignedCertificates,

    /// Per-server inbuilt Tailscale routing: `auto`, `always`, or `never`.
    @Default('auto') String tailscaleRouting,

    /// Whether a client certificate *and* key are both present. The UI shows
    /// this as a state, and the labels below as the filenames the user
    /// picked; neither reveals key material.
    @Default(false) bool hasMutualTlsCredentials,
    String? mtlsCertificateLabel,
    String? mtlsPrivateKeyLabel,

    /// Custom header *names* only. A header value is frequently a bearer
    /// token for a reverse proxy, so the values stay daemon-side; the setup
    /// form edits them by sending replacements, not by reading them back.
    @Default(<String>[]) List<String> customHeaderNames,

    /// Whether switching to this server would restore a session rather than
    /// ask for credentials. True for the active server when it is signed in,
    /// and for any server holding a vaulted token.
    ///
    /// A hint for the UI's "signed in" marker, not a guarantee: the server
    /// may have revoked the token since, which is only discovered by using
    /// it.
    @Default(false) bool hasStoredSession,
  }) = _ServerSummary;

  factory ServerSummary.fromJson(Map<String, dynamic> json) =>
      _$ServerSummaryFromJson(json);
}

/// Params for `servers.update`, and the server half of `accounts.add`.
///
/// Every secret field is nullable and "null means leave alone", so the setup
/// form can save a rename without having to round-trip a private key it was
/// never given. [clearMutualTls] is how a caller actually removes one, since
/// null cannot mean both "unchanged" and "delete".
///
/// There is deliberately no API key here. The core strips `apiKey` from every
/// persisted `ServerConfig` -- an API key is a credential, kept in secure
/// storage, not server metadata -- so a field for it would be one the daemon
/// silently discards. `auth.loginWithApiKey` is the way in.
@freezed
abstract class ServerDraft with _$ServerDraft {
  const factory ServerDraft({
    /// The account whose server this edits, on `servers.update`. Ignored by
    /// `accounts.add`, which always makes a new account.
    String? id,
    required String name,
    required String url,
    @Default(false) bool allowSelfSignedCertificates,
    @Default('auto') String tailscaleRouting,
    String? mtlsCertificateChainPem,
    String? mtlsCertificateLabel,
    String? mtlsPrivateKeyPem,
    String? mtlsPrivateKeyLabel,
    String? mtlsPrivateKeyPassword,
    @Default(false) bool clearMutualTls,

    /// Replaces the whole header map when present, leaves it alone when null.
    Map<String, String>? customHeaders,
  }) = _ServerDraft;

  factory ServerDraft.fromJson(Map<String, dynamic> json) =>
      _$ServerDraftFromJson(json);
}

/// How the daemon's last attempt to reach the active server went.
@JsonEnum(fieldRename: FieldRename.none)
enum ServerReachability {
  /// Nothing has been attempted yet this launch.
  unknown,
  reachable,

  /// The request did not arrive: DNS, TLS, a refused connection, a proxy
  /// still challenging.
  unreachable,

  /// Something answered, but it is not an Open WebUI instance. Worth telling
  /// apart from unreachable, because the fix is a different URL rather than a
  /// different network.
  notOpenWebUi,
}

/// The live state of the active server, as opposed to its stored config.
///
/// One call serves the notice about a newer server ([versionNotice]) and the
/// connection-issue page ([reachability] and [errorCode]); both need to know
/// whether there is an active server at all.
@freezed
abstract class ServerStatus with _$ServerStatus {
  const factory ServerStatus({
    String? activeServerId,
    @Default(Capabilities.none) Capabilities capabilities,
    @Default(ServerReachability.unknown) ServerReachability reachability,

    /// As the server reports it, or null when it has not been asked yet or
    /// did not say.
    String? version,

    /// Fails open. An unparseable or absent version is treated as supported,
    /// because blocking a user over a version string nobody can read is worse
    /// than letting them through.
    @Default(true) bool isVersionSupported,

    /// Whether to say that this server is newer than [maxSupportedVersion]:
    /// it is, and the notice was not put away for this server and version
    /// (`servers.dismissVersionNotice`). A notice only: the server is used all
    /// the same.
    @Default(false) bool versionNotice,

    /// The newest server version this build is known to work with, so the
    /// warning can name it rather than saying "too new".
    required String maxSupportedVersion,

    /// Whether the server signs in with a pasted session token. Open WebUI
    /// 0.14.2 and later take none from an app (one lasts 15 minutes, with
    /// nothing to renew); true while the version is unknown.
    @Default(true) bool takesPastedToken,

    /// Set when [reachability] is not `reachable`; localized in the UI.
    String? errorCode,

    /// [errorCode]'s arguments, as an `RpcError` carries them: for
    /// `net.tailscaleNotConnected`, the refusal's `reason`, and `routing:
    /// always` when the server is set to Always use Tailscale.
    @Default(<String, String>{}) Map<String, String> errorArgs,

    /// A sign-in proxy answered in the server's place ([reachability] is
    /// `notOpenWebUi` then). For an account being added, its sign-in goes
    /// first: what that captures goes to `auth.completeExternal`.
    @Default(false) bool behindProxy,
  }) = _ServerStatus;

  factory ServerStatus.fromJson(Map<String, dynamic> json) =>
      _$ServerStatusFromJson(json);
}

/// Params for `servers.dismissVersionNotice`: [ServerStatus.activeServerId]
/// and [ServerStatus.version] of the status whose notice was put away.
@freezed
abstract class ServerVersionRef with _$ServerVersionRef {
  const factory ServerVersionRef({required String serverId, String? version}) =
      _ServerVersionRef;

  factory ServerVersionRef.fromJson(Map<String, dynamic> json) =>
      _$ServerVersionRefFromJson(json);
}

/// Why an address of a saved server cannot be used, or why it was not
/// saved: the core's `ServerAddressProblem`, which each app words itself.
@JsonEnum(fieldRename: FieldRename.none)
enum ServerAddressProblemCode {
  addressEmpty,
  invalidAddress,
  unsupportedScheme,
  missingHost,
  portOutOfRange,
  invalidIpAddress,
  headerFieldMissing,
  headerNameTooLong,
  headerNameInvalidCharacters,

  /// The header is one the app sets itself; [ServerAddressCheckResult.headerName]
  /// names it.
  headerNameReserved,
  headerValueTooLong,
  headerValueInvalidCharacters,
  headerValueUnsafe,

  /// Two headers of one name; [ServerAddressCheckResult.headerName] names it.
  headerAlreadyAdded,
  tooManyHeaders,
  mutualTlsIncomplete,
  certificatePemRequired,
  privateKeyPemRequired,
  pemFileUnreadable,
  mutualTlsRefused,
  mutualTlsConnectionClosed,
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

  /// The server's device turned this one away on the tailnet.
  tailscaleNotAllowed,

  /// Not tried: a list of saved servers could not be read.
  savedServersUnread,
  notOpenWebUi,
  serverUnavailable,
  serverError,
  certificateRejected,
  serverMissing,
  differentServer,

  /// Another saved server is reached there exactly so:
  /// [ServerAddressSaveResult.savedAs].
  savedOnAnotherServer,
  needsSignIn,
  proxySessionRevoked,

  /// Signed in through the proxy, the address still did not answer as an
  /// Open WebUI server. The desktop's own: the phone's connection page says
  /// it in its own words.
  proxyVerificationFailed,
}

/// One address a saved Open WebUI server is reached at, in the order they
/// are tried. As [ServerSummary], no secret: header names, not values;
/// whether a client certificate and its key are saved, not the key.
@freezed
abstract class ServerAddressDto with _$ServerAddressDto {
  const factory ServerAddressDto({
    required String id,
    required String url,

    /// What the user called it ("Home network"), or null.
    String? label,

    /// The address the active account reaches the server through now.
    @Default(false) bool inUse,
    @Default(false) bool allowSelfSignedCertificates,

    /// Inbuilt Tailscale routing for this address: `auto`, `always`, or
    /// `never`.
    @Default('auto') String tailscaleRouting,

    /// The custom headers sent to it, by name; their values stay with the
    /// daemon. The proxy cookie an account keeps here is not one of them.
    @Default(<String>[]) List<String> customHeaderNames,
    @Default(false) bool hasMutualTlsCredentials,
    String? mtlsCertificateLabel,
    String? mtlsPrivateKeyLabel,
    @Default(false) bool hasPrivateKeyPassword,
  }) = _ServerAddressDto;

  factory ServerAddressDto.fromJson(Map<String, dynamic> json) =>
      _$ServerAddressDtoFromJson(json);
}

/// Reply to `servers.addresses.list`: a saved server's addresses.
@freezed
abstract class ServerAddresses with _$ServerAddresses {
  const factory ServerAddresses({
    required String serverId,

    /// The server's name, as its page is titled.
    required String name,
    @Default(<ServerAddressDto>[]) List<ServerAddressDto> addresses,

    /// Whether an address can be removed: one is always left.
    @Default(false) bool removable,
  }) = _ServerAddresses;

  factory ServerAddresses.fromJson(Map<String, dynamic> json) =>
      _$ServerAddressesFromJson(json);
}

/// Params naming a saved Open WebUI server (not an account).
@freezed
abstract class ServerRef with _$ServerRef {
  const factory ServerRef({required String serverId}) = _ServerRef;

  factory ServerRef.fromJson(Map<String, dynamic> json) =>
      _$ServerRefFromJson(json);
}

/// A custom header in an address's form. A null [value] keeps the value
/// saved under that name, which the window was never given.
@freezed
abstract class ServerAddressHeader with _$ServerAddressHeader {
  const factory ServerAddressHeader({required String name, String? value}) =
      _ServerAddressHeader;

  factory ServerAddressHeader.fromJson(Map<String, dynamic> json) =>
      _$ServerAddressHeaderFromJson(json);
}

/// What an address's editor holds. Editing a saved address, a null
/// certificate, key or key password keeps the saved one, and
/// [clearMutualTls] removes them.
@freezed
abstract class ServerAddressForm with _$ServerAddressForm {
  const factory ServerAddressForm({
    @Default('') String url,
    @Default('') String label,
    @Default(false) bool allowSelfSignedCertificates,
    @Default('auto') String tailscaleRouting,
    @Default(<ServerAddressHeader>[]) List<ServerAddressHeader> headers,
    String? mtlsCertificateChainPem,
    String? mtlsCertificateLabel,
    String? mtlsPrivateKeyPem,
    String? mtlsPrivateKeyLabel,
    String? mtlsPrivateKeyPassword,
    @Default(false) bool clearMutualTls,
  }) = _ServerAddressForm;

  factory ServerAddressForm.fromJson(Map<String, dynamic> json) =>
      _$ServerAddressFormFromJson(json);
}

/// Params for `servers.addresses.check`.
@freezed
abstract class ServerAddressCheckRequest with _$ServerAddressCheckRequest {
  const factory ServerAddressCheckRequest({
    required String serverId,

    /// The address being edited; null adds one.
    String? endpointId,
    required ServerAddressForm form,

    /// The form as the editor was filled when it opened on [endpointId]. What
    /// [form] holds alike was not changed, and stays as saved now: another
    /// window may have changed it since. Null takes all of [form].
    ServerAddressForm? filledWith,
  }) = _ServerAddressCheckRequest;

  factory ServerAddressCheckRequest.fromJson(Map<String, dynamic> json) =>
      _$ServerAddressCheckRequestFromJson(json);
}

/// What checking an address found.
@JsonEnum(fieldRename: FieldRename.none)
enum ServerAddressCheckOutcome {
  /// It answered as an Open WebUI server: `servers.addresses.save` next.
  answered,

  /// A sign-in proxy in front of it wants its own sign-in first, in a
  /// window at [ServerAddressCheckResult.url]; then
  /// `servers.addresses.save` with what that window captured.
  behindProxy,

  /// It cannot be used: [ServerAddressCheckResult.problem] or
  /// [ServerAddressCheckResult.errorText] says why.
  unusable,
}

/// Reply to `servers.addresses.check`.
@freezed
abstract class ServerAddressCheckResult with _$ServerAddressCheckResult {
  const factory ServerAddressCheckResult({
    required ServerAddressCheckOutcome outcome,

    /// What `servers.addresses.save` takes, once answered or behind a proxy.
    /// The daemon keeps the checked address under it for a while.
    String? checkId,

    /// The address as it will be saved (a scheme added, a redirect to https
    /// followed).
    String? url,

    /// The Tailscale setting it was checked with, which the proxy's sign-in
    /// window takes too: it can be another window's, not the form's.
    String? tailscaleRouting,
    ServerAddressProblemCode? problem,

    /// The error's own words, its secrets taken out, when no [problem]
    /// says it better.
    String? errorText,

    /// The header a header problem is about.
    String? headerName,
  }) = _ServerAddressCheckResult;

  factory ServerAddressCheckResult.fromJson(Map<String, dynamic> json) =>
      _$ServerAddressCheckResultFromJson(json);
}

/// What saving an address asks the user first.
@JsonEnum(fieldRename: FieldRename.none)
enum ServerAddressConfirmation {
  /// An account's session goes to a host it has not reached before, to
  /// prove the address is this server ([ServerAddressSaveResult.host]).
  sendSession,

  /// A reply arrives through the address in use, and changing or removing
  /// it stops the reply.
  replyInProgress,
}

/// Params for `servers.addresses.save`.
@freezed
abstract class ServerAddressSaveRequest with _$ServerAddressSaveRequest {
  const factory ServerAddressSaveRequest({
    required String checkId,

    /// The user agreed to send a session to the new host.
    @Default(false) bool sendSessionConfirmed,

    /// The user agreed to stop the reply arriving through the address in
    /// use.
    @Default(false) bool stopReplies,

    /// What the proxy's sign-in window captured, for an address that was
    /// behind a proxy.
    ExternalAuthCompletion? proxy,
  }) = _ServerAddressSaveRequest;

  factory ServerAddressSaveRequest.fromJson(Map<String, dynamic> json) =>
      _$ServerAddressSaveRequestFromJson(json);
}

/// What an address change came to.
@JsonEnum(fieldRename: FieldRename.none)
enum ServerAddressChangeOutcome {
  done,

  /// Nothing changed: [ServerAddressSaveResult.problem] says why, or with
  /// none, the user chose not to go on.
  notSaved,

  /// Ask [ServerAddressSaveResult.confirmation] first, then call again
  /// with the user's answer.
  needsConfirmation,
}

/// Reply to `servers.addresses.save` and `servers.useHttps`.
@freezed
abstract class ServerAddressSaveResult with _$ServerAddressSaveResult {
  const factory ServerAddressSaveResult({
    required ServerAddressChangeOutcome outcome,
    ServerAddressConfirmation? confirmation,

    /// The host [ServerAddressConfirmation.sendSession] names.
    String? host,

    /// What the question of `servers.useHttps` is about: a yes to it goes
    /// back with this.
    String? confirmationId,
    ServerAddressProblemCode? problem,

    /// What Accounts calls the server the address is saved on
    /// ([ServerAddressProblemCode.savedOnAnotherServer]).
    String? savedAs,
    String? errorText,

    /// The server's addresses after the change; not told by
    /// `servers.useHttps`.
    ServerAddresses? addresses,
  }) = _ServerAddressSaveResult;

  factory ServerAddressSaveResult.fromJson(Map<String, dynamic> json) =>
      _$ServerAddressSaveResultFromJson(json);
}

/// Params for `servers.httpsOffer`.
@freezed
abstract class ServerHttpsOfferRequest with _$ServerHttpsOfferRequest {
  const factory ServerHttpsOfferRequest({
    required String url,
    @Default(false) bool allowSelfSignedCertificates,
    @Default('auto') String tailscaleRouting,

    /// The saved server the address is for; null for one being added.
    String? serverId,

    /// The address of [serverId] it is, or is typed in place of; null for a
    /// new one.
    String? endpointId,
  }) = _ServerHttpsOfferRequest;

  factory ServerHttpsOfferRequest.fromJson(Map<String, dynamic> json) =>
      _$ServerHttpsOfferRequestFromJson(json);
}

/// Params for `servers.signInHttps`.
@freezed
abstract class SignInHttpsRequest with _$SignInHttpsRequest {
  const factory SignInHttpsRequest({
    /// The account that signs in.
    required String accountId,

    /// By LDAP rather than with the server's own password.
    @Default(false) bool ldap,
  }) = _SignInHttpsRequest;

  factory SignInHttpsRequest.fromJson(Map<String, dynamic> json) =>
      _$SignInHttpsRequestFromJson(json);
}

/// Reply to `servers.httpsOffer` and `servers.signInHttps`.
@freezed
abstract class ServerHttpsAddress with _$ServerHttpsAddress {
  const factory ServerHttpsAddress({
    /// The full https address, or null for none.
    String? address,
  }) = _ServerHttpsAddress;

  factory ServerHttpsAddress.fromJson(Map<String, dynamic> json) =>
      _$ServerHttpsAddressFromJson(json);
}

/// Params for `servers.useHttps`: [accountId] or [server].
@freezed
abstract class ServerUseHttpsRequest with _$ServerUseHttpsRequest {
  const factory ServerUseHttpsRequest({
    /// The saved account whose server moves.
    String? accountId,

    /// The server about to be added, at its http address still.
    ServerDraft? server,

    /// What `servers.signInHttps` or `servers.httpsOffer` gave for it: another
    /// address is refused. Null for the https one of the address in use, as a
    /// waiting message's card asks for it: the one saved beside it with the
    /// same settings, which is used from then on, else the one those calls give
    /// now. With none, nothing is saved ([ServerAddressProblemCode.unreachable]);
    /// in use at https already, it is done.
    String? address,

    /// [ServerAddressSaveResult.confirmationId] of the last question. A yes
    /// below counts only with it, for what was asked under it: with the address
    /// in use or its https one another by now, it is asked again.
    String? confirmationId,

    /// As in [ServerAddressSaveRequest].
    @Default(false) bool sendSessionConfirmed,
    @Default(false) bool stopReplies,
  }) = _ServerUseHttpsRequest;

  factory ServerUseHttpsRequest.fromJson(Map<String, dynamic> json) =>
      _$ServerUseHttpsRequestFromJson(json);
}

/// Params for `servers.addresses.remove`.
@freezed
abstract class ServerAddressRemoveRequest with _$ServerAddressRemoveRequest {
  const factory ServerAddressRemoveRequest({
    required String serverId,
    required String endpointId,

    /// The user agreed to stop the reply arriving through it.
    @Default(false) bool stopReplies,
  }) = _ServerAddressRemoveRequest;

  factory ServerAddressRemoveRequest.fromJson(Map<String, dynamic> json) =>
      _$ServerAddressRemoveRequestFromJson(json);
}

/// Params for `servers.addresses.reorder`.
@freezed
abstract class ServerAddressReorderRequest with _$ServerAddressReorderRequest {
  const factory ServerAddressReorderRequest({
    required String serverId,

    /// Address ids in the order to try them. Any not named keep their place
    /// after these; an id no longer there is passed over.
    @Default(<String>[]) List<String> order,
  }) = _ServerAddressReorderRequest;

  factory ServerAddressReorderRequest.fromJson(Map<String, dynamic> json) =>
      _$ServerAddressReorderRequestFromJson(json);
}

/// Reply to `servers.addresses.remove` and `servers.addresses.reorder`.
@freezed
abstract class ServerAddressEditResult with _$ServerAddressEditResult {
  const factory ServerAddressEditResult({
    required ServerAddressChangeOutcome outcome,
    ServerAddressConfirmation? confirmation,
    required ServerAddresses addresses,
  }) = _ServerAddressEditResult;

  factory ServerAddressEditResult.fromJson(Map<String, dynamic> json) =>
      _$ServerAddressEditResultFromJson(json);
}

/// Payload of `servers.changed`: a saved server's name or addresses
/// changed, or which of them is in use (fetch `servers.addresses.list`), or
/// whether the core can reach it (`servers.status`).
@freezed
abstract class ServersChanged with _$ServersChanged {
  const factory ServersChanged({String? serverId}) = _ServersChanged;

  factory ServersChanged.fromJson(Map<String, dynamic> json) =>
      _$ServersChangedFromJson(json);
}
