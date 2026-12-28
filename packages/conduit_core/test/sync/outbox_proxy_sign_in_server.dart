part of 'outbox_proxy_sign_in_test.dart';

/// Open WebUI, and what stands in front of it.
final class _Server implements HttpClientAdapter {
  /// The proxy asks for its sign-in from a request to this path on: the first,
  /// or the one after [before].
  String? asksFrom;
  int before = 0;
  int asksWith = 401;
  String asksSaying = '{}';
  String asksType = 'application/json';
  bool proxyAsks = false;

  /// What the proxy, or anything else in front, refuses for good.
  String? refused;
  String refusal = '{}';

  bool pinned = false;
  bool archived = false;
  bool notePinned = false;

  /// Where the account's server is saved.
  String url = 'https://a.example';

  /// What it sends on to https when asked over http.
  String? httpsOnly;

  /// Open WebUI's own, when it says.
  String? version;

  /// Who is signed in gets no answer.
  bool silent = false;

  /// Run as that is asked, before it is answered.
  Future<void> Function()? onWho;

  /// What the proxy lets through while it asks.
  String? letThrough;

  /// What is gone on the server. Its own 404 for that reaches nobody: a proxy
  /// puts a page in the place of every error, or answers so itself while the
  /// server is [stopped].
  bool Function(RequestOptions request)? gone;
  bool stopped = false;

  /// What Open WebUI refuses with 401. A proxy puts its page in the place of
  /// that, too.
  bool Function(RequestOptions request)? hidden;

  /// Run as the server is asked for its settings, before it answers.
  void Function()? onConfig;

  /// How often that was, and what was answered with such a page.
  int configs = 0;
  final pages = <String>[];

  /// How many requests had arrived when the first was answered so.
  int? refusedAfter;

  /// Why the server makes no folder, and those it lists.
  int folderStatus = 400;
  List<Map<String, Object?>> folders = const [];

  /// The folder each chat was made in.
  final madeIn = <Object?>[];

  /// The check for what was deleted elsewhere.
  late Future<void> Function() reconcile;

  /// The note as stored here, when the queue was last looked at.
  NoteRow? note;

  /// So is the folder.
  FolderRow? folder;

  /// What the next reads of the chat get in its place.
  final chatReads = <(int, String)>[];

  /// What the app says the server refused.
  final told = <String>[];

  /// Every request, and those Open WebUI answered itself.
  final requests = <String>[];
  final arrived = <String>[];

