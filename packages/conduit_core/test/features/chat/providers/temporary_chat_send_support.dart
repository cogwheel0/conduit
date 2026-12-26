part of 'temporary_chat_send_test.dart';

/// What a send waits for before it goes out.
enum _Wait { settings, model, file }

/// A server that answers every chat at once, but for what [held] names, which
/// it answers once [answer] completes.
final class _Server implements HttpClientAdapter {
  _Wait? held;
  final asked = Completer<void>();
  final answer = Completer<void>();
  final created = <Object?>[];
  final completions = <Map<String, dynamic>>[];
  bool refusesSettings = false;

  /// Run as the settings are read.
  void Function()? onSettings;
  final completed = Completer<void>();

  /// Holds the account's folders as [held] holds an answer.
  bool holdsFolders = false;

  /// What an answer streams from, when it does not come at once.
  StreamController<Uint8List>? streams;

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
      case '/api/v1/chats/new':
        created.add(options.data);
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
        url: 'https://$id.example.test',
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
      await regenerateMessage(container, asked.first.content, null);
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
