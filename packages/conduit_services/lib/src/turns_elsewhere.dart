part of 'turns_service.dart';

/// Answers another of the account's devices asked for, in the chats the
/// windows show: each is told as a turn, as those begun here are. Over an
/// app's own container the app's page follows them ([TurnsService._followAppTurn]).
///
/// They are not ours: nothing but Stop stops them, neither leaving the account
/// nor the end of this service.
extension _AnswersElsewhere on TurnsService {
  /// The chats a window shows that the server says are answering, and no turn
  /// here runs in.
  void _followElsewhere() {
    if (_followsAppChat || _disposed) return;
    for (final chatId in _container.read(activeChatIdsProvider)) {
      if (_events.watches(chatId) && !isRunning(chatId)) {
        unawaited(_followIn(chatId));
      }
    }
  }

  Future<void> _followIn(String chatId) async {
    if (!_lookingElsewhere.add(chatId)) return;
    try {
      // The server also lists what it does after an answer, as making a title:
      // only its copy says whether one is being written.
      final chat = await _container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
      if (chat == null || !answersUnfinished(chat) || isRunning(chatId)) return;
      final here = _sessionOf(chatId);
      final session = await _sessionFor(chatId, follow: false);
      try {
        if (!TurnsService._busy(session) && _events.watches(chatId)) {
          session.followsElsewhere = true;
          // One that opens just now opens on the answer, and follows it.
          if (identical(session, here)) {
            await followAnswerIn(
              session.scope.container.read(chatMessagesProvider.notifier),
              chat,
            );
          }
          _project(session);
        }
      } finally {
        _release(session);
      }
    } on Object catch (error, stackTrace) {
      // Another account is in charge, or the chat can't be read now: its end
      // brings the answer, as `chats.changed` does.
      DebugLogger.error(
        'answer-elsewhere-not-followed',
        scope: 'daemon/turns',
        error: error,
        stackTrace: stackTrace,
        data: <String, Object?>{'chatId': chatId},
      );
    } finally {
      _lookingElsewhere.remove(chatId);
    }
  }
}
