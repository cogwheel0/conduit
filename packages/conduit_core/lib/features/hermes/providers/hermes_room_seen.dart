import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;

import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:riverpod/riverpod.dart';

/// The rooms' read marks could not be kept, so none was made.
final class HermesRoomMarksNotKept implements Exception {
  const HermesRoomMarksNotKept();

  @override
  String toString() => "The rooms' read marks could not be kept.";
}

/// What this device has seen of each Hermes room, kept across launches: the
/// newest event shown, by room. Hermes keeps no read state for rooms.
final hermesRoomSeenProvider =
    NotifierProvider<HermesRoomSeen, Map<String, int>>(HermesRoomSeen.new);

class HermesRoomSeen extends Notifier<Map<String, int>> {
  Timer? _write;
  Future<void> _marking = Future<void>.value();

  /// How far each room was read (shown, or first listed) since [markAll]
  /// began: a failed write takes a room back to this, not further.
  final Map<String, int> _readSince = <String, int>{};

  @override
  Map<String, int> build() {
    ref.onDispose(() => _write?.cancel());
    try {
      final raw = PreferencesStore.getString(PreferenceKeys.hermesRoomSeen);
      if (raw == null) return const <String, int>{};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const <String, int>{};
      return <String, int>{
        for (final MapEntry(:key, :value) in decoded.entries)
          if (key is String && value is int) key: value,
      };
    } on Object {
      return const <String, int>{};
    }
  }

  /// Rooms first listed here count as read up to where they are: only what
  /// is said after reads as new.
  void listed(Iterable<HermesRoom> rooms) {
    for (final room in rooms) {
      final latest = room.latestSeq;
      if (latest != null && !state.containsKey(room.id)) shown(room.id, latest);
    }
  }

  /// Room [roomId] was shown up to event [seq].
  void shown(String roomId, int seq) {
    _readSince[roomId] = max(_readSince[roomId] ?? seq, seq);
    if ((state[roomId] ?? -1) >= seq) return;
    state = {...state, roomId: seq};
    _writeSoon();
  }

  /// Mark All as Read: every room read up to [upTo], what was last shown of
  /// it: a message said since has not been seen, and reads as news. Kept at
  /// once rather than after [shown]'s pause, so a relaunch straight after
  /// finds it read; a write that fails puts back what was kept before, and
  /// throws [HermesRoomMarksNotKept].
  ///
  /// One runs at a time: one that waited for another marks after that one
  /// kept or took back its own. [stillWanted] is asked as its turn comes, and
  /// stops it by throwing.
  Future<void> markAll(
    Map<String, int> upTo, {
    void Function()? stillWanted,
  }) async {
    final previous = _marking;
    final done = Completer<void>();
    _marking = done.future;
    try {
      await previous;
      stillWanted?.call();
      await _markAll(upTo);
    } finally {
      done.complete();
    }
  }

  Future<void> _markAll(Map<String, int> upTo) async {
    // What this marks, and what each was before: a failed write takes back
    // only these, and none read again meanwhile.
    _readSince.clear();
    final before = <String, int?>{
      for (final MapEntry(key: id, value: latest) in upTo.entries)
        if ((state[id] ?? -1) < latest) id: state[id],
    };
    state = {...state, for (final id in before.keys) id: upTo[id]!};
    final waiting = _write?.isActive ?? false;
    _write?.cancel();
    _write = null;
    try {
      await PreferencesStore.putChecked(
        PreferenceKeys.hermesRoomSeen,
        jsonEncode(state),
      );
    } on Object {
      if (!ref.mounted) rethrow;
      var kept = false;
      final back = {...state};
      for (final MapEntry(key: id, value: was) in before.entries) {
        final read = _readSince[id];
        final now = read == null ? was : max(was ?? read, read);
        kept |= now != was;
        if (now == null) {
          back.remove(id);
        } else {
          back[id] = now;
        }
      }
      state = back;
      // A read meanwhile is kept, and saved as any read is.
      if (waiting || kept) _writeSoon();
      // No room had news: no mark is lost.
      if (before.isEmpty) return;
      throw const HermesRoomMarksNotKept();
    }
  }

  void _writeSoon() {
    _write?.cancel();
    _write = Timer(const Duration(milliseconds: 500), () {
      unawaited(
        PreferencesStore.put(PreferenceKeys.hermesRoomSeen, jsonEncode(state)),
      );
    });
  }
}

/// Whether something was said in [room] since this device last showed it.
/// One on screen ([shown]) is read as it is said.
bool hermesRoomShowsUnread(
  HermesRoom room,
  Map<String, int> seen, {
  required bool shown,
}) {
  final latest = room.latestSeq;
  final at = seen[room.id];
  return !shown && latest != null && at != null && latest > at;
}

/// Keeps [hermesRoomSeenProvider] for a host whose pages draw Hermes
/// themselves: the rooms as they are listed, and the one on screen
/// ([hermesOpenRoomProvider]) as it is read. The services do it for their
/// windows.
final hermesShownRoomsReadProvider = Provider<void>((ref) {
  void listed() {
    if (!ref.mounted || !ref.read(hermesRoomsProvider.exists)) return;
    final rooms = hermesStillRead(
      ref.read(hermesApiServiceProvider),
      ref.read(hermesRoomsProvider),
    );
    if (rooms != null) ref.read(hermesRoomSeenProvider.notifier).listed(rooms);
  }

  ProviderSubscription<HermesRoomView>? open;
  void follow(String? roomId) {
    open?.close();
    open = roomId == null
        ? null
        : ref.listen(hermesRoomProvider(roomId), (_, view) {
            final latest = view.room?.latestSeq;
            if (latest == null) return;
            ref.read(hermesRoomSeenProvider.notifier).shown(roomId, latest);
          }, fireImmediately: true);
  }

  ref
    ..listen(hermesRoomsProvider, weak: true, (_, _) => listed())
    ..listen(hermesOpenRoomProvider, (_, roomId) => follow(roomId));
  // Providers can't change while one is built.
  scheduleMicrotask(() {
    if (!ref.mounted) return;
    listed();
    if (open == null) follow(ref.read(hermesOpenRoomProvider));
  });
});
