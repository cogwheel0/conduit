part of 'temporary_chat_send_test.dart';

/// A question a Direct model answered.
final _askedOfDirect = [
  ChatMessage(
    id: 'q1',
    role: 'user',
    content: 'Any herons?',
    timestamp: DateTime.utc(2026),
  ),
  ChatMessage(
    id: 'a1',
    role: 'assistant',
    content: 'Two.',
    model: 'direct:reef:reef',
    timestamp: DateTime.utc(2026),
    metadata: const {'transport': 'direct', 'parentId': 'q1'},
  ),
];

/// What a send waits for before it goes out.
enum _Wait { settings, model, file }

/// A server that answers every chat at once, but for what [held] names, which
/// it answers once [answer] completes.
final class _Server implements HttpClientAdapter {
  _Wait? held;
  final asked = Completer<void>();
  final answer = Completer<void>();
  final created = <Object?>[];
  bool refusesChats = false;

  /// How it answers a read of the chat it made.
  (int, Map<String, Object?>) chat = (404, const {});

  /// Whether it lists the account's chats, as it does while its session lasts.
  bool listsChats = false;

  /// Run as a chat is to be made.
  Future<void> Function()? onChats;
  final completions = <Map<String, dynamic>>[];
  bool refusesSettings = false;

  /// Reached at http, which it only sends on to https.
  bool httpsOnly = false;

  /// Reached at http.
  bool http = false;

  /// Run as the settings are read.
  void Function()? onSettings;
  final completed = Completer<void>();

  /// Holds the account's folders as [held] holds an answer.
  bool holdsFolders = false;

  /// What an answer streams from, when it does not come at once.
  StreamController<Uint8List>? streams;

  /// What an answer to a request tells besides its words, when it streams.
  List<Map<String, dynamic>>? Function(Map<String, dynamic> request)? tells;

  Future<void> hold(_Wait wait) async {
    if (held == wait) await _wait();
  }

