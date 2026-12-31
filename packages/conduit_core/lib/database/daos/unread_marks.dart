/// A chat as Mark All as Read saw it: the date it reads it through, and its
/// hold as stored then.
typedef ChatReadThrough = ({int through, bool heldUnread, int? heldTextAt});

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
