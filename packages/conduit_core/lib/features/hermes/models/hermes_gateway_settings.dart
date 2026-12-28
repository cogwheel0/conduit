/// The Hermes gateway settings Conduit edits (Settings › Hermes Agent):
/// the keys of the gateway's `config.yaml` it reads and writes, and the
/// rules a change follows.
///
/// The gateway's PUT `/api/config` stores whatever it is sent (no type or
/// range check), answers `{ok: true}` even where a package manager keeps it
/// from saving, and its reads carry no version. So every value is checked
/// here before it is sent, and a change's outcome is decided from a read
/// made after it, never from the gateway's answer. Its reads also carry
/// secrets (`delegation.api_key`, `auxiliary.*.api_key`): only the keys
/// listed in [hermesGatewaySettings] are ever taken out of one.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';

/// What kind of control a setting is.
enum HermesGatewaySettingKind {
  /// On or off.
  toggle,

  /// One of a list of names.
  choice,

  /// A whole number within bounds.
  number,

  /// A list of commands, replaced whole on every change.
  commandList,
}

/// One setting: its key in the gateway's config and its rules.
@immutable
final class HermesGatewaySettingSpec {
  const HermesGatewaySettingSpec(
    this.key,
    this.kind, {
    this.choices = const <String>[],
    this.min,
    this.max,
    this.zeroIsAutomatic = false,
  });

  /// The dotted key in `config.yaml` (`approvals.mode`).
  final String key;
  final HermesGatewaySettingKind kind;

  /// A choice's fixed names; empty when they come from the gateway
  /// (time zones, personalities).
  final List<String> choices;

  /// A number's bounds, inclusive.
  final int? min;
  final int? max;

  /// A number whose 0 means "the gateway decides" (allowed beside the
  /// bounds).
  final bool zeroIsAutomatic;
}

/// The keys of the settings (the one place they are named).
abstract final class HermesGatewaySettingKeys {
  static const personality = 'display.personality';
  static const timezone = 'timezone';
  static const showReasoning = 'display.show_reasoning';

  /// What Hermes's own apps read before [showReasoning], and what
  /// `/reasoning show` and `hide` write. The setting shows the one that
  /// counts and changes both, as in Hermes Desktop.
  static const showReasoningLocally = 'display.platforms.cli.show_reasoning';
  static const imageInputMode = 'agent.image_input_mode';
  static const approvalMode = 'approvals.mode';
  static const approvalTimeout = 'approvals.timeout';
  static const commandAllowlist = 'command_allowlist';
  static const redactSecrets = 'security.redact_secrets';
  static const checkpoints = 'checkpoints.enabled';
  static const autoArchive = 'sessions.auto_archive';
  static const autoArchiveDays = 'sessions.auto_archive_days';

  /// The context window override; the gateway's GET `/api/config` gives
  /// `model.context_length` under this name, 0 for automatic.
  static const contextLength = 'model_context_length';
  static const reasoningEffort = 'agent.reasoning_effort';
  static const serviceTier = 'agent.service_tier';
}

/// The settings, in the order they are shown.
const List<HermesGatewaySettingSpec> hermesGatewaySettings = [
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.personality,
    HermesGatewaySettingKind.choice,
  ),
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.timezone,
    HermesGatewaySettingKind.choice,
  ),
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.showReasoning,
    HermesGatewaySettingKind.toggle,
  ),
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.imageInputMode,
    HermesGatewaySettingKind.choice,
    choices: ['auto', 'native', 'text'],
  ),
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.approvalMode,
    HermesGatewaySettingKind.choice,
    choices: ['manual', 'smart', 'off'],
  ),
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.approvalTimeout,
    HermesGatewaySettingKind.number,
    min: 1,
    max: 3600,
  ),
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.commandAllowlist,
    HermesGatewaySettingKind.commandList,
  ),
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.redactSecrets,
    HermesGatewaySettingKind.toggle,
  ),
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.checkpoints,
    HermesGatewaySettingKind.toggle,
  ),
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.autoArchive,
    HermesGatewaySettingKind.toggle,
  ),
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.autoArchiveDays,
    HermesGatewaySettingKind.number,
    min: 1,
    max: 3650,
  ),
  // The default model's (Model).
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.contextLength,
    HermesGatewaySettingKind.number,
    min: 1024,
    max: 10000000,
    zeroIsAutomatic: true,
  ),
  // Absent ('') until set: Hermes then uses medium.
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.reasoningEffort,
    HermesGatewaySettingKind.choice,
    choices: [
      '',
      'none',
      'minimal',
      'low',
      'medium',
      'high',
      'xhigh',
      'max',
      'ultra',
    ],
  ),
  // Every tier the gateway takes; Conduit offers '' and 'fast', and shows
  // the others as they are stored.
  HermesGatewaySettingSpec(
    HermesGatewaySettingKeys.serviceTier,
    HermesGatewaySettingKind.choice,
    choices: ['', 'normal', 'fast', 'auto', 'cold', 'priority', 'ultrafast'],
  ),
];