  Future<void> _wait() async {
    if (!asked.isCompleted) asked.complete();
    await answer.future;
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Object body = const <String, dynamic>{};
    var status = 200;
    if (httpsOnly && options.path == '/api/v1/auths/') {
      return ResponseBody.fromString(
        '',
        301,
        headers: {
          'location': ['${options.uri.replace(scheme: 'https')}'],
        },
      );
    }
    switch (options.path) {
      case '/api/v1/users/user/settings':
        await hold(_Wait.settings);
        onSettings?.call();
        if (refusesSettings) status = 500;
        body = const <String, dynamic>{'ui': <String, dynamic>{}};
      case final path when path.startsWith('/api/v1/files/file-1'):
        await hold(_Wait.file);
        body = const <String, dynamic>{'id': 'file-1', 'filename': 'tides.txt'};
      case '/api/config':
        body = const <String, dynamic>{
          'status': true,
          'version': '0.14.3',
          'features': <String, dynamic>{},
        };
      case final path when path.startsWith('/api/v1/folders'):
        body = const <Object>[];
      case '/api/v1/chats/' when listsChats:
        body = const <Object>[];
      case '/api/v1/chats/server-chat':
        final (code, read) = chat;
        status = code;
        body = read;
      case '/api/v1/chats/new':
        await onChats?.call();
        created.add(options.data);
        if (refusesChats) status = 500;
        body = <String, dynamic>{
          'id': 'server-chat',
          'title': 'New Chat',
          'chat': <String, dynamic>{},
          'created_at': 1782000000,
          'updated_at': 1782000000,
        };
      case '/api/chat/completions':
        completions.add(
          jsonDecode(jsonEncode(options.data)) as Map<String, dynamic>,
        );
        if (!completed.isCompleted) completed.complete();
        if (streams case final streams?) {
          return ResponseBody(
            streams.stream,
            200,
            headers: {
              Headers.contentTypeHeader: ['text/event-stream'],
            },
          );
        }
        if (tells?.call(completions.last) case final told?) {
          final events = [
            ...told,
            {
              'choices': [
                {
                  'delta': {'content': 'Two herons.'},
                },
              ],
            },
          ];
          return ResponseBody.fromString(
            [
              for (final event in events) 'data: ${jsonEncode(event)}\n\n',
              'data: [DONE]\n\n',
            ].join(),
            200,
            headers: {
              Headers.contentTypeHeader: ['text/event-stream'],
            },
          );
        }
        body = const <String, dynamic>{
          'choices': [
            {
              'message': {'content': 'Two herons.'},
            },
          ],
        };
      default:
        status = 404;
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

const _model = Model(id: 'model-1', name: 'Model 1');

/// The account's models, which the server may hold back.
final class _Models extends Models {
  _Models(this.server, this.model);
  final _Server server;
  final Model model;

  @override
  Future<List<Model>> build() async {
    await server.hold(_Wait.model);
    return [model];
  }

  void list(Model model) => state = AsyncData([model]);
}

final class _Folders extends Folders {
  _Folders(this.server);
  final _Server server;

  @override
  Future<List<Folder>> build() async {
    final folders = super.build();
    if (server.holdsFolders) await server._wait();
    return folders;
  }
}

final class _Selected extends SelectedModel {
  _Selected(this.model);
  final Model model;

  @override
  Model? build() => model;
}

/// Whether the account may keep chats, which it is told late.
final class _Rights extends Notifier<bool> {
  _Rights(this.enforced);
  final bool enforced;

  @override
  bool build() => enforced;

  void enforce(bool on) => state = on;
}

/// The signed-in account's client, another's after [change].
final class _Client extends Notifier<ApiService> {
  _Client(this.server);
  final _Server server;

  @override
  ApiService build() => _api('first');

  void change() => state = _api('second');

  ApiService _api(String id) {
    final api = ApiService(
      serverConfig: ServerConfig(
        id: id,
        name: 'Server',
        url: '${server.http ? 'http' : 'https'}://$id.example.test',
      ),
      workerManager: WorkerManager(),
    );
    api.dio.httpClientAdapter = server;
    api.dio.interceptors.clear();
    return api;
  }
}

/// A connected socket, whose session a reconnect changes.
final class _Socket extends SocketService {
  _Socket(ServerConfig server) : super(serverConfig: server);
  String session = 'socket-a';

  @override
  bool get isConnected => true;

  @override
  String? get sessionId => session;

  @override
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async => true;
}

typedef _Opened = Future<ProviderContainer> Function(
  _Server server, {
  List<ChatMessage>? messages,
  List<Override> more,
});

/// What needs live updates, where there are none: the connection is named, or
/// the http address that they don't follow to https.
void _withoutLiveUpdatesCases(
  ProviderContainer Function(_Server server, List<Override> more) signedInTo,
) {
  for (final (http, httpsOnly) in [(false, false), (true, false), (true, true)]) {
    for (final MapEntry(key: what, value: (temporary, start))
        in <String, (bool, Future<void> Function(ProviderContainer))>{
      'temporary message': (
        true,
        (c) => durableSend(c, 'Any egrets?', null),
      ),
      'comparison': (
        false,
        _compareStored,
      ),
    }.entries) {
      test('a $what without live updates names '
          '${httpsOnly ? 'the address' : 'the connection'}'
          '${http && !httpsOnly ? ' at http, too' : ''}', () async {
        final server = _Server()
          ..http = http
          ..httpsOnly = httpsOnly;
        final container = signedInTo(server, [
          temporaryChatNeedsSocketProvider.overrideWithValue(true),
        ]);
        container.read(temporaryChatEnabledProvider.notifier).set(temporary);
        final told = Completer<List<ChatMessage>>();
        container.listen(chatMessagesProvider, (_, messages) {
          final answers = [
            for (final message in messages)
              if (message.role == 'assistant') message,
          ];
          if (!told.isCompleted &&
              answers.isNotEmpty &&
              answers.every((answer) => answer.error != null)) {
            told.complete(answers);
          }
        }, fireImmediately: true);
        try {
          await start(container);
        } on Exception {
          // Told by the answer, too.
        }
        final answers = await told.future;
        for (final ChatMessage(:error) in answers) {
          check(error).isNotNull();
          check(error!.failure?.known)
              .equals(httpsOnly ? AnswerErrorCode.httpsOnly : null);
          check(error.content ?? '').contains(
            httpsOnly ? 'https address' : 'live connection to the server',
          );
        }
        check(server.completions).isEmpty();
      });
    }

    test('an answer is not continued without live updates, for '
        '${httpsOnly ? 'the address' : 'the connection'}'
        '${http && !httpsOnly ? ' at http, too' : ''}', () async {
      final server = _Server()
        ..http = http
        ..httpsOnly = httpsOnly;
      final container = signedInTo(server, const []);
      container
          .read(activeConversationProvider.notifier)
          .set(
            withChatStorageProvenance(
              Conversation(
                id: 'stored',
                title: 'Birds',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
                messages: [
                  for (final (id, role) in [('q1', 'user'), ('a1', 'assistant')])
                    ChatMessage(
                      id: id,
                      role: role,
                      content: 'Herons.',
                      model: 'model-1',
                      timestamp: DateTime.utc(2026),
                    ),
                ],
              ),
              ChatStorageKind.openWebUi,
            ),
          );
      await container.read(modelsProvider.future);
      await check(
        continueOpenWebUiAnswer(container, 'a1'),
      ).throws<ContinueAnswerNeedsConnection>(
        (it) => it.has((e) => e.httpsOnly, 'httpsOnly').equals(httpsOnly),
      );
      check(server.completions).isEmpty();
    });
  }
}

/// Asks two models at once in a stored chat, which is open.
Future<void> _compareStored(ProviderContainer container) async {
  final asked = DateTime.utc(2026);
  final messages = [
    ChatMessage(
      id: 'q1',
      role: 'user',
      content: 'Any egrets?',
      timestamp: asked,
    ),
    for (final id in ['a1', 'a2'])
      ChatMessage(
        id: id,
        role: 'assistant',
        content: '',
        timestamp: asked,
        isStreaming: true,
      ),
  ];
  final stored = withChatStorageProvenance(
    Conversation(
      id: 'stored',
      title: 'Birds',
      createdAt: asked,
      updatedAt: asked,
      messages: messages,
    ),
    ChatStorageKind.openWebUi,
  );
  container.read(activeConversationProvider.notifier).set(stored);
  await runComparisonCompletion(
    container,
    chatId: stored.id,
    group: const ComparisonGroupSnapshot(
      userMessageId: 'q1',
      slots: [
        ComparisonSlotSnapshot(
          assistantMessageId: 'a1',
          model: 'model-1',
          modelIdx: 0,
        ),
        ComparisonSlotSnapshot(
          assistantMessageId: 'a2',
          model: 'model-2',
          modelIdx: 1,
        ),
      ],
    ),
    messages: messages,
    conversation: stored,
    live: true,
  );
}

/// What a turn agreed to goes by while the account is asked, and after.
void _whatWasAgreedToCases(
  _Opened opened,
  Map<
    String,
    (
      Future<void> Function(ProviderContainer, EarlierMessagesYes?),
      List<String>,
    )
  >
  starts,
  List<ChatMessage> asked,
  String chatId,
) {
  for (final what in ['message', 'regenerated answer']) {
    test('a $what goes out with the switches, filters and effort it was agreed '
        'to with', () async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final server = _Server();
      final container = await opened(
        server,
        more: [
          webSearchAvailableProvider.overrideWithValue(true),
          imageGenerationAvailableProvider.overrideWithValue(true),
        ],
      );
      const filter = ToggleFilter(id: 'tide-filter', name: 'Tides');
      container
          .read(selectedModelProvider.notifier)
          .set(_model.copyWith(filters: const [filter]));
      final filters = container.read(selectedFilterIdsProvider.notifier)
        ..set([filter.id]);
      server.onSettings = () {
        container.read(webSearchEnabledProvider.notifier).set(true);
        container.read(imageGenerationEnabledProvider.notifier).set(true);
        filters.set(const []);
        container
            .read(localReasoningEffortsProvider.notifier)
            .set('openwebui:first:model-1', 'high')
            .ignore();
      };
      final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
      await starts[what]!.$1(container, yes);
      await server.completed.future;
      final request = server.completions.single;
      check(request['filter_ids'] as List).deepEquals([filter.id]);
      final features = request['features'] as Map?;
      check(features?['web_search'] ?? false).equals(false);
      check(features?['image_generation'] ?? false).equals(false);
      check((request['params'] as Map?)?['reasoning_effort']).isNull();
    });
  }

  test('an edit whose document is only on this device leaves the chat the '
      'device\'s, whatever is picked while the account is asked', () async {
    final server = _Server();
    final container = await opened(
      server,
      messages: [
        asked.first.copyWith(attachmentIds: ['direct-local:tides']),
        asked.last,
      ],
    );
    final direct = container
        .read(directModelRegistryProvider)
        .replaceProfileModels(
          DirectConnectionProfile(
            id: 'reef',
            name: 'Reef',
            adapterKey: 'ollama',
            baseUrl: 'http://reef.example.test',
          ),
          [DirectRemoteModel(id: 'reef')],
        )
        .single;
    server.onSettings = () =>
        container.read(selectedModelProvider.notifier).set(direct);
    final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
    await check(starts['edit']!.$1(container, yes)).throws<Object>();
    check(server.completions).isEmpty();
    final chat = container.read(activeConversationProvider)!;
    check(chat.id).equals(chatId);
    check(chatOwnerOf(chat)).equals(ChatOwner.device);
    check(container.read(chatMessagesProvider).map((m) => m.content))
        .deepEquals(['Any herons?', 'Two.']);
  });

  test('stays as it was where a connection is needed by now and there is '
      'none', () async {
    var needed = false;
    final container = await opened(
      _Server(),
      more: [temporaryChatNeedsSocketProvider.overrideWith((_) => needed)],
    );
    final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
    await readyToTakeEarlierMessages(container, yes);
    needed = true;
    container.invalidate(temporaryChatNeedsSocketProvider);
    check(() => takeAgreedEarlierMessages(container, yes))
        .throws<ChatSendNotSent>();
    check(container.read(activeConversationProvider)?.id).equals(chatId);
    await check(readyToTakeEarlierMessages(container, yes)!)
        .throws<TemporaryChatNeedsConnectionException>();
  });

  for (final stopped in [false, true]) {
    test("an answer a Direct model gives again in the account's chat "
        '${stopped ? 'is as if never asked for when it is stopped before it '
                  'is sent' : 'has not been to its server'}', () async {
      final reef = DirectConnectionProfile(
        id: 'reef',
        name: 'Reef',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://reef.example.test',
      );
      final server = _Server();
      final provider = _Reef();
      final container = await opened(
        server,
        more: [
          directConnectionProfilesProvider.overrideWith(
            () => _Profiles([reef]),
          ),
          directProviderAdapterRegistryProvider.overrideWithValue(
            DirectProviderAdapterRegistry([provider]),
          ),
        ],
      );
      final yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
      await readyToTakeEarlierMessages(container, yes);
      check(takeAgreedEarlierMessages(container, yes)).isTrue();
      check(earlierMessagesNotSent(container, model: _model)).isNull();

      final direct = container
          .read(directModelRegistryProvider)
          .replaceProfileModels(reef, [DirectRemoteModel(id: 'reef')])
          .single;
      container.read(selectedModelProvider.notifier).set(direct);
      container.read(isManualModelSelectionProvider.notifier).set(true);
      final before = container.read(activeConversationProvider)!;
      if (stopped) {
        final watch = container.listen(chatMessagesProvider, (_, messages) {
          if (messages.last.isStreaming) {
            unawaited(container.read(stopGenerationSettledProvider)());
          }
        });
        addTearDown(watch.close);
      }
      await container.read(
        effectiveDirectConnectionProfilesFutureProvider.future,
      );
      final onReef = EarlierMessagesYes(earlierMessagesNotSent(container)!);
      takeAgreedEarlierMessages(container, onReef);
      await regenerateMessage(
        container,
        asked.first.content,
        null,
        agreed: onReef,
      );
      await pumpEventQueue();
      if (stopped) {
        check(provider.asked).equals(0);
        final now = container.read(activeConversationProvider)!;
        check((now.id, now.model)).equals((before.id, before.model));
        check(container.read(chatMessagesProvider).last.content).equals('Two.');
        check(earlierMessagesNotSent(container, model: _model)).isNull();
        check(container.read(selectedModelProvider)?.id).equals(direct.id);
        return;
      }

      final answer = container.read(chatMessagesProvider).last;
      check(answer.content.trim()).equals('Three.');
      check(answer.metadata!['transport']).equals('direct');
      check(answer.isStreaming).isFalse();
      check(answer.error).isNull();
      check(server.completions).isEmpty();
      check(earlierMessagesNotSent(container, model: _model)).isNotNull();
      check(chatOwnerOf(container.read(activeConversationProvider)!))
          .equals(ChatOwner.openWebUi);
    });
  }

