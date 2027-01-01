part of 'turns_service.dart';

/// The follow-up questions of an answer, which Open WebUI makes after it, with a
/// slow model long after. The windows read the chat again for them.
///
/// The server tells of them before it saves them, and saves them without a new date
/// for the chat: nothing that goes by that date sees them.
extension _LateFollowUps on TurnsService {
  /// They came over the socket of [session], whose [turn] is over.
  void _tellLateFollowUps(
    _ChatSession session,
    _Turn turn,
    List<ChatMessage> messages,
  ) {
    final chatId = session.chatId;
    final now = [
      for (final id in turn.answers)
        ...?TurnsService._find(session, messages, id)?.followUps,
    ];
    if (session.root ||
        chatId == null ||
        now.isEmpty ||
        const ListEquality<String>().equals(now, turn.lateFollowUps)) {
      return;
    }
    turn.lateFollowUps = now;
    final switches = _container.read(accountSwitchCountProvider);
    unawaited(() async {
      // The windows are given the stored copy, which has them after this one's
      // write: that is asked for once the listeners of the messages are through.
      await null;
      await _container
          .read(chatLocksProvider)
          .runExclusive(chatId, () async {});
      if (_disposed ||
          _container.read(accountSwitchCountProvider) != switches) {
        return;
      }
      _announce(chatId);
    }());
  }

  /// The server says that [chatId] runs nothing any more ([ActiveChatIds.idle]), so
  /// what it made after the answer is saved. No turn here may be left to hear of it.
  void _readOnceIdle(String chatId) {
    if (_followsAppChat ||
        _disposed ||
        !_events.watches(chatId) ||
        isRunning(chatId)) {
      return;
    }
    unawaited(_announceWhenSynced(() => chatId));
  }
}
