import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show composerDraftStoreOf;
import 'package:conduit_core/utils/debug_logger.dart';

import 'hermes_room_sends.dart' show HermesRoomPlace;

final hermesRoomDraftsProvider = Provider<HermesRoomDrafts>(
  HermesRoomDrafts.new,
);

/// What is typed in the message boxes of rooms and not sent. It is stored on the
/// device with the chats' drafts of the same connection, and goes with that.
class HermesRoomDrafts {
  HermesRoomDrafts(this._ref);

  final Ref _ref;
  final _words = <HermesRoomPlace, String>{};
  final _toStore = <HermesRoomPlace>{};

  /// The words of [room]'s box, once they are known.
  Future<String> read(HermesRoomPlace room) async {
    if (_words[room] case final words?) return words;
    try {
      final stored = await composerDraftStoreOf(
        _ref,
        _ref.read(directLocalDatabaseProvider),
      ).read(_scope(room), room.roomId);
      return _words[room] ??= stored ?? '';
    } catch (error) {
      _log('hermes-room-words-not-read', error);
      return _words[room] ?? '';
    }
  }

  /// [words] are in [room]'s box: one write for what is typed until its turn.
  void type(HermesRoomPlace room, String words) {
    _words[room] = words;
    if (_toStore.add(room)) unawaited(_store(room));
  }

  Future<void> _store(HermesRoomPlace room) async {
    // Behind what else is typed in this turn.
    await null;
    _toStore.remove(room);
    try {
      await composerDraftStoreOf(
        _ref,
        _ref.read(directLocalDatabaseProvider),
      ).save(_scope(room), room.roomId, _words[room] ?? '');
    } catch (error) {
      _log('hermes-room-words-not-stored', error);
    }
  }

  /// One of the connection's own ([ComposerDraftsDao.hermesOwnerOf]), beside that
  /// of the room's messages that weren't sent.
  static String _scope(HermesRoomPlace room) => 'hermes:${room.owner}:room-box';

  static void _log(String what, Object error) => DebugLogger.warning(
    what,
    scope: 'hermes/rooms',
    data: {'errorType': error.runtimeType.toString()},
  );
}
