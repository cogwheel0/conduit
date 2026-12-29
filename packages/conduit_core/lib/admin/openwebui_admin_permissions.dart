/// Permissions as the admin panel edits them, a group's and the defaults
/// every user has: the switches drawn from what the server returns, what
/// each one's members already get elsewhere, the merge a save writes, the
/// switches that ask first and those hidden with their server feature.
/// Pure Dart; the reads are in the API service.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:conduit_core/models/backend_config.dart';

/// The sections in the web's order; any other section the server returns
/// follows them, as it comes.
const openWebUiPermissionSections = <String>[
  'workspace',
  'sharing',
  'access_grants',
  'chat',
  'features',
  'settings',
];

/// Switches that let members reach beyond their own chats, run code or
/// publish: turning one on asks first. Every `sharing.public_*` is one too.
const _sensitive = <String>{
  'workspace.tools',
  'workspace.skills',
  'workspace.models_hidden',
  'features.code_interpreter',
  'features.api_keys',
  'features.automations',
  'features.webhooks',
  'chat.system_prompt',
  'chat.valves',
  'sharing.open_chats',
};

bool openWebUiPermissionSensitive(String path) =>
    _sensitive.contains(path) || path.startsWith('sharing.public_');

/// One switch of a group's permissions.
final class OpenWebUiPermissionEntry {
  const OpenWebUiPermissionEntry({
    required this.section,
    required this.key,
    required this.own,
    required this.granted,
  });

  final String section;
  final String key;

  /// The group's own value as stored; null when it doesn't set it (then
  /// it grants nothing here).
  final bool? own;

  /// Its members get it anyway, from the defaults or a parent group: a
  /// group can only grant, so turning it off here doesn't take it away.
  final bool granted;

  String get path => '$section.$key';
  bool get sensitive => openWebUiPermissionSensitive(path);
}

/// The switches to draw for a group: every leaf of what it inherits (the
/// server's preview), filled from the defaults read for a server that
/// doesn't fill it (0.12), then any leaf only the group has. A leaf of the
/// group's own that isn't true or false (a value this app doesn't know) is
/// kept by a save but not drawn; an inherited one draws as not granted.
List<OpenWebUiPermissionEntry> openWebUiPermissionEntries({
  required Map<String, Object?> own,
  required Map<String, Object?> inherited,
  required Map<String, Object?> defaults,
}) {
  final baseline = _fill(inherited, defaults);
  final sections = <String>[
    ...openWebUiPermissionSections,
    for (final s in [...baseline.keys, ...own.keys])
      if (!openWebUiPermissionSections.contains(s)) s,
  ];
  final entries = <OpenWebUiPermissionEntry>[];
  final seen = <(String, String)>{};
  for (final section in sections) {
    final granted = _section(baseline, section);
    final mine = _section(own, section);
    for (final key in [...granted.keys, ...mine.keys]) {
      final value = mine[key];
      final inheritedValue = switch (granted[key]) {
        final bool b => b,
        _ => null,
      };
      if (value is! bool?) continue;
      if (value == null && inheritedValue == null) continue;
      if (!seen.add((section, key))) continue;
      entries.add(
        OpenWebUiPermissionEntry(
          section: section,
          key: key,
          own: value,
          granted: inheritedValue ?? false,
        ),
      );
    }
  }
  return List.unmodifiable(entries);
}

/// What a save sends: the group's permissions as just read, with only the
/// switches changed written into them (`(section, key)` → value; a name
/// may hold a dot). Everything else, unknown keys and values included,
/// goes back as it was; a section the group never had gains only the
/// switches changed.
Map<String, Object?> mergeOpenWebUiPermissions(
  Map<String, Object?> stored,
  Map<(String, String), bool> changes,
) {
  final out = <String, Object?>{
    for (final e in stored.entries)
      e.key: e.value is Map
          ? Map<String, Object?>.from(e.value! as Map)
          : e.value,
  };
  for (final change in changes.entries) {
    final (section, key) = change.key;
    final current = out[section];
    final into = current is Map<String, Object?>
        ? current
        : <String, Object?>{};
    into[key] = change.value;
    out[section] = into;
  }
  return out;
}

/// The sensitive switches `changes` turns on, in the editor's order (by
/// section, then as given): a save of these asks first. Turning one off
/// doesn't.
List<String> openWebUiSensitiveTurnedOn(Map<String, bool> changes) {
  int order(String path) {
    final i = openWebUiPermissionSections.indexOf(path.split('.').first);
    return i < 0 ? openWebUiPermissionSections.length : i;
  }

  final on = [
    for (final e in changes.entries)
      if (e.value && openWebUiPermissionSensitive(e.key)) e.key,
  ];
  final indexed = on.indexed.toList()
    ..sort((a, b) {
      final bySection = order(a.$2).compareTo(order(b.$2));
      return bySection != 0 ? bySection : a.$1.compareTo(b.$1);
    });
  return [for (final (_, path) in indexed) path];
}

Map<String, Object?> _section(Map<String, Object?> m, String section) {
  final v = m[section];
  return v is Map ? Map<String, Object?>.from(v) : const {};
}

/// `inherited` with what it lacks taken from `defaults`, as the server's
/// own fill does (never overriding what is there).
Map<String, Object?> _fill(
  Map<String, Object?> inherited,
  Map<String, Object?> defaults,
) {
  final out = <String, Object?>{
    for (final e in inherited.entries)
      e.key: e.value is Map
          ? Map<String, Object?>.from(e.value! as Map)
          : e.value,
  };
  for (final e in defaults.entries) {
    final have = out[e.key];
    if (have is Map<String, Object?> && e.value is Map) {
      for (final leaf in (e.value! as Map).entries) {
        have.putIfAbsent('${leaf.key}', () => leaf.value);
      }
    } else {
      out.putIfAbsent(e.key, () => e.value);
    }
  }
  return out;
}

