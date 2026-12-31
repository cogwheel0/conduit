import 'dart:math' show max;

import '../mappers/conversation_assembler.dart' show shownLastReadAt;
import 'chats_dao.dart' show AllReadBoundary;

/// A chat as Mark All as Read saw it: the date it reads it through, and its
/// hold as stored then.
typedef ChatReadThrough = ({int through, bool heldUnread, int? heldTextAt});

/// Each Mark All as Read that the server has not answered: its chats show as read
/// meanwhile. Nothing of it is stored before the server took it, so there is
/// nothing to undo.
final class UnansweredAllReads {
  final _boundaries = <AllReadBoundary>[];

  void add(AllReadBoundary boundary) => _boundaries.add(boundary);

  void remove(AllReadBoundary boundary) =>
      _boundaries.removeWhere((other) => identical(other, boundary));

  /// The read chat [chatId] shows for what is stored of it: as it is once the
  /// server took them all (`ChatsDao.markAllRead`). A read or a mark of unread
  /// [pressedAt] since the press counts over it, and so does another hold.
  int? shownRead(
    String chatId, {
    required int? lastReadAt,
    required int updatedAt,
    required bool heldUnread,
    required int? heldTextAt,
    required int pressedAt,
  }) {
    var read = lastReadAt;
    var held = heldUnread;
    for (final (:chats, :began) in _boundaries) {
      final seen = chats[chatId];
      if (seen == null || pressedAt > began) continue;
      read = max(read ?? 0, seen.through);
      if (heldUnread == seen.heldUnread && heldTextAt == seen.heldTextAt) {
        held = false;
        read = max(read, heldTextAt ?? 0);
      }
    }
    return shownLastReadAt(read, updatedAt, heldUnread: held);
  }
}

/// The marks of unread whose request is under way, by chat, and the reads by
/// Mark All as Read that passed a chat over for one.
final class UnreadMarks {
  final _underWay = <String, int>{};
  final _passedOver = <String, ChatReadThrough>{};

  bool isUnderWay(String chatId) => _underWay.containsKey(chatId);

  void begin(String chatId) =>
      _underWay.update(chatId, (n) => n + 1, ifAbsent: () => 1);

  /// Whether Mark All as Read, which would read chat [chatId] as [seen],
  /// leaves it to a mark under way. The server has read it all the same, so
  /// [end] gives [seen] back if it refuses the mark.
  bool passesOver(String chatId, ChatReadThrough seen) {
    if (!isUnderWay(chatId)) return false;
    _passedOver[chatId] = seen;
    return true;
  }

  /// Ends one mark of chat [chatId]. Gives the read it was passed over for,
  /// once no mark is left and the server took none since.
  ChatReadThrough? end(String chatId, {required bool refused}) {
    if (!refused) _passedOver.remove(chatId);
    final left = (_underWay[chatId] ?? 1) - 1;
    if (left > 0) {
      _underWay[chatId] = left;
      return null;
    }
    _underWay.remove(chatId);
    return _passedOver.remove(chatId);
  }
}