  test('the draft of a Hermes chat follows it to another session, and to no '
      'other chat', () {
    const from = '${kHermesSessionConversationIdPrefix}tides';
    const to = '${kHermesSessionConversationIdPrefix}tides-again';
    final container = ProviderContainer();
    addTearDown(container.dispose);
    bool follows(String next) =>
        draftFollowsChat(container.read, previousId: from, nextId: next);
    check(follows(to)).isFalse();
    container
        .read(activeConversationInPlaceRemapProvider.notifier)
        .mark(
          fromId: from,
          toId: to,
          namespace: ActiveConversationRemapNamespace.hermes,
        );
    check(follows(to)).isTrue();
    check(follows('${kHermesSessionConversationIdPrefix}rails')).isFalse();
  });
}

final class _Profiles extends DirectConnectionProfilesController {
  _Profiles(this.all);
  final List<DirectConnectionProfile> all;

  @override
  Future<List<DirectConnectionProfile>> build() async => all;
}

/// A connection that answers at once.
final class _Reef implements DirectProviderAdapter {
  int asked = 0;

  @override
  String get key => kOllamaAdapterKey;

  @override
  Future<List<DirectRemoteModel>> listModels(
    DirectConnectionProfile profile,
  ) async => const [];

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async =>
      const DirectConnectionProbe(reachable: true);

