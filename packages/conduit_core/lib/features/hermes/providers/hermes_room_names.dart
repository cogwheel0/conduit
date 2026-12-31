import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/providers/unanswered_changes.dart';

/// What the rooms renamed here are called now, by id. The open room and the list
/// each keep what they read last, which can be older ([hermesRoomNamed]).
final hermesRoomNamesProvider =
    NotifierProvider<HermesRoomNames, Map<String, String>>(HermesRoomNames.new);

/// [room], as it was read once, under the name it has now.
HermesRoom hermesRoomNamed(HermesRoom room, Map<String, String> names) =>
    switch (names[room.id]) {
      final name? when name != room.name => room.named(name),
      _ => room,
    };

/// The rooms of [service], as they are read ([HermesRoomNames.reading]).
Future<List<HermesRoom>> readHermesRooms(
  Ref ref,
  HermesDesktopApiService service,
) => ref
    .read(hermesRoomNamesProvider.notifier)
    .reading(service.listRooms, (rooms) => rooms);

/// A room's name is what the newest read told that began since Hermes took the last
/// name given here, else that name. One asked for and not answered yet lies over it.
class HermesRoomNames extends Notifier<Map<String, String>> {
  var _rooms = <String, _Renamed>{};

  /// Counts the reads and the names taken, in the order they began and came.
  int _clock = 0;

  @override
  Map<String, String> build() {
    ref.watch(hermesApiServiceProvider);
    // Another connection's from here on.
    _rooms = {};
    return const {};
  }

  /// Names room [roomId], which was read as [before], [name] on [service]. The
  /// last of several counts. Refused, it is as it was, and this throws.
  Future<void> rename(
    String roomId,
    String name, {
    required String? before,
    required HermesDesktopApiService service,
  }) {
    final rooms = _rooms;
    final room = rooms[roomId] ??= _Renamed(before);
    return room.names.change<void>(
      over: (_) => name,
      send: () => service.renameRoom(roomId, name),
      taken: (_, _) {
        room.since = ++_clock;
        return name;
      },
      shows: () => _show(rooms),
    );
  }

  /// Runs [read], which tells of [rooms]. Every read of a room or of the list goes
  /// through this.
  Future<T> reading<T>(
    Future<T> Function() read,
    Iterable<HermesRoom> Function(T answer) rooms,
  ) async {
    final (renamed, began) = (_rooms, ++_clock);
    final answer = await read();
    for (final told in rooms(answer)) {
      final room = renamed[told.id];
      if (room == null || began < room.since) continue;
      room
        ..since = began
        ..names.read(told.name);
    }
    _show(renamed);
    return answer;
  }

  void _show(Map<String, _Renamed> rooms) {
    if (!ref.mounted || !identical(rooms, _rooms)) return;
    final now = {
      for (final MapEntry(key: id, value: room) in rooms.entries)
        id: ?room.names.shown,
    };
    if (now.length != state.length ||
        now.entries.any((room) => state[room.key] != room.value)) {
      state = now;
    }
  }
}

class _Renamed {
  _Renamed(String? before) {
    if (before != null) names.read(before);
  }

  final names = UnansweredChanges<String>();

  /// When what is known of its name was taken, or its read began.
  int since = 0;
}
