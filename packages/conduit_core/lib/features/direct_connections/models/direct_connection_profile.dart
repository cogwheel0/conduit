import 'dart:collection';
import 'dart:convert';

import 'package:uuid/uuid.dart';

import 'package:conduit_core/features/direct_connections/models/direct_custom_header.dart';
import 'package:conduit_core/features/direct_connections/models/ollama_keep_alive.dart';
import 'package:conduit_core/features/direct_connections/models/ollama_thinking.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/network/network_address.dart';
import 'package:conduit_core/utils/loopback_host.dart';

enum DirectCredentialIssue {
  httpsRequired('TLS client credentials require an HTTPS URL.'),
  invalidHeader('A custom header is invalid.'),
  reservedHeader(
    'Authorization, Host, and Content-Length cannot be custom headers.',
  ),
  apiKeyConflict('Remove the duplicate api-key custom header.'),
  invalidLineBreak('A credential contains an invalid line break.');

  const DirectCredentialIssue(this.message);
  final String message;
}

/// Profiles may store the files separately. Only a pair enables client TLS.
enum DirectClientCertificate { none, incomplete, ready }

/// Built-in adapter key for OpenAI-compatible APIs.
const String kOpenAiCompatibleAdapterKey = 'openai-compatible';

/// Built-in adapter key for Ollama's native HTTP API.
const String kOllamaAdapterKey = 'ollama';

/// App-owned adapter for Apple's Foundation Models framework.
const String kApplePccAdapterKey = 'apple-pcc';
const String kAppleOnDeviceProfileId = 'apple-on-device';
const String kAppleOnDeviceBaseUrl = 'foundation-models://on-device';
const String kAppleOnDeviceRemoteModelId = 'system-language-model';
const String kApplePccProfileId = 'apple-pcc';
const String kApplePccBaseUrl = 'pcc://apple';
const String kApplePccRemoteModelId = 'private-cloud-compute';

/// Images Apple's Foundation Models bridge accepts in one request.
const int kApplePccMaxImages = 4;

/// Reasoning levels Apple's Private Cloud Compute model accepts, in the
/// order the picker lists them.
const List<String> kApplePccReasoningEfforts = <String>[
  'automatic',
  'light',
  'moderate',
  'deep',
];

/// Canonical first-party OpenRouter API root.
const String kOpenRouterApiBaseUrl = 'https://openrouter.ai/api/v1';

/// OpenAI-family completion protocol selected for one connection profile.
///
/// This remains profile data rather than a separate adapter key so OpenAI,
/// Azure OpenAI, LM Studio, vLLM, LocalAI, OpenRouter, and similar providers
/// can share the same adapter implementation while choosing the API shape
/// their endpoint supports.
enum DirectOpenAiApiMode {
  chatCompletions('chat-completions'),
  responses('responses');

  const DirectOpenAiApiMode(this.storageValue);

  final String storageValue;

  static DirectOpenAiApiMode fromStorage(Object? value) {
    if (value == null) return chatCompletions;
    final mode = values
        .where((candidate) => candidate.storageValue == value)
        .firstOrNull;
    if (mode == null) {
      throw const FormatException('Unsupported OpenAI completion API mode.');
    }
    return mode;
  }
}

/// Header convention used when a profile has an API key.
enum DirectApiKeyAuthMode {
  bearer('bearer'),
  apiKeyHeader('api-key-header');

  const DirectApiKeyAuthMode(this.storageValue);

  final String storageValue;

  static DirectApiKeyAuthMode fromStorage(Object? value) {
    if (value == null) return bearer;
    final mode = values
        .where((candidate) => candidate.storageValue == value)
        .firstOrNull;
    if (mode == null) {
      throw const FormatException('Unsupported direct API-key auth mode.');
    }
    return mode;
  }
}

