import 'dart:convert';

import 'package:riverpod/riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/ollama_thinking.dart';
import 'package:conduit_core/features/direct_connections/models/openrouter_reasoning.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';

import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart';
import 'package:conduit_core/models/model_controls.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart'
    show kChatParamReasoningEffort;

import 'chat_providers.dart' show pendingOpenWebUiChatSettingsProvider;

part 'reasoning_effort_provider.g.dart';

const String kAutomaticReasoningEffort = 'automatic';
const List<String> kStandardReasoningEfforts = <String>[
  'low',
  'medium',
  'high',
];
const List<String> kReasoningEffortOptions = <String>[
  kAutomaticReasoningEffort,
  ...kStandardReasoningEfforts,
];

final class ReasoningEffortPolicy {
  const ReasoningEffortPolicy({
    required this.visible,
    required this.options,
    required this.allowsCustom,
    this.restrictsValues = false,
  });

  static const generic = ReasoningEffortPolicy(
    visible: true,
    options: kReasoningEffortOptions,
    allowsCustom: true,
  );

  static const unsupported = ReasoningEffortPolicy(
    visible: false,
    options: <String>[],
    allowsCustom: false,
    restrictsValues: true,
  );

  final bool visible;
  final List<String> options;
  final bool allowsCustom;
  final bool restrictsValues;

  String? effectiveConfiguredEffort(String? configured) {
    if (configured == null || configured == kAutomaticReasoningEffort) {
      return null;
    }
    if (!restrictsValues) return configured;
    return options.contains(configured) ? configured : null;
  }

  bool accepts(String effort) =>
      effort == kAutomaticReasoningEffort ||
      !restrictsValues ||
      options.contains(effort);
}

String normalizeReasoningEffort(String value) {
  final normalized = value.trim().toLowerCase();
  if (normalized.isEmpty || normalized.length > 64) {
    throw const FormatException('Reasoning effort must be 1 to 64 characters.');
  }
  if (!RegExp(r'^[a-z0-9][a-z0-9_-]*$').hasMatch(normalized)) {
    throw const FormatException(
      'Reasoning effort may contain letters, numbers, hyphens, and underscores.',
    );
  }
  return normalized;
}

String? modelConfiguredReasoningEffort(Model? model) {
  final metadata = model?.metadata;
  if (metadata == null) return null;

  final info = metadata['info'];
  return _reasoningEffortFromParams(<Object?>[
    if (info is Map) info['params'],
    metadata['params'],
  ]);
}

String? _reasoningEffortFromParams(Iterable<Object?> candidates) {
  for (final candidate in candidates) {
    if (candidate is! Map) continue;
    final rawEffort = candidate['reasoning_effort'];
    if (rawEffort is! String) continue;
    try {
      return normalizeReasoningEffort(rawEffort);
    } on FormatException {
      // Ignore malformed server metadata and continue to the user preference.
    }
  }
  return null;
}

bool _isOpenWebUiWorkspaceModel(Model model) {
  final info = model.metadata?['info'];
  if (info is! Map) return false;
  return info['id']?.toString() == model.id &&
      (info.containsKey('user_id') || info.containsKey('base_model_id'));
}

final class ServerModelReasoningEffort {
  const ServerModelReasoningEffort.known(this.value)
    : canUsePersonalizationFallback = true;

  const ServerModelReasoningEffort.unavailable()
    : value = null,
      canUsePersonalizationFallback = false;

  final String? value;
  final bool canUsePersonalizationFallback;
}

/// Loads private workspace-model parameters that OpenWebUI intentionally omits
/// from `/api/models`. The detail route returns them only to callers with write
/// access; read-only callers receive an empty params map.
@riverpod
Future<ServerModelReasoningEffort> serverModelReasoningEffort(
  Ref ref,
  Model model,
) async {
  if (!_isOpenWebUiWorkspaceModel(model)) {
    return const ServerModelReasoningEffort.known(null);
  }
  final api = ref.watch(apiServiceProvider);
  if (api == null) return const ServerModelReasoningEffort.unavailable();
  final details = await api.getModelDetails(model.id);
  if (details == null) return const ServerModelReasoningEffort.unavailable();
  final effort = _reasoningEffortFromParams(<Object?>[details['params']]);
  if (effort != null || details['write_access'] == true) {
    return ServerModelReasoningEffort.known(effort);
  }
  // OpenWebUI deliberately returns an empty params map to read-only callers.
  // Do not mistake that hidden value for confirmed absence and override it
  // with the user's personalization setting.
  return const ServerModelReasoningEffort.unavailable();
}

