import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Persists Tailscale non-secret settings in [PreferencesStore] and stores
/// sensitive auth keys plus `tsnet` machine state/keys in [SecureKeyValueStore].
final class TailscaleStorage {
  TailscaleStorage({required SecureKeyValueStore secureStorage})
    : _secureStorage = secureStorage;

  static const String _authKeyStorageKey = 'tailscale_auth_key_v1';
  static const String _stateStoreStorageKey = 'tailscale_tsnet_state_v1';

  final SecureKeyValueStore _secureStorage;

  Map<String, String>? _cachedStateMap;
  Future<void> _writeQueue = Future<void>.value();

  Future<TailscaleConfig> readConfig() async {
    final enabled =
        PreferencesStore.getBool(PreferenceKeys.tailscaleEnabled) ?? false;
    final routingMode = TailscaleRoutingMode.fromStorage(
      PreferencesStore.getString(PreferenceKeys.tailscaleRoutingMode),
    );
    final controlUrl =
        PreferencesStore.getString(PreferenceKeys.tailscaleControlUrl) ?? '';
    final hostname =
        PreferencesStore.getString(PreferenceKeys.tailscaleHostname) ?? '';
    final authKey = await readAuthKey();
    return TailscaleConfig(
      enabled: enabled,
      routingMode: routingMode,
      controlUrl: controlUrl,
      hostname: hostname,
      hasAuthKey: authKey != null && authKey.isNotEmpty,
    );
  }

  Future<void> saveConfig(TailscaleConfig config) async {
    await PreferencesStore.put(
      PreferenceKeys.tailscaleEnabled,
      config.enabled,
    );
    await PreferencesStore.put(
      PreferenceKeys.tailscaleRoutingMode,
      config.routingMode.storageValue,
    );
    await PreferencesStore.put(
      PreferenceKeys.tailscaleControlUrl,
      config.controlUrl.trim(),
    );
    await PreferencesStore.put(
      PreferenceKeys.tailscaleHostname,
      config.hostname.trim(),
    );
  }

  Future<String?> readAuthKey() async {
    try {
      final raw = await _secureStorage.read(key: _authKeyStorageKey);
      if (raw == null || raw.trim().isEmpty) return null;
      return raw.trim();
    } catch (error) {
      DebugLogger.warning(
        'auth-key-read-failed',
        scope: 'tailscale/storage',
        data: {'error': error.toString()},
      );
      return null;
    }
  }

  Future<void> saveAuthKey(String? authKey) async {
    final trimmed = authKey?.trim() ?? '';
    if (trimmed.isEmpty) {
      await _secureStorage.delete(key: _authKeyStorageKey);
    } else {
      await _secureStorage.write(key: _authKeyStorageKey, value: trimmed);
    }
  }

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
    } catch (error) {
      DebugLogger.warning(
        'state-store-read-failed',
        scope: 'tailscale/storage',
        data: {'error': error.toString()},
      );
      _cachedStateMap = <String, String>{};
      return <String, String>{};
    }
  }

  Future<void> writeStateEntry(String key, String valueBase64) {
    _writeQueue = _writeQueue.then((_) async {
      final current = await readStateStore();
      current[key] = valueBase64;
      _cachedStateMap = current;
      await _secureStorage.write(
        key: _stateStoreStorageKey,
        value: jsonEncode(current),
      );
    }).catchError((Object error) {
      DebugLogger.warning(
        'state-store-write-failed',
        scope: 'tailscale/storage',
        data: {'error': error.toString()},
      );
    });
    return _writeQueue;
  }

  Future<void> clearStateStore() {
    _writeQueue = _writeQueue.then((_) async {
      _cachedStateMap = <String, String>{};
      await _secureStorage.delete(key: _stateStoreStorageKey);
    }).catchError((Object error) {
      DebugLogger.warning(
        'state-store-clear-failed',
        scope: 'tailscale/storage',
        data: {'error': error.toString()},
      );
    });
    return _writeQueue;
  }

  Future<void> clearAll() async {
    await clearStateStore();
    await saveAuthKey(null);
    await saveConfig(const TailscaleConfig());
  }
}
