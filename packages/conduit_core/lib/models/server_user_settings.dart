import 'package:meta/meta.dart';

/// Server-backed user settings loaded from OpenWebUI.
@immutable
class ServerUserSettings {
  const ServerUserSettings({
    this.systemPrompt,
    this.memoryEnabled = false,
    this.memorySetting,
    this.defaultModelIds = const <String>[],
    this.pinnedModelIds = const <String>[],
    this.reasoningEffort,
    this.notificationEnabled,
    this.notificationSound,
    this.notificationSoundAlways,
  });

  final String? systemPrompt;
  final bool memoryEnabled;

  /// The Memory setting these settings hold (see [memorySettingIn]); null
  /// when [memoryEnabled] is the server's default.
  final bool? memorySetting;
  final List<String> defaultModelIds;
  final List<String> pinnedModelIds;
  final String? reasoningEffort;

  /// Open WebUI notification preferences, kept under `ui` as the web client
  /// keeps them. Earlier Conduit builds wrote them at the top level, where
  /// nothing else reads them; that copy counts only when `ui` has none. Null
  /// means the server has no stored value yet, so the client default applies.
  final bool? notificationEnabled;
  final bool? notificationSound;
  final bool? notificationSoundAlways;

  /// The user's preferred default model, if one is configured.
  String? get defaultModelId =>
      defaultModelIds.isEmpty ? null : defaultModelIds.first;

  /// [memoryDefault] is what memory is when [json] holds no Memory setting
  /// (see [memorySettingIn]).
  factory ServerUserSettings.fromJson(
    Map<String, dynamic> json, {
    bool memoryDefault = false,
  }) {
    final ui = _coerceJsonMap(json['ui']);
    final uiSystem = normalizeServerSettingText(ui?['system']);
    final rootSystem = normalizeServerSettingText(json['system']);
    final params = _coerceJsonMap(json['params']);
    final memorySetting = memorySettingIn(json);

    return ServerUserSettings(
      systemPrompt: uiSystem ?? rootSystem,
      memoryEnabled: memorySetting ?? memoryDefault,
      memorySetting: memorySetting,
      defaultModelIds: _coerceStringList(ui?['models']),
      pinnedModelIds: _coerceUniqueStringList(ui?['pinnedModels']),
      reasoningEffort: normalizeServerSettingText(params?['reasoning_effort']),
      notificationEnabled:
          _coerceBool(ui?['notificationEnabled']) ??
          _coerceBool(json['notificationEnabled']),
      notificationSound:
          _coerceBool(ui?['notificationSound']) ??
          _coerceBool(json['notificationSound']),
      notificationSoundAlways:
          _coerceBool(ui?['notificationSoundAlways']) ??
          _coerceBool(json['notificationSoundAlways']),
    );
  }

  ServerUserSettings copyWith({
    Object? systemPrompt = _serverUserSettingsUnset,
    bool? memoryEnabled,
    bool? memorySetting,
    List<String>? defaultModelIds,
    List<String>? pinnedModelIds,
    Object? reasoningEffort = _serverUserSettingsUnset,
    bool? notificationEnabled,
    bool? notificationSound,
    bool? notificationSoundAlways,
  }) {
    return ServerUserSettings(
      systemPrompt: systemPrompt == _serverUserSettingsUnset
          ? this.systemPrompt
          : systemPrompt as String?,
      memoryEnabled: memoryEnabled ?? this.memoryEnabled,
      memorySetting: memorySetting ?? this.memorySetting,
      defaultModelIds: defaultModelIds ?? this.defaultModelIds,
      pinnedModelIds: pinnedModelIds ?? this.pinnedModelIds,
      reasoningEffort: reasoningEffort == _serverUserSettingsUnset
          ? this.reasoningEffort
          : reasoningEffort as String?,
      notificationEnabled: notificationEnabled ?? this.notificationEnabled,
      notificationSound: notificationSound ?? this.notificationSound,
      notificationSoundAlways:
          notificationSoundAlways ?? this.notificationSoundAlways,
    );
  }
}

const Object _serverUserSettingsUnset = Object();

/// The Memory setting in [settings], as `/api/v1/users/user/settings` gives
/// them (the account's own, else one the server's Interface defaults hold),
/// or null when there is none: Open WebUI's web client then follows the
/// server's default.
bool? memorySettingIn(Map<String, dynamic>? settings) =>
    _coerceBool(_coerceJsonMap(settings?['ui'])?['memory']);

Map<String, dynamic>? _coerceJsonMap(dynamic value) {
  if (value is Map<String, dynamic>) {
    return value;
  }
  if (value is Map) {
    return value.map((key, entryValue) => MapEntry(key.toString(), entryValue));
  }
  return null;
}

/// A text setting (the system prompt, the reasoning effort) as it is saved
/// and read: trimmed, and null when empty or not text.
String? normalizeServerSettingText(Object? value) {
  if (value is! String) {
    return null;
  }
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

bool? _coerceBool(dynamic value) {
  if (value is bool) {
    return value;
  }
  if (value is num) {
    return value != 0;
  }
  if (value is String) {
    switch (value.trim().toLowerCase()) {
      case 'true':
      case '1':
      case 'yes':
        return true;
      case 'false':
      case '0':
      case 'no':
        return false;
    }
  }
  return null;
}

List<String> _coerceStringList(dynamic value) {
  if (value is! List) {
    return const <String>[];
  }
  return List<String>.unmodifiable(
    value
        .map((entry) => entry.toString().trim())
        .where((entry) => entry.isNotEmpty),
  );
}

List<String> _coerceUniqueStringList(dynamic value) {
  final entries = _coerceStringList(value);
  if (entries.isEmpty) {
    return const <String>[];
  }

  final uniqueEntries = <String>[];
  final seen = <String>{};
  for (final entry in entries) {
    if (seen.add(entry)) {
      uniqueEntries.add(entry);
    }
  }
  return List<String>.unmodifiable(uniqueEntries);
}