/// A direct backend connection, including its credentials.
///
/// The complete object is persisted only in secure storage. Do not copy this
/// object, its JSON, or its [apiKey]/[customHeaders] into logs, preferences, or
/// model metadata.
final class DirectConnectionProfile {
  DirectConnectionProfile({
    this.schemaVersion = currentSchemaVersion,
    required this.id,
    required this.name,
    required this.adapterKey,
    required this.baseUrl,
    this.endpointRevision,
    this.openAiApiMode = DirectOpenAiApiMode.chatCompletions,
    this.apiKeyAuthMode = DirectApiKeyAuthMode.bearer,
    String? apiVersion,
    String? modelIdPrefix,
    List<String> tags = const [],
    this.enabled = true,
    this.apiKey,
    Map<String, String> customHeaders = const {},
    List<String> manualModelIds = const [],
    Map<String, String> ollamaKeepAliveByModel = const {},
    Map<String, String> ollamaThinkingByModel = const {},
    this.allowSelfSignedCertificates = false,
    this.mtlsCertificateChainPem,
    this.mtlsCertificateLabel,
    this.mtlsPrivateKeyPem,
    this.mtlsPrivateKeyLabel,
    this.mtlsPrivateKeyPassword,
    this.tailscaleRouting = ServerTailscaleRouting.auto,
  }) : apiVersion = _trimmedOrNull(apiVersion),
       modelIdPrefix = _trimmedOrNull(modelIdPrefix),
       customHeaders = UnmodifiableMapView(Map.of(customHeaders)),
       tags = List.unmodifiable(_deduplicateNonEmpty(tags)),
       manualModelIds = List.unmodifiable(_deduplicateNonEmpty(manualModelIds)),
       ollamaKeepAliveByModel = UnmodifiableMapView(
         normalizeOllamaKeepAliveByModel(ollamaKeepAliveByModel),
       ),
       ollamaThinkingByModel = UnmodifiableMapView(
         normalizeOllamaThinkingByModel(ollamaThinkingByModel),
       );

  factory DirectConnectionProfile.applePrivateCloudCompute() =>
      DirectConnectionProfile(
        id: kApplePccProfileId,
        name: 'Apple Private Cloud Compute',
        adapterKey: kApplePccAdapterKey,
        baseUrl: kApplePccBaseUrl,
      );

  factory DirectConnectionProfile.appleOnDevice() => DirectConnectionProfile(
    id: kAppleOnDeviceProfileId,
    name: 'Apple On-Device',
    adapterKey: kApplePccAdapterKey,
    baseUrl: kAppleOnDeviceBaseUrl,
  );

  static const int currentSchemaVersion = 1;

  final int schemaVersion;
  final String id;
  final String name;

  /// String registry key, intentionally not an enum so plugins can add
  /// adapters without changing the persisted schema.
  final String adapterKey;
  final String baseUrl;

  /// Rotates with an endpoint edit in the same secure write. Returning to a
  /// previous URL must not reactivate its retired tool preferences.
  final String? endpointRevision;
  final DirectOpenAiApiMode openAiApiMode;
  final DirectApiKeyAuthMode apiKeyAuthMode;

  /// Optional `api-version` query value, primarily for Azure OpenAI endpoints.
  final String? apiVersion;

  /// Optional display namespace for models from this profile.
  final String? modelIdPrefix;
  final List<String> tags;
  final bool enabled;
  final String? apiKey;
  final Map<String, String> customHeaders;

  /// Explicit model ids for servers that do not implement model discovery.
  /// When non-empty, discovery must not make a network request.
  final List<String> manualModelIds;

  /// Per-model native Ollama `keep_alive` overrides.
  ///
  /// Missing entries intentionally defer to the Ollama server default.
  final Map<String, String> ollamaKeepAliveByModel;
  final Map<String, String> ollamaThinkingByModel;

  String? ollamaKeepAliveFor(String modelId) =>
      ollamaKeepAliveByModel[modelId.trim()];

  OllamaThinkingSetting? ollamaThinkingFor(String modelId) {
    final value = ollamaThinkingByModel[modelId.trim()];
    return value == null ? null : OllamaThinkingSetting.fromStorage(value);
  }

  bool get isOllamaCloud =>
      adapterKey == kOllamaAdapterKey && isOllamaCloudApiBaseUrl(baseUrl);

  bool get supportsOllamaCloudWebSearch => isOllamaCloud;

