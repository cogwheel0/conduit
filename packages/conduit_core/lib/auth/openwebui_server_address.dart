import 'dart:convert';
import 'dart:io'
    show HandshakeException, HttpClient, HttpException, SocketException;

import 'package:dio/dio.dart';
import 'package:dio/io.dart' show IOHttpClientAdapter;
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import '../features/auth/providers/unified_auth_providers.dart'
    show authTokenProvider3;
import '../features/tailscale/models/tailscale_models.dart';
import '../features/tailscale/services/tailscale_router.dart'
    show applyTailscaleProxyToHttpClient;
import '../models/openwebui_registry.dart';
import '../models/server_config.dart';
import '../network/conduit_user_agent.dart';
import '../providers/app_providers.dart';
import '../providers/openwebui_route_resolver.dart'
    show
        OpenWebUiRouteStatus,
        logoutFenceSuppressesCookies,
        openWebUiRouteResolverProvider,
        reloadAfterRoutesEdited;
import '../services/api_service.dart';
import '../services/optimized_storage_service.dart' show ServerConnectionTaken;
import '../services/worker_manager.dart';
import '../utils/debug_logger.dart';
import '../utils/sensitive_value_utils.dart';
import '../utils/unicode_prefix.dart';
import 'openwebui_address_check.dart';

/// Checking and saving an address of an Open WebUI server, and keeping a
/// server's list of addresses: what an address editor does, whichever host
/// draws it.
///
/// Nothing here is worded. What goes wrong is a [ServerAddressProblem], or a
/// [ServerAddressFailure] when the server or the transport said something
/// worth showing as it is; each app words the problems itself.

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
  const ServerAddressProblemFailure(this.problem);

  final ServerAddressProblem problem;

  @override
  bool operator ==(Object other) =>
      other is ServerAddressProblemFailure && other.problem == problem;

  @override
  int get hashCode => problem.hashCode;

  @override
  String toString() => 'ServerAddressProblemFailure(${problem.name})';
}

/// It failed with an error best shown as it reads: [text], sanitized and
/// bounded ([sanitizeServerConnectionProviderText]).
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
  const ServerAddressInputException(this.problem);

  final ServerAddressProblem problem;

  @override
  String toString() => 'ServerAddressInputException: ${problem.name}';
}

const int _maxConnectionProviderDetailCharacters = 300;

/// The longest a connection error shown to the user is.
const int maxConnectionErrorCharacters = 640;
const int _maxConnectionSecretCharacters = 8 * 1024;
const int _maxConnectionSecretPatterns = 32;
const int _maxConnectionSecretTotalCharacters = 32 * 1024;

/// Builds the deliberately credential-free client options used to discover
/// whether a scheme-less address redirects from HTTP to HTTPS.
///
/// This request is the only request sent before the user-selected scheme is
/// known. Custom headers can contain bearer tokens, cookies, or reverse-proxy
/// credentials, so they must not be exposed to the initial plaintext origin.
BaseOptions buildSchemeLessPlaintextHealthProbeOptions(String baseUrl) {
  return BaseOptions(
    baseUrl: baseUrl,
    connectTimeout: const Duration(seconds: 2),
    receiveTimeout: const Duration(seconds: 2),
    followRedirects: false,
    validateStatus: (status) => true,
    headers: ConduitUserAgent.mergeHeaders(),
  );
}

/// Whether a failed connection to a server configured with a client
/// certificate failed in the TLS handshake itself, which is a certificate
/// problem and nothing else.
bool isLikelyMutualTlsRejection(
  String errorText, {
  required bool hasMutualTlsInput,
}) {
  if (!hasMutualTlsInput) return false;
  return errorText.contains('HandshakeException') ||
      errorText.contains('TlsException') ||
      errorText.contains('CERTIFICATE_VERIFY_FAILED') ||
      errorText.contains('alert bad certificate');
}

/// Whether a failed HTTPS connection, to a server configured with a client
/// certificate, was closed before the first response header arrived.
///
/// With TLS 1.3 the client finishes its side of the handshake before the
/// server checks the certificate, so a refusal does not surface as a
/// handshake error: the server closes the connection instead. A proxy reset or
/// a server restart closes it the same way, so this cannot say the certificate
/// was refused, only that it is worth checking. A plain HTTP request cannot
/// involve a client certificate.
bool isConnectionClosedWithClientCertificate(
  String errorText, {
  required bool hasMutualTlsInput,
}) =>
    hasMutualTlsInput &&
    errorText.contains('Connection closed before full header was received') &&
    errorText.contains('uri = https://');

/// Redacts configured header values before normalizing and bounding text that
/// came from a server, proxy, or transport error.
///
/// The working prefix includes enough Unicode scalars to recognize a secret
/// that begins inside the visible limit. If the defensive working limit still
/// cuts through a secret, the partial suffix is dropped before whitespace
/// normalization can move it back into view.
String? sanitizeServerConnectionProviderText(
  Object? value, {
  required Iterable<String> sensitiveValues,
  int maxCharacters = _maxConnectionProviderDetailCharacters,
}) {
  if (value == null) return null;
  if (maxCharacters <= 0) {
    throw RangeError.value(maxCharacters, 'maxCharacters');
  }

  final secrets = <String>{};
  var totalSecretCharacters = 0;
  for (final configuredValue in sensitiveValues) {
    final variants = boundedSensitiveValueVariants(
      configuredValue,
      maxCharacters: _maxConnectionSecretCharacters,
      maxVariants: _maxConnectionSecretPatterns,
    );
    if (variants == null) return null;
    for (final candidate in variants) {
      if (candidate.isEmpty || !secrets.add(candidate)) continue;
      totalSecretCharacters += candidate.length;
      if (secrets.length > _maxConnectionSecretPatterns ||
          totalSecretCharacters > _maxConnectionSecretTotalCharacters) {
        // Imported configuration is untrusted too. Fail closed rather than
        // building an unbounded redaction expression or leaking a fragment.
        return null;
      }
    }
  }

  final orderedSecrets = secrets.toList(growable: false)
    ..sort((a, b) {
      final runeLength = b.runes.length.compareTo(a.runes.length);
      return runeLength != 0 ? runeLength : b.length.compareTo(a.length);
    });
  final raw = value.toString();
  final safe = redactSensitiveValuesInUnicodePrefix(
    raw,
    sensitiveValues: orderedSecrets,
    maxVisibleScalars: maxCharacters,
  );
  return _normalizeAndBoundConnectionText(safe, maxCharacters: maxCharacters);
}