@Riverpod(keepAlive: true)
class LocalReasoningEfforts extends _$LocalReasoningEfforts {
  @override
  Map<String, String> build() {
    final raw = PreferencesStore.getString(
      PreferenceKeys.reasoningEffortByModel,
    );
    if (raw == null || raw.isEmpty) return const <String, String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const <String, String>{};
      final result = <String, String>{};
      for (final entry in decoded.entries) {
        final key = entry.key.toString().trim();
        if (key.isEmpty || entry.value is! String) continue;
        try {
          result[key] = normalizeReasoningEffort(entry.value as String);
        } catch (_) {
          // Preserve other per-model preferences when one entry is corrupt.
        }
      }
      return Map<String, String>.unmodifiable(result);
    } catch (_) {
      return const <String, String>{};
    }
  }

  int _picks = 0;
  final _latest = <String, int>{};

  /// Numbers a pick as it is made, for [setPicked] once it may be recorded.
  int picked() => ++_picks;

  /// Whether [pick] is the latest for [key] so far; it then counts as made.
  bool takesPick(int pick, String key) {
    if (pick < (_latest[key] ?? 0)) return false;
    _latest[key] = pick;
    return true;
  }

  /// [set], unless a pick made after [pick] is recorded already.
  Future<void> setPicked(int pick, String key, String? effort) {
    if (!takesPick(pick, key)) return Future<void>.value();
    final done = set(key, effort);
    _latest[key] = pick;
    return done;
  }

  Future<void> set(String key, String? effort) async {
    final normalizedKey = key.trim();
    if (normalizedKey.isEmpty) return;
    _latest[normalizedKey] = picked();
    final updated = Map<String, String>.of(state);
    if (effort == null) {
      updated.remove(normalizedKey);
    } else {
      updated[normalizedKey] = normalizeReasoningEffort(effort);
    }
    state = Map.unmodifiable(updated);
    try {
      await PreferencesStore.putOrKeep(
        PreferenceKeys.reasoningEffortByModel,
        jsonEncode(updated),
      );
    } catch (_) {
      if (ref.mounted) state = build();
      rethrow;
    }
  }
}

String? _openWebUiEffortKey(ReasoningEffortReader read, Model model) {
  final serverId = read(apiServiceProvider)?.serverConfig.id;
  if (serverId == null || serverId.isEmpty) return null;
  return 'openwebui:$serverId:${model.id}';
}

/// Storage key in [LocalReasoningEfforts] for the user's own pick on [model].
///
/// Open WebUI server models are namespaced by the active server id so the
/// same model id on two servers never shares a preference.
String? localReasoningEffortKeyForModel(
  ReasoningEffortReader read,
  Model model,
) {
  if (isHermesModel(model)) return 'hermes:${model.id}';
  final binding = read(directModelRegistryProvider).resolve(model);
  if (binding != null) {
    return 'direct:${binding.profileId}:${binding.remoteModelId}';
  }
  return _openWebUiEffortKey(read, model);
}

/// The raw per-model pick stored locally for [model], or null when the user
/// has not chosen one. Open WebUI models may store an explicit
/// [kAutomaticReasoningEffort] to mean "let the server decide".
String? localReasoningEffortForModel(ReasoningEffortReader read, Model model) {
  final key = localReasoningEffortKeyForModel(read, model);
  if (key == null) return null;
  return read(localReasoningEffortsProvider)[key];
}

bool _isOpenWebUiServerModel(ReasoningEffortReader read, Model model) =>
    !isHermesModel(model) &&
    read(directModelRegistryProvider).resolve(model) == null;

String? _localEffortKey(Ref ref) {
  final model = ref.watch(selectedModelProvider);
  if (model == null) return null;
  return localReasoningEffortKeyForModel(ref.watch, model);
}

final configuredReasoningEffortProvider = Provider<String?>(
  _configuredReasoningEffort,
);