  /// OpenRouter intentionally shares the OpenAI-compatible adapter. Provider
  /// identity is bound to the exact HTTPS API root before Conduit enables
  /// OpenRouter-owned tools or sends OpenRouter-specific request fields.
  bool get isOpenRouter =>
      adapterKey == kOpenAiCompatibleAdapterKey &&
      isOpenRouterApiBaseUrl(baseUrl);

  /// The OpenAI platform itself (`api.openai.com` or a regional
  /// `*.api.openai.com` host), as opposed to a compatible server.
  bool get isOpenAiPlatform =>
      adapterKey == kOpenAiCompatibleAdapterKey &&
      isOpenAiPlatformBaseUrl(baseUrl);

  bool get supportsOpenRouterWebSearch =>
      isOpenRouter && openAiApiMode == DirectOpenAiApiMode.chatCompletions;
  bool get supportsOpenRouterImageGeneration => isOpenRouter;
  bool get supportsOpenRouterPdfInputs =>
      isOpenRouter && openAiApiMode == DirectOpenAiApiMode.chatCompletions;

  /// Ollama Cloud executes models remotely and does not expose the local
  /// `/api/ps` RAM/VRAM lifecycle used by self-hosted Ollama servers.
  bool get supportsOllamaModelLifecycle =>
      adapterKey == kOllamaAdapterKey && !isOllamaCloudApiBaseUrl(baseUrl);

  bool get isApplePrivateCloudCompute =>
      id == kApplePccProfileId &&
      adapterKey == kApplePccAdapterKey &&
      baseUrl == kApplePccBaseUrl;

  bool get isAppleOnDevice =>
      id == kAppleOnDeviceProfileId &&
      adapterKey == kApplePccAdapterKey &&
      baseUrl == kAppleOnDeviceBaseUrl;

  final bool allowSelfSignedCertificates;
  final String? mtlsCertificateChainPem;
  final String? mtlsCertificateLabel;
  final String? mtlsPrivateKeyPem;
  final String? mtlsPrivateKeyLabel;
  final String? mtlsPrivateKeyPassword;
  final ServerTailscaleRouting tailscaleRouting;

  bool get isUsable => enabled && validateOrNull() == null;

  DirectClientCertificate get clientCertificate {
    final certificate = mtlsCertificateChainPem?.trim().isNotEmpty ?? false;
    final key = mtlsPrivateKeyPem?.trim().isNotEmpty ?? false;
    if (certificate && key) return DirectClientCertificate.ready;
    if (certificate ||
        key ||
        (mtlsPrivateKeyPassword?.trim().isNotEmpty ?? false)) {
      return DirectClientCertificate.incomplete;
    }
    return DirectClientCertificate.none;
  }

  bool get hasMutualTlsCredentials =>
      clientCertificate == DirectClientCertificate.ready;

  bool get suppliesApiKeyHeader =>
      apiKeyAuthMode == DirectApiKeyAuthMode.apiKeyHeader &&
      (apiKey ?? '').trim().isNotEmpty;

  /// Canonical scheme/host/port used to bind credentials to an origin.
  String? get origin => originOf(baseUrl);

  /// The origin that gets this profile's key or headers unencrypted: plain
  /// HTTP on another device.
  String? get plainHttpOrigin {
    final uri = Uri.tryParse(baseUrl);
    // A key of spaces alone is not sent.
    return ((apiKey ?? '').trim().isNotEmpty || customHeaders.isNotEmpty) &&
            uri?.scheme == 'http' &&
            !isLoopbackHost(uri!.host)
        ? origin
        : null;
  }

  /// Validates persisted/user-entered fields without exposing their values.
  void validate() {
    final error = validateOrNull();
    if (error != null) throw FormatException(error);
  }

