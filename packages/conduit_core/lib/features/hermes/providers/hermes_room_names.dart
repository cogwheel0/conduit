import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/providers/unanswered_changes.dart';

/// A name asked for: [name] in place of [before], the one read last.
typedef HermesRoomNaming = ({String before, String name, bool waiting});

/// The rooms whose names were changed here, by id: over what is read of them
/// ([hermesRoomNamed]), at once and until a read has it.
final hermesRoomNamesProvider =
    NotifierProvider<HermesRoomNames, Map<String, HermesRoomNaming>>(
      HermesRoomNames.new,
    );

/// [room], as it was read, under the name that was asked for. Once Hermes took
/// that, another name than the one before it is a newer one.
HermesRoom hermesRoomNamed(
  HermesRoom room,
  Map<String, HermesRoomNaming> names,
) => switch (names[room.id]) {
  (:final before, :final name, :final waiting)
      when waiting || room.name == before =>
    room.named(name),
  _ => room,
};

class HermesRoomNames extends Notifier<Map<String, HermesRoomNaming>> {
  final _changes = <String, UnansweredChanges<String>>{};

  @override
  Map<String, HermesRoomNaming> build() {
    ref.watch(hermesApiServiceProvider);
    _changes.clear();
    return const {};
  }

  /// Names room [roomId], which was read as [before], [name] on [service]. The
  /// last of several counts. Refused, it is as it was, and this throws.
  Future<void> rename(
    String roomId,
    String name, {
    required String before,
    required HermesDesktopApiService service,
  }) {
    final changes = _changes[roomId] ??= UnansweredChanges();
    var first = !changes.isWaiting;
    if (first) changes.read(before);
    return changes.change<void>(
      over: (_) => name,
      send: () => service.renameRoom(roomId, name),
      taken: (_, _) => name,
      shows: () {
        // Another connection's rooms by now.
        if (!ref.mounted || !identical(_changes[roomId], changes)) return;
        final read = first ? null : state[roomId]?.before;
        first = false;
        state = {
          ...state,
          roomId: (
            before: read ?? before,
            name: changes.shown!,
            waiting: changes.isWaiting,
          ),
        };
      },
    );
  }

  /// The room and the list were read as [name] since Hermes took one for
  /// [roomId].
  void read(String roomId, String name) {
    final asked = ref.mounted ? state[roomId] : null;
    if (asked == null) return;
    if (asked.waiting) {
      state = {
        ...state,
        roomId: (before: name, name: asked.name, waiting: true),
      };
      return;
    }
    _changes.remove(roomId);
    state = {...state}..remove(roomId);
  }
}
