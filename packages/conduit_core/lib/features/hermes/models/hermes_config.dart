import 'dart:collection';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/network/network_address.dart';
import 'package:conduit_core/utils/loopback_host.dart';

/// Sentinel for [HermesConfig.copyWith] to distinguish "omitted" from an
/// explicit `null` (which clears a secret).
const Object _unset = Object();

enum HermesBackendMode { responsesApi, desktopGateway }

enum HermesDesktopAuthKind { legacyToken, nativePkce, dashboardCookie }

/// What keeps a connection's access headers from being saved
/// ([HermesConfig.accessHeadersProblem]).
enum HermesAccessHeaderIssue {
  /// More than [HermesConfig.maxAccessHeaders].
  tooMany,

  /// A name that is not an HTTP token, or has spaces around it.
  invalidName,

  /// Two headers with one name (compared without case).
  duplicate,

  /// A name the connection sets itself ([HermesConfig.reservedAccessHeaderNames]).
  reserved,

  /// A name over 64 characters or a value over 1024.
  tooLong,

  /// A value with characters a header cannot carry.
  invalidValue,
}

enum HermesDesktopTurnState {
  idle,
  running,
  synchronizing,
  reconnecting,
  unsupportedGateway,
}

final class HermesSessionBinding {
  const HermesSessionBinding({required this.storedId, required this.runtimeId});

  final String storedId;
  final String runtimeId;
}

final class HermesDesktopTokenSet {
  const HermesDesktopTokenSet({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
  });

  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;

  bool get needsRefresh => expiresWithin(const Duration(seconds: 60));

  /// Whether the access token has expired, or will within [margin].
  bool expiresWithin(Duration margin) =>
      !expiresAt.isAfter(clock.now().add(margin));

  Map<String, dynamic> toJson() => {
    'access_token': accessToken,
    'refresh_token': refreshToken,
    'expires_at': expiresAt.toUtc().toIso8601String(),
  };

  static HermesDesktopTokenSet? fromJson(Object? value) {
    if (value is! Map) return null;
    final accessToken = value['access_token'];
    final refreshToken = value['refresh_token'];
    final expiresAt = DateTime.tryParse(value['expires_at']?.toString() ?? '');
    if (accessToken is! String ||
        accessToken.isEmpty ||
        refreshToken is! String ||
        refreshToken.isEmpty ||
        expiresAt == null) {
      return null;
    }
    return HermesDesktopTokenSet(
      accessToken: accessToken,
      refreshToken: refreshToken,
      expiresAt: expiresAt,
    );
  }
}

/// Origin-bound Desktop Gateway credentials. The complete document is stored
/// only in secure storage.
final class HermesDesktopCredentials {
  HermesDesktopCredentials({
    this.legacyToken,
    this.nativeTokens,
    Map<String, String> accessHeaders = const {},
  }) : accessHeaders = UnmodifiableMapView(Map.of(accessHeaders));

  final String? legacyToken;
  final HermesDesktopTokenSet? nativeTokens;
  final Map<String, String> accessHeaders;

  bool get isEmpty =>
      (legacyToken == null || legacyToken!.isEmpty) &&
      nativeTokens == null &&
      accessHeaders.isEmpty;

  Map<String, dynamic> toJson() => {
    'version': 1,
    if (legacyToken != null) 'legacy_token': legacyToken,
    if (nativeTokens != null) 'native_tokens': nativeTokens!.toJson(),
    'access_headers': accessHeaders,
  };

  static HermesDesktopCredentials fromJson(Object? value) {
    if (value is! Map) return HermesDesktopCredentials();
    final headers = <String, String>{};
    final rawHeaders = value['access_headers'];
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        if (entry.key is String && entry.value is String) {
          headers[entry.key as String] = entry.value as String;
        }
      }
    }
    return HermesDesktopCredentials(
      legacyToken: value['legacy_token'] is String
          ? value['legacy_token'] as String
          : null,
      nativeTokens: HermesDesktopTokenSet.fromJson(value['native_tokens']),
      accessHeaders: headers,
    );
  }
}

