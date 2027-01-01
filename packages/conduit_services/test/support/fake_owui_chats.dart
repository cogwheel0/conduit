part of 'fake_owui_auth_server.dart';

/// The chats of a [FakeOwuiAuthServer] that takes sends, as Open WebUI
/// serves the core's client: a Socket.IO session over Engine.IO (a
/// websocket, or long-polling) on `/ws/socket.io/`, `POST /api/v1/chats/new` to
/// make a chat, `GET`/`POST /api/v1/chats/{id}` to read and save it, and
/// `POST /api/chat/completions` to answer with [answer]: run as a task whose
/// words arrive as `chat:completion` events on the socket, or, sent with no
/// socket session, streamed in the response. Every completion asked for is
/// in [completions].
///
/// [holdAdmission], while set, keeps a completion request waiting after its
/// turn is stored, before its task starts: [admissionAsked] completes as one
/// reaches it. Hold a send in a chat already made: a held first send of a
/// new chat loses its answer here, which it does not against Open WebUI.
/// [holdStream], while set, is taken by the next answer to start: that one
/// keeps running after its first word until the hold is completed or its
/// task is stopped (counted in [stopped]).
/// [refusal], while set, refuses each completion let through admission with
/// it, as Open WebUI's 400.
/// [runElsewhere] starts an answer as another device would; a completion
/// sent under it while it runs is held as Open WebUI 0.13.4 holds one
/// (`{queued: true}`), and answered under new ids once it ends.
final class FakeOwuiChats {
  /// The answer every completion streams.
  String answer = 'The kettle is on.';

  final Map<String, Map<String, dynamic>> stored =
      <String, Map<String, dynamic>>{};

  /// The body of every completion request, in order.
  final List<Map<String, dynamic>> completions = <Map<String, dynamic>>[];

  /// A continuation's words are stored only once the chat has been read
  /// after it ended, as Open WebUI saves the answer after it tells the
  /// socket the answer is done: the first read after the end still has the
  /// answer as it was.
  bool saveContinuationLate = false;
  void Function()? _lateSave;

  /// Shared chats by share id, as `GET /api/v1/chats/share/{id}` answers
  /// them (Open WebUI's `ChatAccessResponse`); a share not here is refused
  /// with 401, as Open WebUI refuses one the user may not read.
  final Map<String, Map<String, dynamic>> shares =
      <String, Map<String, dynamic>>{};

  static const _noShare = "We could not find what you're looking for :/";

  /// What a request without a session that counts is told at [path], where
  /// that is a share's: Open WebUI takes the reader optionally there
  /// (`get_shared_chat_by_id`, 0.11 to 0.14.3), and speaks of the session only
  /// for a share there is.
  String? _shareRefusedToNobody(String path) {
    final id = RegExp(r'^/api/v1/chats/share/([^/]+)$').firstMatch(path)?[1];
    if (id == null) return null;
    shareReads.add(id);
    return shares.containsKey(id)
        ? 'Your session has expired or the token is invalid. '
              'Please sign in again.'
        : _noShare;
  }

  /// The share ids read, in order.
  final List<String> shareReads = <String>[];

  /// What a filter leaves of an answer that a client asks it for, as before 0.9.
  String? filterLeaves;

  /// While set, the filter takes until it completes; [filterAsked] completes as it
  /// begins.
  Completer<void>? holdFilter;
  final Completer<void> filterAsked = Completer<void>();

  Completer<void>? holdAdmission;
  Completer<void> admissionAsked = Completer<void>();

  Completer<void>? holdStream;

  /// Completes once a completion's task is running here, as Open WebUI
  /// registers it before it answers the request.
  Completer<void> taskStarted = Completer<void>();

  /// While set, taken by the next answer to start, whose first word waits
  /// for it: a model that is slow to start, so the client is listening by
  /// then.
  Completer<void>? holdFirstWord;

  /// Whether the first word of the next answer to start is still on its way
  /// here when it is stopped: saved, but never heard. With [holdStream].
  bool firstWordUnheard = false;

  Map<String, dynamic>? refusal;

  /// While set, a new turn is refused with it, as 403, before anything of it is
  /// stored.
  Map<String, dynamic>? turnRefusal;

  /// The summary a Compact (`POST /api/v1/chats/{id}/compact`) writes on
  /// the chat's current message, as Open WebUI stores it.
  String compactSummary = 'The kettle was put on.';

  /// Each Compact asked, by chat id and the model it named.
  final List<({String chatId, String? model})> compactions =
      <({String chatId, String? model})>[];

  /// While set, a Compact waits for it once it has been asked
  /// ([compactAsked]), before anything is stored.
  Completer<void>? holdCompaction;
  Completer<void> compactAsked = Completer<void>();

  /// While set, a Compact that stored its summary waits for it before it
  /// answers ([compactStored] completes once the summary is stored).
  Completer<void>? holdCompactionReply;
  Completer<void> compactStored = Completer<void>();

  /// A Compact that stored its summary never answers: its connection is
  /// cut, as a reply lost on the way is.
  bool dropCompactionReply = false;

  /// The next new chat, once it is stored: a send can be told as begun before.
  Future<Map<String, dynamic>> get nextNewChat =>
      (_newChat ??= Completer()).future;
  Completer<Map<String, dynamic>>? _newChat;

  /// While set, a new chat (`POST /api/v1/chats/new`) waits for it before it
  /// is made; [newChatAsked] completes as one reaches it.
  Completer<void>? holdNewChats;
  Completer<void> newChatAsked = Completer<void>();

  /// While set, reads of a chat it keeps (`GET /api/v1/chats/{id}`) wait for
  /// it, once [chatReadsToPass] more reads have gone through; [chatReadAsked]
  /// completes as one reaches it.
  Completer<void>? holdChatReads;

  /// How often each chat it keeps was read.
  final Map<String, int> chatReads = <String, int>{};
  int chatReadsToPass = 0;
  Completer<void> chatReadAsked = Completer<void>();

