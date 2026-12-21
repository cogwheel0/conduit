import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Persists Tailscale non-secret settings in [PreferencesStore] and stores
/// sensitive auth keys plus `tsnet` machine state/keys in [SecureKeyValueStore].
final class TailscaleStorage {
  TailscaleStorage({required SecureKeyValueStore secureStorage})
    : _secureStorage = secureStorage,
      _credentials = SecureCredentialStorage(instance: secureStorage);

  static const String _stateStoreStorageKey = 'tailscale_tsnet_state_v1';

  final SecureKeyValueStore _secureStorage;
  final SecureCredentialStorage _credentials;

  Map<String, String>? _cachedStateMap;
  Future<void> _writeQueue = Future<void>.value();

  Future<TailscaleConfig> readConfig() async {
    final enabled =
        PreferencesStore.getBool(PreferenceKeys.tailscaleEnabled) ?? false;
    final controlUrl =
        PreferencesStore.getString(PreferenceKeys.tailscaleControlUrl) ?? '';
    final hostname =
        PreferencesStore.getString(PreferenceKeys.tailscaleHostname) ?? '';
    bool hasAuthKey;
    try {
      hasAuthKey = await readAuthKey() != null;
    } catch (_) {
      // Unreadable now, it may still hold a key: offer to clear it.
      hasAuthKey = true;
    }
    bool hasSavedNode;
    try {
      hasSavedNode = (await readStateStore()).isNotEmpty;
    } catch (_) {
      // Unreadable now, it may still hold keys: offer to remove them.
      hasSavedNode = true;
    }
    return TailscaleConfig(
      enabled: enabled,
      controlUrl: controlUrl,
      hostname: hostname,
      hasAuthKey: hasAuthKey,
      hasSavedNode: hasSavedNode,
    );
  }

  Future<void> saveConfig(TailscaleConfig config) async {
    // Checked: a write the platform refused would leave the next launch
    // connecting (or not) against what the user chose. Turning off lands
    // first and turning on last, so a save refused partway never leaves the
    // next launch connecting on settings that were not all saved.
    if (!config.enabled) {
      await PreferencesStore.putChecked(PreferenceKeys.tailscaleEnabled, false);
    }
    await PreferencesStore.putChecked(
      PreferenceKeys.tailscaleControlUrl,
      config.controlUrl.trim(),
    );
    await PreferencesStore.putChecked(
      PreferenceKeys.tailscaleHostname,
      config.hostname.trim(),
    );
    if (config.enabled) {
      await PreferencesStore.putChecked(PreferenceKeys.tailscaleEnabled, true);
    }
  }

  /// Fails when storage cannot be read: a start without the key would ask
  /// for a browser sign-in instead.
  Future<String?> readAuthKey() async {
    try {
      final raw = await _credentials.getTailscaleAuthKey();
      if (raw == null || raw.trim().isEmpty) return null;
      return raw.trim();
    } catch (error) {
      DebugLogger.warning(
        'auth-key-read-failed',
        scope: 'tailscale/storage',
        data: {'error': error.toString()},
      );
      rethrow;
    }
  }

  Future<void> saveAuthKey(String? authKey) async {
    final trimmed = authKey?.trim() ?? '';
    if (trimmed.isEmpty) {
      await _credentials.deleteTailscaleAuthKey();
    } else {
      await _credentials.saveTailscaleAuthKey(trimmed);
    }
  }

  /// Whether the next launch reads Tailscale as on.
  bool get savedEnabled =>
      PreferencesStore.getBool(PreferenceKeys.tailscaleEnabled) ?? false;

  /// Saves only whether Tailscale is on. Fails when it was refused.
  Future<void> saveEnabled(bool enabled) =>
      PreferencesStore.putChecked(PreferenceKeys.tailscaleEnabled, enabled);

  Future<Map<String, String>> readStateStore() async {
    if (_cachedStateMap != null) {
      return Map<String, String>.from(_cachedStateMap!);
    }
    try {
      final raw = await _secureStorage.read(key: _stateStoreStorageKey);
      if (raw == null || raw.isEmpty) {
        _cachedStateMap = <String, String>{};
        return <String, String>{};
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        _cachedStateMap = <String, String>{};
        return <String, String>{};
      }
      final result = <String, String>{
        for (final entry in decoded.entries)
          if (entry.key != null && entry.value != null)
            entry.key.toString(): entry.value.toString(),
      };
      _cachedStateMap = result;
      return Map<String, String>.from(result);
    } on FormatException {
      // Unreadable contents hold nothing to keep.
      _cachedStateMap = <String, String>{};
      return <String, String>{};
    } catch (error) {
      // Storage that cannot be read now may still hold the node's keys:
      // nothing is cached, so no write replaces them with an empty store.
      DebugLogger.warning(
        'state-store-read-failed',
        scope: 'tailscale/storage',
        data: {'error': error.toString()},
      );
      rethrow;
    }
  }

  /// The node has accepted the change by the time it reports it, so the
  /// cache takes it at once (a restart starts from it); storage that
  /// refuses it is written again, whole, with the next change or on
  /// [settled]. Fails when this write is refused.
  Future<void> writeStateEntry(String key, String valueBase64) =>
      _enqueue('state-store-write-failed', () async {
        final current = await readStateStore();
        // The node writes an empty value to delete a key.
        if (valueBase64.isEmpty) {
          if (current.remove(key) == null && !_unsaved) return;
        } else {
          current[key] = valueBase64;
        }
        _cachedStateMap = current;
        await _saveCache();
      });

  bool _unsaved = false;

  Future<void> _saveCache() async {
    _unsaved = true;
    await _secureStorage.write(
      key: _stateStoreStorageKey,
      value: jsonEncode(_cachedStateMap ?? const <String, String>{}),
    );
    _unsaved = false;
  }

  /// Fails when secure storage refuses the delete, so a reset is never
  /// reported while the node keys are still stored.
  Future<void> clearStateStore() =>
      _enqueue('state-store-clear-failed', () async {
        await _secureStorage.delete(key: _stateStoreStorageKey);
        _cachedStateMap = <String, String>{};
        _unsaved = false;
      });

  /// Completes once every state write queued so far has landed or failed,
  /// after one more try at saving a change storage refused. Never fails:
  /// what storage still refuses stays cached for the next try.
  Future<void> settled() async {
    await _writeQueue;
    if (_unsaved) {
      await _enqueue(
        'state-store-write-failed',
        _saveCache,
      ).catchError((Object _) {});
    }
  }

  /// After the app's own wipe: what was cached is gone from storage too.
  void forgetCache() {
    _cachedStateMap = null;
    _unsaved = false;
  }

  Future<void> _enqueue(String failure, Future<void> Function() change) {
    final run = _writeQueue.then((_) => change());
    _writeQueue = run.catchError((Object error) {
      DebugLogger.warning(
        failure,
        scope: 'tailscale/storage',
        data: {'error': error.toString()},
      );
    });
    return run;
  }

  Future<void> clearAll() async {
    await clearStateStore();
    await saveAuthKey(null);
    await saveConfig(const TailscaleConfig());
  }
}