/// Immutable configuration for the optional direct Hermes Agent backend.
///
/// Describes the active saved connection. Non-secret fields persist in shared
/// preferences ([enabled] globally, the rest in that connection's profile);
/// [apiKey] and [sessionKey] are secrets held in `SecureCredentialStorage` and
/// merged in by the config notifier.
class HermesConfig {
  const HermesConfig({
    this.enabled = false,
    this.connectionId,
    this.name,
    this.baseUrl = '',
    this.mode = HermesBackendMode.responsesApi,
    this.desktopAuthKind = HermesDesktopAuthKind.legacyToken,
    this.desktopProfile = 'default',
    this.allowSelfSignedCertificates = false,
    this.tailscaleRouting = ServerTailscaleRouting.auto,
    this.plainHttpConsentOrigin,
    this.apiKey,
    this.sessionKey,
    this.desktopCredentials,
  });

  /// Whether the Hermes agent is toggled on and should surface in the picker.
  final bool enabled;

  /// Id of the saved connection this config describes; null when no saved
  /// connection is active, or for a draft that has not been saved yet.
  final String? connectionId;

  /// Display name of that saved connection.
  final String? name;

  /// Base URL of the Hermes API server, e.g. `http://192.168.1.10:8642/v1`.
  final String baseUrl;

  /// Existing configurations intentionally default to Responses API.
  final HermesBackendMode mode;

  final HermesDesktopAuthKind desktopAuthKind;

  /// Profile selected for Desktop Gateway REST and RPC operations.
  final String desktopProfile;

  /// Trusts an unverified TLS certificate for this server, matching the
  /// equivalent Open WebUI and direct-connection setting.
  final bool allowSelfSignedCertificates;

  /// Per-server routing override for Conduit's inbuilt Tailscale.
  final ServerTailscaleRouting tailscaleRouting;

  /// The origin the user agreed to send this connection's credentials to
  /// without encryption ([plainHttpOrigin]). It holds only while [baseUrl]
  /// keeps that origin: another host or port asks again.
  final String? plainHttpConsentOrigin;

  /// Bearer token (`API_SERVER_KEY`) for the Hermes server.
  final String? apiKey;

  /// Long-term memory scope key (`X-Hermes-Session-Key`), per user.
  final String? sessionKey;

  final HermesDesktopCredentials? desktopCredentials;

  Map<String, String> get accessHeaders =>
      desktopCredentials?.accessHeaders ?? const {};

  Iterable<String> get sensitiveValues => <String>[
    if (apiKey?.isNotEmpty == true) apiKey!,
    if (sessionKey?.isNotEmpty == true) sessionKey!,
    if (desktopCredentials?.legacyToken?.isNotEmpty == true)
      desktopCredentials!.legacyToken!,
    if (desktopCredentials?.nativeTokens?.accessToken.isNotEmpty == true)
      desktopCredentials!.nativeTokens!.accessToken,
    if (desktopCredentials?.nativeTokens?.refreshToken.isNotEmpty == true)
      desktopCredentials!.nativeTokens!.refreshToken,
    ...accessHeaders.values.where((value) => value.isNotEmpty),
  ];

  /// [value], typed or saved, as a connection's [baseUrl].
  static String normalizeBaseUrl(String value) => networkAddress(value.trim());