  String? validateOrNull() {
    if (schemaVersion != currentSchemaVersion) {
      return 'Unsupported direct connection profile version.';
    }
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      return 'Profile id must contain only letters, numbers, underscores, or dashes.';
    }
    if (name.trim().isEmpty) return 'Profile name is required.';
    if (adapterKey.trim().isEmpty || adapterKey.contains(RegExp(r'\s'))) {
      return 'Adapter key is invalid.';
    }
    if (adapterKey == kApplePccAdapterKey) {
      if ((!isApplePrivateCloudCompute && !isAppleOnDevice) ||
          (apiKey ?? '').isNotEmpty ||
          customHeaders.isNotEmpty ||
          manualModelIds.isNotEmpty ||
          allowSelfSignedCertificates ||
          _hasTlsCredentialMaterial) {
        return 'Apple Foundation Models are app-managed connections.';
      }
      return null;
    }
    if (originOf(baseUrl) == null) return 'Use a valid http(s) URL.';
    final normalizedApiVersion = apiVersion?.trim();
    if (normalizedApiVersion != null &&
        normalizedApiVersion.isNotEmpty &&
        !RegExp(r'^[A-Za-z0-9._-]{1,128}$').hasMatch(normalizedApiVersion)) {
      return 'API version contains unsupported characters.';
    }
    final normalizedPrefix = modelIdPrefix?.trim();
    if (normalizedPrefix != null &&
        normalizedPrefix.isNotEmpty &&
        !RegExp(r'^[A-Za-z0-9_.-]{1,64}$').hasMatch(normalizedPrefix)) {
      return 'Model prefix must contain only letters, numbers, periods, underscores, or dashes.';
    }
    if (tags.any(
      (tag) =>
          tag.length > 64 || _containsLineBreak(tag) || tag.contains('\u0000'),
    )) {
      return 'A model tag is invalid.';
    }

