/// A chat as Mark All as Read saw it: the date it reads it through, and its
/// hold as stored then.
typedef ChatReadThrough = ({int through, bool heldUnread, int? heldTextAt});

/// A chat's read state as stored.
typedef StoredReadState = ({int? lastReadAt, bool heldUnread});

/// A chat that Mark All as Read read here before the server took it: what it
/// was, and the [ChatsDao.localReadStateClock] of that read.
final class _ReadAhead {
  _ReadAhead(this.was, this.at);

  final StoredReadState was;
  final int at;

  /// The change made next here is a mark of unread.
  bool marked = false;
}

/// The marks of unread and the reads by Mark All as Read whose request is under
/// way, by chat, and the reads by Mark All as Read that passed a chat over for a
/// mark.
final class UnreadMarks {
  final _underWay = <String, int>{};
  final _passedOver = <String, ChatReadThrough>{};
  final _ahead = <String, _ReadAhead>{};
  final _before = <String, StoredReadState>{};

  bool isUnderWay(String chatId) => _underWay.containsKey(chatId);

  /// Whether the server is still to answer a change of chat [chatId]'s read
  /// state: until then no list it gives says what is so.
  bool isUnanswered(String chatId) =>
      isUnderWay(chatId) || _ahead.containsKey(chatId);

  /// Begins a mark of chat [chatId], whose read state was last changed here
  /// [at].
  void begin(String chatId, {required int? at}) {
    _underWay.update(chatId, (n) => n + 1, ifAbsent: () => 1);
    if (_ahead[chatId] case final ahead? when ahead.at == at) {
      ahead.marked = true;
    }
  }

  void readAhead(String chatId, StoredReadState was, {required int at}) =>
      _ahead[chatId] = _ReadAhead(was, at);

  /// What chat [chatId] is again as the server refuses Mark All as Read: null
  /// where something here changed it since [readAhead], [at] being the last
  /// change. A mark of unread made since gives it back, if it is refused, too
  /// ([takeBefore]).
  StoredReadState? takeAheadBack(String chatId, {required int? at}) {
    final ahead = _ahead[chatId];
    if (ahead == null) return null;
    if (ahead.at == at) return ahead.was;
    if (ahead.marked && isUnderWay(chatId)) _before[chatId] = ahead.was;
    return null;
  }

  void endAhead(Iterable<String> chatIds) => chatIds.forEach(_ahead.remove);

  StoredReadState? takeBefore(String chatId) => _before.remove(chatId);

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
    if (!refused) {
      _passedOver.remove(chatId);
      _before.remove(chatId);
    }
    final left = (_underWay[chatId] ?? 1) - 1;
    if (left > 0) {
      _underWay[chatId] = left;
      return null;
    }
    _underWay.remove(chatId);
    _before.remove(chatId);
    return _passedOver.remove(chatId);
  }
}