String? _normalizeAndBoundConnectionText(
  String value, {
  required int maxCharacters,
}) {
  final safe = value
      .replaceAll(RegExp(r'[\u0000-\u001F\u007F-\u009F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (safe.isEmpty) return null;

  final characters = safe.runes.toList(growable: false);
  if (characters.length <= maxCharacters) return safe;
  if (maxCharacters == 1) return '…';
  return '${String.fromCharCodes(characters.take(maxCharacters - 1))}…';
}

/// Formats a Dio failure without allowing server-controlled status, redirect,
/// or response-body text to reflect custom-header credentials into the UI.
String formatServerConnectionDioExceptionForDisplay(
  DioException error, {
  required Iterable<String> sensitiveValues,
}) {
  final response = error.response;
  if (response != null) {
    final statusCode = response.statusCode;
    final statusMessage = sanitizeServerConnectionProviderText(
      response.statusMessage,
      sensitiveValues: sensitiveValues,
      maxCharacters: 120,
    );
    final status = [
      if (statusCode != null) '$statusCode',
      ?statusMessage,
    ].join(' ');
    final wasRedirected =
        response.headers.value('location')?.trim().isNotEmpty == true;
    final detail = sanitizeServerConnectionProviderText(
      _serverConnectionResponseErrorDetail(response.data),
      sensitiveValues: sensitiveValues,
    );
    final parts = [
      if (status.isNotEmpty) 'HTTP $status',
      'from the server',
      if (wasRedirected) 'redirected by server',
      ?detail,
    ];
    return _normalizeAndBoundConnectionText(
          parts.join(' - '),
          maxCharacters: maxConnectionErrorCharacters,
        ) ??
        'Could not connect to the server.';
  }

  final formatted = '${error.type.name} while contacting the server';
  return _normalizeAndBoundConnectionText(
        formatted,
        maxCharacters: maxConnectionErrorCharacters,
      ) ??
      'Could not connect to the server.';
}

Object? _serverConnectionResponseErrorDetail(Object? data) => switch (data) {
  {'detail': final Object value} => value,
  {'message': final Object value} => value,
  {'error': final Object value} => value,
  final String value => value,
  _ => null,
};

/// [error], from connecting to an address, as the user is told it, with
/// [sensitiveValues] -- the headers' values -- kept out of it.
ServerAddressFailure classifyServerConnectionError(
  Object error, {
  required Iterable<String> sensitiveValues,
  required bool hasMutualTlsInput,
}) {
  const unreachable = ServerAddressProblemFailure(
    ServerAddressProblem.unreachable,
  );
  if (error is ServerAddressInputException) {
    return ServerAddressProblemFailure(error.problem);
  }
  final errorText = error.toString();
  final cleanError = sanitizeServerConnectionProviderText(
    errorText
        .replaceFirst('Exception: ', '')
        .replaceFirst('DioException [', '['),
    sensitiveValues: sensitiveValues,
    maxCharacters: maxConnectionErrorCharacters,
  );
  final ServerAddressFailure clean = cleanError == null
      ? unreachable
      : ServerAddressErrorText(cleanError);
  if (errorText.contains('mTLS certificate setup failed')) return clean;
  if (isLikelyMutualTlsRejection(
    errorText,
    hasMutualTlsInput: hasMutualTlsInput,
  )) {
    return const ServerAddressProblemFailure(
      ServerAddressProblem.mutualTlsRefused,
    );
  }
  if (isConnectionClosedWithClientCertificate(
    errorText,
    hasMutualTlsInput: hasMutualTlsInput,
  )) {
    return const ServerAddressProblemFailure(
      ServerAddressProblem.mutualTlsConnectionClosed,
    );
  }
  switch (error) {
    case DioException(response: null, type: DioExceptionType.badCertificate):
      return const ServerAddressProblemFailure(
        ServerAddressProblem.certificateRejected,
      );
    case DioException(response: null):
      return unreachable;
    case DioException():
      return ServerAddressErrorText(
        formatServerConnectionDioExceptionForDisplay(
          error,
          sensitiveValues: sensitiveValues,
        ),
      );
    case SocketException():
      return unreachable;
    case HttpException():
      return const ServerAddressProblemFailure(
        ServerAddressProblem.serverError,
      );
    case HandshakeException():
      return const ServerAddressProblemFailure(
        ServerAddressProblem.certificateRejected,
      );
  }
  if (errorText.contains('This does not appear to be an Open-WebUI server')) {
    return const ServerAddressProblemFailure(
      ServerAddressProblem.notOpenWebUi,
    );
  }
  return clean;
}

/// A client for checking an address typed into an editor, through
/// [container]'s providers.
///
/// An address being edited is checked with the proxy cookie the server's
/// accounts keep there. An incomplete logout keeps that cookie off every
/// other client, and a check can outlast the editor into one.
ApiService buildAddressCheckApi(
  ProviderContainer container,
  ServerConfig config, {
  String? authToken,
}) => ApiService(
  serverConfig: config,
  workerManager: container.read(workerManagerProvider),
  authToken: authToken,
  shouldSuppressCookieCustomHeader: logoutFenceSuppressesCookies(
    container.read,
  ),
);

/// Checks that [address] reaches the saved server [serverId]
/// ([checkOpenWebUiAddress]) with its accounts' sessions: the live one of
/// the active account and those kept for the others.
///
/// Active as storage counts it, which keeps no id for an account only
/// flagged active or the only one saved; its session is the live one, not
/// one kept for an inactive account. Returns what the check found and that
/// account's id. Throws when storage cannot be read.
///
/// With [onlyAccountId], only that account's session is tried
/// ([checkOpenWebUiAddress]).
Future<({OpenWebUiAddressCheckResult found, String? activeAccountId})>
checkSavedServerAddress(
  ProviderContainer container, {
  required OpenWebUiRegistry registry,
  required String serverId,
  required String address,
  required Future<bool> Function(Uri address) confirmSendingSession,
  required Future<String> Function(String accountId, String token) userAt,
  String? onlyAccountId,
}) async {
  final storage = container.read(optimizedStorageServiceProvider);
  final activeAccountId = await storage.getEffectiveActiveServerId();
  final found = await checkOpenWebUiAddress(
    registry: registry,
    serverId: serverId,
    address: address,
    activeAccountId: activeAccountId,
    onlyAccountId: onlyAccountId,
    liveToken: container.read(authTokenProvider3),
    keptTokenFor: storage.vaultedTokenFor,
    accountsWithSession: await storage.accountIdsWithSession(),
    confirmSendingSession: confirmSendingSession,
    userAt: userAt,
  );
  return (found: found, activeAccountId: activeAccountId);
}

/// Thrown inside the write of an edited address that is no longer stored as
/// the edit began from it -- removed since, or moved by another edit while
/// this one changes how it is reached ([editedAddress]) -- or whose edit
/// never said what it began from.
final class _AddressGone implements Exception {
  const _AddressGone();
}

/// What an edit of an address saves onto [stored], the address as stored
/// when the write runs: each field [edited] changes from [from] -- the
/// address as the edit began from it -- and every other field as stored, so
/// a header another window changed or added since is kept. A client
/// certificate and its key are one field.
///
/// Header names are one name in any case ([_headerKey]), as the form
/// checks them: two spellings of one header never both stay.
///
/// An edit that moves the address to another origin takes [edited]'s
/// headers and client identity whole: none of those stored goes to a host
/// it was not given for. Null when another edit moved the address since
/// [from] while this one moves it too, or changes how it is reached: what
/// this one checked, and was given for, is no longer where the address goes
/// -- unless the address stored is already this edit's result (its own
/// move, written before its answer was lost, tried again).
OpenWebUiEndpoint? editedAddress({
  required OpenWebUiEndpoint stored,
  required OpenWebUiEndpoint from,
  required OpenWebUiEndpoint edited,
}) {
  T pick<T>(T Function(OpenWebUiEndpoint) field) =>
      field(edited) != field(from) ? field(edited) : field(stored);
  final label = pick((e) => e.label);
  String origin(OpenWebUiEndpoint e) => openWebUiServerIdentityUrl(e.url);
  OpenWebUiEndpoint named(OpenWebUiEndpoint connection) => OpenWebUiEndpoint(
    id: stored.id,
    url: connection.url,
    label: label,
    customHeaders: connection.customHeaders,
    allowSelfSignedCertificates: connection.allowSelfSignedCertificates,
    mtlsCertificateChainPem: connection.mtlsCertificateChainPem,
    mtlsCertificateLabel: connection.mtlsCertificateLabel,
    mtlsPrivateKeyPem: connection.mtlsPrivateKeyPem,
    mtlsPrivateKeyLabel: connection.mtlsPrivateKeyLabel,
    mtlsPrivateKeyPassword: connection.mtlsPrivateKeyPassword,
    tailscaleRouting: connection.tailscaleRouting,
  );
  final movedElsewhere = origin(stored) != origin(from);
  if (origin(edited) != origin(from)) {
    if (origin(stored) == origin(edited) && stored.sameConnection(edited)) {
      return named(stored);
    }
    return movedElsewhere ? null : named(edited);
  }
  if (movedElsewhere) {
    return edited.sameConnection(from) ? named(stored) : null;
  }
  Object identity(OpenWebUiEndpoint e) => (
    e.mtlsCertificateChainPem,
    e.mtlsCertificateLabel,
    e.mtlsPrivateKeyPem,
    e.mtlsPrivateKeyLabel,
    e.mtlsPrivateKeyPassword,
  );
  final tls = identity(edited) != identity(from) ? edited : stored;
  final began = {
    for (final entry in from.customHeaders.entries)
      _headerKey(entry.key): entry.value,
  };
  final kept = {
    for (final name in edited.customHeaders.keys) _headerKey(name),
  };
  final headers = <String, MapEntry<String, String>>{
    for (final entry in stored.customHeaders.entries)
      if (!began.containsKey(_headerKey(entry.key)) ||
          kept.contains(_headerKey(entry.key)))
        _headerKey(entry.key): entry,
    for (final entry in edited.customHeaders.entries)
      if (began[_headerKey(entry.key)] != entry.value)
        _headerKey(entry.key): entry,
  };
  return OpenWebUiEndpoint(
    id: stored.id,
    url: pick((e) => e.url),
    label: label,
    customHeaders: Map.fromEntries(headers.values),
    allowSelfSignedCertificates: pick((e) => e.allowSelfSignedCertificates),
    mtlsCertificateChainPem: tls.mtlsCertificateChainPem,
    mtlsCertificateLabel: tls.mtlsCertificateLabel,
    mtlsPrivateKeyPem: tls.mtlsPrivateKeyPem,
    mtlsPrivateKeyLabel: tls.mtlsPrivateKeyLabel,
    mtlsPrivateKeyPassword: tls.mtlsPrivateKeyPassword,
    tailscaleRouting: pick((e) => e.tailscaleRouting),
  );
}

/// [edited] as it is saved onto [endpoints], in place of the address of its
/// id: what it changes from [editedFrom] ([editedAddress]). Throws
/// [_AddressGone] once that address is no longer stored as the edit began,
/// or -- when the save [keepsSession], a proxy cookie captured for [edited]
/// -- once what is saved no longer reaches the destination that cookie was
/// issued for ([OpenWebUiEndpoint.sameSessionOwner]). Without [editedFrom]
/// it throws too: the form would be written over the address whole, and
/// what it never read of it lost.
OpenWebUiEndpoint _savedEdit(
  List<OpenWebUiEndpoint> endpoints,
  OpenWebUiEndpoint edited, {
  required OpenWebUiEndpoint? editedFrom,
  required bool keepsSession,
}) {
  final stored = endpoints.where((e) => e.id == edited.id).firstOrNull;
  if (stored == null || editedFrom == null) throw const _AddressGone();
  final saving =
      editedAddress(stored: stored, from: editedFrom, edited: edited) ??
      (throw const _AddressGone());
  if (keepsSession && !saving.sameSessionOwner(edited)) {
    throw const _AddressGone();
  }
  return saving;
}

/// [endpoints], the addresses as stored when the write runs, with [route]
/// saved onto them as the write saves it: added whole when [adding], else
/// the edit [_savedEdit] makes of the address as stored (throwing
/// [_AddressGone] as it does). [saving] is that address. One rule for the
/// write and for every check made before it of what the write would save.
({OpenWebUiEndpoint saving, List<OpenWebUiEndpoint> endpoints}) _routesSaving(
  List<OpenWebUiEndpoint> endpoints,
  OpenWebUiEndpoint route, {
  required bool adding,
  required OpenWebUiEndpoint? editedFrom,
  required bool keepsSession,
}) {
  final saving = adding
      ? route
      : _savedEdit(
          endpoints,
          route,
          editedFrom: editedFrom,
          keepsSession: keepsSession,
        );
  return (
    saving: saving,
    endpoints: withEditedRoute(endpoints, saving, adding: adding),
  );
}

/// Saves [route], an address of the server [serverId] that has just been
/// checked -- in place of the address of its id, or as a new one when
/// [adding] -- and keeps the proxy cookie in [headers] for [cookieOwner], the
/// account whose session proved it (see
/// `OptimizedStorageService.editServerEndpointsWithSession`).
///
/// An edit saves only what it changes from [editedFrom], the address as it
/// began from it ([editedAddress]); one without it, or of an address no
/// longer stored as it began, throws [_AddressGone], saving nothing.
///
/// The address and its cookie are saved together: saved without it, an
/// address behind a proxy would be refused. When the cookie cannot be kept
/// nothing is saved, and the address in use stays where it was; a failure is
/// rethrown for the editor to report. Returns false when there is no
/// [cookieOwner] to keep the cookie for, or storage declined it, a sign-out
/// having revoked cookies since [sessionRevision].
Future<bool> saveCheckedAddress(
  ProviderContainer container, {
  required String serverId,
  required OpenWebUiEndpoint route,
  required bool adding,
  required String? cookieOwner,
  required Map<String, String> headers,
  required int sessionRevision,
  OpenWebUiEndpoint? editedFrom,
  void Function(
    List<OpenWebUiEndpoint> stored,
    OpenWebUiEndpoint saving,
    OpenWebUiRegistry registry,
    String? activeAccountId,
  )?
  beforeWrite,
}) async {
  final storage = container.read(optimizedStorageServiceProvider);
  // Onto the routes as stored now, not as read before the check, which can
  // take a while; an address removed meanwhile stays removed. [beforeWrite]
  // runs right before the write, nothing awaited between, with the accounts
  // and the active one as storage holds them then: what it checks (and
  // throws on) holds for what is written.
  final keepsSession = headers.keys.any(isCapturedSessionHeader);
  late OpenWebUiRegistry atWriteRegistry;
  String? atWriteActive;
  void atWrite(OpenWebUiRegistry registry, String? activeAccountId) {
    atWriteRegistry = registry;
    atWriteActive = activeAccountId;
  }

  List<OpenWebUiEndpoint> edit(List<OpenWebUiEndpoint> endpoints) {
    final next = _routesSaving(
      endpoints,
      route,
      adding: adding,
      editedFrom: editedFrom,
      keepsSession: keepsSession,
    );
    beforeWrite?.call(endpoints, next.saving, atWriteRegistry, atWriteActive);
    return next.endpoints;
  }

  final bool saved;
  if (keepsSession) {
    saved =
        cookieOwner != null &&
        await storage.editServerEndpointsWithSession(
          serverId,
          edit,
          accountId: cookieOwner,
          routeId: route.id,
          headers: headers,
          sessionRevision: sessionRevision,
          atWrite: beforeWrite == null ? null : atWrite,
        );
  } else {
    await storage.editServerEndpoints(
      serverId,
      edit,
      atWrite: beforeWrite == null ? null : atWrite,
    );
    saved = true;
  }
  if (!saved) return false;
  // The addresses shown and the route in use follow it, and the clients
  // when the active connection changed.
  await reloadAfterRoutesEdited(container, serverId, endpointId: route.id);
  return true;
}

/// The account of [serverId] a proxy sign-in on one of its addresses is kept
/// for: the one whose session proved the address, else -- with nothing to
/// prove -- the active account when it is one of the server's, else the
/// server's only account. None when it could be any of several.
///
/// A sign-in whose window named the account it was for ([capturedFor]) is
/// that account's only once its own session proved the address: no other
/// account, and no fallback, ever keeps it.
///
/// Accounts still being signed in to are not counted: none is a user yet.
String? addressCookieOwner(
  OpenWebUiRegistry registry, {
  required String serverId,
  required String? provedBy,
  required String? activeAccountId,
  String? capturedFor,
}) {
  if (capturedFor != null) return provedBy == capturedFor ? provedBy : null;
  if (provedBy != null) return provedBy;
  final accounts = [
    for (final account in registry.accountsOn(serverId))
      if (account.userId != null) account.id,
  ];
  if (accounts.contains(activeAccountId)) return activeAccountId;
  return accounts.length == 1 ? accounts.single : null;
}

bool _sameHeaders(Map<String, String>? a, Map<String, String> b) =>
    a != null &&
    a.length == b.length &&
    b.entries.every((entry) => a[entry.key] == entry.value);

/// Whether [endpointId] of [serverId] is the address [route] is in use.
bool isServerAddressInUse(
  OpenWebUiRouteStatus route, {
  required String serverId,
  required String endpointId,
}) => route.serverId == serverId && route.endpointId == endpointId;

/// Whether one of [server]'s addresses can be removed: one is always left.
bool serverAddressesRemovable(OpenWebUiServer? server) =>
    (server?.endpoints.length ?? 0) > 1;

/// [endpoints] without the address [endpointId].
List<OpenWebUiEndpoint> withoutServerAddress(
  List<OpenWebUiEndpoint> endpoints,
  String endpointId,
) => [
  for (final endpoint in endpoints)
    if (endpoint.id != endpointId) endpoint,
];

/// [endpoints] in the order of the ids in [order], as dragged: those it
/// names first, in its order, then any it does not name, as they were. An
/// id of an address no longer there is passed over.
List<OpenWebUiEndpoint> serverAddressesInOrder(
  List<OpenWebUiEndpoint> endpoints,
  List<String> order,
) => [
  for (final id in order)
    ?endpoints.where((endpoint) => endpoint.id == id).firstOrNull,
  for (final endpoint in endpoints)
    if (!order.contains(endpoint.id)) endpoint,
];

/// Saves the addresses of [serverId] as [edit] makes them, applied to the
/// addresses as stored now, not as an editor last showed them: another edit
/// may have landed since. The addresses shown and the route in use follow.
/// Throws when storage cannot be written.
Future<void> editServerAddresses(
  ProviderContainer container,
  String serverId,
  List<OpenWebUiEndpoint> Function(List<OpenWebUiEndpoint>) edit,
) async {
  await container
      .read(optimizedStorageServiceProvider)
      .editServerEndpoints(serverId, edit);
  await reloadAfterRoutesEdited(container, serverId);
}

/// The most custom headers an address carries.
const maxServerAddressHeaders = 10;

/// What an address editor holds: where the address is, what to call it,
/// and how to reach it -- its headers, whether a self-signed certificate is
/// trusted, and a client certificate with its key.
final class ServerAddressDraft {
  ServerAddressDraft({
    this.url = '',
    this.label = '',
    Map<String, String>? headers,
    this.allowSelfSigned = false,
    this.certificatePem,
    this.certificateLabel,
    this.privateKeyPem,
    this.privateKeyLabel,
    this.privateKeyPassword = '',
    this.tailscaleRouting = ServerTailscaleRouting.auto,
    this.from,
  }) : headers = {...?headers};

  /// The draft of [endpoint] as saved, its session headers left out: they
  /// belong to the accounts, and stay with the address.
  factory ServerAddressDraft.of(OpenWebUiEndpoint endpoint) =>
      ServerAddressDraft(
        from: endpoint,
        url: endpoint.url,
        label: endpoint.label ?? '',
        headers: {
          for (final entry in endpoint.customHeaders.entries)
            if (!isCapturedSessionHeader(entry.key)) entry.key: entry.value,
        },
        allowSelfSigned: endpoint.allowSelfSignedCertificates,
        certificatePem: endpoint.mtlsCertificateChainPem,
        certificateLabel: endpoint.mtlsCertificateLabel,
        privateKeyPem: endpoint.mtlsPrivateKeyPem,
        privateKeyLabel: endpoint.mtlsPrivateKeyLabel,
        privateKeyPassword: endpoint.mtlsPrivateKeyPassword ?? '',
        tailscaleRouting: endpoint.tailscaleRouting,
      );

  /// The saved address this draft began from, which its save tells its
  /// changes by ([saveVerifiedServerAddress]); none for a new address.
  final OpenWebUiEndpoint? from;

  String url;
  String label;
  final Map<String, String> headers;
  bool allowSelfSigned;
  String? certificatePem;
  String? certificateLabel;
  String? privateKeyPem;
  String? privateKeyLabel;
  String privateKeyPassword;
  ServerTailscaleRouting tailscaleRouting;

  bool get hasCertificate => certificatePem?.isNotEmpty ?? false;
  bool get hasPrivateKey => privateKeyPem?.isNotEmpty ?? false;

  /// The key's password as it is sent, or null when none was typed.
  String? get normalizedPrivateKeyPassword {
    final trimmed = privateKeyPassword.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  bool get hasMutualTlsInput =>
      hasCertificate || hasPrivateKey || normalizedPrivateKeyPassword != null;

  void clearMutualTls() {
    certificatePem = null;
    certificateLabel = null;
    privateKeyPem = null;
    privateKeyLabel = null;
    privateKeyPassword = '';
  }

  /// What the draft holds, to tell whether it was edited.
  Object get contents => (
    url,
    label,
    [for (final header in headers.entries) '${header.key}\u0000${header.value}']
        .join('\u0001'),
    allowSelfSigned,
    certificatePem,
    privateKeyPem,
    privateKeyPassword,
    tailscaleRouting,
  );
}

/// [input] as a server address: with a scheme (http when none was typed)
/// and no trailing slash. Throws a [ServerAddressInputException] saying what
/// is wrong with it.
String formatServerAddressInput(String input) {
  Never refuse(ServerAddressProblem problem) =>
      throw ServerAddressInputException(problem);
  var url = input.trim();
  if (url.isEmpty) refuse(ServerAddressProblem.addressEmpty);
  if (!url.startsWith('http://') && !url.startsWith('https://')) {
    url = 'http://$url';
  }
  if (url.endsWith('/')) url = url.substring(0, url.length - 1);
  final uri = Uri.tryParse(url);
  if (uri == null) refuse(ServerAddressProblem.invalidAddress);
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    refuse(ServerAddressProblem.unsupportedScheme);
  }
  if (uri.host.isEmpty) refuse(ServerAddressProblem.missingHost);
  if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) {
    refuse(ServerAddressProblem.portOutOfRange);
  }
  if (RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(uri.host) &&
      !uri.host.split('.').every((part) {
        final number = int.tryParse(part);
        return number != null && number >= 0 && number <= 255;
      })) {
    refuse(ServerAddressProblem.invalidIpAddress);
  }
  return url;
}

/// Whether [input] names its scheme itself.
bool hasExplicitHttpScheme(String input) {
  final normalized = input.trim().toLowerCase();
  return normalized.startsWith('http://') || normalized.startsWith('https://');
}

/// [url], typed without a scheme and so tried over http first, as the https
/// address its server redirects to on the same host; else [url] itself. The
/// probe carries no custom header, which may hold credentials.
Future<String> upgradeSchemeLessServerUrl(
  String url, {
  ServerTailscaleRouting routing = ServerTailscaleRouting.auto,
}) async {
  final original = Uri.parse(url);
  if (original.scheme != 'http') return url;
  final dio = Dio(buildSchemeLessPlaintextHealthProbeOptions(url));
  // The address is not saved yet, so its route is not among the router's.
  if (routing != ServerTailscaleRouting.auto) {
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        applyTailscaleProxyToHttpClient(client, explicitOverride: routing);
        return client;
      },
    );
  }
  try {
    final response = await dio.get('/health');
    return _sameHostHttpsRedirect(
          original,
          statusCode: response.statusCode,
          location: response.headers.value('location'),
        ) ??
        url;
  } catch (error) {
    DebugLogger.log(
      'Scheme-less HTTPS canonicalization skipped: ${error.runtimeType}',
      scope: 'auth/connection',
    );
    return url;
  } finally {
    dio.close(force: true);
  }
}

