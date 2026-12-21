import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// The saved-server lists a server set to Always can be in.
enum SavedServerList { openWebUi, libreChat, direct }

/// One yes or no per saved-server list: whether the document last stored
/// for it may hold a server set to Always use Tailscale (#1864). It lives in
/// plain preferences beside the list, holds no address, name or credential,
/// and is read while the list itself cannot be: a list unread (failed, or
/// still loading after the start-up wait) whose marker says yes holds back
/// every request that names no routing ([TailscaleRouter.decide]).
///
/// Absent (an install upgraded from a release that never wrote it, or
/// preferences cleared) reads as yes. Only the stored document sets it:
///
/// * A write that stores a document holding such a server raises it first,
///   every time, with a write that must reach disk, through the sign-out
///   wipe's hold on preference writes; the document is not stored if that
///   fails. A write storing one without, or a removal, lowers it after,
///   unless another write of that list began meanwhile.
/// * A read that returned a document sets it from that document, unless a
///   write of that list was under way or began during the read: it may have
///   read the document from before it. A read that found nothing changes
///   nothing, since the secure store says null for absent and unreadable
///   alike. A document that does not parse may hold one.
///
/// A release that does not keep it (a rollback) leaves it stale until the
/// list is next read or written here.
final class SavedServersAlwaysMarker {
  SavedServersAlwaysMarker._();

  /// The preference key of [list]'s marker.
  static String keyOf(SavedServerList list) =>
      'tailscale_list_may_hold_always_${list.name}_v1';

  static final Map<SavedServerList, int> _writesBegun = {};
  static final Map<SavedServerList, int> _writesUnderWay = {};

  static final StreamController<void> _changes =
      StreamController<void>.broadcast(sync: true);

  /// Fires when a marker may have changed.
  static Stream<void> get changes => _changes.stream;

  /// Whether [list] may hold a server set to Always: yes unless its marker
  /// says no.
  static bool mayHoldAlways(SavedServerList list) =>
      PreferencesStore.getBool(keyOf(list)) ?? true;

  /// Whether the JSON document [raw] may hold a server set to Always: any
  /// routing in it, at any depth, saying so, or a document that does not
  /// parse. Read by key, not by any one list's schema, so a document from
  /// another version counts as well.
  static bool documentMayHoldAlways(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return true;
    }
    return _holdsAlways(decoded);
  }

  static bool _holdsAlways(Object? node) => switch (node) {
    Map() => node.entries.any(
      (entry) =>
          ((entry.key == 'tailscaleRouting' ||
                  entry.key == 'tailscale_routing') &&
              ServerTailscaleRouting.fromStorage(entry.value) ==
                  ServerTailscaleRouting.always) ||
          _holdsAlways(entry.value),
    ),
    List() => node.any(_holdsAlways),
    _ => false,
  };

  /// Stores [list]'s document [raw] with [store], keeping the marker at or
  /// above it.
  static Future<void> storing(
    SavedServerList list,
    String raw,
    Future<void> Function() store,
  ) => _writing(list, store, holdsAlways: documentMayHoldAlways(raw));

  /// Removes [list]'s document with [remove], then lowers the marker.
  static Future<void> removing(
    SavedServerList list,
    Future<void> Function() remove,
  ) => _writing(list, remove, holdsAlways: false);

  static Future<void> _writing(
    SavedServerList list,
    Future<void> Function() write, {
    required bool holdsAlways,
  }) async {
    final begun = _writesBegun[list] = (_writesBegun[list] ?? 0) + 1;
    _writesUnderWay[list] = (_writesUnderWay[list] ?? 0) + 1;
    try {
      if (holdsAlways && PreferencesStore.isReady) {
        await PreferencesStore.putChecked(
          keyOf(list),
          true,
          bypassAppDataClearBarrier: true,
        );
        _changes.add(null);
      }
      await write();
    } finally {
      _writesUnderWay[list] = _writesUnderWay[list]! - 1;
    }
    if (!holdsAlways) {
      await _set(list, false, stillOwns: () => _writesBegun[list] == begun);
    }
  }

  /// Runs [read], a read of [list]'s stored document, and sets the marker
  /// from what it returned.
  static Future<String?> reading(
    SavedServerList list,
    Future<String?> Function() read,
  ) async {
    final quiet = (_writesUnderWay[list] ?? 0) == 0;
    final begun = _writesBegun[list] ?? 0;
    final raw = await read();
    if (raw != null && quiet) {
      await _set(
        list,
        documentMayHoldAlways(raw),
        stillOwns: () =>
            (_writesBegun[list] ?? 0) == begun &&
            (_writesUnderWay[list] ?? 0) == 0,
      );
    }
    return raw;
  }

  /// Best effort: a marker left higher than its list only holds back more.
  static Future<void> _set(
    SavedServerList list,
    bool mayHold, {
    required bool Function() stillOwns,
  }) async {
    if (!PreferencesStore.isReady) return;
    if (PreferencesStore.getBool(keyOf(list)) == mayHold) return;
    try {
      if (await PreferencesStore.putCheckedIf(
        keyOf(list),
        mayHold,
        canWrite: stillOwns,
      )) {
        _changes.add(null);
      }
    } catch (_) {
      DebugLogger.warning(
        'marker-write-failed',
        scope: 'tailscale/always-marker',
        data: {'list': list.name},
      );
    }
  }
}