    return credentialIssue?.message;
  }

  bool get _hasTlsCredentialMaterial =>
      clientCertificate != DirectClientCertificate.none;

  DirectCredentialIssue? get credentialIssue {
    if (Uri.tryParse(baseUrl.trim())?.scheme == 'http' &&
        _hasTlsCredentialMaterial) {
      return DirectCredentialIssue.httpsRequired;
    }
    for (final entry in customHeaders.entries) {
      final error = validateDirectCustomHeader(
        const [],
        name: entry.key,
        value: entry.value,
      );
      if (error?.issue == DirectHeaderValidationIssue.reservedName) {
        return DirectCredentialIssue.reservedHeader;
      }
      if (error != null) return DirectCredentialIssue.invalidHeader;
    }
    if (suppliesApiKeyHeader &&
        customHeaders.keys.any(
          (name) => directHeaderConflictsWithAuth(name, apiKeyHeader: true),
        )) {
      return DirectCredentialIssue.apiKeyConflict;
    }
    if (_containsLineBreak(apiKey ?? '') ||
        _containsLineBreak(mtlsPrivateKeyPassword ?? '')) {
      return DirectCredentialIssue.invalidLineBreak;
    }
    return null;
  }

  /// Retains bearer/custom-header edits but clears TLS trust and client-key
  /// material, which must never be inferred from bearer/header confirmation.
  DirectConnectionProfile withoutTlsSettings() => DirectConnectionProfile(
    schemaVersion: schemaVersion,
    id: id,
    name: name,
    adapterKey: adapterKey,
    baseUrl: baseUrl,
    endpointRevision: endpointRevision,
    openAiApiMode: openAiApiMode,
    apiKeyAuthMode: apiKeyAuthMode,
    apiVersion: apiVersion,
    modelIdPrefix: modelIdPrefix,
    tags: tags,
    enabled: enabled,
    apiKey: apiKey,
    customHeaders: customHeaders,
    manualModelIds: manualModelIds,
    ollamaKeepAliveByModel: ollamaKeepAliveByModel,
    ollamaThinkingByModel: ollamaThinkingByModel,
    tailscaleRouting: tailscaleRouting,
  );

  /// Applies an edit while preventing credentials from silently moving to a
  /// different origin. Callers may set [secretsConfirmedForNewOrigin] (the key
  /// and the headers) and [certificateConfirmedForNewOrigin] only after
  /// the user has explicitly supplied/confirmed the replacement values, and
  /// [next] then holds no saved one beside them.
  static DirectConnectionProfile secureUpdate({
    required DirectConnectionProfile previous,
    required DirectConnectionProfile next,
    bool secretsConfirmedForNewOrigin = false,
    bool certificateConfirmedForNewOrigin = false,
  }) {
    final changed = previous.baseUrl != next.baseUrl ||
        previous.adapterKey != next.adapterKey;
    next = next.copyWith(
      endpointRevision: changed ? const Uuid().v4() : previous.endpointRevision,
    );
    if (sameNetworkOrigin(previous.origin, next.origin)) {
      return next;
    }
    final kept = secretsConfirmedForNewOrigin
        ? next
        : next.copyWith(apiKey: null, customHeaders: const {});
    return certificateConfirmedForNewOrigin
        ? kept.copyWith(allowSelfSignedCertificates: false)
        : kept.withoutTlsSettings();
  }

  DirectConnectionProfile copyWith({
    String? name,
    String? adapterKey,
    String? baseUrl,
    Object? endpointRevision = _keep,
    DirectOpenAiApiMode? openAiApiMode,
    DirectApiKeyAuthMode? apiKeyAuthMode,
    Object? apiVersion = _keep,
    Object? modelIdPrefix = _keep,
    List<String>? tags,
    bool? enabled,
    Object? apiKey = _keep,
    Map<String, String>? customHeaders,
    List<String>? manualModelIds,
    Map<String, String>? ollamaKeepAliveByModel,
    Map<String, String>? ollamaThinkingByModel,
    bool? allowSelfSignedCertificates,
    Object? mtlsCertificateChainPem = _keep,
    Object? mtlsCertificateLabel = _keep,
    Object? mtlsPrivateKeyPem = _keep,
    Object? mtlsPrivateKeyLabel = _keep,
    Object? mtlsPrivateKeyPassword = _keep,
    ServerTailscaleRouting? tailscaleRouting,
  }) => DirectConnectionProfile(
    schemaVersion: schemaVersion,
    id: id,
    name: name ?? this.name,
    adapterKey: adapterKey ?? this.adapterKey,
    baseUrl: baseUrl ?? this.baseUrl,
    endpointRevision: identical(endpointRevision, _keep)
        ? this.endpointRevision
        : endpointRevision as String?,
    openAiApiMode: openAiApiMode ?? this.openAiApiMode,
    apiKeyAuthMode: apiKeyAuthMode ?? this.apiKeyAuthMode,
    apiVersion: identical(apiVersion, _keep)
        ? this.apiVersion
        : apiVersion as String?,
    modelIdPrefix: identical(modelIdPrefix, _keep)
        ? this.modelIdPrefix
        : modelIdPrefix as String?,
    tags: tags ?? this.tags,
    enabled: enabled ?? this.enabled,
    apiKey: identical(apiKey, _keep) ? this.apiKey : apiKey as String?,
    customHeaders: customHeaders ?? this.customHeaders,
    manualModelIds: manualModelIds ?? this.manualModelIds,
    ollamaKeepAliveByModel:
        ollamaKeepAliveByModel ?? this.ollamaKeepAliveByModel,
    ollamaThinkingByModel: ollamaThinkingByModel ?? this.ollamaThinkingByModel,
    allowSelfSignedCertificates:
        allowSelfSignedCertificates ?? this.allowSelfSignedCertificates,
    mtlsCertificateChainPem: identical(mtlsCertificateChainPem, _keep)
        ? this.mtlsCertificateChainPem
        : mtlsCertificateChainPem as String?,
    mtlsCertificateLabel: identical(mtlsCertificateLabel, _keep)
        ? this.mtlsCertificateLabel
        : mtlsCertificateLabel as String?,
    mtlsPrivateKeyPem: identical(mtlsPrivateKeyPem, _keep)
        ? this.mtlsPrivateKeyPem
        : mtlsPrivateKeyPem as String?,
    mtlsPrivateKeyLabel: identical(mtlsPrivateKeyLabel, _keep)
        ? this.mtlsPrivateKeyLabel
        : mtlsPrivateKeyLabel as String?,
    mtlsPrivateKeyPassword: identical(mtlsPrivateKeyPassword, _keep)
        ? this.mtlsPrivateKeyPassword
        : mtlsPrivateKeyPassword as String?,
    tailscaleRouting: tailscaleRouting ?? this.tailscaleRouting,
  );

  Map<String, dynamic> toJson() => {
    'schemaVersion': schemaVersion,
    'id': id,
    'name': name,
    'adapterKey': adapterKey,
    'baseUrl': baseUrl,
    if (endpointRevision != null) 'endpointRevision': endpointRevision,
    'openAiApiMode': openAiApiMode.storageValue,
    'apiKeyAuthMode': apiKeyAuthMode.storageValue,
    'apiVersion': apiVersion,
    'modelIdPrefix': modelIdPrefix,
    'tags': tags,
    'enabled': enabled,
    'apiKey': apiKey,
    'customHeaders': customHeaders,
    'manualModelIds': manualModelIds,
    'ollamaKeepAliveByModel': ollamaKeepAliveByModel,
    'ollamaThinkingByModel': ollamaThinkingByModel,
    'allowSelfSignedCertificates': allowSelfSignedCertificates,
    'mtlsCertificateChainPem': mtlsCertificateChainPem,
    'mtlsCertificateLabel': mtlsCertificateLabel,
    'mtlsPrivateKeyPem': mtlsPrivateKeyPem,
    'mtlsPrivateKeyLabel': mtlsPrivateKeyLabel,
    'mtlsPrivateKeyPassword': mtlsPrivateKeyPassword,
    if (tailscaleRouting != ServerTailscaleRouting.auto)
      'tailscaleRouting': tailscaleRouting.storageValue,
  };

  factory DirectConnectionProfile.fromJson(Map<String, dynamic> json) {
    final version = _int(json['schemaVersion']) ?? currentSchemaVersion;
    if (version != currentSchemaVersion) {
      throw const FormatException(
        'Unsupported direct connection profile version.',
      );
    }
    final profile = DirectConnectionProfile(
      schemaVersion: version,
      id: _requiredString(json, 'id'),
      name: _requiredString(json, 'name'),
      adapterKey: _requiredString(json, 'adapterKey'),
      baseUrl: _requiredString(json, 'baseUrl'),
      endpointRevision: _optionalString(json['endpointRevision']),
      openAiApiMode: DirectOpenAiApiMode.fromStorage(json['openAiApiMode']),
      apiKeyAuthMode: DirectApiKeyAuthMode.fromStorage(json['apiKeyAuthMode']),
      apiVersion: _optionalString(json['apiVersion']),
      modelIdPrefix: _optionalString(json['modelIdPrefix']),
      tags: _stringList(json['tags']),
      enabled: json['enabled'] is bool ? json['enabled'] as bool : true,
      apiKey: _optionalString(json['apiKey']),
      customHeaders: _stringMap(json['customHeaders']),
      manualModelIds: _stringList(json['manualModelIds']),
      ollamaKeepAliveByModel: _stringMap(
        json['ollamaKeepAliveByModel'],
        errorMessage: 'Ollama keep-alive settings are invalid.',
      ),
      ollamaThinkingByModel: _stringMap(
        json['ollamaThinkingByModel'],
        errorMessage: 'Ollama thinking settings are invalid.',
      ),
      allowSelfSignedCertificates: json['allowSelfSignedCertificates'] == true,
      mtlsCertificateChainPem: _optionalString(json['mtlsCertificateChainPem']),
      mtlsCertificateLabel: _optionalString(json['mtlsCertificateLabel']),
      mtlsPrivateKeyPem: _optionalString(json['mtlsPrivateKeyPem']),
      mtlsPrivateKeyLabel: _optionalString(json['mtlsPrivateKeyLabel']),
      mtlsPrivateKeyPassword: _optionalString(json['mtlsPrivateKeyPassword']),
      tailscaleRouting: ServerTailscaleRouting.fromStorage(
        json['tailscaleRouting'],
      ),
    );
    profile.validate();
    return profile;
  }

  static String? originOf(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        (uri.scheme.toLowerCase() != 'http' &&
            uri.scheme.toLowerCase() != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    final scheme = uri.scheme.toLowerCase();
    final port = uri.hasPort ? uri.port : (scheme == 'https' ? 443 : 80);
    return '$scheme://${uri.host.toLowerCase()}:$port';
  }

  /// URI used as Dio's exact request root. A trailing slash ensures relative
  /// adapter paths preserve an endpoint prefix such as `/v1`.
  Uri requestBaseUri() {
    validate();
    final uri = Uri.parse(baseUrl.trim());
    final path = uri.path.endsWith('/') ? uri.path : '${uri.path}/';
    return uri.replace(path: path);
  }

  static const reservedHeaderNames = directReservedHeaderNames;
  static bool isValidCustomHeaderName(String value) =>
      isValidDirectHeaderName(value);
  static bool isValidCustomHeaderValue(String value) =>
      isValidDirectHeaderValue(value);

  static const Object _keep = Object();
}