  /// Canonical origin used to bind secrets to their intended server.
  static String? connectionOrigin(String value) {
    final uri = Uri.tryParse(normalizeBaseUrl(value));
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}:$port';
  }

  /// The origin of [value] when credentials sent to it travel unencrypted:
  /// a plain `http` URL to a host that is not this device. Null for `https`,
  /// for this device (`localhost`, `127.x.x.x`, `::1`) and for an invalid URL.
  static String? plainHttpOrigin(String value) {
    final origin = connectionOrigin(value);
    final uri = Uri.tryParse(value.trim());
    if (origin == null ||
        uri == null ||
        uri.scheme.toLowerCase() != 'http' ||
        isLoopbackHost(uri.host)) {
      return null;
    }
    return origin;
  }

  /// Whether this connection may send its credentials: they are encrypted,
  /// stay on this device, or the user agreed for this origin.
  bool get mayUsePlainHttp {
    final origin = plainHttpOrigin(baseUrl);
    return origin == null || origin == plainHttpConsentOrigin;
  }

  /// Canonical request root used to detect endpoint changes.
  static String? connectionEndpoint(String value) {
    var normalized = value.trim();
    while (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    if (normalized.endsWith('/v1')) {
      normalized = normalized.substring(0, normalized.length - '/v1'.length);
    }

    final uri = Uri.tryParse(normalized);
    final origin = connectionOrigin(normalized);
    if (uri == null || origin == null) return null;
    return '$origin${uri.path}'
        '${uri.hasQuery ? '?${uri.query}' : ''}'
        '${uri.hasFragment ? '#${uri.fragment}' : ''}';
  }

  /// Whether there is enough config to actually talk to a Hermes server.
  bool get isUsable {
    if (!enabled || connectionOrigin(baseUrl) == null) return false;
    return (mode == HermesBackendMode.desktopGateway &&
            isValidDesktopProfile(desktopProfile)) ||
        (apiKey?.trim().isNotEmpty ?? false);
  }

  /// A desktop gateway that signs in natively and has not signed in yet:
  /// [isUsable] counts it set up, but it has nothing to authenticate its
  /// requests by.
  bool get awaitsSignIn =>
      mode == HermesBackendMode.desktopGateway &&
      desktopAuthKind == HermesDesktopAuthKind.nativePkce &&
      desktopCredentials?.nativeTokens == null;

  static bool isValidDesktopProfile(String value) =>
      RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(value);

  static const int maxAccessHeaders = 10;
  static const Set<String> reservedAccessHeaderNames = {
    'authorization',
    'cookie',
    'host',
    'origin',
    'content-length',
    'connection',
    'upgrade',
    'sec-websocket-key',
    'sec-websocket-version',
    'sec-websocket-protocol',
    'sec-websocket-extensions',
    'x-hermes-session-token',
  };

  static String? validateAccessHeaders(Map<String, String> headers) {
    final problem = accessHeadersProblem(headers);
    return switch (problem?.issue) {
      null => null,
      HermesAccessHeaderIssue.tooMany => 'At most 10 headers are allowed.',
      HermesAccessHeaderIssue.invalidName => 'A header name is invalid.',
      HermesAccessHeaderIssue.duplicate => 'Header names must be unique.',
      HermesAccessHeaderIssue.reserved => '${problem!.name} is reserved.',
      HermesAccessHeaderIssue.tooLong => 'A header is too long.',
      HermesAccessHeaderIssue.invalidValue => 'A header value is invalid.',
    };
  }

  /// The first thing wrong with [headers] as a connection's access headers,
  /// and the header it is about (null for [HermesAccessHeaderIssue.tooMany]),
  /// or null when they can be saved. [validateAccessHeaders] words it.
  static ({HermesAccessHeaderIssue issue, String? name})? accessHeadersProblem(
    Map<String, String> headers,
  ) {
    if (headers.length > maxAccessHeaders) {
      return (issue: HermesAccessHeaderIssue.tooMany, name: null);
    }
    final seen = <String>{};
    for (final entry in headers.entries) {
      final name = entry.key.trim();
      ({HermesAccessHeaderIssue issue, String? name}) problem(
        HermesAccessHeaderIssue issue,
      ) => (issue: issue, name: entry.key);
      if (name != entry.key) {
        return problem(HermesAccessHeaderIssue.invalidName);
      }
      final lower = name.toLowerCase();
      if (!RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$").hasMatch(name)) {
        return problem(HermesAccessHeaderIssue.invalidName);
      }
      if (!seen.add(lower)) return problem(HermesAccessHeaderIssue.duplicate);
      if (reservedAccessHeaderNames.contains(lower) ||
          lower.startsWith('sec-websocket-')) {
        return problem(HermesAccessHeaderIssue.reserved);
      }
      if (name.length > 64 || entry.value.length > 1024) {
        return problem(HermesAccessHeaderIssue.tooLong);
      }
      for (final codeUnit in entry.value.codeUnits) {
        if (codeUnit != 0x09 && (codeUnit < 0x20 || codeUnit >= 0x7f)) {
          return problem(HermesAccessHeaderIssue.invalidValue);
        }
      }
    }
    return null;
  }

  HermesConfig copyWith({
    bool? enabled,
    Object? connectionId = _unset,
    Object? name = _unset,
    String? baseUrl,
    HermesBackendMode? mode,
    HermesDesktopAuthKind? desktopAuthKind,
    String? desktopProfile,
    bool? allowSelfSignedCertificates,
    ServerTailscaleRouting? tailscaleRouting,
    Object? plainHttpConsentOrigin = _unset,
    // Sentinel-typed so secrets can be explicitly cleared: passing `null`
    // clears, while omitting keeps the current value.
    Object? apiKey = _unset,
    Object? sessionKey = _unset,
    Object? desktopCredentials = _unset,
  }) {
    return HermesConfig(
      enabled: enabled ?? this.enabled,
      connectionId: identical(connectionId, _unset)
          ? this.connectionId
          : connectionId as String?,
      name: identical(name, _unset) ? this.name : name as String?,
      baseUrl: baseUrl ?? this.baseUrl,
      mode: mode ?? this.mode,
      desktopAuthKind: desktopAuthKind ?? this.desktopAuthKind,
      desktopProfile: desktopProfile ?? this.desktopProfile,
      allowSelfSignedCertificates:
          allowSelfSignedCertificates ?? this.allowSelfSignedCertificates,
      tailscaleRouting: tailscaleRouting ?? this.tailscaleRouting,
      plainHttpConsentOrigin: identical(plainHttpConsentOrigin, _unset)
          ? this.plainHttpConsentOrigin
          : plainHttpConsentOrigin as String?,
      apiKey: identical(apiKey, _unset) ? this.apiKey : apiKey as String?,
      sessionKey: identical(sessionKey, _unset)
          ? this.sessionKey
          : sessionKey as String?,
      desktopCredentials: identical(desktopCredentials, _unset)
          ? this.desktopCredentials
          : desktopCredentials as HermesDesktopCredentials?,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is HermesConfig &&
      other.enabled == enabled &&
      other.connectionId == connectionId &&
      other.name == name &&
      other.baseUrl == baseUrl &&
      other.mode == mode &&
      other.desktopAuthKind == desktopAuthKind &&
      other.desktopProfile == desktopProfile &&
      other.allowSelfSignedCertificates == allowSelfSignedCertificates &&
      other.tailscaleRouting == tailscaleRouting &&
      other.plainHttpConsentOrigin == plainHttpConsentOrigin &&
      other.apiKey == apiKey &&
      other.sessionKey == sessionKey &&
      other.desktopCredentials?.legacyToken ==
          desktopCredentials?.legacyToken &&
      other.desktopCredentials?.nativeTokens?.accessToken ==
          desktopCredentials?.nativeTokens?.accessToken &&
      other.desktopCredentials?.nativeTokens?.refreshToken ==
          desktopCredentials?.nativeTokens?.refreshToken &&
      other.desktopCredentials?.nativeTokens?.expiresAt ==
          desktopCredentials?.nativeTokens?.expiresAt &&
      _mapsEqual(
        other.desktopCredentials?.accessHeaders ?? const {},
        desktopCredentials?.accessHeaders ?? const {},
      );

  @override
  int get hashCode {
    final headers =
        (desktopCredentials?.accessHeaders.entries ?? const Iterable.empty())
            .toList()
          ..sort((left, right) => left.key.compareTo(right.key));
    return Object.hash(
      enabled,
      connectionId,
      name,
      baseUrl,
      mode,
      desktopAuthKind,
      desktopProfile,
      allowSelfSignedCertificates,
      tailscaleRouting,
      plainHttpConsentOrigin,
      apiKey,
      sessionKey,
      desktopCredentials?.legacyToken,
      desktopCredentials?.nativeTokens?.accessToken,
      desktopCredentials?.nativeTokens?.refreshToken,
      desktopCredentials?.nativeTokens?.expiresAt,
      Object.hashAll(
        headers.map((entry) => Object.hash(entry.key, entry.value)),
      ),
    );
  }
}

/// A connection whose credentials would travel unencrypted was saved
/// without the user's consent for its origin
/// ([HermesConfig.plainHttpConsentOrigin]).
final class HermesPlainHttpConsentRequired implements Exception {
  const HermesPlainHttpConsentRequired();

  @override
  String toString() =>
      'HermesPlainHttpConsentRequired: sending credentials over plain HTTP '
      'needs consent for this server.';
}

bool _mapsEqual(Map<String, String> left, Map<String, String> right) {
  if (left.length != right.length) return false;
  for (final entry in left.entries) {
    if (right[entry.key] != entry.value) return false;
  }
  return true;
}

/// What tells one Hermes connection from another: its saved id, mode,
/// address and profile. A client built again for the same connection (a
/// certificate or credential setting changed) has the same identity; two
/// gateways never do, since their address or saved id differs.
String hermesConnectionIdentity(HermesConfig config) => jsonEncode([
  config.connectionId,
  config.mode.name,
  config.baseUrl,
  config.desktopProfile,
]);