String? _configuredReasoningEffort(Ref ref) {
  final model = ref.watch(selectedModelProvider);
  if (model == null) return null;
  final binding = ref.watch(directModelRegistryProvider).resolve(model);
  if (binding != null) {
    if (binding.adapterKey == kOllamaAdapterKey) {
      final profiles = ref.watch(directConnectionProfilesProvider);
      if (!profiles.hasValue) return null;
      final profile = profiles.requireValue
          .where((candidate) => candidate.id == binding.profileId)
          .firstOrNull;
      return profile?.ollamaThinkingFor(binding.remoteModelId)?.storageValue;
    }
  }

  final localKey = _localEffortKey(ref);
  final localEffort = localKey == null
      ? null
      : ref.watch(localReasoningEffortsProvider)[localKey];
  // A user's own pick always wins. Hermes and Direct models have no
  // server-side default, so they resolve entirely from the local record.
  if (localEffort != null ||
      (localKey != null && !_isOpenWebUiServerModel(ref.watch, model))) {
    return ref
        .watch(reasoningEffortPolicyProvider)
        .effectiveConfiguredEffort(localEffort);
  }

  String? detailedModelEffort;
  if (_isOpenWebUiWorkspaceModel(model)) {
    final detailedEffort = ref.watch(serverModelReasoningEffortProvider(model));
    // Until OpenWebUI returns the private workspace params, do not let a
    // user-level fallback override the model's server-side configuration.
    if (detailedEffort.isLoading || detailedEffort.hasError) return null;
    final detail = detailedEffort.asData?.value;
    if (detail == null || !detail.canUsePersonalizationFallback) return null;
    detailedModelEffort = detail.value;
  }
  final modelEffort =
      detailedModelEffort ?? modelConfiguredReasoningEffort(model);
  if (modelEffort != null) {
    return reasoningEffortPolicyForModel(
      ref.watch,
      model,
    ).effectiveConfiguredEffort(modelEffort);
  }

  // The user-level fallback is only safe for models that advertise support:
  // a silent value an undeclared model never opted into is what issue #613
  // guards against, while issue #779 is solved by the explicit pick above.
  if (model.advertisesReasoningEffort &&
      ref.watch(apiServiceProvider) != null) {
    final configured = ref
        .watch(personalizationSettingsProvider)
        .asData
        ?.value
        .reasoningEffort;
    return reasoningEffortPolicyForModel(
      ref.watch,
      model,
    ).effectiveConfiguredEffort(configured);
  }
  return null;
}

final reasoningEffortProvider = Provider<String>(_reasoningEffort);

String _reasoningEffort(Ref ref) {
  final model = ref.watch(selectedModelProvider);
  final pick =
      ref.watch(configuredReasoningEffortProvider) ?? kAutomaticReasoningEffort;
  return model == null
      ? pick
      : reasoningEffortInOpenChat(ref.watch, model, pick: pick);
}

/// What a turn through [model] is sent in the open chat, or the next new one,
/// with [pick] the model's own effort ([reasoningEffortSent]).
String reasoningEffortInOpenChat(
  ReasoningEffortReader read,
  Model model, {
  required String pick,
}) => _isOpenWebUiServerModel(read, model)
    ? reasoningEffortSent(
        model,
        chatParams:
            read(activeConversationProvider.select((c) => c?.chatParams)) ??
            read(pendingOpenWebUiChatSettingsProvider),
        pick: pick,
      )
    : pick;

/// The effort a turn through the Open WebUI [model] is sent in a chat saving
/// [chatParams], as `ApiService` decides it for the request: every picker shows
/// this one. [pick] is the model's own ([reasoningEffortForModel]), which one
/// that doesn't say it takes an effort is sent over the chat's.
String reasoningEffortSent(
  Model model, {
  required Map<String, dynamic> chatParams,
  required String pick,
}) {
  // Refused outright, none is sent, whatever else the model says of itself.
  if (model.explicitlyRejectsReasoningEffort) return kAutomaticReasoningEffort;
  if (!chatParams.containsKey(kChatParamReasoningEffort)) return pick;
  final saved = chatParams[kChatParamReasoningEffort];
  final own = saved is String && saved.trim().isNotEmpty
      ? saved.trim().toLowerCase()
      : kAutomaticReasoningEffort;
  return own == kAutomaticReasoningEffort || model.advertisesReasoningEffort
      ? own
      : pick;
}

final reasoningEffortPolicyProvider = Provider<ReasoningEffortPolicy>(
  _reasoningEffortPolicy,
);

ReasoningEffortPolicy _reasoningEffortPolicy(Ref ref) =>
    reasoningEffortPolicyForModel(ref.watch, ref.watch(selectedModelProvider));

final reasoningEffortAllowsCustomProvider = Provider<bool>(
  _reasoningEffortAllowsCustom,
);

bool _reasoningEffortAllowsCustom(Ref ref) =>
    ref.watch(reasoningEffortPolicyProvider).allowsCustom;