/// The defaults' switches: each its stored value, as the server returns
/// them (a key its model lacks, such as `sharing.automations` on 0.13.5,
/// isn't returned, so isn't drawn). Nothing grants them elsewhere: they
/// are what every user starts from.
List<OpenWebUiPermissionEntry> openWebUiDefaultPermissionEntries(
  Map<String, Object?> defaults,
) => openWebUiPermissionEntries(
  own: defaults,
  inherited: const {},
  defaults: const {},
);

/// What a defaults save sends: the defaults as just read with only the
/// switches changed written in, every section kept (the server replaces
/// the whole object and refuses a body without all six). Keys the server
/// returned go back as they were; none is added, so a change to a key the
/// read lacks is dropped.
Map<String, Object?> openWebUiDefaultPermissionsBody(
  Map<String, Object?> read,
  Map<(String, String), bool> changes,
) => {
  for (final section in openWebUiPermissionSections)
    section: const <String, Object?>{},
  ...mergeOpenWebUiPermissions(read, {
    for (final c in changes.entries)
      if (_section(read, c.key.$1).containsKey(c.key.$2)) c.key: c.value,
  }),
};

/// A version of permissions as read, for a save's changed-elsewhere check
/// where the server keeps none: a digest of their canonical JSON (keys in
/// order), so it moves with any change to any value and not with key
/// order. Fits in 53 bits, so every client reads it exactly.
int openWebUiPermissionsVersion(Map<String, Object?> permissions) {
  Object? canonical(Object? v) => switch (v) {
    final Map<Object?, Object?> m => {
      for (final k in (m.keys.map((k) => '$k').toList()..sort()))
        k: canonical(m[k]),
    },
    final List<Object?> l => [for (final e in l) canonical(e)],
    _ => v,
  };
  final bytes = sha256.convert(utf8.encode(jsonEncode(canonical(permissions))));
  var version = 0;
  for (final b in bytes.bytes.take(7)) {
    version = (version << 8) | b;
  }
  return version & ((1 << 53) - 1);
}

/// The switches the web hides because their server feature is off, for
/// the flags this app reads ([BackendConfig]): hidden only when the
/// active server's config says the feature is off; not said, or said for
/// another server, they're shown.
/// Each server feature flag (`/api/config`'s `features`) and the switches
/// the web hides while it is off (`Groups/Permissions.svelte`).
const _hiddenBy = <String, List<(String, String)>>{
  'enable_web_search': [('features', 'web_search')],
  'enable_message_rating': [('chat', 'rate_response')],
  'enable_user_webhooks': [('features', 'webhooks')],
  'enable_code_interpreter': [('features', 'code_interpreter')],
  'enable_automations': [('features', 'automations'), ('sharing', 'automations')],
  'enable_calendar': [('features', 'calendar'), ('sharing', 'public_calendars')],
  'enable_artifacts': [
    ('features', 'artifacts'),
    ('sharing', 'artifacts'),
    ('sharing', 'public_artifacts'),
  ],
  'enable_tools': [
    ('workspace', 'tools'),
    ('workspace', 'tools_import'),
    ('workspace', 'tools_export'),
  ],
  'enable_notes': [
    ('features', 'notes'),
    ('sharing', 'notes'),
    ('sharing', 'public_notes'),
  ],
  'enable_folders': [('features', 'folders'), ('sharing', 'folders')],
  'enable_api_keys': [('features', 'api_keys')],
  // The web shows encrypted channels only with channels on too.
  'enable_channels': [('features', 'channels'), ('features', 'encrypted_channels')],
  'enable_encrypted_channels': [('features', 'encrypted_channels')],
  'enable_image_generation': [('features', 'image_generation')],
  'enable_video_generation': [('features', 'video_generation')],
  'enable_memories': [('features', 'memories')],
  'enable_subagents': [('features', 'subagents')],
};

/// The switches hidden by a server's features as `/api/config` reports
/// them: only a flag that says `false` hides; one not reported, or not true
/// or false, leaves its switches shown.
Set<(String, String)> openWebUiPermissionsHiddenByFeatures(
  Map<String, Object?> features,
) => {
  for (final e in _hiddenBy.entries)
    if (features[e.key] == false) ...e.value,
};

Set<(String, String)> openWebUiPermissionsHidden({
  required BackendConfig? config,
  required String? activeServerId,
}) {
  if (config == null ||
      activeServerId == null ||
      config.serverId != activeServerId) {
    return const {};
  }
  return {
    if (config.enableWebSearch == false) ('features', 'web_search'),
    if (config.enableMessageRating == false) ('chat', 'rate_response'),
    if (config.enableUserWebhooks == false) ('features', 'webhooks'),
    if (config.enableCodeInterpreter == false) ('features', 'code_interpreter'),
    if (config.enableAutomations == false) ...{
      ('features', 'automations'),
      ('sharing', 'automations'),
    },
    if (config.enableCalendar == false) ...{
      ('features', 'calendar'),
      ('sharing', 'public_calendars'),
    },
    if (config.enableArtifacts == false) ...{
      ('features', 'artifacts'),
      ('sharing', 'artifacts'),
      ('sharing', 'public_artifacts'),
    },
  };
}
