import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:meta/meta.dart';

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
///   fails, and the marker goes back if the document is not stored over one
///   that holds none. A
///   write storing one without, or a removal, lowers it after,
///   unless another write of that list began meanwhile or is still storing,
///   or the list's writes may be rolled back (Open WebUI's): a rollback
///   puts back a document whose raise may fail.
/// * A read that returned a document sets it from that document, unless a
///   write of that list was under way or began during the read: it may have
///   read the document from before it. It only raises it when the document
///   is not the one last stored here, as when a write does not read back,
///   and, for a list whose writes may be rolled back, once any write of it
///   was made here: a rollback may follow a read too.
///   A read that found nothing changes nothing, since the secure store
///   says null for absent and unreadable alike. A document that does not
///   parse may hold one.
///
/// A release that does not keep it (a rollback) leaves it stale until the
/// list is next read or written here.
final class SavedServersAlwaysMarker {
  SavedServersAlwaysMarker._();

  /// Forgets what this run wrote, for tests that share an isolate.
  @visibleForTesting
  static void debugReset() {
    _writesBegun.clear();
    _writesUnderWay.clear();
    _lastStored.clear();
    _mayRollBack.clear();
    _foundNothing.clear();
  }

  /// The preference key of [list]'s marker.
  static String keyOf(SavedServerList list) =>
      'tailscale_list_may_hold_always_${list.name}_v1';

  static final Map<SavedServerList, int> _writesBegun = {};

  /// The document each list's last write here stored; null for a removal.
  static final Map<SavedServerList, String?> _lastStored = {};

  /// Lists written here with a write that does not lower: theirs may be
  /// rolled back.
  static final Set<SavedServerList> _mayRollBack = {};

  /// Lists whose last read here found no document, with no write since.
  static final Map<SavedServerList, bool> _foundNothing = {};