/// This library's share of a chat session scope (`ChatSessionScope` in the
/// chat library): the reasoning effort the composer would send follows the
/// scope's own selected model. The per-model picks themselves
/// ([localReasoningEffortsProvider]) are a saved preference and stay shared.
List<Override> chatSessionScopedReasoningOverrides() => <Override>[
  configuredReasoningEffortProvider.overrideWith(_configuredReasoningEffort),
  reasoningEffortProvider.overrideWith(_reasoningEffort),
  reasoningEffortPolicyProvider.overrideWith(_reasoningEffortPolicy),
  reasoningEffortAllowsCustomProvider.overrideWith(
    _reasoningEffortAllowsCustom,
  ),
];

typedef ReasoningEffortReader = T Function<T>(ProviderListenable<T> provider);

String reasoningEffortForModel(ReasoningEffortReader read, Model? model) {
  if (model == null) return kAutomaticReasoningEffort;
  final binding = read(directModelRegistryProvider).resolve(model);
  if (binding != null) {
    if (binding.adapterKey == kOllamaAdapterKey) {
      final profile = _readDirectProfile(read, binding.profileId);
      return profile?.ollamaThinkingFor(binding.remoteModelId)?.storageValue ??
          kAutomaticReasoningEffort;
    }
    final configured = read(
      localReasoningEffortsProvider,
    )['direct:${binding.profileId}:${binding.remoteModelId}'];
    return reasoningEffortPolicyForModel(
          read,
          model,
        ).effectiveConfiguredEffort(configured) ??
        kAutomaticReasoningEffort;
  }
  if (isHermesModel(model)) {
    return read(localReasoningEffortsProvider)['hermes:${model.id}'] ??
        kAutomaticReasoningEffort;
  }
  final localEffort = localReasoningEffortForModel(read, model);
  if (localEffort != null) {
    return reasoningEffortPolicyForModel(
          read,
          model,
        ).effectiveConfiguredEffort(localEffort) ??
        kAutomaticReasoningEffort;
  }
  String? detailedModelEffort;
  if (_isOpenWebUiWorkspaceModel(model)) {
    final detailedEffort = read(serverModelReasoningEffortProvider(model));
    if (detailedEffort.isLoading || detailedEffort.hasError) {
      return kAutomaticReasoningEffort;
    }
    final detail = detailedEffort.asData?.value;
    if (detail == null || !detail.canUsePersonalizationFallback) {
      return kAutomaticReasoningEffort;
    }
    detailedModelEffort = detail.value;
  }
  final modelEffort =
      detailedModelEffort ?? modelConfiguredReasoningEffort(model);
  final policy = reasoningEffortPolicyForModel(read, model);
  if (modelEffort != null) {
    return policy.effectiveConfiguredEffort(modelEffort) ??
        kAutomaticReasoningEffort;
  }
  if (model.advertisesReasoningEffort && read(apiServiceProvider) != null) {
    final configured = read(personalizationSettingsProvider)
        .asData
        ?.value
        .reasoningEffort;
    return policy.effectiveConfiguredEffort(configured) ??
        kAutomaticReasoningEffort;
  }
  return kAutomaticReasoningEffort;
}

bool reasoningEffortAllowsCustomForModel(
  ReasoningEffortReader read,
  Model? model,
) => reasoningEffortPolicyForModel(read, model).allowsCustom;

