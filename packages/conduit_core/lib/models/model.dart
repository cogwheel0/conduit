import 'package:freezed_annotation/freezed_annotation.dart';

import '../features/tether/tether_offers.dart' show kTetherUrlScheme;
import 'toggle_filter.dart';

part 'model.freezed.dart';

bool? _safeBool(dynamic value) {
  if (value == null) return null;
  if (value is bool) return value;
  if (value is String) {
    final lower = value.toLowerCase();
    if (lower == 'true' || lower == '1') return true;
    if (lower == 'false' || lower == '0') return false;
  }
  if (value is num) return value != 0;
  return null;
}

dynamic _mapValue(dynamic value, String key) {
  if (value is Map) return value[key];
  return null;
}

String? _adminDescription(Map<String, dynamic>? metadata, String name) {
  final meta = _mapValue(metadata?['info'], 'meta') ?? metadata?['meta'];
  final value = _mapValue(meta, 'description');
  if (value is! String) return null;
  // Written in a multi-line box, shown in one-line rows.
  final text = value.trim().replaceAll(RegExp(r'\s+'), ' ');
  return text.isEmpty || text == name.trim() ? null : text;
}

String? _tagName(dynamic value) {
  final raw = switch (value) {
    String() => value,
    Map() => value['name'] ?? value['id'],
    _ => null,
  };
  final tag = raw?.toString().trim();
  return tag == null || tag.isEmpty ? null : tag;
}

List<String> _coerceModelTags(dynamic value) {
  if (value is! Iterable) return const [];

  final tags = <String>[];
  final seen = <String>{};
  for (final item in value) {
    final tag = _tagName(item);
    if (tag == null) continue;
    if (seen.add(tag.toLowerCase())) {
      tags.add(tag);
    }
  }
  return tags;
}

bool _containsReasoningEffortParameter(Object? value) {
  if (value is! Iterable) return false;
  return value.any(
    (parameter) =>
        parameter.toString().trim().toLowerCase() == 'reasoning_effort',
  );
}

bool _paramsConfigureReasoningEffort(Object? value) =>
    value is Map && value.containsKey('reasoning_effort');

bool _isOpenAiReasoningEffortModel(String value) {
  final id = value.trim().toLowerCase();
  if (id.isEmpty) return false;

  // Keep this aligned with OpenWebUI's is_openai_new_model routing rule.
  if (RegExp(r'(?:^|[/.:])o\d+').hasMatch(id)) return true;
  final match = RegExp(r'(?:^|[/.:])gpt-(\d+)').firstMatch(id);
  return match != null && int.parse(match.group(1)!) >= 5;
}

/// Whether a model advertises support for the OpenAI `reasoning_effort`
/// request parameter, either through its catalog metadata or through a model
/// name that follows the OpenAI reasoning naming scheme. Absence is not a
/// refusal: see [modelExplicitlyRejectsReasoningEffort] for that.
bool modelAdvertisesReasoningEffort({
  required String modelId,
  Object? supportedParameters,
  Map<String, dynamic>? capabilities,
  Map<String, dynamic>? metadata,
}) {
  if (_containsReasoningEffortParameter(supportedParameters) ||
      _containsReasoningEffortParameter(
        capabilities?['supported_parameters'],
      )) {
    return true;
  }

  final explicitCapability = capabilities?['reasoning_effort'];
  if (explicitCapability is bool) return explicitCapability;
  if (explicitCapability is Map) return true;

  final reasoningCapability = capabilities?['reasoning'];
  if (reasoningCapability is Map &&
      reasoningCapability.containsKey('supported_efforts')) {
    final supportedEfforts = reasoningCapability['supported_efforts'];
    if (supportedEfforts == null) return true;
    return supportedEfforts is Iterable && supportedEfforts.isNotEmpty;
  }

  final info = metadata?['info'];
  if (_paramsConfigureReasoningEffort(metadata?['params']) ||
      _paramsConfigureReasoningEffort(info is Map ? info['params'] : null)) {
    return true;
  }

  final candidateIds = <Object?>[
    modelId,
    metadata?['base_model_id'],
    if (info is Map) info['base_model_id'],
  ];
  return candidateIds.any(
    (candidate) =>
        candidate != null &&
        _isOpenAiReasoningEffortModel(candidate.toString()),
  );
}

