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
    final controlUrl =
        PreferencesStore.getString(PreferenceKeys.tailscaleControlUrl) ?? '';
    final hostname =
        PreferencesStore.getString(PreferenceKeys.tailscaleHostname) ?? '';
    final authKey = await readAuthKey();
    return TailscaleConfig(
      enabled: enabled,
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

  /// Fails when secure storage refuses the write; the cache follows only
  /// what was stored.
  Future<void> writeStateEntry(String key, String valueBase64) =>
      _enqueue('state-store-write-failed', () async {
        final current = await readStateStore();
        // The node writes an empty value to delete a key.
        if (valueBase64.isEmpty) {
          if (current.remove(key) == null) return;
        } else {
          current[key] = valueBase64;
        }
        await _secureStorage.write(
          key: _stateStoreStorageKey,
          value: jsonEncode(current),
        );
        _cachedStateMap = current;
      });

  /// Fails when secure storage refuses the delete, so a reset is never
  /// reported while the node keys are still stored.
  Future<void> clearStateStore() =>
      _enqueue('state-store-clear-failed', () async {
        await _secureStorage.delete(key: _stateStoreStorageKey);
        _cachedStateMap = <String, String>{};
      });

  /// Completes once every state write queued so far has landed or failed.
  Future<void> settled() => _writeQueue;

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
