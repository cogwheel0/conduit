part of 'push_sync.dart';

/// Messages sent one after the other while the server was away.
extension WaitingMessages on PushSync {
  /// The [answers] of [messages], chat [chatId]'s, that a push leaves out as
  /// their turn will ask to be held (the server would move the question below
  /// its own answer), and all that is [below] them. That is owed until its own
  /// turn: under another message the model would never hear the answer it
  /// follows. A pull keeps both while the turns are queued.
  Future<({Set<String> answers, Set<String> below})> _answersToCome(
    String chatId,
    List<MessageRow> messages,
  ) async {
    final answers = await _db.outboxDao.answersKeptForQueue(chatId);
    return (answers: answers, below: _below(answers, messages));
  }

  /// What follows [ids] among [messages], however far down.
  static Set<String> _below(Set<String> ids, List<MessageRow> messages) {
    final below = <String>{};
    if (ids.isEmpty) return below;
    final repliesTo = <String?, List<String>>{};
    for (final MessageRow(:id, :parentId) in messages) {
      (repliesTo[parentId] ??= []).add(id);
    }
    final next = [...ids];
    while (next.isNotEmpty) {
      next.addAll((repliesTo[next.removeLast()] ?? const []).where(below.add));
    }
    return below;
  }

  /// Whether the question that answer [answerId] of chat [chatId] is about to
  /// be asked for is with no save yet: it waited for the answer it follows
  /// ([_answersToCome]), which is there now.
  Future<bool> questionWaits(String chatId, String answerId) async =>
      (await _questionOf(chatId, answerId))?.dirty ?? false;

  Future<MessageRow?> _questionOf(String chatId, String answerId) async {
    final dao = _db.messagesDao;
    final parentId = (await dao.getMessage(chatId, answerId))?.parentId;
    return parentId == null ? null : dao.getMessage(chatId, parentId);
  }

  /// Saves that question, under what it follows. Of the rest only what is above
  /// it and the server lacks goes too, such as an answer taken back before it
  /// was asked for: Open WebUI refuses a question whose parent it lacks
  /// (`insert_chat_turn`). Any answer it has is left alone, whatever is here.
  /// A server that would lose what is not sent gets the whole chat, and so does
  /// one that holds no history of it: it is asked anew which it is, as this has
  /// waited. Throws [chatIsGone] when the chat is.
  Future<void> pushWaitingQuestion(String chatId, String answerId) async {
    final client = _ownedClient(chatId);
    final raw = await client.getChatRaw(chatId);
    if (raw == null) throw chatIsGone;
    final there = PushSync._serverMessages(chatId, raw['chat']);
    if (there.isEmpty || !await client.keepsAnswersLeftOut(again: true)) {
      return pushUpdateChat(chatId);
    }
    await _chatLocks.runExclusive(chatId, () async {
      final chat = await _db.chatsDao.getChat(chatId);
      final question = await _questionOf(chatId, answerId);
      if (chat == null || chat.deleted || question == null) return;
      final messages = await _db.messagesDao.getForChat(chatId);
      final byId = {for (final message in messages) message.id: message};
      final sent = {question.id};
      var above = byId[question.parentId];
      while (above != null &&
          !there.containsKey(above.id) &&
          sent.add(above.id)) {
        above = byId[above.parentId];
      }
      final rows = chatRowsFromDb(chat, messages)
          .withoutMessages(_below({question.id}, messages))
          .withRefusedAnswersWaiting();
      final blob = ChatBlobMapper.rowsToBlob(PushSync._forServer(rows));
      final answer = await client.updateChat(chatId, {
        'history': {
          'messages': _leaveOut(blob, {
            for (final message in rows.messages)
              if (!sent.contains(message.id)) message.id,
          }),
          'currentId': question.id,
        },
      });
      if (answer == null) throw chatIsGone;
      _db.chatsDao.notePushLanded(chatId);
      // Its answers go as they are written, and the server's copy wins then.
      await _clearDirty(
        chatId: chatId,
        messageIds: [
          question.id,
          for (final message in messages)
            if (message.parentId == question.id) message.id,
        ],
        chatRow: false,
      );
    });
  }
}
