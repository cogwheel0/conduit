import 'dart:async';

import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// The saved-server lists a server set to Always can be in.
enum SavedServerList { openWebUi, libreChat, direct }

/// Whether a saved-server list has held a server set to Always use
/// Tailscale (#1860): one yes or no per list, in plain preferences, with no
/// address or name in it. Absent (a first launch, or after a reset) counts
/// as yes.
///
/// While a list is unread, or its read failed, only a list that may hold
/// such a server keeps a request that names no routing from going out, so
/// the flag must never say no while the stored list holds one. Two rules
/// keep it so:
///
/// * Only a writer raises it, before the list is stored, with a write that
///   reaches disk (each time: a value cached in memory proves nothing); if
///   that fails, the list is not stored.
/// * Only a read lowers it, and only a read that found the list absent or
///   decoded it whole ([readInPart]), began with no write under way, and
///   saw none begin before it ended: a read that overlaps a write may have
///   read the list from before it.
final class AlwaysServersFlag {
  const AlwaysServersFlag(this.list);

  final SavedServerList list;

  /// Each list's writes begun and ended so far, and those under way.
  static final Map<SavedServerList, int> _writeEvents = {};
  static final Map<SavedServerList, int> _writesUnderWay = {};

  String get _key => 'tailscale_always_held_${list.name}_v1';

  /// Whether the list may hold a server set to Always.
  bool get mayHoldAlways => PreferencesStore.getBool(_key) ?? true;

  static final Expando<bool> _readInPart = Expando<bool>('read in part');

  /// Marks [value] as what a read could take from a stored list it could
  /// not decode whole: unreadable, from another version, or with an entry
  /// dropped, which may have been the Always server. Callers may still show
  /// it, but it is not a read: it lowers no flag, and while the flag says
  /// yes, requests that name no routing wait as for a list unread. [value]
  /// must be a new object, never a constant shared with whole reads.
  static T readInPart<T extends Object>(T value) {
    _readInPart[value] = true;
    return value;
  }

  /// Whether [value] was marked by [readInPart].
  static bool wasReadInPart(Object? value) => switch (value) {
    // None of these can carry a mark.
    null || num() || String() || bool() || Record() => false,
    _ => _readInPart[value] ?? false,
  };

  /// Runs [read], a read of the stored list, and sets the flag from what it
  /// found ([holdsAlways]): raised if the list holds such a server, lowered
  /// only if it read the list whole and no write overlapped the read.
  Future<T> reading<T>(
    Future<T> Function() read,
    bool Function(T value) holdsAlways,
  ) async {
    final quiet = (_writesUnderWay[list] ?? 0) == 0;
    final before = _writeEvents[list] ?? 0;
    final value = await read();
    if (holdsAlways(value)) {
      _set(true);
    } else if (!wasReadInPart(value) &&
        quiet &&
        (_writeEvents[list] ?? 0) == before) {
      _set(false);
    }
    return value;
  }

  /// Runs [write], which stores the list or removes it: when the list it
  /// stores [hasAlways], the flag reaches disk as yes first, and [write]
  /// does not run if it cannot. [throughWipe] lets that flag write past the
  /// sign-out wipe's hold on preference writes, for the server details the
  /// wipe itself puts back.
  Future<T> writing<T>(
    Future<T> Function() write, {
    required bool hasAlways,
    bool throughWipe = false,
  }) async {
    _writeEvents[list] = (_writeEvents[list] ?? 0) + 1;
    _writesUnderWay[list] = (_writesUnderWay[list] ?? 0) + 1;
    try {
      if (hasAlways && PreferencesStore.isReady) {
        await PreferencesStore.putChecked(
          _key,
          true,
          bypassAppDataClearBarrier: throughWipe,
        );
      }
      return await write();
    } finally {
      _writesUnderWay[list] = _writesUnderWay[list]! - 1;
      _writeEvents[list] = _writeEvents[list]! + 1;
    }
  }

  void _set(bool hasAlways) {
    if (!PreferencesStore.isReady) return;
    if (PreferencesStore.getBool(_key) == hasAlways) return;
    unawaited(
      PreferencesStore.put(_key, hasAlways).catchError((Object error) {
        DebugLogger.warning(
          'always-flag-write-failed',
          scope: 'tailscale/always-flag',
          data: {'list': list.name},
        );
      }),
    );
  }
}
