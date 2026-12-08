import 'package:conduit_core/admin/openwebui_admin_users.dart'
    show openWebUiEmailFormatValid;

/// The kinds of value an admin setting Conduit edits takes.
enum OpenWebUiAdminSettingKind {
  /// A switch: `true` or `false`.
  flag,

  /// Free text; empty means the server's own (sent as null).
  text,

  /// An email address, or empty for none (sent as null).
  email,

  /// `pending`, `user` or `admin`.
  role,

  /// A group's id, or empty for none (sent as `''`, as the server stores it).
  group,

  /// A whole number above 0, or empty for none: sent as a number, or null
  /// (the server takes no string for its character limits, and stores the
  /// folder file count's null as `''`).
  limit,

  /// Where a model answers a mention at a channel's top level: `thread` or
  /// `channel`.
  responseMode,

  /// The server's public address: free text, sent as typed, empty as `''`
  /// (the server takes no null for it).
  url,

  /// Model ids, in order: stored as one comma-joined string, read as the
  /// server's readers split it (trimmed, empties dropped), each once.
  modelIds,
}

/// The objects the admin settings come from, each read and saved whole on
/// its own route: the admin config (`/api/v1/auths/admin/config`) and the
/// models config (`/api/v1/configs/models`). A save changes one of them.
enum OpenWebUiAdminSettingsObject { config, models }

/// The object [key] belongs to.
OpenWebUiAdminSettingsObject openWebUiAdminSettingObject(String key) =>
    _modelsKeys.contains(key)
    ? OpenWebUiAdminSettingsObject.models
    : OpenWebUiAdminSettingsObject.config;

const Set<String> _modelsKeys = {'DEFAULT_MODELS', 'DEFAULT_PINNED_MODELS'};

/// The admin settings Conduit edits in Open WebUI's admin config
/// (`GET/POST /api/v1/auths/admin/config`), by the server's own field
/// names, in the order they are shown.
const Map<String, OpenWebUiAdminSettingKind> openWebUiAdminSettingKinds = {
  'ENABLE_SIGNUP': OpenWebUiAdminSettingKind.flag,
  'DEFAULT_USER_ROLE': OpenWebUiAdminSettingKind.role,
  'DEFAULT_GROUP_ID': OpenWebUiAdminSettingKind.group,
  'PENDING_USER_OVERLAY_TITLE': OpenWebUiAdminSettingKind.text,
  'PENDING_USER_OVERLAY_CONTENT': OpenWebUiAdminSettingKind.text,
  'SHOW_ADMIN_DETAILS': OpenWebUiAdminSettingKind.flag,
  'ADMIN_EMAIL': OpenWebUiAdminSettingKind.email,
  'ENABLE_COMMUNITY_SHARING': OpenWebUiAdminSettingKind.flag,
  'ENABLE_MESSAGE_RATING': OpenWebUiAdminSettingKind.flag,
  'ENABLE_FOLDERS': OpenWebUiAdminSettingKind.flag,
  'FOLDER_MAX_FILE_COUNT': OpenWebUiAdminSettingKind.limit,
  'ENABLE_MEMORIES': OpenWebUiAdminSettingKind.flag,
  'ENABLE_MEMORY_SYSTEM_CONTEXT': OpenWebUiAdminSettingKind.flag,
  'ENABLE_SKILL_LAZY_LOADING': OpenWebUiAdminSettingKind.flag,
  'SKILL_CONTENT_MAX_CHARS': OpenWebUiAdminSettingKind.limit,
  'SKILL_PREVIEW_MAX_CHARS': OpenWebUiAdminSettingKind.limit,
  'VIEW_CHAT_MAX_CHARS': OpenWebUiAdminSettingKind.limit,
  'TOOL_OUTPUT_MAX_CHARS': OpenWebUiAdminSettingKind.limit,
  'ENABLE_NOTES': OpenWebUiAdminSettingKind.flag,
  'ENABLE_COMMENTS': OpenWebUiAdminSettingKind.flag,
  'ENABLE_NOTIFICATIONS': OpenWebUiAdminSettingKind.flag,
  'ENABLE_CHANNELS': OpenWebUiAdminSettingKind.flag,
  'ENABLE_ENCRYPTED_CHANNELS': OpenWebUiAdminSettingKind.flag,
  'CHANNEL_MODEL_RESPONSE_MODE': OpenWebUiAdminSettingKind.responseMode,
  'ENABLE_APPS': OpenWebUiAdminSettingKind.flag,
  'ENABLE_CALENDAR': OpenWebUiAdminSettingKind.flag,
  'ENABLE_AUTOMATIONS': OpenWebUiAdminSettingKind.flag,
  'ENABLE_AUTOMATION_WEBHOOKS': OpenWebUiAdminSettingKind.flag,
  'ENABLE_USER_WEBHOOKS': OpenWebUiAdminSettingKind.flag,
  'ENABLE_USER_STATUS': OpenWebUiAdminSettingKind.flag,
  'RESPONSE_WATERMARK': OpenWebUiAdminSettingKind.text,
  'WEBUI_URL': OpenWebUiAdminSettingKind.url,
  'DEFAULT_MODELS': OpenWebUiAdminSettingKind.modelIds,
  'DEFAULT_PINNED_MODELS': OpenWebUiAdminSettingKind.modelIds,
};

