import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';
import 'package:synchronized/synchronized.dart';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_room_log.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart'
    show hermesRoomRefusalDetail, hermesRoomRefusalWords;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/unsent_place.dart';

/// A room of one Hermes connection, whose drafts are [owner]'s
/// (`hermesDraftOwnerProvider`).
typedef HermesRoomPlace = ({String owner, String roomId});

enum HermesRoomSendState {
  /// On its way to Hermes, or waiting for the one written before it.
  sending,

  /// Hermes has it; the room's log is still to show it.
  taken,

  /// It isn't sent, and waits for [HermesRoomSends.again].
  failed,
}

/// A message written here that its room's log doesn't show yet.
final class HermesRoomUnsent {
  const HermesRoomUnsent({
    required this.send,
    required this.at,
    this.after,
    this.state = HermesRoomSendState.sending,
    this.reason,
  });

  final HermesRoomSend send;
  final DateTime at;

  /// The newest event the log had as it was written, 0 where it had none: known
  /// at the latest with the first read of it.
  final int? after;
  final HermesRoomSendState state;

  /// Hermes's own words for why it refused it, if it gave any.
  final String? reason;

  /// What it goes by, here and in the log.
  String get id => send.logEventId;

  /// The key of its row (`HermesRoomMessageItem.key`).
  String get key => 'message:$id';
  String get text => send.text;
  bool get failed => state == HermesRoomSendState.failed;

  /// Its place in the log: behind what was there as it was written, once it
  /// wasn't sent.
  int get place => failed ? after ?? atTheEnd : atTheEnd;

  HermesRoomUnsent _with({
    HermesRoomSendState? state,
    int? after,
    String? reason,
  }) => HermesRoomUnsent(
    send: send,
    at: at,
    after: after ?? this.after,
    state: state ?? this.state,
    reason: reason,
  );

  Map<String, Object?> _toJson() => {
    'id': send.eventId,
    'thread': send.threadId,
    'text': text,
    'at': at.millisecondsSinceEpoch,
    'after': after,
    'reason': ?reason,
  };

  /// The last there is a [DateTime] for.
  static const _lastDate = 8640000000000000;

  /// One an earlier run left: nobody knows whether Hermes has it, until the log
  /// is read.
  static HermesRoomUnsent? _fromJson(Object? json) => switch (json) {
    {
      'id': final String id,
      'thread': final String thread,
      'text': final String text,
      'at': final int at,
      'after': final int? after,
    } && final stored
        when at.abs() <= _lastDate =>
      HermesRoomUnsent(
        send: HermesRoomSend(text: text, eventId: id, threadId: thread),
        at: DateTime.fromMillisecondsSinceEpoch(at),
        after: after,
        state: HermesRoomSendState.failed,
        reason: hermesRoomRefusalWords(stored['reason']),
      ),
    _ => null,
  };
}

/// The messages of each room that its log doesn't show yet, in the order
/// written. They are stored on the device until Hermes has them: neither a
/// closed page nor the end of the app loses their words.
final hermesRoomSendsProvider =
    NotifierProvider<
      HermesRoomSends,
      Map<HermesRoomPlace, List<HermesRoomUnsent>>
    >(HermesRoomSends.new);

