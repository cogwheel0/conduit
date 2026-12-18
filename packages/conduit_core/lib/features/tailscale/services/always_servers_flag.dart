import 'dart:async';

import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// The saved-server lists a server set to Always can be in.
enum SavedServerList { openWebUi, libreChat, direct }

/// Whether a saved-server list has held a server set to Always use
/// Tailscale (#1860): one yes or no per list, in plain preferences, with no
/// address or name in it.
///
/// While a list is unread, or its read failed, only a list that may hold
/// such a server keeps a request that names no routing from going out. The
/// flag follows the list: each successful read or write of it sets the
/// flag, and it turns to yes before the list is written with such a server,
/// so a list can never hold one while its flag says no. A failed read leaves
/// it as it was. Absent (a first launch, or after a reset) counts as yes.
final class AlwaysServersFlag {
  const AlwaysServersFlag(this.list);

  final SavedServerList list;

  static final Map<SavedServerList, int> _writes = <SavedServerList, int>{};

  String get _key => 'tailscale_always_held_${list.name}_v1';

  /// Whether the list may hold a server set to Always.
  bool get mayHoldAlways => PreferencesStore.getBool(_key) ?? true;

  /// Taken as a read of the list starts: [readFinished] then sets the flag
  /// only if no write began meanwhile, whose list this read did not see.
  int readStarted() => _writes[list] ?? 0;

  /// The list read since [started] holds a server set to Always, or not.
  void readFinished(int started, {required bool hasAlways}) {
    if ((_writes[list] ?? 0) != started) return;
    _set(hasAlways);
  }

  /// Runs [write], which stores the list or removes it: the flag turns to
  /// yes first when the list it stores [hasAlways] (and [write] does not run
  /// if that fails), and to no once a list without one is stored.
  Future<T> writing<T>(
    Future<T> Function() write, {
    required bool hasAlways,
  }) async {
    _writes[list] = (_writes[list] ?? 0) + 1;
    if (hasAlways &&
        PreferencesStore.isReady &&
        PreferencesStore.getBool(_key) != true) {
      await PreferencesStore.putChecked(_key, true);
    }
    final written = await write();
    if (!hasAlways) _set(false);
    return written;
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