/// The value of a setting that, when a save turns it to that value, asks
/// first: anyone may then create an account, new accounts are admins,
/// everyone signed in (pending accounts too) sees the admin contact, or
/// any encrypted conversation in progress ends for everyone. The channel
/// switches ask whatever the other one holds: it can change elsewhere
/// before the save, and the save checks only the settings it changes.
const Map<String, Object> openWebUiAdminSettingAsksWhen = {
  'ENABLE_SIGNUP': true,
  'DEFAULT_USER_ROLE': 'admin',
  'SHOW_ADMIN_DETAILS': true,
  'ENABLE_CHANNELS': false,
  'ENABLE_ENCRYPTED_CHANNELS': false,
};

/// The admin config's two-step policy fields (`utils/mfa.py`
/// `MFA_CONFIG_KEYS`). A save that holds any of them takes the server's
/// policy lock, and one that changes the policy signs every account on
/// the server out. Never sent: the server keeps them when left out.
const Set<String> openWebUiAdminConfigMfaKeys = {
  'ENABLE_MFA',
  'MFA_ALLOW_OAUTH_BYPASS',
  'MFA_ALLOW_TRUSTED_HEADER_BYPASS',
};

/// Fields of the admin config left out of every save, so the server keeps
/// what it holds: the two-step policy ([openWebUiAdminConfigMfaKeys]), and
/// the interface translations, which the server re-validates and cleans on
/// every save that holds them.
const Set<String> openWebUiAdminConfigLeftOut = {
  ...openWebUiAdminConfigMfaKeys,
  'I18N',
};

/// The roles the server takes as the default role. Any other value is
/// silently not written (`routers/auths.py` `update_admin_config`).
const Set<String> openWebUiAdminRoles = {'pending', 'user', 'admin'};

/// The channel response modes the server takes. Any other value is
/// silently not written (`routers/auths.py` `update_admin_config`).
const Set<String> openWebUiChannelResponseModes = {'thread', 'channel'};

/// Why a value can't be sent for an admin setting.
enum OpenWebUiAdminSettingProblem {
  /// Not a setting Conduit edits.
  unknownKey,

  /// Not of the setting's kind.
  wrongKind,

  /// A role the server doesn't take.
  role,

  /// Not an address the server reads as one.
  email,

  /// Not a whole number above 0 (nor empty, for none).
  number,

  /// A channel response mode the server doesn't take.
  responseMode,

  /// A model id that is empty or holds a comma (the list is stored
  /// comma-joined, so it couldn't be read back).
  modelId,
}

/// The settings Conduit edits, from an admin config read: each one the
/// read holds, as shown (a switch as `bool`, any other as `String`, with
/// null read as `''`), in [openWebUiAdminSettingKinds]' order. A field the
/// read doesn't hold (an older server) is left out, so it isn't drawn.
Map<String, Object> openWebUiAdminSettingsShown(Map<String, Object?> read) => {
  for (final MapEntry(:key, value: kind) in openWebUiAdminSettingKinds.entries)
    if (read.containsKey(key)) key: _shown(kind, read[key]),
};

Object _shown(OpenWebUiAdminSettingKind kind, Object? raw) => switch (kind) {
  OpenWebUiAdminSettingKind.flag => raw == true,
  OpenWebUiAdminSettingKind.modelIds => _ids(
    raw is String ? raw.split(',') : (raw is List ? raw : const []),
  ),
  _ => raw is String ? raw : (raw == null ? '' : '$raw'),
};

/// What is wrong with sending [value] for [key], or null when it can be
/// sent.
OpenWebUiAdminSettingProblem? openWebUiAdminSettingProblem(
  String key,
  Object value,
) {
  final kind = openWebUiAdminSettingKinds[key];
  if (kind == null) return OpenWebUiAdminSettingProblem.unknownKey;
  if (kind == OpenWebUiAdminSettingKind.modelIds) {
    if (value is! List<String>) return OpenWebUiAdminSettingProblem.wrongKind;
    return value.any((id) => id.trim().isEmpty || id.contains(','))
        ? OpenWebUiAdminSettingProblem.modelId
        : null;
  }
  if ((kind == OpenWebUiAdminSettingKind.flag) != (value is bool) ||
      (value is! bool && value is! String)) {
    return OpenWebUiAdminSettingProblem.wrongKind;
  }
  if (kind == OpenWebUiAdminSettingKind.role &&
      !openWebUiAdminRoles.contains(value)) {
    return OpenWebUiAdminSettingProblem.role;
  }
  if (kind == OpenWebUiAdminSettingKind.responseMode &&
      !openWebUiChannelResponseModes.contains(value)) {
    return OpenWebUiAdminSettingProblem.responseMode;
  }
  if (kind == OpenWebUiAdminSettingKind.limit) {
    final typed = (value as String).trim();
    if (typed.isNotEmpty && _limit(typed) == null) {
      return OpenWebUiAdminSettingProblem.number;
    }
  }
  if (kind == OpenWebUiAdminSettingKind.email) {
    final email = (value as String).trim();
    if (email.isNotEmpty && !openWebUiEmailFormatValid(email)) {
      return OpenWebUiAdminSettingProblem.email;
    }
  }
  return null;
}