ReasoningEffortPolicy reasoningEffortPolicyForModel(
  ReasoningEffortReader read,
  Model? model,
) {
  if (model == null) {
    return const ReasoningEffortPolicy(
      visible: false,
      options: <String>[],
      allowsCustom: false,
    );
  }
  // A coding agent, or a model with an effort control of its own, takes its
  // effort from that control; a second picker would only contradict it.
  if (isTerminalAgentModel(model) || modelHasReasoningEffortControl(model)) {
    return ReasoningEffortPolicy.unsupported;
  }
  if (isHermesModel(model)) return ReasoningEffortPolicy.generic;
  // A LibreChat turn sends its spec's preset or the server's own settings,
  // so a pick here would change nothing.
  if (isLibreChatModel(model)) return ReasoningEffortPolicy.unsupported;
  final binding = read(directModelRegistryProvider).resolve(model);
  if (binding == null) {
    // Open WebUI server model: the picker is offered for every model that
    // does not explicitly refuse the parameter (issue #779). Whether a value
    // is actually sent is decided by the explicit-pick rules in this file and
    // at the request boundary.
    return model.explicitlyRejectsReasoningEffort
        ? ReasoningEffortPolicy.unsupported
        : ReasoningEffortPolicy.generic;
  }
  if (binding.adapterKey == kOllamaAdapterKey) {
    return const ReasoningEffortPolicy(
      visible: true,
      options: kReasoningEffortOptions,
      allowsCustom: false,
      restrictsValues: true,
    );
  }
  if (binding.adapterKey == kApplePccAdapterKey &&
      binding.profileId == kApplePccProfileId) {
    return const ReasoningEffortPolicy(
      visible: true,
      options: kApplePccReasoningEfforts,
      allowsCustom: false,
      restrictsValues: true,
    );
  }
  if (binding.adapterKey == kApplePccAdapterKey) {
    return ReasoningEffortPolicy.unsupported;
  }
  if (model.capabilities?['openrouter'] != true) {
    return ReasoningEffortPolicy.generic;
  }
  final support = OpenRouterReasoningSupport.tryParseCatalog(
    model.capabilities?['reasoning'],
  );
  final efforts = support?.selectableEfforts ?? const <String>[];
  return ReasoningEffortPolicy(
    visible: efforts.isNotEmpty,
    options: List<String>.unmodifiable(<String>[
      if (efforts.isNotEmpty) kAutomaticReasoningEffort,
      ...efforts,
    ]),
    allowsCustom: false,
    restrictsValues: true,
  );
}

Future<void> setReasoningEffort(
  ReasoningEffortReader read,
  String effort,
) async {
  final model = read(selectedModelProvider);
  if (model == null) return;
  await setReasoningEffortForModel(read, model, effort);
}

/// [effort] as it is kept for [model], which may refuse it.
String acceptedReasoningEffort(
  ReasoningEffortReader read,
  Model model,
  String effort,
) {
  final normalized = normalizeReasoningEffort(effort);
  if (reasoningEffortPolicyForModel(read, model).accepts(normalized)) {
    return normalized;
  }
  throw const FormatException(
    'This model does not support that reasoning effort.',
  );
}

/// [pick] is [LocalReasoningEfforts.picked] of when it was made, where it had
/// to wait since.
Future<void> setReasoningEffortForModel(
  ReasoningEffortReader read,
  Model model,
  String effort, {
  int? pick,
}) async {
  final normalized = acceptedReasoningEffort(read, model, effort);
  final configured = normalized == kAutomaticReasoningEffort
      ? null
      : normalized;
  final picks = read(localReasoningEffortsProvider.notifier);
  final made = pick ?? picks.picked();
  final binding = read(directModelRegistryProvider).resolve(model);
  if (binding != null) {
    final key = 'direct:${binding.profileId}:${binding.remoteModelId}';
    if (binding.adapterKey == kOllamaAdapterKey) {
      final profiles = await read(directConnectionProfilesProvider.future);
      final profile = profiles
          .where(
            (candidate) =>
                candidate.id == binding.profileId &&
                candidate.enabled &&
                candidate.adapterKey == kOllamaAdapterKey,
          )
          .firstOrNull;
      if (profile == null) {
        throw StateError('Ollama connection is unavailable.');
      }
      if (!picks.takesPick(made, key)) return;
      await read(directConnectionProfilesProvider.notifier).setOllamaThinking(
        binding.profileId,
        binding.remoteModelId,
        configured == null
            ? null
            : OllamaThinkingSetting.fromStorage(configured),
      );
      return;
    }
    await picks.setPicked(made, key, configured);
    return;
  }
  if (isHermesModel(model)) {
    await picks.setPicked(made, 'hermes:${model.id}', configured);
    return;
  }
  // Open WebUI server models: keep the pick per model and per server, like the
  // web client's chat-level Controls, and send it explicitly with each
  // completion so it wins over the model's configured default. An explicit
  // "automatic" is stored too, so the pick can override a model default back
  // to "let the server decide".
  final serverKey = _openWebUiEffortKey(read, model);
  if (serverKey != null) {
    await picks.setPicked(made, serverKey, normalized);
  }
}

DirectConnectionProfile? _readDirectProfile(
  ReasoningEffortReader read,
  String profileId,
) {
  final profiles =
      read(directConnectionProfilesProvider).value ??
      const <DirectConnectionProfile>[];
  for (final profile in profiles) {
    if (profile.id == profileId) return profile;
  }
  return null;
}
