/// A group's permissions as the admin panel edits them: the switches drawn
/// from what the server returns, what each one's members already get
/// elsewhere, the sparse merge a save writes, and the switches that ask
/// first. Pure Dart; the reads are in the API service.
library;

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