String? _sameHostHttpsRedirect(
  Uri original, {
  required int? statusCode,
  required String? location,
}) {
  if (location == null || location.isEmpty) return null;
  if (!const {301, 302, 303, 307, 308}.contains(statusCode)) return null;
  final redirect = original.resolve(location);
  if (redirect.scheme != 'https' ||
      redirect.host.toLowerCase() != original.host.toLowerCase()) {
    return null;
  }
  final path = original.path == '/'
      ? ''
      : original.path.replaceFirst(RegExp(r'/+$'), '');
  return Uri(
    scheme: 'https',
    host: redirect.host,
    port: redirect.hasPort && redirect.port != 443 ? redirect.port : null,
    path: path,
  ).toString();
}

/// The host of [url], as a server is named until it names itself.
String serverNameFromUrl(String url) {
  final host = Uri.tryParse(url)?.host;
  return host == null || host.isEmpty ? 'Server' : host;
}

const _reservedHeaderNames = {
  'authorization',
  // A session cookie is captured through the proxy's sign-in and kept for
  // the account that proved it; one typed in an address never becomes it.
  'cookie',
  'content-type',
  'content-length',
  'host',
  'user-agent',
  'accept',
  'accept-encoding',
  'connection',
  'transfer-encoding',
  'upgrade',
  'via',
  'warning',
};