/// The spec for [key], or null for a key Conduit does not edit.
HermesGatewaySettingSpec? hermesGatewaySettingSpec(String key) {
  for (final spec in hermesGatewaySettings) {
    if (spec.key == key) return spec;
  }
  return null;
}

/// The personalities Hermes ships (`hermes_cli/personality.py`
/// `BUILTIN_PERSONALITIES`); a config's own `agent.personalities` are added
/// to them.
const List<String> hermesBuiltinPersonalities = [
  'helpful',
  'concise',
  'technical',
  'creative',
  'teacher',
  'kawaii',
  'catgirl',
  'pirate',
  'shakespeare',
  'surfer',
  'noir',
  'uwu',
  'philosopher',
  'hype',
];

/// A setting's value as the gateway holds it: a bool, an int, a string or
/// a list of strings, or [unreadable] when what it holds is not of the
/// setting's kind (shown as such, never coerced and written back).
///
/// An unreadable value carries a [fingerprint] of what the gateway holds,
/// so a change made where it was shown is refused if the gateway now holds
/// another unreadable value. It is a hash of the one key's own value; the
/// keys listed here are display, safety, archiving and model-default
/// choices, never credentials, so it carries no secret.
@immutable
final class HermesGatewaySettingValue {
  const HermesGatewaySettingValue._(
    this.raw, {
    this.unreadable = false,
    this.fingerprint,
  });

  const HermesGatewaySettingValue.flag(bool value) : this._(value);
  const HermesGatewaySettingValue.number(int value) : this._(value);
  const HermesGatewaySettingValue.text(String value) : this._(value);
  HermesGatewaySettingValue.items(List<String> value)
    : this._(List<String>.unmodifiable(value));
  const HermesGatewaySettingValue.unreadableAs(String fingerprint)
    : this._(null, unreadable: true, fingerprint: fingerprint);

  /// What the gateway holds for a setting, not of its kind.
  factory HermesGatewaySettingValue.unreadableFrom(Object? stored) =>
      HermesGatewaySettingValue.unreadableAs(
        sha256
            .convert(utf8.encode(jsonEncode(stored)))
            .toString()
            .substring(0, 16),
      );

  /// `bool`, `int`, `String` or `List<String>`; null when [unreadable].
  final Object? raw;
  final bool unreadable;

  /// For an unreadable value: which one it is.
  final String? fingerprint;

  bool? get flag => raw is bool ? raw as bool : null;
  int? get number => raw is int ? raw as int : null;
  String? get text => raw is String ? raw as String : null;
  List<String>? get items => raw is List<String> ? raw as List<String> : null;

  @override
  bool operator ==(Object other) {
    if (other is! HermesGatewaySettingValue) return false;
    if (unreadable || other.unreadable) {
      return unreadable == other.unreadable && fingerprint == other.fingerprint;
    }
    final (a, b) = (raw, other.raw);
    if (a is List<String> && b is List<String>) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) return false;
      }
      return true;
    }
    return a == b;
  }

  @override
  int get hashCode => unreadable
      ? fingerprint.hashCode
      : raw is List<String>
      ? Object.hashAll(raw as List<String>)
      : raw.hashCode;

  @override
  String toString() =>
      unreadable ? 'HermesGatewaySettingValue(unreadable)' : 'Value($raw)';
}

