part of 'fake_owui_auth_server.dart';

/// How a completion is answered: its words or a continuation's, as they are told and
/// stored, and the end of one nobody runs.
extension _OwuiAnswers on FakeOwuiChats {
  /// A chat's stop with no task of [userId]'s running there, as Open WebUI
  /// 0.13 answers it: each of the user's answers in [chatId] still not done is
  /// marked done, with the text it has stored and without moving the chat's
  /// `updated_at`, and the user's sockets hear that it ended.
  void _finishUnfinished(String chatId, String userId) {
    final row = stored[chatId];
    final messages =
        ((row?['chat'] as Map?)?['history'] as Map?)?['messages'] as Map?;
    for (final message in messages?.values ?? const <Object?>[]) {
      if (message is! Map ||
          message['role'] != 'assistant' ||
          message['done'] != false ||
          (message['user_id'] ?? row!['user_id']) != userId) {
        continue;
      }
      message['done'] = true;
      final id = message['id'] as String;
      _event(chatId, id, <String, dynamic>{
        'type': 'chat:completion',
        'data': <String, dynamic>{'done': true, 'output': null},
      });
      _event(chatId, id, <String, dynamic>{'type': 'chat:tasks:cancel'});
      _event(chatId, id, <String, dynamic>{
        'type': 'chat:active',
        'data': <String, dynamic>{'active': false},
      });
    }
  }

  /// Streams [task]'s answer [messageId] in [chatId], word by word, into
  /// [message] (its stored copy) and onto the socket; a stopped task ends
  /// where it was.
  Future<void> _run(
    String task,
    String chatId,
    String messageId,
    Map<String, dynamic>? message,
  ) async {
    final words = answer.split(' ');
    final open = holdStream;
    holdStream = null;
    if (open != null) _holds[task] = open;
    final unheard = firstWordUnheard;
    firstWordUnheard = false;
    final first = holdFirstWord;
    holdFirstWord = null;
    if (message != null) _written[task] = message;
    if (first != null) {
      await first.future;
      if (!_running.containsKey(task)) return;
    }
    for (var i = 0; i < words.length; i++) {
      final content = words.take(i + 1).join(' ');
      message?['content'] = content;
      if (i > 0 || !unheard) {
        _event(chatId, messageId, <String, dynamic>{
          'type': 'chat:completion',
          'data': <String, dynamic>{'content': content},
        });
      }
      if (i == 0 && open != null) await open.future;
      if (!_running.containsKey(task)) return;
    }
    message?['done'] = true;
    _running.remove(task);
    _written.remove(task);
    _holds.remove(task);
    _event(chatId, messageId, <String, dynamic>{
      'type': 'chat:completion',
      'data': <String, dynamic>{'done': true, 'content': answer},
    });
  }

  /// Continues [task]'s stored answer [message] with [answer]'s words, as
  /// Open WebUI 0.13.4 streams a continuation: every event a snapshot of the
  /// whole output, its earlier words first; a stopped task ends where it was.
  Future<void> _continue(
    String task,
    String chatId,
    String messageId,
    Map<String, dynamic> message,
  ) async {
    final before = message['content'] as String? ?? '';
    final words = answer.split(' ');
    final open = holdStream;
    holdStream = null;
    if (open != null) _holds[task] = open;
    List<Map<String, dynamic>> output(String text, String status) => [
      <String, dynamic>{
        'type': 'message',
        'id': 'msg-$messageId',
        'role': 'assistant',
        'status': status,
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'output_text', 'text': text},
        ],
      },
    ];
    final late = saveContinuationLate;
    var text = before;
    for (var i = 0; i < words.length; i++) {
      text = '$before ${words.take(i + 1).join(' ')}';
      if (!late) {
        message
          ..['content'] = text
          ..['output'] = output(text, 'in_progress');
      }
      _event(chatId, messageId, <String, dynamic>{
        'type': 'chat:completion',
        'data': <String, dynamic>{
          'output': output(text, 'in_progress'),
          'flush': true,
        },
      });
      if (i == 0 && open != null) await open.future;
      if (!_running.containsKey(task)) {
        message['done'] = true;
        return;
      }
    }
    void save() => message
      ..['done'] = true
      ..['content'] = text
      ..['output'] = output(text, 'completed');
    if (late) {
      message['done'] = true;
      _lateSave = save;
    } else {
      save();
    }
    _running.remove(task);
    _holds.remove(task);
    _event(chatId, messageId, <String, dynamic>{
      'type': 'chat:completion',
      'data': <String, dynamic>{
        'done': true,
        'output': output(text, 'completed'),
      },
    });
  }

  /// The answer [id] to [question], in [chatId]'s stored history, as Open
  /// WebUI adds them when it takes the completion; null for a chat it does
  /// not keep. Only an answer the chat did not have becomes its current
  /// message (`upsert_message_to_history` in Open WebUI's `models/chats.py`).
  Map<String, dynamic>? _answerIn(
    String chatId, {
    required String id,
    required Map<String, dynamic>? question,
    required String? model,
    int modelIdx = 0,
  }) {
    final row = stored[chatId];
    if (row == null) return null;
    final chat = row['chat'] as Map<String, dynamic>;
    final history = Map<String, dynamic>.of(
      chat['history'] as Map<String, dynamic>? ?? const {},
    );
    final messages = Map<String, dynamic>.of(
      history['messages'] as Map<String, dynamic>? ?? const {},
    );
    final questionId = question?['id'] as String?;
    if (questionId != null) {
      final asked = messages[questionId] = <String, dynamic>{
        ...question!,
        ...?messages[questionId] as Map<String, dynamic>?,
      };
      asked['childrenIds'] = <Object?>{
        ...asked['childrenIds'] as List? ?? const [],
        id,
      }.toList();
    }
    final known = messages.containsKey(id);
    final message = messages[id] = <String, dynamic>{
      'id': id,
      'parentId': questionId,
      'childrenIds': <String>[],
      'role': 'assistant',
      'content': '',
      'model': model,
      'modelName': model,
      'modelIdx': modelIdx,
      'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'done': false,
    };
    history
      ..['messages'] = messages
      ..['currentId'] = known ? history['currentId'] : id;
    chat['history'] = history;
    return message;
  }
}