/// What is wrong with [name] as a custom header's name, or null.
ServerAddressProblem? validateServerAddressHeaderName(String name) {
  if (name.isEmpty) return null;
  if (name.length > 64) return ServerAddressProblem.headerNameTooLong;
  // RFC 7230 token characters.
  if (!RegExp(r'^[a-zA-Z0-9!#$&\-^_`|~]+$').hasMatch(name)) {
    return ServerAddressProblem.headerNameInvalidCharacters;
  }
  if (_reservedHeaderNames.contains(name.toLowerCase())) {
    return ServerAddressProblem.headerNameReserved;
  }
  return null;
}

/// What is wrong with [value] as a custom header's value, or null.
ServerAddressProblem? validateServerAddressHeaderValue(String value) {
  if (value.isEmpty) return null;
  if (value.length > 1024) return ServerAddressProblem.headerValueTooLong;
  for (final unit in value.codeUnits) {
    // Printable ASCII and tab.
    if (unit != 9 && (unit < 32 || unit > 126)) {
      return ServerAddressProblem.headerValueInvalidCharacters;
    }
  }
  if (value.toLowerCase().contains('script') ||
      value.contains('<') ||
      value.contains('>')) {
    return ServerAddressProblem.headerValueUnsafe;
  }
  return null;
}