/// One setting as read: its value and, for a choice, the names it can take.
@immutable
final class HermesGatewaySetting {
  const HermesGatewaySetting({
    required this.key,
    required this.value,
    this.choices = const <String>[],
  });

  final String key;
  final HermesGatewaySettingValue value;
  final List<String> choices;
}

/// Why a value cannot be sent.
enum HermesGatewaySettingProblem {
  /// A time zone the gateway does not list.
  timeZoneUnknown,

  /// A number outside the setting's bounds, or not a whole number.
  outOfRange,

  /// A command that is empty, spans lines, or is listed twice.
  commandInvalid,

  /// A name the setting does not take, or a value of another kind.
  notAllowed,
}

/// The settings read only from the config as written
/// (`GET /api/config?include_defaults=false`), never from [config]: their
/// values are sent back whole, and the merged read expands each `${NAME}`
/// reference to its value, which Hermes keeps as a reference again only
/// where it is unchanged at the same place. So a list built from the
/// merged read writes a secret as plain text once an item moves.
const hermesGatewaySettingsReadAsWritten = {
  HermesGatewaySettingKeys.commandAllowlist,
};

/// Reads the settings out of the gateway's `GET /api/config` reply
/// ([config], merged with defaults), those in
/// [hermesGatewaySettingsReadAsWritten] out of [asWritten] (the config as
/// written), with each choice's names: the time zones from [timeZones] (the
/// schema's `timezone` options). Nothing else of either is kept.
List<HermesGatewaySetting> readHermesGatewaySettings(
  Map<String, Object?> config, {
  required Map<String, Object?> asWritten,
  required List<String> timeZones,
}) {
  final custom = switch (_at(config, 'agent.personalities')) {
    final Map<Object?, Object?> named =>
      named.keys.whereType<String>().toList(),
    _ => const <String>[],
  };
  return [
    for (final spec in hermesGatewaySettings)
      _settingFrom(
        spec,
        hermesGatewaySettingsReadAsWritten.contains(spec.key)
            ? _asWritten(spec, asWritten)
            : _inEffect(config, spec.key),
        timeZones,
        custom,
      ),
  ];
}

HermesGatewaySetting _settingFrom(
  HermesGatewaySettingSpec spec,
  Object? stored,
  List<String> timeZones,
  List<String> customPersonalities,
) {
  final value = _valueOf(spec, stored);
  var choices = spec.choices;
  if (spec.key == HermesGatewaySettingKeys.timezone) {
    choices = ['', ...timeZones.where((z) => z.isNotEmpty)];
  } else if (spec.key == HermesGatewaySettingKeys.personality) {
    choices = [
      '',
      ...hermesBuiltinPersonalities,
      ...customPersonalities.where(
        (p) => p.isNotEmpty && !hermesBuiltinPersonalities.contains(p),
      ),
    ];
    // A personality only the gateway's own setup knows is still its name.
    final current = value.text;
    if (current != null && current.isNotEmpty && !choices.contains(current)) {
      choices = [...choices, current];
    }
  }
  final shown = switch (value.text) {
    final text?
        when spec.kind == HermesGatewaySettingKind.choice &&
            !choices.contains(text) =>
      HermesGatewaySettingValue.unreadableFrom(text),
    _ => value,
  };
  return HermesGatewaySetting(
    key: spec.key,
    value: shown,
    choices: List<String>.unmodifiable(choices),
  );
}

