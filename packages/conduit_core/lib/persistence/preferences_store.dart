import 'dart:async';

import 'package:conduit_core/conduit_core.dart';
import 'package:meta/meta.dart';

/// Test-only interception point for preference writes.
///
/// Returning null continues to the real platform write. Returning true or
/// false replaces its result, which lets tests pause or fail a specific write
/// without replacing SharedPreferences' transitive platform implementation.
@visibleForTesting
typedef PreferenceWriteInterceptor = Future<bool?> Function(
  KeyValueStore preferences,
  String key,
  Object? value,
);

/// Synchronous key-value preference store backed by a single preloaded
/// [KeyValueStore].
///
/// This is the seam that replaces the Hive `preferences_v1` box. The whole app
/// reads simple config (theme, locale, settings, drawer/sidebar UI state,
/// feature flags) SYNCHRONOUSLY during provider/widget build, so we deliberately
/// require a store that is fully loaded before first read: after a single
/// awaited [ensureInitialized] at bootstrap, every getter is synchronous
/// against the in-memory view and writes update that view synchronously (the
/// returned Future is just the disk flush).
///
/// The backing store is injected rather than reached for directly,
/// because `shared_preferences` is a Flutter plugin and the `conduitd`
/// sidecar has to answer the same questions from its own file store. The
/// static facade stays: most readers arrive from non-Riverpod code and need
/// the synchronous getters.
///
/// Exposed as a static (not a Riverpod provider) because most readers reach it
/// from non-Riverpod code (e.g. `current_localizations.dart`) or static service
/// methods.
class PreferencesStore {
  PreferencesStore._();

  static KeyValueStore? _prefs;

  /// Loads the host's store. Installed at bootstrap — `main.dart` binds
  /// `FlutterKeyValueStore.load`, the daemon binds its own.
  static Future<KeyValueStore> Function()? _loader;

  /// ignore: use_setters_to_change_properties
  static void installLoader(Future<KeyValueStore> Function() loader) {
    _loader = loader;
  }

  static PreferenceWriteInterceptor? _debugWriteInterceptor;
  static bool _appDataClearBlocked = false;
  static int _activeWrites = 0;
  static Completer<void>? _writesDrained;

  /// True once [ensureInitialized] has completed and synchronous reads are safe.
  static bool get isReady => _prefs != null;

  /// The preloaded instance. Throws if [ensureInitialized] hasn't run.
  static KeyValueStore get instance {
    final prefs = _prefs;
    if (prefs == null) {
      throw StateError(
        'PreferencesStore.ensureInitialized() must be awaited at bootstrap '
        'before any synchronous preference read.',
      );
    }
    return prefs;
  }

  /// Preloads the shared instance. Safe to call multiple times.
  static Future<KeyValueStore> ensureInitialized() async {
    final existing = _prefs;
    if (existing != null) return existing;
    final loader = _loader;
    if (loader == null) {
      throw StateError(
        'PreferencesStore has no host store. Call '
        'PreferencesStore.installLoader(FlutterKeyValueStore.load) during '
        'bootstrap, or debugOverride one in tests.',
      );
    }
    return _prefs = await loader();
  }

  /// Test seam: inject a (mock) instance.
  @visibleForTesting
  static void debugOverride(
    KeyValueStore prefs, {
    PreferenceWriteInterceptor? writeInterceptor,
  }) {
    _prefs = prefs;
    _debugWriteInterceptor = writeInterceptor;
  }

  @visibleForTesting
  static void debugReset() {
    _prefs = null;
    _debugWriteInterceptor = null;
    _appDataClearBlocked = false;
    _activeWrites = 0;
    _writesDrained = null;
    _choicesOut.clear();
  }

  // --- reads (synchronous) -------------------------------------------------

  /// Hive-box-like dynamic read. Returns null when not ready or absent.
  static Object? getRaw(String key) => _prefs?.get(key);

  /// Typed read that returns null on absence or type mismatch (mirrors the old
  /// `_getPreference<T>` Hive helper).
  static T? get<T>(String key) {
    final value = _prefs?.get(key);
    return value is T ? value : null;
  }

  static bool? getBool(String key) => _prefs?.getBool(key);
  static int? getInt(String key) => _prefs?.getInt(key);
  static double? getDouble(String key) => _prefs?.getDouble(key);
  static String? getString(String key) => _prefs?.getString(key);
  static List<String>? getStringList(String key) => _prefs?.getStringList(key);
  static bool containsKey(String key) => _prefs?.containsKey(key) ?? false;

  /// Every stored key; empty until the store is loaded.
  static Set<String> keys() => _prefs?.keys ?? const <String>{};

  // --- writes --------------------------------------------------------------

  /// Hive-box-like write that dispatches by runtime type. A null value removes
  /// the key. Lists are coerced to `List<String>` (the only list type
  /// shared_preferences supports).
  static Future<void> put(String key, Object? value) async {
    var blockedByBarrier = false;
    final succeeded = await _writeValue(
      key,
      value,
      onBarrierBlock: () => blockedByBarrier = true,
    );
    if (!succeeded && blockedByBarrier) {
      throw StateError('Preference changes are unavailable while signing out.');
    }
  }

  /// Persists [value] and throws if the platform reports a failed disk write.
  ///
  /// Use this for security boundaries whose in-memory cache must not be treated
  /// as durable when SharedPreferences returns false (notably trust revocation
  /// and principal rotation). Ordinary UI preferences retain [put]'s legacy
  /// best-effort behavior.
  static Future<void> putChecked(
    String key,
    Object? value, {
    bool bypassAppDataClearBarrier = false,
  }) async {
    if (_prefs == null) {
      throw StateError(
        'PreferencesStore.ensureInitialized() must be awaited before a checked '
        'preference write.',
      );
    }
    if (!await _writeValue(
      key,
      value,
      bypassAppDataClearBarrier: bypassAppDataClearBarrier,
    )) {
      throw StateError('Preference write failed for "$key".');
    }
  }