bool isOllamaCloudApiBaseUrl(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      uri.host.toLowerCase() != 'ollama.com' ||
      (uri.hasPort && uri.port != 443) ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    return false;
  }
  return uri.path.isEmpty || uri.path == '/';
}

bool isOpenRouterApiBaseUrl(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      !const <String>{
        'openrouter.ai',
        'eu.openrouter.ai',
      }.contains(uri.host.toLowerCase()) ||
      (uri.hasPort && uri.port != 443) ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    return false;
  }
  return uri.path == '/api/v1' || uri.path == '/api/v1/';
}

bool isOpenAiPlatformBaseUrl(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      (uri.hasPort && uri.port != 443) ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    return false;
  }
  final host = uri.host.toLowerCase();
  return host == 'api.openai.com' || host.endsWith('.api.openai.com');
}

/// Versioned envelope used for the single secure-storage profile document.
final class DirectConnectionProfilesDocument {
  DirectConnectionProfilesDocument(Iterable<DirectConnectionProfile> profiles)
    : profiles = List.unmodifiable(profiles);

  static const int currentVersion = 1;
  final List<DirectConnectionProfile> profiles;

  String encode() => jsonEncode({
    'version': currentVersion,
    'profiles': [for (final profile in profiles) profile.toJson()],
  });