  @override
  DirectCompletionRun startCompletion(
    DirectConnectionProfile profile,
    DirectCompletionRequest request,
  ) {
    asked++;
    return DirectCompletionRun(
      id: 'reef-run',
      profileId: profile.id,
      remoteModelId: request.remoteModelId,
      events: Stream.fromIterable(const [
        DirectContentDelta('Three.'),
        DirectStreamDone(),
      ]),
      cancelToken: CancelToken(),
      done: Future.value(),
    );
  }
}

const _heron = User(
  id: 'heron',
  username: 'heron',
  email: 'heron@example.test',
  role: 'user',
);

Conversation chat(String id, List<ChatMessage> messages) => Conversation(
  id: id,
  title: 'Birds',
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
  model: _model.id,
  messages: messages,
);

/// What the questions of a temporary chat say of the server's last summary.
void _summaryCases(
  ProviderContainer Function(_Server server, List<Override> overrides) signedIn,
) {
  const chatId = 'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';
  final ways = <String, Future<void> Function(ProviderContainer)>{
    'a message': (c) => durableSend(c, 'Any egrets?', null),
    'a regenerated answer': (c) => regenerateHistoricalMessageById(c, 'a2'),
    'an edit': (c) =>
        resendEditedUserMessage(c, messageId: 'q2', newText: 'Any egrets?'),
  };
  Map<String, dynamic> text(String words) => {
    'type': 'message',
    'content': [
      {'type': 'output_text', 'text': words},
    ],
  };
  const lookedUp = [
    {
      'type': 'function_call',
      'status': 'completed',
      'call_id': 'c1',
      'name': 'count',
      'arguments': '{}',
    },
    {
      'type': 'function_call_output',
      'call_id': 'c1',
      'output': [
        {'type': 'input_text', 'text': '7'},
      ],
    },
  ];
  // Answers with their output, and whether the server gets their words there.
  final answers = <(String, List<Map<String, dynamic>>, bool)>[
    ('Three.', [text('Three.')], true),
    ('I look.\n\nSeven.', [text('I look.'), ...lookedUp, text('Seven.')], true),
    ('Five, no, six.', [text('Five.')], false),
    ('Eight.', lookedUp, false),
    ('Nine.', [], false),
  ];
  for (final MapEntry(key: what, value: start) in ways.entries) {
    for (final compacts in [true, false]) {
      test('$what in a temporary chat ${compacts ? 'takes along' : 'leaves out'}'
          ' what a server that ${compacts ? 'shortens' : 'does not shorten'} '
          'chats told it', () async {
        final server = _Server();
        final container = signedIn(server, [
          contextCompactionEnabledProvider.overrideWithValue(compacts),
        ]);
        ChatMessage said(
          String id,
          String text, {
          String? summary,
          List<Map<String, dynamic>>? output,
        }) =>
            ChatMessage(
              id: id,
              role: id.startsWith('q') ? 'user' : 'assistant',
              content: text,
              timestamp: DateTime.utc(2026),
              model: _model.id,
              contextSummary: summary,
              output: output,
            );
        container
            .read(activeConversationProvider.notifier)
            .set(
              Conversation(
                id: chatId,
                title: 'Birds',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
                model: _model.id,
                messages: [
                  said('q1', 'Any herons?', summary: 'We count birds.'),
                  for (final (index, (words, output, _)) in answers.indexed)
                    said('a1-$index', words, output: output),
                  said('a1', 'Two.'),
                  said('q2', 'Any gulls?'),
                  said('a2', 'Nine.'),
                ],
              ),
            );

        await start(container);
        await server.completed.future;

        final request = server.completions.single;
        final questions = [
          for (final message in request['messages'] as List)
            if ((message as Map)['role'] == 'user') message,
        ];
        check(questions.first['content']).equals('Any herons?');
        check(questions.first['id']).equals(compacts ? 'q1' : null);
        check(questions.first['contextSummary'])
            .equals(compacts ? 'We count birds.' : null);
        // The server names the question it stops at by the id it has here.
        check(questions.last['id'])
            .equals(compacts ? (request['user_message'] as Map)['id'] : null);
        check(questions.last.containsKey('contextSummary')).isFalse();
        // A server that shortens counts an answer's words and its output.
        final sent = [
          for (final message in request['messages'] as List)
            if ((message as Map)['role'] == 'assistant') message,
        ];
        for (final (index, (words, output, outputAlone)) in answers.indexed) {
          final message = sent[index];
          check(because: words, message['output'])
              .isA<List<dynamic>>()
              .deepEquals(output);
          check(because: words, message['content'])
              .equals(compacts && outputAlone ? null : words);
          check(because: words, message.containsKey('content'))
              .equals(!(compacts && outputAlone));
        }
        check(sent[answers.length]['content']).equals('Two.');
      });
    }
  }
}