/// The settings among [seen] (each changed one, with the value shown when
/// it was changed) that [fresh], a read made just before the save, now
/// holds another value for. A save with any is refused with nothing sent.
/// The check is against [fresh] only: the server keeps no version, so a
/// change landing between that read and the write is overwritten, and
/// reads back as made.
Set<String> openWebUiAdminSettingsChangedElsewhere(
  Map<String, Object> seen,
  Map<String, Object?> fresh,
) {
  final now = openWebUiAdminSettingsShown(fresh);
  return {
    for (final MapEntry(:key, :value) in seen.entries)
      if (!_same(now[key], value)) key,
  };
}

/// The admin config to send for [changes] (each a setting Conduit edits
/// and a value [openWebUiAdminSettingProblem] passes): every field of
/// [fresh], a read made just before the save, as read, with only the
/// changed settings replaced, and without the fields in
/// [openWebUiAdminConfigLeftOut].
///
/// The server writes every field of its form it is sent and puts a field
/// left out back to its default, except the ones it skips when left out
/// (the two-step policy among them). So the body carries every field the
/// admin did not touch from [fresh]; a change made elsewhere between that
/// read and the write is put back (one round trip).
Map<String, Object?> openWebUiAdminConfigBody(
  Map<String, Object?> fresh,
  Map<String, Object> changes,
) {
  for (final MapEntry(:key, :value) in changes.entries) {
    final problem = openWebUiAdminSettingProblem(key, value);
    if (problem != null) {
      throw ArgumentError.value(key, 'changes', problem.name);
    }
  }
  return {
    for (final MapEntry(:key, :value) in fresh.entries)
      if (!openWebUiAdminConfigLeftOut.contains(key)) key: value,
    for (final MapEntry(:key, :value) in changes.entries)
      key: _sent(openWebUiAdminSettingKinds[key]!, value),
  };
}

/// [typed] as a limit: a whole number above 0, else null.
int? _limit(String typed) {
  if (!RegExp(r'^[0-9]+$').hasMatch(typed)) return null;
  final n = int.tryParse(typed);
  return n != null && n > 0 ? n : null;
}

Object? _sent(OpenWebUiAdminSettingKind kind, Object value) => switch (kind) {
  OpenWebUiAdminSettingKind.flag ||
  OpenWebUiAdminSettingKind.role ||
  OpenWebUiAdminSettingKind.responseMode ||
  OpenWebUiAdminSettingKind.url => value,
  OpenWebUiAdminSettingKind.limit => _limit((value as String).trim()),
  OpenWebUiAdminSettingKind.modelIds => _ids(value as List).join(','),
  OpenWebUiAdminSettingKind.group => (value as String).trim(),
  OpenWebUiAdminSettingKind.text => (value as String).isEmpty ? null : value,
  OpenWebUiAdminSettingKind.email =>
    (value as String).trim().isEmpty ? null : value.trim(),
};

/// The changed settings that [after], the admin config read after a save,
/// doesn't hold as sent. For a save the server answered as made these were
/// not stored (it skips a value it doesn't take, such as an unknown role);
/// for one whose answer never came, it isn't known whether they will be.
Set<String> openWebUiAdminSettingsNotAsSent(
  Map<String, Object> changes,
  Map<String, Object?> after,
) {
  final now = openWebUiAdminSettingsShown(after);
  return {
    for (final MapEntry(:key, :value) in changes.entries)
      if (!_same(now[key], _shownSent(openWebUiAdminSettingKinds[key]!, value)))
        key,
  };
}

/// [value] as a read shows it once the server stored it as sent.
Object _shownSent(OpenWebUiAdminSettingKind kind, Object value) =>
    _shown(kind, _sent(kind, value));

/// [raw]'s ids as the server's readers take them: trimmed, empties
/// dropped, each once (its first place kept).
List<String> _ids(List<Object?> raw) => [
  ...{
    for (final id in raw)
      if (id is String && id.trim().isNotEmpty) id.trim(),
  },
];

/// Two shown values are the same: lists by their items in order.
bool _same(Object? a, Object? b) {
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
  return a == b;
}