/// [name] as header names compare: in any case, `x-gate` is `X-Gate`.
String _headerKey(String name) => name.toLowerCase();

/// What is wrong with adding header [name] with [value] to [headers], or
/// null when it can be added.
ServerAddressProblem? validateServerAddressHeader(
  Map<String, String> headers, {
  required String name,
  required String value,
}) {
  if (name.isEmpty || value.isEmpty) {
    return ServerAddressProblem.headerFieldMissing;
  }
  final problem =
      validateServerAddressHeaderName(name) ??
      validateServerAddressHeaderValue(value);
  if (problem != null) return problem;
  final key = _headerKey(name);
  if (headers.keys.any((added) => _headerKey(added) == key)) {
    return ServerAddressProblem.headerAlreadyAdded;
  }
  if (headers.length >= maxServerAddressHeaders) {
    return ServerAddressProblem.tooManyHeaders;
  }
  return null;
}

/// What is missing from a client certificate selection, or null: a
/// certificate needs its key, and a password needs both.
ServerAddressProblem? validateMutualTlsSelection({
  required bool hasCertificate,
  required bool hasPrivateKey,
  required bool hasPassword,
}) {
  if (!hasCertificate && !hasPrivateKey) {
    return hasPassword ? ServerAddressProblem.mutualTlsIncomplete : null;
  }
  return hasCertificate && hasPrivateKey
      ? null
      : ServerAddressProblem.mutualTlsIncomplete;
}