/// A temporary chat the server shortened at its third question.
void _shortenedChatCases(
  ProviderContainer Function(_Server server, List<Override> overrides) signedIn,
  AppDatabase Function() store,
) {
  const summary = 'They count birds at the harbour.';
  const summarized = [
    {
      'type': 'open_webui:context_compaction',
      'status': 'completed',
      'call_id': 'call-1',
      'summary': summary,
    },
    {'type': 'message', 'id': 'said'},
  ];
  late _Server server;
  late ProviderContainer container;
  void Function()? meanwhile;
  var afterwards = const <Map<String, dynamic>>[];

  List<Map<String, dynamic>> questions(Map<String, dynamic> request) => [
    for (final message in request['messages'] as List)
      if ((message as Map<String, dynamic>)['role'] == 'user') message,
  ];
  List<ChatMessage> shown() => container.read(chatMessagesProvider);

  Future<void> ask(String text) async {
    final answered = Completer<void>();
    String? running;
    final watch = container.listen(chatMessagesProvider, (_, messages) {
      if (messages.last.isStreaming) {
        running = messages.last.id;
      } else if (messages.last.id == running && !answered.isCompleted) {
        answered.complete();
      }
    });
    await durableSend(container, text, null);
    await answered.future;
    watch.close();
  }

  /// The last request's summaries, by the words of the question they are at.
  Map<String, String> sent() => {
    for (final question in questions(server.completions.last))
      if (question['contextSummary'] case final String said)
        question['content'] as String: said,
  };

  setUp(() async {
    meanwhile = null;
    afterwards = const [];
    server = _Server()
      // As Open WebUI: it names the question by the id the request gave it.
      ..tells = (request) {
        final asked = questions(request);
        if (asked.length != 3) return null;
        meanwhile?.call();
        return [
          {
            'type': 'context_compaction',
            'data': {
              'checkpoint_message_id': asked.last['id'],
              'context_summary': summary,
            },
          },
          ...afterwards,
        ];
      };
    container = signedIn(server, [
      contextCompactionEnabledProvider.overrideWithValue(true),
    ]);
    container.read(activeConversationProvider.notifier).clear();
    container.read(chatMessagesProvider.notifier).clearMessages();
    await ask('One?');
    await ask('Two?');
  });

  test('a summary made in a temporary chat goes back with every later turn, and '
      'is stored nowhere', () async {
    await ask('Three?');
    check(shown()[4].contextSummary).equals(summary);
    for (final text in ['Four?', 'Five?']) {
      await ask(text);
      check(sent()).deepEquals({'Three?': summary});
    }
    final db = store();
    check(await db.select(db.messages).get()).isEmpty();
    check(await db.select(db.chats).get()).isEmpty();
    check(await db.select(db.outboxOps).get()).isEmpty();
  });

  final changes = <String, (Future<void> Function(), bool)>{
    'the first question is edited': (
      () => resendEditedUserMessage(
        container,
        messageId: shown().first.id,
        newText: 'Uno?',
      ),
      false,
    ),
    'the first answer is regenerated': (
      () => regenerateHistoricalMessageById(container, shown()[1].id),
      false,
    ),
    'the first question is deleted': (
      () async {
        await deleteChatMessageGroup(container, [shown().first.id]);
        await ask('Four?');
      },
      false,
    ),
    'the question it was made at is edited': (
      () => resendEditedUserMessage(
        container,
        messageId: shown()[4].id,
        newText: 'Tres?',
      ),
      false,
    ),
    'the answer it was made for is regenerated': (
      () => regenerateHistoricalMessageById(container, shown()[5].id),
      true,
    ),
    'a later question is deleted': (
      () async {
        await ask('Four?');
        await deleteChatMessageGroup(container, [shown()[6].id]);
        await ask('Five?');
      },
      true,
    ),
  };
  for (final MapEntry(key: what, value: (change, stays)) in changes.entries) {
    test('the summary ${stays ? 'stays' : 'does not go along'} when $what', () async {
      await ask('Three?');
      check(shown()[4].contextSummary).equals(summary);
      final before = server.completions.length;
      server.tells = null;
      await change();
      check(server.completions.length).isGreaterThan(before);
      check(sent()).deepEquals({if (stays) 'Three?': summary});
    });
  }

  test('a summary that tells of a question deleted while it was made is not '
      'kept', () async {
    final first = shown().first.id;
    meanwhile = () => deleteChatMessageGroup(container, [first]).ignore();
    // The answer's own output tells it once more.
    afterwards = const [
      {'output': summarized},
    ];
    await ask('Three?');
    check(shown().map((message) => message.contextSummary).nonNulls).isEmpty();
    check(shown().last.output!.map((item) => item['type']))
        .deepEquals(['message']);
  });

  final waits = <String, Future<void> Function()>{
    'a message': () => durableSend(container, 'Four?', null),
    'a regenerated answer': () => regenerateMessage(container, 'Three?', null),
  };
  for (final MapEntry(key: what, value: start) in waits.entries) {
    // The folders are among the last it waits for.
    for (final last in [false, true]) {
      test('$what takes no summary along that a delete took while '
          '${last ? 'the folders were' : 'an attachment was'} read', () async {
        await ask('Three?');
        final before = server.completions.length;
        server.tells = null;
        if (last) {
          final open = container.read(activeConversationProvider)!;
          container
              .read(activeConversationProvider.notifier)
              .set(open.copyWith(folderId: 'folder-1'));
          server.holdsFolders = true;
          container.invalidate(foldersProvider);
        } else {
          container
              .read(chatMessagesProvider.notifier)
              .updateMessageById(
                shown()[2].id,
                (message) => message.copyWith(attachmentIds: ['file-1']),
              );
          server.held = _Wait.file;
        }
        final started = start();
        await server.asked.future;
        await deleteChatMessageGroup(container, [shown().first.id]);
        server.answer.complete();
        await started;
        check(server.completions.length).equals(before + 1);
        check(sent()).isEmpty();
      });
    }
  }

  test('a summary inside an answer goes with a question it tells of', () async {
    final notifier = container.read(chatMessagesProvider.notifier);
    notifier.updateMessageById(
      shown()[3].id,
      (message) => message.copyWith(
        output: summarized,
      ),
    );
    await deleteChatMessageGroup(container, [shown().first.id]);
    check(shown()[1].output!.map((item) => item['type']))
        .deepEquals(['message']);
  });
}

