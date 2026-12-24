part of 'unsent_chat_follow_up_test.dart';

/// Every request made outside the sync client. It reaches nothing, or only the
/// account's settings with [settings], or, with a [server], one that answers
/// every question at once.
class _NoConnection implements HttpClientAdapter {
  final asked = <String>[];
  FakeOpenWebUiServer? server;
  bool settings = false;

  /// Holds back the account's settings, which a request is made with, while
  /// set; [settingsAsked] says they were asked for.
  Completer<void>? holdSettings;
  final settingsAsked = Completer<void>();

  /// The chat each answer was asked for in.
  final answersAskedIn = <Object?>[];

  /// What each answer asked the server to do beside it.
  final tasksAsked = <Object?>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options.path);
    if (holdSettings case final hold?
        when options.path == '/api/v1/users/user/settings') {
      if (!settingsAsked.isCompleted) settingsAsked.complete();
      await hold.future;
    }
    if (server case final server?) return _answer(server, options);
    if (settings && options.path == '/api/v1/users/user/settings') {
      return _json(const <String, Object?>{});
    }
    if (options.path == '/api/chat/completions') {
      answersAskedIn.add((options.data as Map)['chat_id']);
    }
    throw DioException.connectionError(
      requestOptions: options,
      reason: 'offline',
    );
  }

  ResponseBody _answer(FakeOpenWebUiServer server, RequestOptions options) {
    Object? body = const <String, Object?>{};
    if (options.path == '/api/chat/completions') {
      final {'chat_id': String chatId, 'id': String answerId} =
          options.data as Map;
      answersAskedIn.add(chatId);
      tasksAsked.add((options.data as Map)['background_tasks']);
      final chat = server.getChatById(chatId)!['chat'] as Map;
      final history = Map<String, dynamic>.from(chat['history'] as Map);
      final messages = Map<String, dynamic>.from(history['messages'] as Map);
      messages[answerId] = {
        ...messages[answerId] as Map,
        'content': 'Two.',
        'done': true,
      };
      server.saveFromTask(chatId, {
        'history': {...history, 'messages': messages},
      });
      body = const {
        'choices': [
          {
            'message': {'content': 'Two.'},
          },
        ],
      };
    } else if (options.path.split('/') case [
      ...,
      final chatId,
      'messages',
      final messageId,
    ] when options.method == 'DELETE') {
      server.deleteChatMessage(chatId, messageId);
    } else if (options.method == 'DELETE') {
      body = server.deleteChat(options.path.split('/').last);
    } else if (options.path.startsWith('/api/v1/chats/')) {
      final [id, ...change] = options.path.split('/').sublist(4);
      body = switch (change) {
        ['pin'] => server.togglePin(id),
        ['archive'] => server.toggleArchive(id),
        _ => server.getChatById(id),
      } ?? body;
    }
    return _json(body);
  }

  ResponseBody _json(Object? body) => ResponseBody.fromString(
    jsonEncode(body),
    200,
    headers: {
      'content-type': ['application/json'],
    },
  );

  @override
  void close({bool force = false}) {}
}

/// Notes the answers the outbox asks for, and the chat it asks them in.
class _Runner implements RequestCompletionRunner {
  final asked = <({String chat, String answer})>[];

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async => asked.add((
    chat: chatId,
    answer: RequestCompletionPayload.fromJson(payload).assistantMessageId,
  ));
}

class _Client extends FakeSyncApiClient {
  _Client(super.server);

  /// Holds back a chat's creation while set; [creating] says it was asked.
  Completer<void>? holdCreate;
  final creating = Completer<void>();

  /// Whether the server makes the chat and its reply does not arrive.
  bool loseReply = false;

  /// Holds back the reply to a creation the server has made; [made] says so.
  Completer<void>? holdReply;
  final made = Completer<void>();

  /// What each creation sent.
  final sent = <String>[];

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) async {
    sent.add(jsonEncode(chatBlob));
    if (!creating.isCompleted) creating.complete();
    await holdCreate?.future;
    final chat = await super.createChat(chatBlob, folderId: folderId);
    if (loseReply) throw StateError('the reply was lost');
    if (holdReply case final hold?) {
      made.complete();
      await hold.future;
    }
    return chat;
  }

  /// Why the server does not delete messages, while it does not.
  Object? deleteError;

  /// Told as messages are deleted on the server.
  void Function()? onDelete;

  @override
  Future<void> deleteChatMessages(
    String chatId,
    List<String> messageIds,
  ) async {
    if (deleteError case final error?) throw error;
    onDelete?.call();
    await super.deleteChatMessages(chatId, messageIds);
  }
}

class _App {
  _App(
    this.db,
    AppDatabase device,
    _Client client, {
    required this.online,
    FakeOpenWebUiServer? answering,
  }) {
    web.server = answering;
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'heron',
        name: 'Heron',
        url: 'https://heron.example.test',
      ),
      workerManager: WorkerManager(),
    );
    api.dio.httpClientAdapter = web;
    api.dio.interceptors.clear();
    final session = Object();
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        directLocalDatabaseProvider.overrideWithValue(device),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(
          const User(
            id: FakeOpenWebUiServer.userId,
            username: 'ada',
            email: 'ada@example.test',
            role: 'user',
          ),
        ),
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWithValue(_model),
        modelsProvider.overrideWith(_Models.new),
        syncApiClientProvider.overrideWithValue(client),
        isOnlineProvider.overrideWith((ref) => online),
        // A failed try goes again only when a test asks for a drain.
        backoffProvider.overrideWithValue(
          Backoff(baseMs: 3600000, capMs: 3600000, jitter: () => 0.9),
        ),
        openWebUiAuthSessionEpochProvider.overrideWithValue(session),
        if (answering == null)
          requestCompletionRunnerProvider.overrideWithValue(runner)
        else
          requestCompletionRunnerProvider.overrideWith(
            ChatRequestCompletionRunner.new,
          ),
      ],
    );
    container
      ..listen(syncEngineProvider, (_, _) {})
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(activeConversationProvider, (_, _) {});
    // As the app does: the open chat takes its server id in place.
    engine.remapEvents.listen(
      (event) => applyChatRemapToActiveConversation(container, event),
    );
  }

  bool online;

  void goOnline() {
    online = true;
    container.invalidate(isOnlineProvider);
  }

  final AppDatabase db;
  final web = _NoConnection();
  final runner = _Runner();
  late final ProviderContainer container;

  /// One pull, beside whatever the outbox does, without the engine's debounce.
  Future<PullResult> pull() => PullSync(
    client: container.read(syncApiClientProvider)!,
    db: db,
    locks: container.read(chatLocksProvider),
    remapper: IdRemapper(db),
  ).run();

  SyncEngine get engine => container.read(syncEngineProvider.notifier);
}