/// What is missing from [draft]'s client certificate, or null
/// ([validateMutualTlsSelection]).
ServerAddressProblem? validateServerAddressMutualTls(
  ServerAddressDraft draft,
) => validateMutualTlsSelection(
  hasCertificate: draft.hasCertificate,
  hasPrivateKey: draft.hasPrivateKey,
  hasPassword: draft.normalizedPrivateKeyPassword != null,
);

/// The file extensions a picker offers for a client certificate, or with
/// [isPrivateKey] for its key.
List<String> pemFileExtensions({required bool isPrivateKey}) =>
    isPrivateKey ? const ['pem', 'key'] : const ['pem', 'crt', 'cer'];

/// What a picked client certificate, or with [isPrivateKey] its key, is
/// called when its file has no name.
String pemFileFallbackLabel({required bool isPrivateKey}) =>
    isPrivateKey ? 'client-key.pem' : 'client-cert.pem';

/// What is wrong with [content] as a PEM certificate chain, or with
/// [isPrivateKey] a PEM private key, or null.
ServerAddressProblem? validatePickedPem(
  String content, {
  required bool isPrivateKey,
}) {
  if (isPrivateKey) {
    return content.contains('BEGIN ') && content.contains('PRIVATE KEY')
        ? null
        : ServerAddressProblem.privateKeyPemRequired;
  }
  return content.contains('BEGIN CERTIFICATE')
      ? null
      : ServerAddressProblem.certificatePemRequired;
}

/// The text of a picked PEM file of [bytes]. Throws a
/// [ServerAddressInputException] when it is empty or not text.
String decodePickedPem(List<int> bytes) {
  if (bytes.isEmpty) {
    throw const ServerAddressInputException(
      ServerAddressProblem.pemFileUnreadable,
    );
  }
  try {
    return utf8.decode(bytes).trim();
  } catch (_) {
    throw const ServerAddressInputException(
      ServerAddressProblem.pemFileUnreadable,
    );
  }
}

/// What a picked file is called, from its [name] or [path], else
/// [fallback].
String pickedFileLabel({
  required String name,
  required String? path,
  required String fallback,
}) {
  final trimmedName = name.trim();
  if (trimmedName.isNotEmpty) return trimmedName;
  final trimmedPath = path?.trim();
  if (trimmedPath != null && trimmedPath.isNotEmpty) {
    final last = trimmedPath.replaceAll('\\', '/').split('/').last;
    if (last.isNotEmpty) return last;
  }
  return fallback;
}

/// [draft] with the proxy cookie the server's accounts keep on the address
/// being edited, [endpointId]: the cookie of the first of [accountIds] that
/// has one there. Unchanged when adding an address, or once [draft] reaches
/// somewhere else ([keptAddressSessionHeaders]).
ServerConfig withKeptAddressCookie(
  ServerConfig draft, {
  required OpenWebUiRegistry registry,
  required String serverId,
  required String? endpointId,
  required Iterable<String> accountIds,
}) {
  if (endpointId == null) return draft;
  final kept = keptAddressSessionHeaders(
    registry: registry,
    serverId: serverId,
    endpointId: endpointId,
    draft: draft,
    accountIds: accountIds,
  );
  return kept.isEmpty
      ? draft
      : draft.copyWith(customHeaders: {...draft.customHeaders, ...kept});
}

/// The accounts whose kept proxy cookie an address of [serverId] is checked
/// with, first to last: the active one ([activeAccountId], as storage
/// counts it), then the server's accounts.
List<String> addressCheckAccountIds(
  OpenWebUiRegistry registry, {
  required String serverId,
  required String? activeAccountId,
}) => [
  ?activeAccountId,
  for (final account in registry.accountsOn(serverId)) account.id,
];

/// What checking an address found.
sealed class ServerAddressCheck {
  const ServerAddressCheck();
}

/// It answered as an Open WebUI server: [config] is the address to save.
/// [sessionRevision] is the storage's session revision before the check, so
/// a cookie captured after a sign-out revoked them is not kept.
final class ServerAddressAnswered extends ServerAddressCheck {
  const ServerAddressAnswered(this.config, this.sessionRevision);

  final ServerConfig config;
  final int sessionRevision;
}

/// A proxy in front of it wants its own sign-in first, a page of its own.
final class ServerAddressBehindProxy extends ServerAddressCheck {
  const ServerAddressBehindProxy(this.config, this.sessionRevision);

  final ServerConfig config;
  final int sessionRevision;
}

/// It could not be used, for [failure].
final class ServerAddressUnusable extends ServerAddressCheck {
  const ServerAddressUnusable(this.failure);

  final ServerAddressFailure failure;
}