class _MemoryDatabaseOpener implements DatabaseOpenerPort {
  @override
  QueryExecutor open(String serverId) => NativeDatabase.memory();

  @override
  Future<Directory> databaseDirectory() async => Directory.systemTemp;
}

/// Save Chat with a message that waits in [chatId], the chat [opened] with what
/// was [asked].
void _saveChatCases(
  Future<ProviderContainer> Function(_Server server, {List<Override> more})
  opened,
  String chatId,
  List<ChatMessage> asked,
) {
  for (final fails in [false, true]) {
    test('Save Chat ${fails ? 'that fails keeps' : 'takes along'} a message '
        'that waits and the words in the box, and leaving the chat then '
        '${fails ? 'drops them' : 'does not lose them'}', () async {
      final server = _Server()..refusesChats = fails;
      final container = await opened(server);
      container.listen(chatDraftQueueProvider, (_, _) {});
      final input = _Input();
      final box = ComposerDraftBinding(input, onFailure: (_, _) {});
      addTearDown(box.dispose);
      // As a message box follows its chat.
      container.listen(composerDraftContextProvider, (previous, next) {
        unawaited(
          box.bind(
            next,
            remapped:
                previous != null &&
                draftFollowsChat(
                  container.read,
                  previousId: previous.chatId,
                  nextId: next.chatId,
                  saved: previous.temporary && !next.temporary,
                ),
          ),
        );
      }, fireImmediately: true);
      await pumpEventQueue();
      input.type('Half a thought');
      container.read(chatMessagesProvider.notifier).setMessages([
        asked.first,
        asked.last.copyWith(isStreaming: true),
      ]);
      container.read(chatDraftQueueProvider.notifier).enqueue('Any egrets?');
      final refused = Completer<void>();
      final watch = container.listen(activeChatDraftQueueProvider, (_, now) {
        if (!refused.isCompleted && (now?.admissionFailed ?? false)) {
          refused.complete();
        }
      });
      addTearDown(watch.close);
      container.read(chatMessagesProvider.notifier).finishStreaming();
      await refused.future;

      check(await saveTemporaryChat(container)).equals(
        fails
            ? TemporaryChatSaveOutcome.failed
            : TemporaryChatSaveOutcome.saved,
      );
      final queue = container.read(activeChatDraftQueueProvider);
      check(queue?.drafts.map((draft) => draft.text))
          .isNotNull()
          .deepEquals(['Any egrets?']);
      check(queue!.chatId).equals(fails ? chatId : 'server-chat');
      check(
        container
            .read(isManualModelSelectionProvider.notifier)
            .pickIn(container.read(activeConversationProvider)),
      ).equals(_model);
      check(queue.temporary).equals(fails);
      await pumpEventQueue();
      check(input.text).equals('Half a thought');

      final open = container.read(activeConversationProvider.notifier);
      final chat = container.read(activeConversationProvider)!;
      open.set(null);
      await pumpEventQueue();
      check(input.text).isEmpty();
      check(container.read(activeChatDraftQueueProvider)).isNull();
      check(container.read(chatDraftQueueProvider)).length
          .equals(fails ? 0 : 1);
      if (fails) return;
      open.set(chat);
      await pumpEventQueue();
      check(input.text).equals('Half a thought');
      check(container.read(activeChatDraftQueueProvider)?.id).equals(queue.id);
    });
  }

  for (final (what, :fails, :deleted) in [
    (
      'left while it is saved, the chat has its waiting message and the words '
          'in the box in the saved one',
      fails: false,
      deleted: false,
    ),
    (
      'left while it is saved, the chat takes its waiting message with it when '
          'that fails',
      fails: true,
      deleted: false,
    ),
    (
      'deleted while it is saved, the chat takes its waiting message and the '
          'words in the box with it',
      fails: false,
      deleted: true,
    ),
  ]) {
    test(what, () async {
      final server = _Server()..refusesChats = fails;
      final container = await opened(server);
      container.listen(chatDraftQueueProvider, (_, _) {});
      final input = _Input();
      final box = ComposerDraftBinding(
        input,
        boxes: container.read(messageBoxesProvider),
        onFailure: (_, _) {},
      );
      addTearDown(box.dispose);
      await box.bind(container.read(composerDraftContextProvider));
      input.type('Half a thought');
      await pumpEventQueue();
      container.read(chatMessagesProvider.notifier).setMessages([
        asked.first,
        asked.last.copyWith(isStreaming: true),
      ]);
      container.read(chatDraftQueueProvider.notifier).enqueue('Any egrets?');
      final refused = Completer<void>();
      final watch = container.listen(activeChatDraftQueueProvider, (_, now) {
        if (!refused.isCompleted && (now?.admissionFailed ?? false)) {
          refused.complete();
        }
      });
      addTearDown(watch.close);
      container.read(chatMessagesProvider.notifier).finishStreaming();
      await refused.future;

      final other = withChatStorageProvenance(
        Conversation(
          id: 'other-chat',
          title: 'Boats',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
        ChatStorageKind.openWebUi,
      );
      Future<void>? bound;
      server.onChats = () async {
        if (deleted) await deleteConversation(container, chatId);
        container.read(activeConversationProvider.notifier).set(other);
        bound = box.bind(container.read(composerDraftContextProvider));
      };
      check(await saveTemporaryChat(container)).equals(
        fails
            ? TemporaryChatSaveOutcome.skipped
            : TemporaryChatSaveOutcome.savedAside,
      );
      await bound;
      await pumpEventQueue();

      check(input.text).isEmpty();
      check(container.read(activeConversationProvider)!.id).equals(other.id);
      final queues = container.read(chatDraftQueueProvider);
      if (fails || deleted) {
        check(queues).isEmpty();
      }
      if (fails) return;
      if (!deleted) {
        check(queues.single.chatId).equals('server-chat');
        check(queues.single.temporary).isFalse();
      }
      check(server.completions).isEmpty();

      container
          .read(activeConversationProvider.notifier)
          .set(
            withChatStorageProvenance(
              other.copyWith(id: 'server-chat', messages: asked),
              ChatStorageKind.openWebUi,
            ),
          );
      check(container.read(activeChatDraftQueueProvider)?.id)
          .equals(queues.firstOrNull?.id);
      await box.bind(container.read(composerDraftContextProvider));
      check(input.text).equals(deleted ? '' : 'Half a thought');
    });
  }

  // The queue's waits pass at once, and what it sends is kept.
  final sent = <String>[];
  final queueOverrides = [
    chatTurnGateSettingsProvider.overrideWithValue(
      ChatTurnGateSettings.atOnce.withClock(pause: (_) => Future<void>(() {})),
    ),
    chatDraftQueueSendProvider.overrideWithValue((
      ref,
      text,
      fileIds, {
      required attachmentStates,
      toolIds,
      contextAttachments,
      onAssistantPlaceholderCreated,
      onCommitted,
      agreed,
      askedBy,
    }) async {
      sent.add(text);
      onCommitted?.call();
    }),
  ];

  /// The chat with a message that waits, whose answer ends as it is saved.
  Future<TemporaryChatSaveOutcome> savedAsItsAnswerEnds(
    ProviderContainer container,
  ) {
    sent.clear();
    container
      ..listen(chatDraftQueueProvider, (_, _) {})
      ..read(chatMessagesProvider.notifier)
          .setMessages([asked.first, asked.last.copyWith(isStreaming: true)])
      ..read(chatDraftQueueProvider.notifier).enqueue('Any egrets?')
      ..read(chatMessagesProvider.notifier).finishStreaming();
    return saveTemporaryChat(container);
  }

  for (final fails in [false, true]) {
    test('left for another as its answer ends and it is saved, the chat '
        '${fails ? 'takes its waiting message with it when that fails' : 'has '
                  'its waiting message in the saved one'}', () async {
      final server = _Server()..refusesChats = fails;
      final container = await opened(server, more: queueOverrides);
      server.onChats = () async {
        check(container.read(chatDraftQueueProvider)).length.equals(1);
        container
            .read(activeConversationProvider.notifier)
            .set(
              withChatStorageProvenance(
                Conversation(
                  id: 'other-chat',
                  title: 'Boats',
                  createdAt: DateTime.utc(2026),
                  updatedAt: DateTime.utc(2026),
                ),
                ChatStorageKind.openWebUi,
              ),
            );
        // The batch gives up its wait meanwhile.
        await pumpEventQueue();
      };
      check(await savedAsItsAnswerEnds(container)).equals(
        fails
            ? TemporaryChatSaveOutcome.skipped
            : TemporaryChatSaveOutcome.savedAside,
      );
      await pumpEventQueue();
      check([
        for (final queue in container.read(chatDraftQueueProvider))
          (queue.chatId, queue.drafts.single.text),
      ]).deepEquals([if (!fails) ('server-chat', 'Any egrets?')]);
      check(sent).isEmpty();
    });
  }

  // As Open WebUI says it of a chat that is not there.
  const notFound = {
    'detail': "We could not find what you're looking for :/",
  };

  test('a message that waits in a chat just saved, whose copy can\'t be read, '
      'goes once a later sync has stored it', () async {
    final server = _Server()..chat = (500, notFound);
    final container = await opened(server, more: queueOverrides);
    check(await savedAsItsAnswerEnds(container))
        .equals(TemporaryChatSaveOutcome.saved);
    await pumpEventQueue();
    check(sent).isEmpty();
    // It waits as any other does, and the next message behind it.
    final queue = container.read(activeChatDraftQueueProvider)!;
    check(queue.phase).equals(ChatDraftQueuePhase.idle);
    check(queue.admissionFailed || queue.held).isFalse();
    check(composerBusyFacts(container.read))
      ..has((facts) => facts.queue, 'queue').isTrue()
      ..has((facts) => facts.answering, 'answering').isTrue();
    container.read(chatDraftQueueProvider.notifier).enqueue('And rails?');

    server.chat = (
      200,
      {
        'id': 'server-chat',
        'title': 'Herons',
        'chat': {
          'title': 'Herons',
          'history': {'messages': <String, Object?>{}, 'currentId': null},
        },
        'created_at': 1782000000,
        'updated_at': 1782000001,
      },
    );
    await container
        .read(syncEngineProvider.notifier)
        .pullChatNow('server-chat');
    await pumpEventQueue();
    check(sent).deepEquals(['Any egrets?\n\nAnd rails?']);
    check(composerBusyFacts(container.read).queue).isFalse();
  });

  for (final status in [401, 404]) {
    test('a message does not wait for the copy of a saved chat the server says '
        'is gone ($status)', () async {
      final server = _Server()
        ..chat = (status, notFound)
        ..listsChats = true;
      final container = await opened(server, more: queueOverrides);
      await savedAsItsAnswerEnds(container);
      await pumpEventQueue();
      check(container.read(chatsAwaitingCopyProvider)).isEmpty();
      check(sent).deepEquals(['Any egrets?']);
    });
  }

  test('nor for one a later sync does not find', () async {
    final server = _Server()..chat = (500, notFound);
    final container = await opened(server, more: queueOverrides);
    await savedAsItsAnswerEnds(container);
    await pumpEventQueue();
    check(sent).isEmpty();
    server
      ..chat = (401, notFound)
      ..listsChats = true;
    await container
        .read(syncEngineProvider.notifier)
        .requestPull(reason: 'test');
    await pumpEventQueue();
    check(sent).deepEquals(['Any egrets?']);
  });

  for (final stored in [false, true]) {
    test('nor for one deleted here meanwhile, ${stored ? 'after' : 'before'} it '
        'was seen', () async {
      // An ended session refuses the chat as if it were gone.
      final server = _Server()..chat = (401, notFound);
      final container = await opened(server, more: queueOverrides);
      await savedAsItsAnswerEnds(container);
      await pumpEventQueue();
      check(container.read(chatsAwaitingCopyProvider))
          .deepEquals({'server-chat'});
      final chats = container.read(appDatabaseProvider)!.chatsDao;
      await chats.upsertEnvelopeStub(
        id: 'server-chat',
        title: 'Herons',
        createdAt: 1782000000,
        updatedAt: 1782000001,
      );
      if (stored) await pumpEventQueue();
      check(sent).isEmpty();
      await chats.purgeReconciledChat('server-chat');
      await pumpEventQueue();
      check(container.read(chatsAwaitingCopyProvider)).isEmpty();
      check(sent).deepEquals(['Any egrets?']);
    });
  }
}