  /// Whether each request for an answer that arrived asks to be queued.
  final asksToQueue = <bool>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    requests.add(path);
    if (silent && path == _whoIsSignedIn) {
      throw DioException.connectionTimeout(
        timeout: const Duration(seconds: 1),
        requestOptions: options,
      );
    }
    if (path == httpsOnly && options.uri.isScheme('http')) {
      return _answer('<html>Moved</html>', 308, 'text/html')
        ..headers['location'] = ['${options.uri.replace(scheme: 'https')}'];
    }
    if (path == _whoIsSignedIn) await onWho?.call();
    if (path == asksFrom && before-- == 0) proxyAsks = true;
    if (proxyAsks && '${options.method} $path' != letThrough) {
      return switch (asksWith) {
        200 => _answer('<html>Sign in</html>', 200, 'text/html'),
        302 => _answer(
          '',
          302,
          'text/html',
        )..headers['location'] = ['https://idp.example/authorize?state=x'],
        _ => _answer(asksSaying, asksWith, asksType),
      };
    }
    if (gone case final gone?) {
      if (path == '/api/config') {
        configs++;
        onConfig?.call();
      }
      if (stopped || gone(options)) {
        pages.add('${options.method} $path');
        refusedAfter ??= arrived.length;
        return _answer('<html>Not found</html>', 404, 'text/html');
      }
      if (path == '/api/config') {
        return _answer('{"status":true,"version":"0.14.2","features":{}}');
      }
      if (path == '/api/v1/notes/create') {
        arrived.add('POST $path');
        return _answer(
          jsonEncode({
            ...options.data as Map<String, dynamic>,
            'id': 'n-new',
            'user_id': FakeOpenWebUiServer.userId,
            'created_at': 4,
            'updated_at': 4,
          }),
        );
      }
      if (path == '/api/v1/chats/new') {
        arrived.add('POST $path');
        madeIn.add((options.data as Map)['folder_id']);
        return _answer(jsonEncode({..._chat, 'id': 'chat-new'}));
      }
    }
    if (hidden?.call(options) ?? false) {
      return _answer('<html>Not allowed</html>', 401, 'text/html');
    }
    if (path == refused || '${options.method} $path' == refused) {
      return _answer(refusal, 403);
    }
    if (path == _completions) {
      asksToQueue.add((options.data as Map)['queue'] == true);
    }
    if (path == '/api/v1/chats/$_chatId/pin') pinned = true;
    if (path == '/api/v1/chats/$_chatId/archive') archived = true;
    if (path == '/api/v1/notes/n1/pin') notePinned = true;
    arrived.add('${options.method} $path');
    if ('${options.method} $path' == 'GET /api/v1/chats/$_chatId' &&
        chatReads.isNotEmpty) {
      final (status, body) = chatReads.removeAt(0);
      return _answer(body, status);
    }
    if (path == '/api/v1/folders/') {
      return options.method == 'GET'
          ? _answer(jsonEncode(folders))
          : _answer(
              '{"detail":"[ERROR: Folder already exists]"}',
              folderStatus,
            );
    }
    return switch (path) {
      _whoIsSignedIn => _answer(
        jsonEncode({
          'id': FakeOpenWebUiServer.userId,
          'email': 'ada@example.com',
          'name': 'ada',
          'role': 'user',
        }),
      ),
      '/api/v1/users/user/settings' => _answer('{"ui":{}}'),
      '/api/config' when version != null => _answer('{"version":"$version"}'),
      '/api/v1/chats/$_chatId' ||
      '/api/v1/chats/$_chatId/pin' ||
      '/api/v1/chats/$_chatId/archive' ||
      '/api/v1/chats/$_chatId/folder' ||
      '/api/v1/chats/$_chatId/messages/a2' => _answer(
        options.method == 'DELETE' && !path.contains('/messages/')
            ? 'true'
            : jsonEncode({
                ..._chat,
                'pinned': pinned,
                'archived': archived,
                if (path.endsWith('/folder'))
                  'folder_id': (options.data as Map)['folder_id'],
              }),
      ),
      _completions => _answer('{"choices":[{"message":{"content":"Yes"}}]}'),
      '/api/v1/chats/$_chatId/pinned' => _answer('$pinned'),
      '/api/v1/notes/n1' ||
      '/api/v1/notes/n1/update' ||
      '/api/v1/notes/n1/pin' => _answer(
        jsonEncode({
          'id': 'n1',
          'user_id': 'ben',
          'title': 'Rushes',
          'data': {
            'content': {'md': ''},
          },
          'write_access': true,
          'is_pinned': notePinned,
          'created_at': 1,
          'updated_at': 2,
        }),
      ),
      '/api/v1/notes/n1/delete' || '/api/v1/folders/f1' => _answer('true'),
      '/api/v1/folders/f1/update' ||
      '/api/v1/folders/f1/update/parent' ||
      '/api/v1/folders/f1/update/expanded' => _answer(
        '{"id":"f1","name":"Fen"}',
      ),
      '/api/tasks/chat/$_chatId' => _answer('{"task_ids":[]}'),
      _ => _answer('[]'),
    };
  }

  ResponseBody _answer(
    String body, [
    int status = 200,
    String type = 'application/json',
  ]) => ResponseBody.fromString(
    body,
    status,
    headers: {
      Headers.contentTypeHeader: [type],
    },
  );

  @override
  void close({bool force = false}) {}
}