  /// While set, the first page of the chat list (`GET /api/v1/chats/`)
  /// waits for it: a sync cycle, which starts there, reads no chat until it
  /// completes, while a pull of one chat reads it as before.
  Completer<void>? holdChatLists;

  /// While set, saves of a chat it keeps (`POST /api/v1/chats/{id}`) wait
  /// for it; [chatSaveAsked] completes as one reaches it.
  Completer<void>? holdChatSaves;
  Completer<void> chatSaveAsked = Completer<void>();

  final _storedAs = <(bool Function(), Completer<void>)>[];

  /// Completes once [ready], asked now and after each answered request.
  Future<void> storedAs(bool Function() ready) {
    if (ready()) return Future.value();
    final told = Completer<void>();
    _storedAs.add((ready, told));
    return told.future;
  }

  void _tellStored() => _storedAs.removeWhere((waits) {
    if (!waits.$1()) return false;
    waits.$2.complete();
    return true;
  });

  /// Completed with the chat's id, and cleared, once a save of a chat it
  /// keeps is applied.
  Completer<String>? chatSaved;
  Map<String, dynamic>? lastSave;

  /// While set, a chat's delete (`DELETE /api/v1/chats/{id}`) waits for it;
  /// [chatDeleteAsked] completes as one reaches it.
  Completer<void>? holdChatDeletes;
  Completer<void> chatDeleteAsked = Completer<void>();

  /// While set, a copy of a chat, a branch, its link and Compact are refused with
  /// it, as 400.
  Map<String, dynamic>? actionRefusal;

  /// Chats whose delete is refused, as Open WebUI refuses it to an account that
  /// has no right to delete chats.
  final refusedChatDeletes = <String>{};

  /// While set, a message delete (`DELETE /api/v1/chats/{id}/messages/{id}`)
  /// is done, and its answer waits for it. [messageDeleteAsked] completes as
  /// one is done, held or not.
  Completer<void>? holdMessageDeletes;
  Completer<void> messageDeleteAsked = Completer<void>();

  /// A held chat read or save, once let go, loses its connection instead of
  /// being answered, as when the network drops.
  bool dropHeldChats = false;

  /// The answers streaming in a response, held after their first word.
  final Set<Completer<void>> _streamHolds = <Completer<void>>{};

  /// The stream holds the running tasks took.
  final Map<String, Completer<void>> _holds = <String, Completer<void>>{};

  /// Task ids stopped, by `/api/tasks/stop/{id}` or with their chat's
  /// (`/api/tasks/chat/{id}/stop`).
  final List<String> stopped = <String>[];

  /// While set, a stop of a task ([stopped]) is answered once it completes.
  Completer<void>? holdStop;

  /// The running tasks, by id, and the chat each answers in.
  final Map<String, String> _running = <String, String>{};
  /// Whether the list of a chat's tasks can't be read.
  bool taskListsFail = false;

  /// While set, the list of a chat's tasks is answered once it completes.
  Completer<void>? holdTaskLists;

  /// Their answers, which a stop finishes with the words written by then, as
  /// Open WebUI saves a cancelled one before it answers the stop. It says
  /// before that, too, when the chat has no other task.
  final _written = <String, Map<String, dynamic>>{};
  /// The next stopped answer's unheard text, saved with its stop or [late].
  ({String text, bool late})? textOfStopped;
  Future<void> _finishStopped(String task, String? chat) async {
    await holdStop?.future;
    final message = _written.remove(task), said = textOfStopped;
    textOfStopped = null;
    void save() => message?.addAll({'content': ?said?.text, 'done': true});
    said?.late ?? false ? _lateSave = save : save();
    if (chat != null && !_running.containsValue(chat)) {
      chatActive(chat, active: false);
    }
  }

  var _made = 0;
  var _tasks = 0;

  /// Answers [runElsewhere] started that are still running, by message id.
  final Set<String> _elsewhere = <String>{};

  /// Completion requests held behind an answer running elsewhere.
  final List<Map<String, dynamic>> heldCompletions = <Map<String, dynamic>>[];

  /// While set, the end of an answer [runElsewhere] answers a message held
  /// alone under it in place, under its own id, rather than as a copy under
  /// a new one. Several held under it are still answered as one copy, as
  /// Open WebUI keeps a message's id only for a batch of one.
  bool answerHeldInPlace = false;

  /// Tool calls answered with `POST /api/v1/chats/{id}/messages/{id}/resolve`,
  /// as `chatId/messageId`.
  final List<String> resolutions = <String>[];

  /// Messages deleted with `DELETE /api/v1/chats/{id}/messages/{id}`, as
  /// `chatId/messageId`.
  final List<String> deletedMessages = <String>[];

  /// Message ids whose delete is refused, as a server that keeps them.
  final Set<String> refusedMessageDeletes = <String>{};

  /// Moves [chatId]'s `updated_at` on, as Open WebUI does with each change
  /// it makes to a chat itself: a pull reads a chat whose date has not moved
  /// as unchanged. Never the same second twice, so a change made within the
  /// second of the last one still reads as one.
  void _touch(String chatId) {
    final row = stored[chatId]!;
    final now = clock.now().millisecondsSinceEpoch ~/ 1000;
    final last = row['updated_at'] as int? ?? 0;
    row['updated_at'] = now > last ? now : last + 1;
  }

  /// Whether the socket is served over long-polling, as Open WebUI with its
  /// WebSocket support off serves it (and says in its config), instead of
  /// over a websocket. Off, as Open WebUI's default is: a websocket alone,
  /// and every polling handshake answered 400 "Invalid transport".
  bool servesPolling = false;

  /// The transport of every Engine.IO handshake asked for, in order
  /// (`websocket` or `polling`), the ones a stopped server drops included.
  final List<String> socketHandshakes = <String>[];
  final StreamController<String> _handshakes =
      StreamController<String>.broadcast(sync: true);

  /// The transports of the next [count] Engine.IO handshakes to arrive.
  Future<List<String>> nextSocketHandshakes(int count) =>
      _handshakes.stream.take(count).toList();