/// Whether the server explicitly states that the model cannot take the
/// `reasoning_effort` parameter. Only a declared `false` capability or a
/// declared empty set of supported efforts refuses; silence leaves the choice
/// to the user (issue #779).
bool modelExplicitlyRejectsReasoningEffort(Map<String, dynamic>? capabilities) {
  if (capabilities?['reasoning_effort'] == false) return true;
  final reasoning = capabilities?['reasoning'];
  if (reasoning is Map) {
    final efforts = reasoning['supported_efforts'];
    if (efforts != null) return efforts is Iterable && efforts.isEmpty;
  }
  return false;
}

@freezed
sealed class Model with _$Model {
  const Model._();

  const factory Model({
    required String id,
    required String name,
    String? description,
    @Default(false) bool isMultimodal,
    @Default(false) bool supportsStreaming,
    @Default(false) bool supportsRAG,
    Map<String, dynamic>? capabilities,
    Map<String, dynamic>? metadata,
    List<String>? supportedParameters,
    List<String>? toolIds,

    /// Toggleable filters that can be enabled/disabled per chat.
    /// These come from OpenWebUI filters with `toggle = True`.
    List<ToggleFilter>? filters,
  }) = _Model;

  factory Model.fromJson(Map<String, dynamic> json) {
    final cachedIsMultimodal = switch (json['isMultimodal']) {
      final bool value => value,
      _ => json['is_multimodal'] is bool ? json['is_multimodal'] as bool : null,
    };
    final cachedSupportsStreaming = switch (json['supportsStreaming']) {
      final bool value => value,
      _ =>
        json['supports_streaming'] is bool
            ? json['supports_streaming'] as bool
            : null,
    };

    // Handle different response formats from OpenWebUI

    // Preserve provider-specific capability metadata while normalizing the
    // fields Conduit consumes directly.
    final rawCapabilities = json['capabilities'];
    final incomingCapabilities = rawCapabilities is Map
        ? Map<String, dynamic>.from(rawCapabilities)
        : const <String, dynamic>{};

    // Extract architecture info for capabilities
    final architecture =
        (json['architecture'] as Map<String, dynamic>?) ??
        (incomingCapabilities['architecture'] as Map<String, dynamic>?);
    final modality = architecture?['modality'] as String?;
    final inputModalities = architecture?['input_modalities'] as List?;

    // Determine if multimodal based on architecture
    final isMultimodal =
        cachedIsMultimodal ??
        (modality?.contains('image') == true ||
            inputModalities?.contains('image') == true);

    // Extract supported parameters robustly (top-level or nested under provider keys)
    List? supportedParams =
        (json['supported_parameters'] as List?) ??
        (json['supportedParameters'] as List?) ??
        (incomingCapabilities['supported_parameters'] as List?) ??
        (incomingCapabilities['supportedParameters'] as List?);

    if (supportedParams == null) {
      const providerKeys = [
        'openai',
        'anthropic',
        'google',
        'meta',
        'mistral',
        'cohere',
        'xai',
        'perplexity',
        'deepseek',
        'groq',
      ];
      for (final key in providerKeys) {
        final provider = json[key] as Map<String, dynamic>?;
        final list =
            (provider?['supported_parameters'] as List?) ??
            (provider?['supportedParameters'] as List?);
        if (list != null) {
          supportedParams = list;
          break;
        }
      }
    }

    // Determine streaming support from supported parameters if known
    final supportsStreaming =
        cachedSupportsStreaming ?? supportedParams?.contains('stream') ?? true;

    // Convert supported parameters to List<String> if present
    final supportedParamsList = supportedParams
        ?.map((e) => e.toString())
        .toList();

    final baseMetadata = Map<String, dynamic>.from(
      (json['metadata'] as Map<String, dynamic>?) ?? const {},
    );

    final metaSection = json['meta'] as Map<String, dynamic>?;
    final infoSection = json['info'] as Map<String, dynamic>?;

    String? profileImage = json['profile_image_url'] as String?;
    profileImage ??= baseMetadata['profile_image_url'] as String?;
    profileImage ??= metaSection?['profile_image_url'] as String?;
    profileImage ??=
        (infoSection?['meta'] as Map<String, dynamic>?)?['profile_image_url']
            as String?;

    final mergedMetadata = <String, dynamic>{
      ...baseMetadata,
      if (json['canonical_slug'] != null)
        'canonical_slug':
            baseMetadata['canonical_slug'] ?? json['canonical_slug'],
      if (json['created'] != null)
        'created': baseMetadata['created'] ?? json['created'],
      if (json['connection_type'] != null)
        'connection_type':
            baseMetadata['connection_type'] ?? json['connection_type'],
      if (json['tags'] != null) 'tags': baseMetadata['tags'] ?? json['tags'],
      // A Tether model's address names only the user's device, never its
      // endpoint; it marks the model as the device's.
      if (json['base_url'] case final String url
          when url.startsWith(kTetherUrlScheme))
        'base_url': url,
    };

    if (profileImage != null && profileImage.isNotEmpty) {
      mergedMetadata['profile_image_url'] = profileImage;
    }

    // Preserve fields critical for backend routing (pipe models, actions,
    // ownership). Without these, pipe models can't be routed correctly.
    if (json['pipe'] != null) mergedMetadata['pipe'] = json['pipe'];
    if (json['actions'] != null) mergedMetadata['actions'] = json['actions'];
    if (json['owned_by'] != null) mergedMetadata['owned_by'] = json['owned_by'];
    if (json['object'] != null) mergedMetadata['object'] = json['object'];
    if (json['has_user_valves'] != null) {
      mergedMetadata['has_user_valves'] = json['has_user_valves'];
    }
    if (json['hidden'] != null) mergedMetadata['hidden'] = json['hidden'];
    if (json['user_id'] != null) mergedMetadata['user_id'] = json['user_id'];
    if (json['base_model_id'] != null) {
      mergedMetadata['base_model_id'] = json['base_model_id'];
    }
    if (json['params'] != null) mergedMetadata['params'] = json['params'];
    if (json['access_grants'] != null) {
      mergedMetadata['access_grants'] = json['access_grants'];
    }
    if (json['is_active'] != null) {
      mergedMetadata['is_active'] = json['is_active'];
    }
    if (json['write_access'] != null) {
      mergedMetadata['write_access'] = json['write_access'];
    }
    if (json['created_at'] != null) {
      mergedMetadata['created_at'] = json['created_at'];
    }
    if (json['updated_at'] != null) {
      mergedMetadata['updated_at'] = json['updated_at'];
    }

    if (metaSection != null) {
      final existing =
          (mergedMetadata['meta'] as Map<String, dynamic>?) ?? const {};
      mergedMetadata['meta'] = {...existing, ...metaSection};
    }

    if (infoSection != null) {
      final existingInfo =
          (mergedMetadata['info'] as Map<String, dynamic>?) ?? const {};
      mergedMetadata['info'] = {...existingInfo, ...infoSection};
    }

    // Extract toolIds from info.meta.toolIds (OpenWebUI format)
    List<String>? toolIds;
    final infoMeta =
        (infoSection?['meta'] as Map<String, dynamic>?) ??
        (metaSection) ??
        (mergedMetadata['meta'] as Map<String, dynamic>?);
    if (infoMeta != null) {
      final toolIdsData = infoMeta['toolIds'];
      if (toolIdsData is List) {
        toolIds = toolIdsData.map((e) => e.toString()).toList();
      }
    }

    // Extract usage capability from info.meta.capabilities (OpenWebUI format)
    // This indicates whether the model supports stream_options.include_usage
    final infoMetaCapabilities =
        infoMeta?['capabilities'] as Map<String, dynamic>?;
    final supportsUsage = infoMetaCapabilities?['usage'] == true;

    // Fallback to top-level toolIds (for cached models serialized via toJson)
    if (toolIds == null || toolIds.isEmpty) {
      final topLevelToolIds = json['toolIds'];
      if (topLevelToolIds is List) {
        toolIds = topLevelToolIds.map((e) => e.toString()).toList();
      }
    }

    // Extract toggle filters from the model response
    // These come from OpenWebUI filters with toggle=True set
    List<ToggleFilter>? filters;
    final filtersData = json['filters'];
    if (filtersData is List && filtersData.isNotEmpty) {
      filters = filtersData
          .whereType<Map<String, dynamic>>()
          .map((f) => ToggleFilter.fromJson(f))
          .toList();
    }

    final idRaw = json['id'];
    final id = idRaw?.toString();
    if (id == null || id.isEmpty) {
      throw ArgumentError('Model JSON missing required "id" field.');
    }

    final nameRaw = json['name'];
    final name = (nameRaw == null || nameRaw.toString().trim().isEmpty)
        ? id
        : nameRaw.toString();

    return Model(
      id: id,
      name: name,
      description:
          _adminDescription(mergedMetadata, name) ?? json['description'] as String?,
      isMultimodal: isMultimodal,
      supportsStreaming: supportsStreaming,
      supportsRAG: _safeBool(json['supportsRAG']) ?? false,
      supportedParameters: supportedParamsList,
      capabilities: {
        ...incomingCapabilities,
        'architecture': architecture,
        'pricing': json['pricing'] ?? incomingCapabilities['pricing'],
        'context_length':
            json['context_length'] ?? incomingCapabilities['context_length'],
        'supported_parameters': supportedParamsList ?? supportedParams,
        'usage': supportsUsage || incomingCapabilities['usage'] == true,
      },
      metadata: mergedMetadata,
      toolIds: toolIds,
      filters: filters,
    );
  }