/// Queues [kind] with a proxy's cookie on [server], and drains once.
void _queued(
  String what,
  Future<void> Function(
    _Server server,
    Future<OutboxOp?> Function() op,
    Future<void> Function() drain,
    Future<void> Function() signInAtProxy,
  )
  body, {
  required void Function(_Server server) given,
  OutboxKind kind = OutboxKind.requestCompletion,
  Map<String, dynamic>? payload,
  bool shownInPlace = true,
  bool proxyCookie = true,
  bool libreChat = false,
  bool open = false,
  String url = 'https://a.example',
  String? socketSession = 'socket-1',
  Future<void> Function(AppDatabase db)? queue,
}) {
  test(what, () {
    onFakeTime(() async {
      final db = AppDatabase(NativeDatabase.memory());
      final workers = WorkerManager(maxConcurrentTasks: 1);
      final server = _Server()..url = url;
      final clients = <ApiService>[];
      ApiService client(String cookie) {
        final api = ApiService(
          serverConfig: ServerConfig(
            id: 'a',
            name: 'A',
            url: server.url,
            customHeaders: {if (proxyCookie) 'Cookie': 'proxy_session=$cookie'},
          ),
          workerManager: workers,
          authToken: 'invented-token',
        )..dio.httpClientAdapter = server;
        clients.add(api);
        return api;
      }

      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: _chatId,
              title: 'Herons',
              createdAt: 1,
              updatedAt: 1,
              bodySynced: const Value(true),
            ),
          );
      for (final (index, id) in ['q1', 'a1', 'a2'].indexed) {
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                id: id,
                chatId: _chatId,
                parentId: Value(index == 0 ? null : 'q1'),
                role: index == 0 ? 'user' : 'assistant',
                content: index == 0 ? 'Do herons fly?' : '',
                createdAt: 1,
                orderIndex: index,
                payload: '{}',
              ),
            );
      }

      final container = ProviderContainer(
        overrides: [
          openWebUiStorageOpenOverrides().first,
          appDatabaseProvider.overrideWith(
            (ref) => ref.watch(_storageReady) ? db : null,
          ),
          syncClockProvider.overrideWithValue(const _FakeClock()),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          currentUserProvider2.overrideWithValue(
            const User(
              id: FakeOpenWebUiServer.userId,
              username: 'ada',
              email: 'ada@example.com',
              role: 'user',
            ),
          ),
          socketServiceProvider.overrideWithValue(_Socket(socketSession)),
          proxySignInShownInPlaceProvider.overrideWithValue(shownInPlace),
          apiServiceProvider.overrideWith((ref) => ref.watch(_client)),
          isOnlineProvider.overrideWith((ref) => true),
          requestCompletionRunnerProvider.overrideWith(
            (ref) => ref.watch(chatRequestCompletionRunnerProvider),
          ),
          if (open) ...[
            activeConversationProvider.overrideWith(_Open.new),
            chatMessagesProvider.overrideWith(_Transcript.new),
          ],
          hostNoteDeleteRefusedProvider.overrideWithValue(server.told.add),
          hostChatChangeRefusedProvider.overrideWithValue(
            (refusal, title) => server.told.add('$refusal $title'),
          ),
          if (libreChat) primarySyncProvider.overrideWithValue(_LibreChat()),
          legacyConversationCachePurgerProvider.overrideWith(
            (ref) => () async {},
          ),
        ],
      );
      Future<void> settled() =>
          Future<void>.delayed(const Duration(seconds: 2));
      try {
        container.read(_client.notifier).use(client('old'));
        container.listen(proxySignInNeededProvider, (_, _) {});
        container.listen(syncTriggersProvider, (_, _) {});
        container.listen(syncEngineProvider, (_, _) {});
        await Future<void>.delayed(const Duration(minutes: 1));
        given(server);
        await (queue?.call(db) ??
            db.outboxDao.enqueue(
              kind: kind,
              chatId: _chatId,
              payload: payload ?? const {},
            ));
        final engine = container.read(syncEngineProvider.notifier);
        server.reconcile = engine.reconcileNow;
        Future<void> drain() async {
          await engine.drainNow();
          await settled();
        }

        await drain();
        await body(
          server,
          () async {
            server
              ..note = await db.notesDao.getNote('n1')
              ..folder = await db.foldersDao.getFolder('f1');
            return (await db.select(db.outboxOps).get()).firstOrNull;
          },
          drain,
          () async {
            // It brings a new client, a moment later.
            server
              ..asksFrom = null
              ..proxyAsks = false
              ..arrived.clear();
            container.read(_client.notifier).use(null);
            await settled();
            // Its storage is certified for it later still.
            container.read(_storageReady.notifier).say(false);
            container.read(_client.notifier).use(client('new'));
            await settled();
            container.read(_storageReady.notifier).say(true);
            await settled();
          },
        );
      } finally {
        container.dispose();
        for (final it in clients) {
          it.dispose();
        }
        workers.dispose();
        await Future<void>.delayed(Duration.zero);
        await db.close();
      }
    });
  });
}