/// A message box that holds plain words.
final class _Input implements ComposerDraftInput {
  String text = '';
  final _listeners = <void Function()>[];

  void type(String words) {
    text = words;
    for (final listener in [..._listeners]) {
      listener();
    }
  }

  @override
  String snapshotDraft() => text;

  @override
  bool restoreDraft(String snapshot) {
    type(snapshot);
    return true;
  }

  @override
  void replacePlainText(String words) => type(words);

  @override
  void addListener(void Function() listener) => _listeners.add(listener);

  @override
  void removeListener(void Function() listener) => _listeners.remove(listener);
}

/// A yes to a model of a Direct connection kept in the account, in a temporary
/// chat [opened] with it.
void _connectionYesCases(
  Future<ProviderContainer> Function(List<Override> more) opened,
) {
  for (final (elsewhere, what) in [
    (true, 'is asked for again once that is pointed elsewhere'),
    (false, 'still holds once its models were read again'),
  ]) {
    test('a yes to a model of a connection in the account $what', () async {
      final registry = DirectModelRegistry();
      Model listed(String host) => registry
          .replaceProfileModels(
            DirectConnectionProfile(
              id: 'cove',
              name: 'Cove',
              adapterKey: 'ollama',
              baseUrl: 'https://$host.example.test',
            ),
            [DirectRemoteModel(id: 'cove')],
            source: DirectModelSource.openWebUi,
            openWebUiUrlIndex: 0,
          )
          .single;
      final container = await opened([
        directModelRegistryProvider.overrideWithValue(registry),
      ]);
      final chatId = container.read(activeConversationProvider)!.id;
      final models = container.read(modelsProvider.notifier) as _Models;
      final model = listed('cove');
      await container.read(modelsProvider.future);
      models.list(model);
      container.read(selectedModelProvider.notifier).set(model);
      final earlier = earlierMessagesNotSent(container)!;

      models.list(listed(elsewhere ? 'gull' : 'cove'));
      final yes = EarlierMessagesYes(earlier);
      await readyToTakeEarlierMessages(container, yes);
      if (elsewhere) {
        check(() => takeAgreedEarlierMessages(container, yes))
            .throws<EarlierMessagesNotSent>();
      } else {
        check(takeAgreedEarlierMessages(container, yes)).isTrue();
        // Nobody is asked again on its way: it goes nowhere else.
        models.list(listed('gull'));
        check(turnModelNow(container, yes)?.metadata?['directBaseHost'])
            .equals('cove.example.test');
      }
      check(container.read(activeConversationProvider)?.id == chatId)
          .equals(elsewhere);
    });
  }
}