HermesGatewaySettingValue _valueOf(
  HermesGatewaySettingSpec spec,
  Object? stored,
) {
  switch (spec.kind) {
    case HermesGatewaySettingKind.toggle:
      return stored is bool
          ? HermesGatewaySettingValue.flag(stored)
          : HermesGatewaySettingValue.unreadableFrom(stored);
    case HermesGatewaySettingKind.choice:
      // A blank personality or time zone may be stored as null, and an
      // effort never set is absent.
      if (stored == null &&
          (spec.choices.isEmpty || spec.choices.contains(''))) {
        return const HermesGatewaySettingValue.text('');
      }
      return stored is String
          ? HermesGatewaySettingValue.text(stored)
          : HermesGatewaySettingValue.unreadableFrom(stored);
    case HermesGatewaySettingKind.number:
      if (stored is int) return HermesGatewaySettingValue.number(stored);
      if (stored is double && stored == stored.truncateToDouble()) {
        return HermesGatewaySettingValue.number(stored.toInt());
      }
      return HermesGatewaySettingValue.unreadableFrom(stored);
    case HermesGatewaySettingKind.commandList:
      if (stored is List && stored.every((item) => item is String)) {
        return HermesGatewaySettingValue.items(stored.cast<String>());
      }
      return HermesGatewaySettingValue.unreadableFrom(stored);
  }
}

/// What the config as written holds for [spec]: a key it doesn't hold
/// (most installs, for the always-allowed commands) is what Hermes then
/// uses, by the setting's kind; a value it does hold, as it is.
Object? _asWritten(
  HermesGatewaySettingSpec spec,
  Map<String, Object?> asWritten,
) {
  final parts = spec.key.split('.');
  Object? holder = asWritten;
  for (final part in parts.take(parts.length - 1)) {
    holder = holder is Map ? holder[part] : null;
  }
  if (holder is Map && holder.containsKey(parts.last)) {
    return holder[parts.last];
  }
  return switch (spec.kind) {
    HermesGatewaySettingKind.commandList => const <Object?>[],
    // No other kind is read as written yet; one that is states its own.
    _ => null,
  };
}

Object? _inEffect(Map<String, Object?> config, String key) =>
    (key == HermesGatewaySettingKeys.showReasoning
        ? _at(config, HermesGatewaySettingKeys.showReasoningLocally)
        : null) ??
    _at(config, key);

Object? _at(Map<String, Object?> config, String key) {
  Object? node = config;
  for (final part in key.split('.')) {
    if (node is! Map) return null;
    node = node[part];
  }
  return node;
}

/// Why [value] cannot be sent for [setting] (as last read), or null when
/// it can.
HermesGatewaySettingProblem? hermesGatewaySettingProblem(
  HermesGatewaySetting setting,
  HermesGatewaySettingValue value,
) {
  final spec = hermesGatewaySettingSpec(setting.key);
  if (spec == null || value.unreadable) {
    return HermesGatewaySettingProblem.notAllowed;
  }
  switch (spec.kind) {
    case HermesGatewaySettingKind.toggle:
      return value.flag == null ? HermesGatewaySettingProblem.notAllowed : null;
    case HermesGatewaySettingKind.choice:
      final text = value.text;
      if (text == null) return HermesGatewaySettingProblem.notAllowed;
      if (setting.choices.contains(text)) return null;
      return spec.key == HermesGatewaySettingKeys.timezone
          ? HermesGatewaySettingProblem.timeZoneUnknown
          : HermesGatewaySettingProblem.notAllowed;
    case HermesGatewaySettingKind.number:
      final number = value.number;
      if (number == 0 && spec.zeroIsAutomatic) return null;
      if (number == null ||
          (spec.min != null && number < spec.min!) ||
          (spec.max != null && number > spec.max!)) {
        return HermesGatewaySettingProblem.outOfRange;
      }
      return null;
    case HermesGatewaySettingKind.commandList:
      final items = value.items;
      if (items == null) return HermesGatewaySettingProblem.notAllowed;
      final seen = <String>{};
      for (final item in items) {
        if (item.trim().isEmpty ||
            item != item.trim() ||
            item.contains('\n') ||
            item.contains('\r') ||
            !seen.add(item)) {
          return HermesGatewaySettingProblem.commandInvalid;
        }
      }
      return null;
  }
}