/// Sends messages to rooms, and shows them from the press on.
///
/// Hermes files a message under the id it is sent with, and posts one of the
/// same id once. So it can be sent again at any time, and the log says which
/// message is which.
class HermesRoomSends
    extends Notifier<Map<HermesRoomPlace, List<HermesRoomUnsent>>> {
  /// One post at a time for a room, in the order written.
  final _lines = <HermesRoomPlace, Lock>{};
  final _stores = <HermesRoomPlace, Lock>{};
  final _read = <HermesRoomPlace, Future<bool>>{};

  @override
  Map<HermesRoomPlace, List<HermesRoomUnsent>> build() => const {};

  List<HermesRoomUnsent> of(HermesRoomPlace room) => state[room] ?? const [];

  /// Brings what an earlier run left unsent in [room]. Answers whether that is
  /// known: one that couldn't be read is read anew the next time.
  Future<bool> open(HermesRoomPlace room) async {
    final read = _read[room] ??= _bring(room);
    final known = await read;
    if (!known && identical(_read[room], read)) unawaited(_read.remove(room));
    return known;
  }

  Future<bool> _bring(HermesRoomPlace room) async {
    final String? stored;
    try {
      stored =
          (await ref
                  .read(directLocalDatabaseProvider)
                  .composerDraftsDao
                  .readDraft(_scope(room), room.roomId))
              ?.content;
    } catch (error) {
      _unstored('hermes-room-unsent-unread', error);
      return false;
    }
    if (!ref.mounted) return true;
    final here = {for (final one in of(room)) one.id};
    // Those written before this was known are still to be stored.
    if (here.isNotEmpty) unawaited(_store(room));
    if (stored == null) return true;
    _put(room, [
      ..._left(stored).where((one) => !here.contains(one.id)),
      ...of(room),
    ]);
    return true;
  }

  static List<HermesRoomUnsent> _left(String stored) {
    try {
      return [
        for (final one in jsonDecode(stored) as List)
          ?HermesRoomUnsent._fromJson(one),
      ];
    } catch (error) {
      _unstored('hermes-room-unsent-unreadable', error);
      return const [];
    }
  }

  /// Sends [text] to [room] over [service]. It completes once Hermes has it,
  /// and throws when it hasn't: the message then stands there as not sent.
  /// [after] is the newest event of the log shown, null before it is read.
  Future<void> send(
    HermesRoomPlace room,
    String text, {
    required HermesDesktopApiService service,
    required int? after,
  }) {
    final unsent = HermesRoomUnsent(
      send: HermesRoomSend(text: text),
      at: clock.now(),
      after: after,
    );
    _put(room, [...of(room), unsent]);
    return _post(room, unsent, service, _store(room));
  }

  /// Sends the message [id] that wasn't sent once more, behind those written
  /// since.
  Future<void> again(
    HermesRoomPlace room,
    String id, {
    required HermesDesktopApiService service,
  }) {
    final unsent = of(room).where((one) => one.id == id).firstOrNull;
    if (unsent == null || !unsent.failed) return Future.value();
    final sending = unsent._with(state: HermesRoomSendState.sending);
    _put(room, [...of(room).where((one) => one.id != id), sending]);
    return _post(room, sending, service, _store(room));
  }

  /// Lets go of the message [id] that wasn't sent.
  Future<void> drop(HermesRoomPlace room, String id) {
    _put(room, [
      for (final one in of(room))
        if (one.id != id || !one.failed) one,
    ]);
    return _store(room);
  }

  /// [events] are the room's log, which holds those of ours that Hermes has.
  void logged(HermesRoomPlace room, List<HermesRoomEvent> events) {
    final here = of(room);
    if (here.isEmpty) return;
    final there = {for (final event in events) ?event.eventId};
    final newest = events.lastOrNull?.seq ?? 0;
    final left = [
      for (final one in here)
        if (!there.contains(one.id))
          one.after == null
              ? one._with(after: newest, reason: one.reason)
              : one,
    ];
    if (left.length == here.length &&
        left.indexed.every((one) => identical(one.$2, here[one.$1]))) {
      return;
    }
    _put(room, left);
    unawaited(_store(room));
  }

  /// [stored] by now, not once it has its turn: the one before it can hang.
  Future<void> _post(
    HermesRoomPlace room,
    HermesRoomUnsent unsent,
    HermesDesktopApiService service,
    Future<void> stored,
  ) => (_lines[room] ??= Lock()).synchronized(() async {
    await stored;
    try {
      await service.sendRoomMessage(room.roomId, unsent.send);
      _change(
        room,
        unsent.id,
        (one) => one._with(state: HermesRoomSendState.taken),
      );
    } catch (error) {
      // The log can have shown it already: Hermes has it then.
      if (!_change(
        room,
        unsent.id,
        (one) => one._with(
          state: HermesRoomSendState.failed,
          reason: hermesRoomRefusalDetail(error),
        ),
      )) {
        return;
      }
      rethrow;
    } finally {
      await _store(room);
    }
  });

  /// Whether message [id] is still among those of [room].
  bool _change(
    HermesRoomPlace room,
    String id,
    HermesRoomUnsent Function(HermesRoomUnsent one) change,
  ) {
    if (!ref.mounted || !of(room).any((one) => one.id == id)) return false;
    _put(room, [for (final one in of(room)) one.id == id ? change(one) : one]);
    return true;
  }

  void _put(HermesRoomPlace room, List<HermesRoomUnsent> unsent) {
    if (!ref.mounted) return;
    state = {
      for (final MapEntry(:key, :value) in state.entries)
        if (key != room) key: value,
      if (unsent.isNotEmpty) room: List.unmodifiable(unsent),
    };
  }

  /// Stores what Hermes doesn't have of [room], as it is by its turn. Nothing is
  /// written over what couldn't be read.
  Future<void> _store(HermesRoomPlace room) async {
    if (!await open(room)) return;
    await (_stores[room] ??= Lock()).synchronized(() async {
      if (!ref.mounted) return;
      final waiting = [
        for (final one in of(room))
          if (one.state != HermesRoomSendState.taken) one._toJson(),
      ];
      try {
        final drafts = ref.read(directLocalDatabaseProvider).composerDraftsDao;
        waiting.isEmpty
            ? await drafts.deleteDraft(_scope(room), room.roomId)
            : await drafts.saveDraft(
                scope: _scope(room),
                chatId: room.roomId,
                content: jsonEncode(waiting),
                updatedAt: clock.now().millisecondsSinceEpoch,
              );
      } catch (error) {
        _unstored('hermes-room-unsent-unstored', error);
      }
    });
  }

  /// One of the connection's own, so it goes with that.
  static String _scope(HermesRoomPlace room) => 'hermes:${room.owner}:rooms';

  static void _unstored(String what, Object error) => DebugLogger.warning(
    what,
    scope: 'hermes/rooms',
    data: {'errorType': error.runtimeType.toString()},
  );
}