  /// Stores something that somebody chose, or throws. A value that was not
  /// stored does not count either: until the app is closed, the store would
  /// read back what the disk refused. Skipped as [put] is before bootstrap.
  static Future<void> putOrKeep(String key, Object? value) async {
    if (_prefs == null) return;
    final out = _choicesOut[key] ??= _ChoiceOut(get<Object>(key));
    final write = ++out.last;
    out.count++;
    try {
      await putChecked(key, value);
      out.stored = value;
    } catch (_) {
      // A later one is in the store by now, and answers for itself.
      if (write == out.last) await put(key, out.stored).onError((_, _) {});
      rethrow;
    } finally {
      if (--out.count == 0) _choicesOut.remove(key);
    }
  }

  static final _choicesOut = <String, _ChoiceOut>{};

  /// Persists a security-sensitive value only if [canWrite] still owns the
  /// mutation at the exact synchronous cache-write boundary.
  ///
  /// The optional test interceptor may yield before a real SharedPreferences
  /// call. Checking admission inside [_writeValue], after that yield and
  /// immediately before `set*`/`remove`, prevents a queued stale clear from
  /// deleting a newer fail-closed marker. Returns false when ownership was
  /// lost without touching the preference.
  static Future<bool> putCheckedIf(
    String key,
    Object? value, {
    required bool Function() canWrite,
    bool bypassAppDataClearBarrier = false,
  }) async {
    if (_prefs == null) {
      throw StateError(
        'PreferencesStore.ensureInitialized() must be awaited before a checked '
        'preference write.',
      );
    }
    var admitted = false;
    final succeeded = await _writeValue(
      key,
      value,
      beforeWrite: () {
        if (!canWrite()) return false;
        admitted = true;
        return true;
      },
      bypassAppDataClearBarrier: bypassAppDataClearBarrier,
    );
    if (!succeeded) {
      throw StateError('Preference write failed for "$key".');
    }
    return admitted;
  }

  static Future<bool> _writeValue(
    String key,
    Object? value, {
    bool Function()? beforeWrite,
    void Function()? onBarrierBlock,
    bool bypassAppDataClearBarrier = false,
  }) async {
    final prefs = _prefs;
    // Ordinary preference writes are best-effort before bootstrap: true means
    // the write was intentionally skipped, not that anything reached disk.
    if (prefs == null) return true;
    if (_appDataClearBlocked && !bypassAppDataClearBarrier) {
      onBarrierBlock?.call();
      return false;
    }
    _activeWrites++;
    try {
      final interceptor = _debugWriteInterceptor;
      if (interceptor != null) {
        final intercepted = await interceptor(prefs, key, value);
        if (intercepted != null) {
          if (_appDataClearBlocked && !bypassAppDataClearBarrier) {
            onBarrierBlock?.call();
            return false;
          }
          if (beforeWrite != null && !beforeWrite()) return true;
          return intercepted;
        }
      }
      if (_appDataClearBlocked && !bypassAppDataClearBarrier) {
        onBarrierBlock?.call();
        return false;
      }
      if (beforeWrite != null && !beforeWrite()) return true;
      if (value == null) {
        return await prefs.remove(key);
      }
      if (value is bool) {
        return await prefs.setBool(key, value);
      } else if (value is int) {
        return await prefs.setInt(key, value);
      } else if (value is double) {
        return await prefs.setDouble(key, value);
      } else if (value is String) {
        return await prefs.setString(key, value);
      } else if (value is List<String>) {
        return await prefs.setStringList(key, value);
      } else if (value is List) {
        return await prefs.setStringList(
          key,
          value.map((e) => e.toString()).toList(growable: false),
        );
      } else {
        return await prefs.setString(key, value.toString());
      }
    } finally {
      _activeWrites--;
      if (_activeWrites == 0) {
        _writesDrained?.complete();
        _writesDrained = null;
      }
    }
  }

  /// Rejects new preference writes and waits for writes that already crossed
  /// the API boundary to settle before a full app-data wipe.
  static Future<void> blockWritesForAppDataClear() {
    _appDataClearBlocked = true;
    if (_activeWrites == 0) return Future<void>.value();
    return (_writesDrained ??= Completer<void>()).future;
  }

  static void resumeWritesAfterAppDataClear() {
    _appDataClearBlocked = false;
  }

  static Future<void> putAll(Map<String, Object?> entries) async {
    for (final entry in entries.entries) {
      await put(entry.key, entry.value);
    }
  }

  static Future<void> remove(String key) async {
    await put(key, null);
  }

  /// Clears all stored values, optionally preserving [preserve] (e.g. the
  /// migration gate so a wipe doesn't trigger a re-migration of stale Hive
  /// data). Snapshots preserved values, clears, then restores them.
  static Future<void> clear({Set<String> preserve = const {}}) async {
    final prefs = _prefs;
    if (prefs == null) return;
    final saved = <String, Object?>{
      for (final key in preserve)
        if (prefs.containsKey(key)) key: prefs.get(key),
    };
    if (!await prefs.clear()) {
      throw StateError('Preference clear failed.');
    }
    for (final entry in saved.entries) {
      await putChecked(entry.key, entry.value, bypassAppDataClearBarrier: true);
    }
  }
}

/// The writes of one key that [PreferencesStore.putOrKeep] waits for.
final class _ChoiceOut {
  _ChoiceOut(this.stored);

  /// What the device last said it has.
  Object? stored;
  int last = 0;
  int count = 0;
}