  void _handshake(String transport) {
    socketHandshakes.add(transport);
    if (!_handshakes.isClosed) _handshakes.add(transport);
  }

  // The socket: one Engine.IO session at a time, over a websocket or by
  // long-polling (its packets for the client's next poll, and that poll
  // while it waits).
  WebSocket? _webSocket;
  String? _sid;
  var _sessions = 0;
  final List<String> _outgoing = <String>[];
  Completer<void>? _outgoingReady;
  var _closed = false;

  void _push(String packet) {
    if (_webSocket case final socket?) {
      try {
        socket.add(packet);
      } on StateError {
        // The client hung up: nothing more reaches it.
      }
      return;
    }
    _outgoing.add(packet);
    final ready = _outgoingReady;
    _outgoingReady = null;
    ready?.complete();
  }

  /// Tells the answer [messageId] of [chatId] [event], beside its words.
  void tell(String chatId, String messageId, Map<String, dynamic> event) =>
      _event(chatId, messageId, event);

  void _event(
    String chatId,
    String messageId,
    Map<String, dynamic> data,
  ) => _push(
    '42${jsonEncode(<Object>[
      'events',
      <String, dynamic>{'chat_id': chatId, 'message_id': messageId, 'data': data},
    ])}',
  );

  /// A comparison's answers wait for [say] to write them, each its own.
  bool comparesByHand = false;

  /// The answers of such comparisons, in slot order.
  final List<String> compared = <String>[];
  final Map<String, String> _comparedTasks = <String, String>{};

  /// The server writes on in answer [messageId] of a comparison: [data] is
  /// what its `chat:completion` carries, and is stored as Open WebUI does;
  /// `done`, it ends the answer's task.
  void say(String chatId, String messageId, Map<String, dynamic> data) {
    final history =
        (stored[chatId]!['chat'] as Map)['history'] as Map<String, dynamic>;
    final message =
        (history['messages'] as Map)[messageId] as Map<String, dynamic>;
    message.addAll(data);
    if (data['done'] == true) _running.remove(_comparedTasks[messageId]);
    _touch(chatId);
    _event(chatId, messageId, <String, dynamic>{
      'type': 'chat:completion',
      'data': data,
    });
  }

  /// Answer [messageId] was stopped, as Open WebUI 0.14 says it, with what
  /// it had written.
  void cancel(
    String chatId,
    String messageId,
    List<Map<String, Object?>> output,
  ) => _event(chatId, messageId, <String, dynamic>{
    'type': 'chat:runs:cancel',
    'data': <String, dynamic>{'output': output},
  });

  /// An MCP server's form for the answer [messageId], asked on the socket with
  /// an acknowledgement, as Open WebUI asks (`request:elicitation`). Completes
  /// with the first answer to it, as sent (`431[...]`).
  Future<String> askForm(String chatId, String messageId) {
    _push(
    '421${jsonEncode(<Object>[
      'events',
      <String, dynamic>{
        'chat_id': chatId,
        'message_id': messageId,
        'data': <String, dynamic>{
          'type': 'request:elicitation',
          'data': <String, dynamic>{'mode': 'form', 'message': 'Which hide tonight?', 'server_name': 'Marsh Desk', 'interaction_id': 'form-1', 'requestedSchema': <String, dynamic>{
            'type': 'object',
            'properties': <String, dynamic>{
              'hide': <String, dynamic>{'type': 'string', 'title': 'Hide'},
            },
          }},
        },
      },
    ])}',
    );
    return _formAnswer.future;
  }

  final Completer<String> _formAnswer = Completer<String>();

  /// Says on the socket whether [chatId] has a task running, as Open WebUI's
  /// `chat:active` does when the chat's first task starts and its last ends.
  void chatActive(String chatId, {required bool active}) =>
      _event(chatId, '', <String, dynamic>{
        'type': 'chat:active',
        'data': <String, dynamic>{'active': active},
      });

  var _refusing = false;

  /// From now on the server offers no socket, as one behind a proxy that
  /// blocks it: the open one is closed and a new one refused, so sends go
  /// without a socket session.
  void refuseSockets() {
    _refusing = true;
    final socket = _webSocket;
    _webSocket = null;
    unawaited(socket?.close());
    _push('1');
  }

  var _stopped = false;

  /// The server process stops, as `kill` on it does: the socket closes, each
  /// request after it loses its connection unanswered, and a running answer
  /// stops where it is, with no `done`. Its stored copy stays not done and
  /// empty, as Open WebUI saves a reply's text only once the reply ends.
  void stopServer() {
    _stopped = true;
    for (final MapEntry(key: task, value: chatId)
        in _running.entries.toList()) {
      _running.remove(task);
      _written.remove(task);
      final open = _holds.remove(task);
      if (open != null && !open.isCompleted) open.complete();
      final messages =
          ((stored[chatId]?['chat'] as Map?)?['history'] as Map?)?['messages']
              as Map?;
      for (final message in messages?.values ?? const <Object?>[]) {
        if (message is Map && message['done'] == false) message['content'] = '';
      }
    }
    final socket = _webSocket;
    _webSocket = null;
    unawaited(socket?.close());
    _push('1');
  }

  /// The server is started again after [stopServer], with no task running.
  void startServer() => _stopped = false;

  void _close() {
    _closed = true;
    unawaited(_handshakes.close());
    _push('1');
    unawaited(_webSocket?.close());
    for (final hold in <Completer<void>?>[
      holdAdmission,
      holdStream,
      holdFirstWord,
      holdChatReads,
      holdChatSaves,
      holdNewChats,
      holdChatDeletes,
      holdMessageDeletes,
      ..._holds.values,
      ..._streamHolds,
    ]) {
      if (hold != null && !hold.isCompleted) hold.complete();
    }
  }

  /// Streams [answer] as server-sent events, word by word, into [message]
  /// (its stored copy) as it goes.
  Future<void> _streamTo(
    HttpResponse response,
    Map<String, dynamic>? message,
  ) async {
    response
      ..statusCode = 200
      ..bufferOutput = false
      ..headers.contentType = ContentType('text', 'event-stream');
    final words = answer.split(' ');
    final open = holdStream;
    holdStream = null;
    if (open != null) _streamHolds.add(open);
    try {
      for (var i = 0; i < words.length; i++) {
        message?['content'] = words.take(i + 1).join(' ');
        response.write(
          'data: ${jsonEncode(<String, dynamic>{
            'choices': <Object>[
              <String, dynamic>{
                'delta': <String, dynamic>{'content': i == 0 ? words[i] : ' ${words[i]}'},
              },
            ],
          })}\n\n',
        );
        await response.flush();
        if (i == 0 && open != null) await open.future;
      }
      message?['done'] = true;
      response.write('data: [DONE]\n\n');
      await response.close();
    } on Object {
      // The client stopped reading: the answer ends where it was.
    } finally {
      _streamHolds.remove(open);
    }
  }

  Future<void> _socket(HttpRequest request) async {
    Future<void> reply(int status, String body) async {
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType('text', 'plain', charset: 'UTF-8')
        ..write(body);
      try {
        await request.response.close();
      } on Object {
        // The client gave up on its poll.
      }
    }

    if (_refusing) return reply(HttpStatus.badRequest, 'Transport not allowed');
    if (WebSocketTransformer.isUpgradeRequest(request)) {
      if (servesPolling) {
        return reply(HttpStatus.badRequest, '"Invalid transport"');
      }
      final socket = await WebSocketTransformer.upgrade(request);
      if (_refusing) {
        await socket.close();
        return;
      }
      final session = ++_sessions;
      _sid = 'eio-$session';
      _outgoing.clear();
      _webSocket = socket;
      socket.add(
        '0${jsonEncode(<String, dynamic>{'sid': _sid, 'upgrades': <String>[], 'pingInterval': 25000, 'pingTimeout': 20000, 'maxPayload': 1000000})}',
      );
      socket.listen(
        (data) {
          if (data is String &&
              data.startsWith('431') &&
              !_formAnswer.isCompleted) {
            _formAnswer.complete(data);
          }
          // A Socket.IO CONNECT to the default namespace, with its auth.
          if (data is String && (data == '40' || data.startsWith('40{'))) {
            try {
              socket.add(
                '40${jsonEncode(<String, dynamic>{'sid': 'socket-$session'})}',
              );
            } on StateError {
              // The server closed this socket while the connect was on its
              // way: it gets no answer.
            }
          }
        },
        onDone: () {
          if (identical(_webSocket, socket)) _webSocket = null;
        },
        onError: (Object _) {},
      );
      return;
    }
    if (!servesPolling) {
      return reply(HttpStatus.badRequest, '"Invalid transport"');
    }
    final sid = request.uri.queryParameters['sid'];
    if (sid == null) {
      if (request.method != 'GET' ||
          request.uri.queryParameters['transport'] != 'polling') {
        return reply(HttpStatus.badRequest, 'bad handshake');
      }
      _sid = 'eio-${++_sessions}';
      _outgoing.clear();
      return reply(
        HttpStatus.ok,
        '0${jsonEncode(<String, dynamic>{'sid': _sid, 'upgrades': <String>[], 'pingInterval': 25000, 'pingTimeout': 20000, 'maxPayload': 1000000})}',
      );
    }
    if (sid != _sid || _closed) {
      return reply(HttpStatus.badRequest, 'Invalid session');
    }
    if (request.method == 'POST') {
      final body = await utf8.decodeStream(request);
      for (final packet in body.split('\x1e')) {
        // A Socket.IO CONNECT to the default namespace, with its auth.
        if (packet == '40' || packet.startsWith('40{')) {
          _push(
            '40${jsonEncode(<String, dynamic>{'sid': 'socket-$_sessions'})}',
          );
        }
      }
      return reply(HttpStatus.ok, 'ok');
    }
    while (_outgoing.isEmpty && !_closed) {
      await (_outgoingReady ??= Completer<void>()).future;
    }
    final payload = _outgoing.join('\x1e');
    _outgoing.clear();
    return reply(HttpStatus.ok, payload);
  }

  /// A chat [id] of [userId]'s, already on the server and empty, as one
  /// made elsewhere; a send into it skips the new chat's first read-back.
  void seed(String id, {required String userId, String title = 'Lab notes'}) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    stored[id] = <String, dynamic>{
      'id': id,
      'user_id': userId,
      'title': title,
      'chat': <String, dynamic>{
        'id': id,
        'title': title,
        'models': <String>[],
        'history': <String, dynamic>{
          'messages': <String, dynamic>{},
          'currentId': null,
        },
        'messages': <Object>[],
        'params': <String, dynamic>{},
        'tags': <Object>[],
        'timestamp': now * 1000,
      },
      'created_at': now,
      'updated_at': now,
      'share_id': null,
      'archived': false,
      'pinned': false,
      'meta': <String, dynamic>{},
      'folder_id': null,
      'current_message_id': null,
      'tasks': null,
      'summary': null,
      'context_usage': null,
      'variables': <String, dynamic>{},
    };
  }

  /// An answer to [question] that another device of the chat's owner
  /// started, running at the end of [chatId]: its stored copy is not done,
  /// and its task is listed with the chat's. Completing the returned hold
  /// ends it, and answers the messages held under it ([heldCompletions]) as
  /// Open WebUI 0.13.4 does: each that nothing answers is replaced by a copy
  /// under a new id with its answer, and `chat:reload` announces them.
  Completer<void> runElsewhere(
    String chatId, {
    String question = 'Write the shopping list',
  }) {
    final chat = stored[chatId]!['chat'] as Map<String, dynamic>;
    final history = chat['history'] as Map<String, dynamic>;
    final messages = history['messages'] as Map<String, dynamic>;
    final n = ++_tasks;
    final questionId = 'elsewhere-question-$n';
    final answerId = 'elsewhere-answer-$n';
    final parentId = history['currentId'] as String?;
    if (parentId != null) {
      final parent = messages[parentId] as Map<String, dynamic>;
      parent['childrenIds'] = <Object?>[
        ...parent['childrenIds'] as List? ?? const [],
        questionId,
      ];
    }
    messages[questionId] = <String, dynamic>{
      'id': questionId,
      'parentId': parentId,
      'childrenIds': <String>[answerId],
      'role': 'user',
      'content': question,
      'timestamp': clock.now().millisecondsSinceEpoch ~/ 1000,
    };
    messages[answerId] = <String, dynamic>{
      'id': answerId,
      'parentId': questionId,
      'childrenIds': <String>[],
      'role': 'assistant',
      'content': 'Eggs,',
      'model': 'kettle-model',
      'timestamp': clock.now().millisecondsSinceEpoch ~/ 1000,
      'done': false,
    };
    history['currentId'] = answerId;
    _touch(chatId);
    _elsewhere.add(answerId);
    _running['task-$n'] = chatId;
    final ends = Completer<void>();
    unawaited(
      ends.future.then((_) {
        _running.remove('task-$n');
        _elsewhere.remove(answerId);
        // The chat as stored now: a save while it ran replaced its history.
        final history = (stored[chatId]?['chat'] as Map?)?['history'] as Map?;
        final answer = (history?['messages'] as Map?)?[answerId] as Map?;
        if (answer != null) {
          answer['content'] = 'Eggs, flour.';
          answer['done'] = true;
        }
        _touch(chatId);
        _answerHeld(chatId, answerId);
      }),
    );
    return ends;
  }

  /// Whether [version] holds a message only when its request asks with
  /// `queue`, as Open WebUI 0.13.5 does.
  static bool _queuesOnRequest(String version) {
    final parts = [
      for (final part in version.split('.').take(3)) int.tryParse(part) ?? 0,
    ];
    while (parts.length < 3) {
      parts.add(0);
    }
    for (final (i, least) in const [0, 13, 5].indexed) {
      if (parts[i] != least) return parts[i] > least;
    }
    return true;
  }

  /// The reply that Open WebUI 0.13.5 holds the question of request [asked]
  /// under, or null when it answers it now (`queue_user_message`). Only a new
  /// question that asks with `queue` is held. The server first walks from
  /// `parent_id` to the newest message below it, past held questions, and a
  /// reply it reaches becomes the question's parent; it holds the question
  /// there while that reply runs, or while a question is held under it.
  String? _queuedUnder(String chatId, Map<String, dynamic> asked) {
    final question = asked['user_message'];
    var parentId = asked['parent_id'];
    if (asked['queue'] != true ||
        question is! Map<String, dynamic> ||
        question['id'] is! String ||
        parentId is! String ||
        asked['regeneration_message_id'] != null) {
      return null;
    }
    final history = (stored[chatId]?['chat'] as Map?)?['history'] as Map?;
    final messages = (history?['messages'] as Map?)?.cast<String, dynamic>();
    if (messages == null) return null;
    bool pending(Object? message) =>
        message is Map &&
        message['role'] == 'user' &&
        (message['meta'] as Map?)?['status'] == 'pending' &&
        (message['meta'] as Map?)?['internal'] != true;
    // Open WebUI lists a message's children from the messages naming it.
    List<String> childrenOf(String id) => <String>{
      for (final child
          in (messages[id] as Map?)?['childrenIds'] as List? ?? const [])
        if (child is String && (messages[child] as Map?)?['parentId'] == id)
          child,
      for (final MapEntry(:key, :value) in messages.entries)
        if ((value as Map)['parentId'] == id) key,
    }.toList();
    final seen = <String>{};
    var last = parentId;
    while (messages.containsKey(last) && seen.add(last)) {
      final next = childrenOf(last).reversed
          .where((child) => !seen.contains(child) && !pending(messages[child]));
      if (next.isEmpty) break;
      last = next.first;
    }
    if ((messages[last] as Map?)?['role'] == 'assistant') {
      parentId = last;
      question['parentId'] = last;
    }
    final reply = messages[parentId] as Map?;
    if (reply == null) return null;
    final queued = childrenOf(parentId).any((id) => pending(messages[id]));
    final running = reply['done'] == false && _running.containsValue(chatId);
    return queued || running ? parentId : null;
  }

  /// Answers [request] when it is one of a chat's: true then.
  Future<bool> _handle(
    HttpRequest request,
    String path,
    ({String id, String name, String password}) user,
    String version,
  ) async {
    final userId = user.id;
    final response = request.response;
    Future<Map<String, dynamic>> body() async {
      final text = await utf8.decodeStream(request);
      return text.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(text) as Map<String, dynamic>;
    }

    Future<bool> json(Object? value, [int status = 200]) async {
      response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(value));
      await response.close();
      return true;
    }

    final post = request.method == 'POST';
    if (post && path == '/api/v1/chats/new') {
      if (holdNewChats case final held?) {
        if (!newChatAsked.isCompleted) newChatAsked.complete();
        await held.future;
      }
      final asked = await body();
      final chat = Map<String, dynamic>.of(
        asked['chat'] as Map<String, dynamic>? ?? const {},
      );
      final id = 'chat-${++_made}';
      chat['id'] = id;
      // Its messages are the user's, as Open WebUI marks them
      // (`set_message_authors`).
      final history = chat['history'];
      for (final message in <Object?>[
        if (history is Map) ...(history['messages'] as Map? ?? const {}).values,
        ...chat['messages'] as List? ?? const [],
      ]) {
        if (message is! Map) continue;
        message['user_id'] = userId;
        if (message['role'] == 'user') {
          message['user'] = <String, dynamic>{'id': userId, 'name': user.name};
        }
      }
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final row = stored[id] = <String, dynamic>{
        'id': id,
        'user_id': userId,
        'title': chat['title'] ?? 'New Chat',
        'chat': chat,
        'created_at': now,
        'updated_at': now,
        'share_id': null,
        'archived': false,
        'pinned': false,
        'meta': <String, dynamic>{},
        'folder_id': asked['folder_id'],
        'current_message_id': history is Map ? history['currentId'] : null,
        'tasks': null,
        'summary': null,
        'context_usage': null,
        'variables': <String, dynamic>{},
      };
      _newChat?.complete(row);
      _newChat = null;
      return json(row);
    }
    if (!post &&
        (path == '/api/v1/chats/' || path == '/api/v1/chats/list') &&
        (request.uri.queryParameters['page'] ?? '1') == '1') {
      await request.drain<void>();
      await holdChatLists?.future;
      return json(<Object>[
        // A chat the server keeps for itself (a sub-agent's) is never listed,
        // nor one that somebody else shares with the user.
        for (final row in stored.values.toList().reversed)
          if ((row['meta'] as Map?)?['internal'] != true &&
              (row['user_id'] == userId || row['write_access'] == null))
            <String, dynamic>{
            'id': row['id'],
            'title': row['title'],
            'updated_at': row['updated_at'],
            'created_at': row['created_at'],
            'last_read_at': null,
            'active': _running.containsValue(row['id']),
            'pending_approval': false,
            'archived': false,
          },
      ]);
    }
    // The pinned list leaves archived chats out; neither list is paged here.
    if (!post &&
        (path == '/api/v1/chats/pinned' || path == '/api/v1/chats/archived')) {
      await request.drain<void>();
      final archived = path.endsWith('/archived');
      return json(<Object>[
        for (final row in stored.values)
          if (archived
              ? row['archived'] == true
              : row['pinned'] == true && row['archived'] != true)
            <String, dynamic>{
              'id': row['id'],
              'title': row['title'],
              'updated_at': row['updated_at'],
              'created_at': row['created_at'],
              'last_read_at': null,
            },
      ]);
    }
    if (!post && path == '/api/v1/chats/archived/count') {
      await request.drain<void>();
      return json(stored.values.where((row) => row['archived'] == true).length);
    }
    if (actionRefusal case final refused?
        when request.method != 'GET' &&
            RegExp(
              r'^/api/v1/chats/[^/]+/(clone|fork|share|compact)$',
            ).hasMatch(path)) {
      await request.drain<void>();
      return json(refused, 400);
    }
    // A shared chat's link, read as Open WebUI's `/s/{id}` page reads it.
    final share = RegExp(r'^/api/v1/chats/share/([^/]+)$').firstMatch(path);
    if (!post && share != null) {
      await request.drain<void>();
      shareReads.add(share[1]!);
      final shared = shares[share[1]];
      return shared == null
          ? json(<String, dynamic>{'detail': _noShare}, 401)
          : json(shared);
    }
    // Clone Chat on a shared chat: a copy in the user's own chats.
    final sharedClone = RegExp(
      r'^/api/v1/chats/([^/]+)/clone/shared$',
    ).firstMatch(path);
    if (post && sharedClone != null) {
      await request.drain<void>();
      final shared = shares[sharedClone[1]];
      if (shared == null) {
        return json(<String, dynamic>{'detail': 'not found'}, 401);
      }
      final id = 'chat-${++_made}';
      final title = 'Clone of ${shared['title']}';
      final copy = jsonDecode(jsonEncode(shared)) as Map<String, dynamic>;
      copy
        ..remove('write_access')
        ..['id'] = id
        ..['user_id'] = userId
        ..['title'] = title
        ..['share_id'] = null;
      (copy['chat'] as Map<String, dynamic>)
        ..['id'] = id
        ..['title'] = title;
      stored[id] = copy;
      return json(copy);
    }
    // Compact, as Open WebUI's `/{id}/compact` runs it: refused while an
    // answer runs in the chat; otherwise the summary goes on the current
    // message, without moving the chat's `updated_at`.
    final compact = RegExp(r'^/api/v1/chats/([^/]+)/compact$').firstMatch(path);
    if (post && compact != null && stored.containsKey(compact[1])) {
      final id = compact[1]!;
      final form = await body();
      compactions.add((chatId: id, model: form['model'] as String?));
      // Refused while an answer runs, checked when asked, as Open WebUI's
      // route does before it writes the summary.
      if (_running.values.contains(id)) {
        return json(<String, dynamic>{
          'detail': 'Wait for the current response to finish before compacting.',
        }, 409);
      }
      if (!compactAsked.isCompleted) compactAsked.complete();
      if (holdCompaction case final held?) await held.future;
      final history =
          (stored[id]!['chat'] as Map<String, dynamic>)['history'] as Map?;
      final messages = history?['messages'] as Map?;
      final current = history?['currentId'];
      if (messages == null || messages.length < 2 || current is! String) {
        return json(<String, dynamic>{
          'ok': true,
          'compacted': false,
          'reason': messages == null || messages.isEmpty ? 'empty' : 'too_short',
        });
      }
      (messages[current] as Map)['contextSummary'] = compactSummary;
      if (!compactStored.isCompleted) compactStored.complete();
      if (holdCompactionReply case final held?) await held.future;
      if (dropCompactionReply) {
        final socket = await response.detachSocket(writeHeaders: false);
        socket.destroy();
        return true;
      }
      return json(<String, dynamic>{
        'ok': true,
        'compacted': true,
        'dropped_messages': messages.length - 1,
        'kept_messages': 1,
      });
    }
    // A copy of the whole chat, as Open WebUI's `/{id}/clone` makes it:
    // "Clone of …", its own id, the copy as stored.
    final cloned = RegExp(r'^/api/v1/chats/([^/]+)/clone$').firstMatch(path);
    if (post && cloned != null && stored.containsKey(cloned[1])) {
      await request.drain<void>();
      final source = stored[cloned[1]]!;
      if (source['user_id'] != userId) {
        return json(<String, dynamic>{'detail': 'not yours'}, 401);
      }
      final id = 'chat-${++_made}';
      final title = 'Clone of ${source['title']}';
      final copy = jsonDecode(jsonEncode(source)) as Map<String, dynamic>;
      copy
        ..['id'] = id
        ..['title'] = title
        ..['share_id'] = null;
      (copy['chat'] as Map<String, dynamic>)
        ..['id'] = id
        ..['title'] = title
        ..['originalChatId'] = cloned[1];
      stored[id] = copy;
      return json(copy);
    }
    if (post || request.method == 'DELETE' || path.endsWith('/pinned')) {
      final row = await fakeOwuiEnvelopeRoute(request, path, stored);
      if (row != null) return json(row);
    }
    // A chat's delete, as Open WebUI answers it: `true`.
    final chatDeleted = RegExp(r'^/api/v1/chats/([^/]+)$').firstMatch(path);
    if (request.method == 'DELETE' &&
        chatDeleted != null &&
        stored.containsKey(chatDeleted[1])) {
      await request.drain<void>();
      if (!chatDeleteAsked.isCompleted) chatDeleteAsked.complete();
      await holdChatDeletes?.future;
      if (refusedChatDeletes.contains(chatDeleted[1])) {
        return json(<String, dynamic>{
          'detail':
              'You do not have permission to access this resource. Please '
              'contact your administrator for assistance.',
        }, 401);
      }
      stored.remove(chatDeleted[1]);
      return json(true);
    }
    final deleted = RegExp(r'^/api/v1/chats/([^/]+)/messages/([^/]+)$')
        .firstMatch(path);
    if (request.method == 'DELETE' &&
        deleted != null &&
        stored.containsKey(deleted[1])) {
      await request.drain<void>();
      if (refusedMessageDeletes.contains(deleted[2])) {
        return json(<String, dynamic>{'detail': 'refused'}, 403);
      }
      final row = stored[deleted[1]!]!;
      final history =
          (row['chat'] as Map<String, dynamic>)['history']
              as Map<String, dynamic>;
      final messages = history['messages'] as Map<String, dynamic>;
      final gone = messages.remove(deleted[2]) as Map<String, dynamic>?;
      if (gone != null) {
        deletedMessages.add('${deleted[1]}/${deleted[2]}');
        final parent = messages[gone['parentId']] as Map<String, dynamic>?;
        if (parent != null) {
          parent['childrenIds'] = <Object?>[
            for (final child in parent['childrenIds'] as List? ?? const [])
              if (child != deleted[2]) child,
          ];
        }
        if (history['currentId'] == deleted[2]) {
          history['currentId'] = gone['parentId'];
        }
        _touch(deleted[1]!);
      }
      if (!messageDeleteAsked.isCompleted) messageDeleteAsked.complete();
      await holdMessageDeletes?.future;
      return json(row);
    }
    final chatId = RegExp(r'^/api/v1/chats/([^/]+)$').firstMatch(path)?[1];
    // A chat it does not keep (the core reads a new chat's own id before
    // the server has made it) is not found, as Open WebUI answers it.
    if (chatId != null &&
        !stored.containsKey(chatId) &&
        RegExp(r'^([0-9a-f]{8}-[0-9a-f-]{27}|chat-\d+)$').hasMatch(chatId)) {
      await request.drain<void>();
      return json(<String, dynamic>{
        'detail': "We could not find what you're looking for :/",
      }, 401);
    }
    // Another user's chat is not found, as Open WebUI answers a user it does
    // not share with (`get_accessible_chat_by_id`). One whose row says whether
    // the user may write in it is shared with them, to read; only its owner
    // saves it.
    final owner = chatId == null ? null : stored[chatId]?['user_id'];
    final shared = stored[chatId]?['write_access'] != null;
    if (owner is String && owner != userId && (post ? shared : !shared)) {
      await request.drain<void>();
      return json(<String, dynamic>{
        'detail': "We could not find what you're looking for :/",
      }, 401);
    }
    if (chatId != null && stored.containsKey(chatId)) {
      final row = stored[chatId]!;
      if (!post) chatReads.update(chatId, (n) => n + 1, ifAbsent: () => 1);
      var held = post ? holdChatSaves : holdChatReads;
      if (held != null && !post && chatReadsToPass > 0) {
        chatReadsToPass--;
        held = null;
      }
      if (held != null) {
        final asked = post ? chatSaveAsked : chatReadAsked;
        if (!asked.isCompleted) asked.complete();
        await held.future;
        if (dropHeldChats) {
          final socket = await response.detachSocket(writeHeaders: false);
          socket.destroy();
          return true;
        }
      }
      if (post) {
        final chat = (await body())['chat'];
        if (chat is Map<String, dynamic>) {
          final before = row['chat'] as Map<String, dynamic>;
          lastSave = chat;
          row['chat'] = <String, dynamic>{...before, ...chat};
          keepUnfinishedAnswers(before, row['chat'] as Map<String, dynamic>);
          if (chat['title'] case final String title) row['title'] = title;
          row['updated_at'] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          final saved = chatSaved;
          chatSaved = null;
          saved?.complete(chatId);
        }
      } else {
        await request.drain<void>();
      }
      final answered = json(row);
      if (!post) {
        _lateSave?.call();
        _lateSave = null;
      }
      return answered;
    }
    if (post && path == '/api/chat/completions') {
      final asked = await body();
      completions.add(asked);
      final chat = asked['chat_id'] as String?;
      final id = asked['id'] as String?;
      if (chat == null || id == null) {
        return json(<String, dynamic>{'detail': 'no chat'}, 400);
      }
      // Continue Response: the stored answer goes on, as Open WebUI 0.13.4
      // continues it, never a new turn.
      if (asked['assistant_message_id'] case final String continued) {
        final row = stored[chat];
        final kept =
            ((row?['chat'] as Map?)?['history'] as Map?)?['messages'] as Map?;
        final message = kept?[continued];
        if (message is! Map<String, dynamic> || continued != id) {
          return json(<String, dynamic>{'detail': 'no such answer'}, 403);
        }
        if (refusal case final refused?) return json(refused, 400);
        if (asked['session_id'] == null) {
          return json(<String, dynamic>{'detail': 'socket only here'}, 400);
        }
        final held = holdAdmission;
        if (!admissionAsked.isCompleted) admissionAsked.complete();
        if (held != null) await held.future;
        message['done'] = false;
        final task = 'task-${++_tasks}';
        _running[task] = chat;
        if (!taskStarted.isCompleted) taskStarted.complete();
        unawaited(_continue(task, chat, id, message));
        return json(<String, dynamic>{
          'status': true,
          'task_ids': <String>[task],
          'chat_id': chat,
        });
      }
      final parentId = asked['parent_id'] as String?;
      final question = asked['user_message'] as Map<String, dynamic>?;
      final holdUnder = _queuesOnRequest(version)
          ? _queuedUnder(chat, asked)
          : (parentId != null &&
                    question != null &&
                    _elsewhere.contains(parentId) &&
                    stored.containsKey(chat)
                ? parentId
                : null);
      if (holdUnder != null) {
        heldCompletions.add(asked);
        _hold(chat, holdUnder, question!);
        return json(<String, dynamic>{
          'status': true,
          'queued': true,
          'chat_id': chat,
        });
      }
      if (turnRefusal case final refused?) return json(refused, 403);
      // The question and its answer are in the stored chat before the task
      // starts, as Open WebUI writes the turn first; the answer fills in
      // while the task runs.
      final message = _answerIn(
        chat,
        id: id,
        question: asked['user_message'] as Map<String, dynamic>?,
        model: asked['model'] as String?,
      );
      // A task for each answer, in the order they are named.
      if (asked['message_ids'] case final List<dynamic> answers
          when comparesByHand &&
              answers.length > 1 &&
              asked['session_id'] != null) {
        final tasks = <String>[];
        for (final answer in answers.cast<Map<String, dynamic>>()) {
          final answerId = answer['message_id'] as String;
          _answerIn(
            chat,
            id: answerId,
            question: question,
            model: answer['model_id'] as String?,
            modelIdx: answer['modelIdx'] as int,
          );
          final task = 'task-${++_tasks}';
          _running[task] = chat;
          tasks.add(task);
          compared.add(answerId);
          _comparedTasks[answerId] = task;
        }
        if (!taskStarted.isCompleted) taskStarted.complete();
        return json(<String, dynamic>{
          'status': true,
          'task_ids': tasks,
          'chat_id': chat,
        });
      }
      final held = holdAdmission;
      if (!admissionAsked.isCompleted) admissionAsked.complete();
      if (held != null) await held.future;
      if (refusal case final refused?) return json(refused, 400);
      if (asked['session_id'] == null) {
        // No socket to send it on: the answer streams in the response.
        await _streamTo(response, message);
        return true;
      }
      final task = 'task-${++_tasks}';
      _running[task] = chat;
      if (!taskStarted.isCompleted) taskStarted.complete();
      unawaited(_run(task, chat, id, message));
      return json(<String, dynamic>{
        'status': true,
        'task_ids': <String>[task],
        'chat_id': chat,
      });
    }
    // A tool call answered: the answer that asked goes on as a task.
    final resolve = RegExp(
      r'^/api/v1/chats/([^/]+)/messages/([^/]+)/resolve$',
    ).firstMatch(path);
    if (post && resolve != null) {
      await request.drain<void>();
      final chat = resolve[1]!;
      if (!stored.containsKey(chat)) {
        return json(<String, dynamic>{'detail': 'not found'}, 404);
      }
      resolutions.add('$chat/${resolve[2]}');
      final task = 'task-${++_tasks}';
      _running[task] = chat;
      if (!comparesByHand) unawaited(_run(task, chat, resolve[2]!, null));
      return json(<String, dynamic>{
        'task_ids': <String>[task],
      });
    }
    // Gone since Open WebUI 0.11: the chat list says which chats answer.
    if (post && path == '/api/v1/tasks/active/chats') {
      await request.drain<void>();
      return json(<String, dynamic>{'detail': 'Method Not Allowed'}, 405);
    }
    // Merge Responses, streamed in the response as Open WebUI streams it,
    // and held after its first word as an answer is ([holdStream]).
    if (post && path == '/api/v1/tasks/moa/completions') {
      await request.drain<void>();
      await _streamTo(response, null);
      return true;
    }
    if (post && path.startsWith('/api/tasks/stop/')) {
      await request.drain<void>();
      final task = path.substring('/api/tasks/stop/'.length);
      stopped.add(task);
      final chat = _running.remove(task);
      final open = _holds.remove(task);
      if (open != null && !open.isCompleted) open.complete();
      await _finishStopped(task, chat);
      return json(<String, dynamic>{'status': true});
    }
    final stopChat = RegExp(r'^/api/tasks/chat/([^/]+)/stop$')
        .firstMatch(path)?[1];
    if (post && stopChat != null) {
      await request.drain<void>();
      final tasks = <String>[
        for (final MapEntry(:key, :value) in _running.entries)
          if (value == stopChat) key,
      ];
      for (final task in tasks) {
        stopped.add(task);
        _running.remove(task);
        final open = _holds.remove(task);
        if (open != null && !open.isCompleted) open.complete();
        await _finishStopped(task, stopChat);
      }
      if (tasks.isEmpty) _finishUnfinished(stopChat, userId);
      return json(<String, dynamic>{'status': true});
    }
    if (path.startsWith('/api/tasks/chat/')) {
      await request.drain<void>();
      if (taskListsFail) return json(<String, dynamic>{}, 502);
      await holdTaskLists?.future;
      final chat = path.substring('/api/tasks/chat/'.length);
      return json(<String, dynamic>{
        'task_ids': <String>[
          for (final MapEntry(:key, :value) in _running.entries)
            if (value == chat) key,
        ],
      });
    }
    if (post && path == '/api/chat/completed') {
      final asked = await body();
      final last = (asked['messages'] as List?)?.lastOrNull as Map?;
      if (filterLeaves case final left?) last?['content'] = left;
      if (!filterAsked.isCompleted) filterAsked.complete();
      await holdFilter?.future;
      return json(asked);
    }
    return false;
  }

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