  factory DirectConnectionProfilesDocument.decode(String source) {
    final decoded = jsonDecode(source);
    if (decoded is! Map) {
      throw const FormatException(
        'Direct connection document is not an object.',
      );
    }
    final map = decoded.cast<Object?, Object?>();
    if (_int(map['version']) != currentVersion) {
      throw const FormatException(
        'Unsupported direct connection document version.',
      );
    }
    final rawProfiles = map['profiles'];
    if (rawProfiles is! List) {
      throw const FormatException('Direct connection profiles are missing.');
    }
    final profiles = <DirectConnectionProfile>[];
    final ids = <String>{};
    for (final raw in rawProfiles) {
      if (raw is! Map) {
        throw const FormatException('A direct connection profile is invalid.');
      }
      final profile = DirectConnectionProfile.fromJson(
        raw.cast<String, dynamic>(),
      );
      if (!ids.add(profile.id)) {
        throw const FormatException(
          'Direct connection profile ids must be unique.',
        );
      }
      profiles.add(profile);
    }
    return DirectConnectionProfilesDocument(profiles);
  }
}

List<String> _deduplicateNonEmpty(Iterable<String> values) {
  final result = <String>[];
  final seen = <String>{};
  for (final value in values) {
    final trimmed = value.trim();
    if (trimmed.isNotEmpty && seen.add(trimmed)) result.add(trimmed);
  }
  return result;
}

String? _trimmedOrNull(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

String _requiredString(Map<String, dynamic> json, String key) {
  final value = json[key]?.toString().trim() ?? '';
  if (value.isEmpty) throw FormatException('Direct profile is missing $key.');
  return value;
}

String? _optionalString(Object? value) {
  if (value == null) return null;
  final string = value.toString();
  return string.isEmpty ? null : string;
}

int? _int(Object? value) => switch (value) {
  int() => value,
  num() => value.toInt(),
  String() => int.tryParse(value),
  _ => null,
};

Map<String, String> _stringMap(
  Object? value, {
  String errorMessage = 'Custom headers are invalid.',
}) {
  if (value == null) return const {};
  if (value is! Map) throw FormatException(errorMessage);
  return value.map((key, item) => MapEntry(key.toString(), item.toString()));
}

List<String> _stringList(Object? value) {
  if (value == null) return const [];
  if (value is! Iterable) {
    throw const FormatException('Manual model ids are invalid.');
  }
  return value.map((item) => item.toString()).toList(growable: false);
}

bool _containsLineBreak(String value) =>
    value.contains('\r') || value.contains('\n');