  /// Whether [list]'s last read found no document while its marker says
  /// yes: the secure store says null for absent and unreadable alike, and
  /// the document last stored held a server set to Always, so routing
  /// counts the list as unread and reads it again, for as long as that
  /// lasts. Only a read that returns the document, or a write of the list,
  /// changes the marker. An absent marker does not count: every list never
  /// saved would be held.
  static bool foundNothingWhileMarked(SavedServerList list) =>
      _foundNothing[list] == true &&
      PreferencesStore.getBool(keyOf(list)) == true;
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
    Map() => _setsAlways(node) || node.values.any(_holdsAlways),
    List() => node.any(_holdsAlways),
    _ => false,
  };

  /// Whether [node] sets Always under either key a list has stored its
  /// routing by.
  static bool _setsAlways(Map<Object?, Object?> node) =>
      ServerTailscaleRouting.fromStorage(node['tailscaleRouting']) ==
          ServerTailscaleRouting.always ||
      ServerTailscaleRouting.fromStorage(node['tailscale_routing']) ==
          ServerTailscaleRouting.always;

  /// Stores [list]'s document [raw] with [store], keeping the marker at or
  /// above it. A raise that fails stops the store, unless
  /// [evenIfMarkerFails]: a write that must never be refused, which only
  /// puts back what was stored or takes secrets away, goes on without it.
  /// When the document is not stored, a marker this raised goes back to what
  /// it was, if [standing], a read of what is stored now, returns a document
  /// with no such server ([_putBack]).
  static Future<void> storing(
    SavedServerList list,
    String raw,
    Future<void> Function() store, {
    required Future<String?> Function() standing,
    bool evenIfMarkerFails = false,
    bool lowers = true,
  }) => _writing(
    list,
    store,
    raw: raw,
    standing: standing,
    holdsAlways: documentMayHoldAlways(raw),
    evenIfMarkerFails: evenIfMarkerFails,
    lowers: lowers,
  );

  /// Removes [list]'s document with [remove], then lowers the marker
  /// unless [lowers] is false: when another document may still stand for
  /// the list (a migration's source, kept when its result is rolled back).
  static Future<void> removing(
    SavedServerList list,
    Future<void> Function() remove, {
    bool lowers = true,
  }) => _writing(list, remove, raw: null, holdsAlways: false, lowers: lowers);

  static Future<void> _writing(
    SavedServerList list,
    Future<void> Function() write, {
    required String? raw,
    required bool holdsAlways,
    Future<String?> Function()? standing,
    bool lowers = true,
    bool evenIfMarkerFails = false,
  }) async {
    if (!lowers) _mayRollBack.add(list);
    final begun = _writesBegun[list] = (_writesBegun[list] ?? 0) + 1;
    _writesUnderWay[list] = (_writesUnderWay[list] ?? 0) + 1;
    final before = PreferencesStore.getBool(keyOf(list));
    try {
      if (holdsAlways && PreferencesStore.isReady) {
        try {
          await PreferencesStore.putChecked(
            keyOf(list),
            true,
            bypassAppDataClearBarrier: true,
          );
          _changes.add(null);
        } catch (_) {
          if (!evenIfMarkerFails) rethrow;
          DebugLogger.warning(
            'marker-raise-failed',
            scope: 'tailscale/always-marker',
            data: {'list': list.name},
          );
        }
      }
      await write();
      _lastStored[list] = raw;
      _foundNothing[list] = false;
    } catch (_) {
      if (holdsAlways && before != true && standing != null) {
        await _putBack(
          list,
          before,
          standing: standing,
          stillOwns: () =>
              _writesBegun[list] == begun && _writesUnderWay[list] == 1,
        );
      }
      rethrow;
    } finally {
      _writesUnderWay[list] = _writesUnderWay[list]! - 1;
    }
    // Not while an earlier write is still storing: it may store its
    // document, holding such a server, after this one.
    if (!holdsAlways && lowers) {
      await _set(
        list,
        false,
        stillOwns: () =>
            _writesBegun[list] == begun && (_writesUnderWay[list] ?? 0) == 0,
      );
    }
  }

  /// Puts [list]'s marker back to [before], after a write that raised it
  /// was not stored, when the document that stands can be read and holds no
  /// server set to Always. None found proves nothing, as in [reading]; a
  /// document that may hold one can be the very one refused (`conduitd`
  /// keeps it in memory). The marker then stays up, as it does once another
  /// write has begun, or when this fails.
  static Future<void> _putBack(
    SavedServerList list,
    bool? before, {
    required Future<String?> Function() standing,
    required bool Function() stillOwns,
  }) async {
    final String? raw;
    try {
      raw = await standing();
    } catch (_) {
      return;
    }
    if (raw == null || documentMayHoldAlways(raw)) return;
    // Through the sign-out wipe's hold, as the raise went.
    await _set(list, before, stillOwns: stillOwns, throughClear: true);
  }

  /// Runs [read], a read of [list]'s stored document, and sets the marker
  /// from what it returned; only up unless [lowers], for a document that
  /// may not be all the list holds.
  static Future<String?> reading(
    SavedServerList list,
    Future<String?> Function() read, {
    bool lowers = true,
  }) async {
    final quiet = (_writesUnderWay[list] ?? 0) == 0;
    final begun = _writesBegun[list] ?? 0;
    final raw = await read();
    // A blank document is none either.
    final nothing = raw == null || raw.trim().isEmpty;
    final stored = _lastStored[list];
    final lowering =
        lowers &&
        (!_lastStored.containsKey(list) ||
            (stored == raw && !_mayRollBack.contains(list)));
    bool stillOwns() =>
        (_writesBegun[list] ?? 0) == begun &&
        (_writesUnderWay[list] ?? 0) == 0;
    if (!nothing) {
      _foundNothing[list] = false;
      if (quiet && (lowering || documentMayHoldAlways(raw))) {
        await _set(list, documentMayHoldAlways(raw), stillOwns: stillOwns);
      }
    } else if (lowers && quiet && stillOwns()) {
      // One that a write overlapped may have read from before it. A read
      // that only raises (a list's older document, read after the current
      // one found nothing) does not decide it again.
      _foundNothing[list] = true;
    }
    return raw;
  }

  /// The addresses of the servers set to Always in the JSON document
  /// [raw], read by key at any depth as [documentMayHoldAlways] reads them:
  /// a `baseUrl` or `url` beside the routing. Null when one has none the
  /// router takes a host from ([TailscaleRouter.namesServerHost]), or the
  /// document does not parse: then they cannot all be named.
  static List<String>? alwaysUrlsIn(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    final urls = <String>[];
    bool walk(Object? node) {
      if (node is List) return node.every(walk);
      if (node is! Map) return true;
      if (_setsAlways(node)) {
        final url = node['baseUrl'] ?? node['url'];
        if (url is! String || !TailscaleRouter.namesServerHost(url)) {
          return false;
        }
        urls.add(url);
      }
      return node.values.every(walk);
    }

    return walk(decoded) ? urls : null;
  }

  static final Expando<bool> _readInPart = Expando<bool>('read in part');
  static final Expando<List<String>> _alwaysUrls = Expando<List<String>>(
    'Always servers of a list read in part',
  );

  /// Marks [value], a new object, as what a read could take from a stored
  /// list it could not decode whole: an entry it dropped may have been a
  /// server set to Always. With [alwaysUrls] (from [alwaysUrlsIn]) those
  /// are named, and routing counts them set to Always; without, it counts
  /// the list as unread while its marker says it may hold one.
  static T markReadInPart<T extends Object>(
    T value, {
    List<String>? alwaysUrls,
  }) {
    _readInPart[value] = true;
    if (alwaysUrls != null) _alwaysUrls[value] = List.unmodifiable(alwaysUrls);
    return value;
  }

  /// The servers set to Always named for [value], read in part; null when
  /// it was not read in part or they could not be named.
  static List<String>? alwaysUrlsReadInPart(Object? value) =>
      wasReadInPart(value) ? _alwaysUrls[value!] : null;

  /// Whether [value] was marked by [markReadInPart].
  static bool wasReadInPart(Object? value) => switch (value) {
    null || num() || String() || bool() || Record() => false,
    _ => _readInPart[value] ?? false,
  };

  /// Best effort: a marker left higher than its list only holds back more.
  static Future<void> _set(
    SavedServerList list,
    bool? mayHold, {
    required bool Function() stillOwns,
    bool throughClear = false,
  }) async {
    if (!PreferencesStore.isReady) return;
    if (PreferencesStore.getBool(keyOf(list)) == mayHold) return;
    try {
      if (await PreferencesStore.putCheckedIf(
        keyOf(list),
        mayHold,
        canWrite: stillOwns,
        bypassAppDataClearBarrier: throughClear,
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