/// The body PUT `/api/config` merges for one setting: only its own key, and
/// for [HermesGatewaySettingKeys.showReasoning] the one read before it.
Map<String, Object?> hermesGatewaySettingPatch(
  String key,
  HermesGatewaySettingValue value,
) {
  if (key == HermesGatewaySettingKeys.showReasoning) {
    return {
      'display': {
        'show_reasoning': value.raw,
        'platforms': {
          'cli': {'show_reasoning': value.raw},
        },
      },
    };
  }
  Object? node = value.raw;
  for (final part in key.split('.').reversed) {
    node = <String, Object?>{part: node};
  }
  return node! as Map<String, Object?>;
}

/// How a change ended.
enum HermesGatewaySettingOutcome { made, refused, unknown }

/// Why a change was refused, or what is known of one whose outcome is not.
enum HermesGatewaySettingReason {
  /// The value had changed on the gateway since it was shown: nothing was
  /// sent.
  changedElsewhere,

  /// The gateway answered but kept the old value (a package-managed
  /// install skips the save and still says ok).
  notStored,

  /// The value cannot be sent ([HermesGatewaySettingProblem]).
  timeZoneUnknown,
  outOfRange,
  commandInvalid,
  notAllowed,

  /// The gateway refused the request, or it could not be asked first.
  failed,

  /// The outcome is not known and the gateway could not be read again.
  unverified,
}

/// A change's end: its outcome, why, and the setting as read after it
/// (null when no read came).
@immutable
final class HermesGatewaySettingChange {
  const HermesGatewaySettingChange(this.outcome, {this.reason, this.setting});

  final HermesGatewaySettingOutcome outcome;
  final HermesGatewaySettingReason? reason;
  final HermesGatewaySetting? setting;
}

/// How the request that sent a change ended.
enum HermesGatewaySettingSend {
  /// A 2xx answer (which proves nothing about what was kept).
  answered,

  /// A 4xx answer: the gateway refused it.
  refused,

  /// No answer, or a 5xx: it may or may not have been applied.
  unknown,
}

/// A change's outcome, decided from the read made after it ([after]: the
/// value then) and never from the gateway's answer alone: the asked value
/// read back is made; the value it replaced read back after an answer is
/// not stored; anything else, or no answer, is not known.
HermesGatewaySettingChange hermesGatewaySettingOutcome({
  required HermesGatewaySettingSend send,
  required HermesGatewaySettingValue asked,
  required HermesGatewaySettingValue before,
  required HermesGatewaySetting? after,
}) {
  if (send == HermesGatewaySettingSend.refused) {
    return HermesGatewaySettingChange(
      HermesGatewaySettingOutcome.refused,
      reason: HermesGatewaySettingReason.failed,
      setting: after,
    );
  }
  if (after == null) {
    return const HermesGatewaySettingChange(
      HermesGatewaySettingOutcome.unknown,
      reason: HermesGatewaySettingReason.unverified,
    );
  }
  if (after.value == asked) {
    return HermesGatewaySettingChange(
      HermesGatewaySettingOutcome.made,
      setting: after,
    );
  }
  if (send == HermesGatewaySettingSend.answered && after.value == before) {
    return HermesGatewaySettingChange(
      HermesGatewaySettingOutcome.refused,
      reason: HermesGatewaySettingReason.notStored,
      setting: after,
    );
  }
  return HermesGatewaySettingChange(
    HermesGatewaySettingOutcome.unknown,
    setting: after,
  );
}

/// The refusal reason for [problem].
HermesGatewaySettingReason hermesGatewaySettingProblemReason(
  HermesGatewaySettingProblem problem,
) => switch (problem) {
  HermesGatewaySettingProblem.timeZoneUnknown =>
    HermesGatewaySettingReason.timeZoneUnknown,
  HermesGatewaySettingProblem.outOfRange =>
    HermesGatewaySettingReason.outOfRange,
  HermesGatewaySettingProblem.commandInvalid =>
    HermesGatewaySettingReason.commandInvalid,
  HermesGatewaySettingProblem.notAllowed =>
    HermesGatewaySettingReason.notAllowed,
};
