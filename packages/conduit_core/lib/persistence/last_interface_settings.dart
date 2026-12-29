import 'dart:convert';

import 'package:conduit_core/models/interface_settings.dart';

import 'account_scoped_preferences.dart';
import 'persistence_keys.dart';
import 'preferences_store.dart';

String _key(String accountId) =>
    accountScopedPreferenceKey(PreferenceKeys.lastInterfaceSettings, accountId);

Map<String, dynamic>? _kept(String accountId) {
  final kept = PreferencesStore.getString(_key(accountId));
  if (kept == null) return null;
  try {
    return jsonDecode(kept) as Map<String, dynamic>;
  } catch (_) {
    return null;
  }
}

/// What acts by itself. That waits for the server's word: an old setting must not
/// do anything on its own.
const _acting = {
  InterfaceSwitch.responseAutoCopy,
  InterfaceSwitch.responseAutoPlayback,
  InterfaceSwitch.speechAutoSend,
};

/// The Interface settings that the Open WebUI account [accountId] had when its
/// server last said, for a start without it, with nothing on that acts by itself.
/// Null when that isn't known.
InterfaceSettings? lastInterfaceSettings(String accountId) {
  final kept = _kept(accountId);
  return kept == null ? null : InterfaceSettings.resolve(kept);
}

/// What applies to [accountId] where it has set nothing itself: [server]'s
/// defaults or, where they couldn't be read, what applied last. Null when
/// neither is known.
Map<String, dynamic>? interfaceDefaultsOf(
  String accountId,
  ServerInterfaceDefaults server,
) => server.known ? server.ui : _kept(accountId);

/// Keeps [settings], which apply to [accountId] by its server's word.
Future<void> keepInterfaceSettings(
  String accountId,
  InterfaceSettings settings,
) async {
  final key = _key(accountId);
  if (!PreferencesStore.isReady || isClearedAccountPreferenceKey(key)) return;
  final all = InterfaceSettingsChange(
    switches: {
      for (final s in InterfaceSwitch.values)
        if (!_acting.contains(s)) s: settings[s],
    },
    chatDirection: settings.chatDirection,
    imageCompressionSize: settings.imageCompressionSize,
  );
  final next = jsonEncode(all.applyTo(const {}));
  if (next != PreferencesStore.getString(key)) {
    await PreferencesStore.put(key, next);
  }
}