/// Checks [draft], an address of the saved server [serverId] -- the one of
/// [endpointId] being edited, or a new one -- for being an Open WebUI server
/// that answers. An edit that still reaches the address as stored passes its
/// proxy with the cookie the server's accounts keep there.
Future<ServerAddressCheck> checkServerAddressDraft(
  ProviderContainer container, {
  required String serverId,
  required String? endpointId,
  required ServerAddressDraft draft,
}) async {
  ServerAddressUnusable unusable(ServerAddressProblem problem) =>
      ServerAddressUnusable(ServerAddressProblemFailure(problem));
  final storage = container.read(optimizedStorageServiceProvider);
  // Before anything is awaited: a sign-out from here on revokes whatever
  // cookie the check or a proxy sign-in captures.
  final sessionRevision = storage.sessionRevocationRevision;
  final tls = validateServerAddressMutualTls(draft);
  if (tls != null) return unusable(tls);
  var sensitive = <String>[...draft.headers.values];
  ApiService? api;
  try {
    var url = formatServerAddressInput(draft.url);
    if (!hasExplicitHttpScheme(draft.url)) {
      url = await upgradeSchemeLessServerUrl(
        url,
        routing: draft.tailscaleRouting,
      );
    }
    final config = ServerConfig(
      id: const Uuid().v4(),
      name: serverNameFromUrl(url),
      url: url,
      customHeaders: Map.of(draft.headers),
      isActive: true,
      allowSelfSignedCertificates: draft.allowSelfSigned,
      mtlsCertificateChainPem: draft.certificatePem,
      mtlsCertificateLabel: draft.certificateLabel,
      mtlsPrivateKeyPem: draft.privateKeyPem,
      mtlsPrivateKeyLabel: draft.privateKeyLabel,
      mtlsPrivateKeyPassword: draft.normalizedPrivateKeyPassword,
      tailscaleRouting: draft.tailscaleRouting,
    );
    final registry = await storage.getOpenWebUiRegistryStrict();
    final activeId = await storage.getEffectiveActiveServerId();
    final checkConfig = withKeptAddressCookie(
      config,
      registry: registry,
      serverId: serverId,
      endpointId: endpointId,
      accountIds: addressCheckAccountIds(
        registry,
        serverId: serverId,
        activeAccountId: activeId,
      ),
    );
    sensitive = [...sensitive, ...checkConfig.customHeaders.values];
    final check = api = buildAddressCheckApi(container, checkConfig);
    switch (await check.checkHealthWithProxyDetection(
      throwOnConnectionError: true,
    )) {
      case HealthCheckResult.proxyAuthRequired:
        return ServerAddressBehindProxy(config, sessionRevision);
      case HealthCheckResult.unreachable:
        return unusable(ServerAddressProblem.unreachable);
      case HealthCheckResult.notOpenWebUI:
        return unusable(ServerAddressProblem.notOpenWebUi);
      case HealthCheckResult.unhealthy:
        return unusable(ServerAddressProblem.serverUnavailable);
      case HealthCheckResult.healthy:
        break;
    }
    if (await check.verifyAndGetConfig() == null) {
      return unusable(ServerAddressProblem.notOpenWebUi);
    }
    return ServerAddressAnswered(config, sessionRevision);
  } catch (error) {
    DebugLogger.error(
      'server-address-check-failed',
      scope: 'auth/connection',
      data: {'errorType': error.runtimeType.toString()},
    );
    return ServerAddressUnusable(
      classifyServerConnectionError(
        error,
        sensitiveValues: sensitive,
        hasMutualTlsInput: draft.hasMutualTlsInput,
      ),
    );
  } finally {
    api?.dispose();
  }
}

/// What saving a checked address came to.
sealed class ServerAddressSave {
  const ServerAddressSave();
}

/// Saved, and the server's accounts reach it now.
final class ServerAddressSaved extends ServerAddressSave {
  const ServerAddressSaved();
}

/// Not saved, for [problem]; with none, the user chose not to go on.
/// Thrown by [saveVerifiedServerAddress] when, as its write runs, a reply
/// arrives through the address in use that the edit would move: nothing was
/// saved, and the caller asks about the reply again.
final class ServerAddressReplyArriving implements Exception {
  const ServerAddressReplyArriving();
}

final class ServerAddressNotSaved extends ServerAddressSave {
  const ServerAddressNotSaved([this.problem]);

  final ServerAddressProblem? problem;
}

