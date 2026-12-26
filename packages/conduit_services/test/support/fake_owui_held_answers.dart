part of 'fake_owui_auth_server.dart';

extension _HeldAnswers on FakeOwuiChats {
  /// Holds [question], sent under [replyId] while it runs elsewhere.
  void _hold(String chatId, String replyId, Map<String, dynamic> question) {
    final chat = stored[chatId]!['chat'] as Map<String, dynamic>;
    final messages =
        (chat['history'] as Map<String, dynamic>)['messages']
            as Map<String, dynamic>;
    final id = question['id'] as String;
    messages[id] = <String, dynamic>{
      ...question,
      'parentId': replyId,
      'childrenIds': <String>[],
      'meta': <String, dynamic>{'status': 'pending'},
    };
    final reply = messages[replyId] as Map<String, dynamic>;
    reply['childrenIds'] = <Object?>[
      ...reply['childrenIds'] as List? ?? const [],
      id,
    ];
    _touch(chatId);
  }

  /// Answers the messages held under [replyId] that nothing answers: Open
  /// WebUI reads a message's answers from the messages naming it as parent.
  void _answerHeld(String chatId, String replyId) {
    final chat = stored[chatId]!['chat'] as Map<String, dynamic>;
    final history = chat['history'] as Map<String, dynamic>;
    final messages = history['messages'] as Map<String, dynamic>;
    final waiting = <Map<String, dynamic>>[
      for (final message in messages.values.cast<Map<String, dynamic>>())
        if (message['parentId'] == replyId &&
            (message['meta'] as Map?)?['status'] == 'pending' &&
            !messages.values.any(
              (other) => (other as Map)['parentId'] == message['id'],
            ))
          message,
    ];
    if (waiting.isEmpty) return;
    final n = ++_tasks;
    if (answerHeldInPlace && waiting.length == 1) {
      final question = waiting.single;
      final answerId = 'held-answer-$n';
      question['meta'] = <String, dynamic>{};
      question['childrenIds'] = <String>[answerId];
      messages[answerId] = <String, dynamic>{
        'id': answerId,
        'parentId': question['id'],
        'childrenIds': <String>[],
        'role': 'assistant',
        'content': answer,
        'model': 'kettle-model',
        'timestamp': clock.now().millisecondsSinceEpoch ~/ 1000,
        'done': true,
      };
      history['currentId'] = answerId;
      _touch(chatId);
      _event(chatId, answerId, <String, dynamic>{'type': 'chat:reload'});
      return;
    }
    final questionId = 'held-question-$n';
    final answerId = 'held-answer-$n';
    for (final message in waiting) {
      messages.remove(message['id']);
    }
    final reply = messages[replyId] as Map<String, dynamic>;
    reply['childrenIds'] = <Object?>[
      for (final child in reply['childrenIds'] as List? ?? const [])
        if (!waiting.any((m) => m['id'] == child)) child,
      questionId,
    ];
    messages[questionId] = <String, dynamic>{
      'id': questionId,
      'parentId': replyId,
      'childrenIds': <String>[answerId],
      'role': 'user',
      'content': waiting.map((m) => m['content']).join('\n\n'),
      'meta': <String, dynamic>{},
      'timestamp': clock.now().millisecondsSinceEpoch ~/ 1000,
    };
    messages[answerId] = <String, dynamic>{
      'id': answerId,
      'parentId': questionId,
      'childrenIds': <String>[],
      'role': 'assistant',
      'content': answer,
      'model': 'kettle-model',
      'timestamp': clock.now().millisecondsSinceEpoch ~/ 1000,
      'done': true,
    };
    history['currentId'] = answerId;
    _touch(chatId);
    _event(chatId, answerId, <String, dynamic>{'type': 'chat:reload'});
  }
}