  Map<String, dynamic> toJson() {
    final data = <String, dynamic>{
      'id': id,
      'name': name,
      'description': description,
      'isMultimodal': isMultimodal,
      'supportsStreaming': supportsStreaming,
      'supportsRAG': supportsRAG,
      'supported_parameters': supportedParameters,
      'capabilities': capabilities,
      'metadata': metadata,
      'architecture': capabilities?['architecture'],
      'toolIds': toolIds,
      'filters': filters?.map((f) => f.toJson()).toList(),
      // Preserve routing-critical fields for pipe models
      if (metadata?['pipe'] != null) 'pipe': metadata!['pipe'],
      if (metadata?['actions'] != null) 'actions': metadata!['actions'],
      if (metadata?['owned_by'] != null) 'owned_by': metadata!['owned_by'],
      if (metadata?['has_user_valves'] != null)
        'has_user_valves': metadata!['has_user_valves'],
    };
    data.removeWhere((_, value) => value == null);
    return data;
  }

  /// What an Open WebUI admin wrote about this model, on one line;
  /// null when it only repeats the name. The top-level description a server
  /// sends is the provider's.
  String? get adminDescription => _adminDescription(metadata, name);

  String? get workspaceOwnerId => metadata?['user_id']?.toString();
  String? get baseModelId => metadata?['base_model_id']?.toString();
  bool get advertisesReasoningEffort => modelAdvertisesReasoningEffort(
    modelId: id,
    supportedParameters: supportedParameters,
    capabilities: capabilities,
    metadata: metadata,
  );
  bool get explicitlyRejectsReasoningEffort =>
      modelExplicitlyRejectsReasoningEffort(capabilities);
  bool get isWorkspaceActive => _safeBool(metadata?['is_active']) ?? true;
  bool get hasWorkspaceWriteAccess =>
      _safeBool(metadata?['write_access']) ?? false;
  List<Map<String, dynamic>> get workspaceAccessGrants {
    final grants = metadata?['access_grants'];
    return grants is List
        ? grants
              .whereType<Map>()
              .map(Map<String, dynamic>.from)
              .toList(growable: false)
        : const <Map<String, dynamic>>[];
  }

  /// Whether OpenWebUI marks this model as hidden from model selectors.
  bool get isHidden {
    final info = metadata?['info'];
    final infoMeta = _mapValue(info, 'meta');
    final nestedMeta = metadata?['meta'];

    return _safeBool(_mapValue(infoMeta, 'hidden')) ??
        _safeBool(_mapValue(nestedMeta, 'hidden')) ??
        _safeBool(metadata?['hidden']) ??
        false;
  }

  /// OpenWebUI model tags, normalized from supported live and cached payloads.
  List<String> get modelTags {
    final info = metadata?['info'];
    final infoMeta = _mapValue(info, 'meta');
    final rootMeta = metadata?['meta'];

    final tags = <String>[];
    final seen = <String>{};
    for (final candidate in <dynamic>[
      _mapValue(infoMeta, 'tags'),
      _mapValue(info, 'tags'),
      _mapValue(rootMeta, 'tags'),
      metadata?['tags'],
    ]) {
      for (final tag in _coerceModelTags(candidate)) {
        if (seen.add(tag.toLowerCase())) {
          tags.add(tag);
        }
      }
    }
    return tags;
  }
}