/// Saves [verified] -- an address that answered as an Open WebUI server --
/// as an address of the saved server [serverId]: in place of the one of
/// [endpointId], or as a new one under [addedEndpointId], called [label].
///
/// The address must also know the server's accounts: a token one of them
/// holds has to name the same user through it, else every account here
/// would start sending its session to another server. Sending a session to
/// a host it has not reached before is asked first ([confirmSendingSession]),
/// and so is changing the address in use while a reply arrives through it
/// ([confirmChangingInUse]). An editor left while the address was checked
/// abandons the edit ([stillWanted]): the address stays as it was.
///
/// An edit saves what it changes from [editedFrom], the address as the
/// editor began from it, onto the address as stored when the write runs
/// ([editedAddress]). An edit without one, or of an address removed since,
/// or moved elsewhere while the edit changes how it is reached, is not
/// saved: [ServerAddressProblem.serverMissing].
///
/// A proxy sign-in in [verified] whose window named the account it was for
/// ([sessionAccount]) is kept for that account alone, once its own session
/// proved the address: else the address is not saved
/// ([ServerAddressProblem.needsSignIn]).
Future<ServerAddressSave> saveVerifiedServerAddress(
  ProviderContainer container, {
  required String serverId,
  required String? endpointId,
  required String addedEndpointId,
  required String label,
  required ServerConfig verified,
  required OpenWebUiEndpoint? editedFrom,
  String? sessionAccount,
  required int sessionRevision,
  required Future<bool> Function(Uri address) confirmSendingSession,
  required Future<bool> Function() confirmChangingInUse,
  required bool Function() stillWanted,
  bool Function()? replyArrives,
}) async {
  final storage = container.read(optimizedStorageServiceProvider);
  final registry = await storage.getOpenWebUiRegistryStrict();
  final server = registry.server(serverId);
  if (server == null) {
    return const ServerAddressNotSaved(ServerAddressProblem.serverMissing);
  }

  final trimmedLabel = label.trim();
  final route = OpenWebUiEndpoint(
    id: endpointId ?? addedEndpointId,
    url: verified.url,
    label: trimmedLabel.isEmpty ? null : trimmedLabel,
    customHeaders: {
      for (final entry in verified.customHeaders.entries)
        if (!isCapturedSessionHeader(entry.key)) entry.key: entry.value,
    },
    allowSelfSignedCertificates: verified.allowSelfSignedCertificates,
    mtlsCertificateChainPem: verified.mtlsCertificateChainPem,
    mtlsCertificateLabel: verified.mtlsCertificateLabel,
    mtlsPrivateKeyPem: verified.mtlsPrivateKeyPem,
    mtlsPrivateKeyLabel: verified.mtlsPrivateKeyLabel,
    mtlsPrivateKeyPassword: verified.mtlsPrivateKeyPassword,
    tailscaleRouting: verified.tailscaleRouting,
  );
  // The proxy sign-in this save keeps, for the account it settles on.
  final capturedSession = <String, String>{
    for (final entry in verified.customHeaders.entries)
      if (isCapturedSessionHeader(entry.key)) entry.key: entry.value,
  };

  ServerConfig keptCookie(Iterable<String> accountIds) => withKeptAddressCookie(
    verified,
    registry: registry,
    serverId: serverId,
    endpointId: endpointId,
    accountIds: accountIds,
  );
  final (:found, :activeAccountId) = await checkSavedServerAddress(
    container,
    registry: registry,
    serverId: server.id,
    address: verified.url,
    // A sign-in captured for one account is proved by that account alone:
    // another one's session proving the address says nothing about it.
    onlyAccountId: sessionAccount,
    confirmSendingSession: confirmSendingSession,
    userAt: (accountId, token) async {
      // Each account's token travels with its own proxy cookie only.
      final probe = buildAddressCheckApi(
        container,
        keptCookie([accountId]),
        authToken: token,
      );
      try {
        final user = await probe.getCurrentUser(
          suppressAuthFailureNotification: true,
        );
        return user.id;
      } finally {
        probe.dispose();
      }
    },
  );
  final (result: check, :provedBy) = found;
  switch (check) {
    case OpenWebUiAddressCheck.differentServer:
      return const ServerAddressNotSaved(ServerAddressProblem.differentServer);
    case OpenWebUiAddressCheck.needsSignIn:
      return const ServerAddressNotSaved(ServerAddressProblem.needsSignIn);
    case OpenWebUiAddressCheck.declined:
      // Nothing was sent, as the user chose.
      return const ServerAddressNotSaved();
    case OpenWebUiAddressCheck.sameServer ||
        OpenWebUiAddressCheck.nothingToProtect:
      break;
  }
  if (!stillWanted()) return const ServerAddressNotSaved();

  // A proxy sign-in on this address belongs to the account whose session
  // proved it, which need not be the active one.
  final cookieOwner = addressCookieOwner(
    registry,
    serverId: server.id,
    provedBy: provedBy,
    activeAccountId: activeAccountId,
    capturedFor: sessionAccount,
  );
  if (cookieOwner == null &&
      verified.customHeaders.keys.any(isCapturedSessionHeader)) {
    // Kept for none of them, the address would be saved for the proxy to
    // refuse. Once one of them is signed in to, it is that one's.
    return const ServerAddressNotSaved(ServerAddressProblem.needsSignIn);
  }

  // Saved, an edit of the address in use that changes how it is reached --
  // the address, or the session the account in use sends there (the cookie
  // it keeps for the address) -- moves the clients off it, ending a reply
  // arriving through them; that is asked first. A name (label) alone changes
  // no connection: never asked. Judged against [accounts] and [activeId] as
  // given: read before the address was proved, then as storage holds them
  // when the save writes.
  bool changesInUseConnection(
    List<OpenWebUiEndpoint> stored,
    OpenWebUiEndpoint saving,
    OpenWebUiRegistry accounts,
    String? activeId,
  ) {
    if (endpointId == null) return false;
    final before = stored.where((e) => e.id == endpointId).firstOrNull;
    final changesSession =
        capturedSession.isNotEmpty &&
        cookieOwner != null &&
        cookieOwner == activeId &&
        !_sameHeaders(
          accounts.account(cookieOwner)?.capturedHeaders[endpointId] ??
              const <String, String>{},
          capturedSession,
        );
    return before != null &&
        (!before.sameConnection(saving) || changesSession) &&
        isServerAddressInUse(
          container.read(openWebUiRouteResolverProvider),
          serverId: server.id,
          endpointId: endpointId,
        );
  }

  final bool kept;
  try {
    final saving = endpointId == null
        ? route
        : _savedEdit(
            server.endpoints,
            route,
            editedFrom: editedFrom,
            keepsSession: verified.customHeaders.keys.any(
              isCapturedSessionHeader,
            ),
          );
    // Another saved server reached exactly so: this address is that
    // server's. Refused before anything is asked or stopped for a save that
    // cannot happen, judged on what the write would save onto the addresses
    // as stored now (another window may have saved since the check began);
    // the write checks again, and that check is the one that counts.
    final stored = await storage.getOpenWebUiRegistryStrict();
    final now = stored.server(server.id);
    if (now != null) {
      final next = _routesSaving(
        now.endpoints,
        route,
        adding: endpointId == null,
        editedFrom: editedFrom,
        keepsSession: verified.customHeaders.keys.any(isCapturedSessionHeader),
      );
      final saved = OpenWebUiRegistry(
        servers: [
          for (final other in stored.servers)
            other.id == now.id
                ? OpenWebUiServer(
                    id: now.id,
                    name: now.name,
                    endpoints: next.endpoints,
                  )
                : other,
        ],
        accounts: stored.accounts,
      );
      if (saved.connectionTakenSince(stored) != null) {
        return const ServerAddressNotSaved(
          ServerAddressProblem.differentServer,
        );
      }
    }
    if (changesInUseConnection(
          server.endpoints,
          saving,
          registry,
          activeAccountId,
        ) &&
        !await confirmChangingInUse()) {
      return const ServerAddressNotSaved();
    }
    if (!stillWanted()) return const ServerAddressNotSaved();
    kept = await saveCheckedAddress(
      container,
      serverId: server.id,
      route: route,
      adding: endpointId == null,
      cookieOwner: cookieOwner,
      headers: verified.customHeaders,
      sessionRevision: sessionRevision,
      editedFrom: editedFrom,
      // Asked again inside the write, about the address as stored then: a
      // reply that started since the question is never cut off unasked.
      beforeWrite: replyArrives == null
          ? null
          : (stored, saving, accounts, activeId) {
              if (changesInUseConnection(stored, saving, accounts, activeId) &&
                  replyArrives()) {
                throw const ServerAddressReplyArriving();
              }
            },
    );
  } on _AddressGone {
    return const ServerAddressNotSaved(ServerAddressProblem.serverMissing);
  } on ServerConnectionTaken {
    // Another saved server is reached exactly so: the address is that
    // server's, and saved here too it would make the two one.
    return const ServerAddressNotSaved(ServerAddressProblem.differentServer);
  }
  // Not saved: the proxy sign-in that lets requests through was revoked;
  // signing in through the proxy again captures a new one.
  return kept
      ? const ServerAddressSaved()
      : const ServerAddressNotSaved(ServerAddressProblem.proxySessionRevoked);
}
