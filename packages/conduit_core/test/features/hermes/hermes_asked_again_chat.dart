part of 'hermes_asked_again_test.dart';

/// Hermes's gateway as it is while a turn runs: it takes no cut then, and one that is
/// stopped runs until [unwinds], which stores what was said of it.
class _Hermes {
  _Hermes({required bool authority})
    : gateway = EditGateway(authority: authority),
      stored = StoredTranscript([
        {'id': 11, 'role': 'user', 'content': 'Snacks?'},
        {'id': 12, 'role': 'assistant', 'content': 'Rolls.'},
        {'id': 13, 'role': 'user', 'content': 'Drinks?'},
        {'id': 14, 'role': 'assistant', 'content': 'Lemonade.'},
      ]) {
    gateway.handler = _answer;
  }

  final EditGateway gateway;
  final StoredTranscript stored;
  bool running = false;
  bool refusesCuts = false;

  /// Refuses a prompt, after its cut where that is an edit of its own.
  bool refusesPrompts = false;

  /// The request that its socket is cut at, before it is heard.
  String? leavesAt;
  bool historyStays = true;
  void Function()? asItLeaves;

  /// The messages in its queue. One that comes while nothing runs is asked at once.
  final waiting = <String>[];
  String _said = '';
  int _turns = 0;
  int _row = 14;

  Object? _answer(String method, Map<String, dynamic> params) {
    void cut(Object? row) {
      if (row == null) return;
      if (running || refusesCuts) {
        throw const GatewayRefusal(4009, 'session_busy', {
          'reason': 'session_busy',
        });
      }
      stored.transcript = [
        for (final it in stored.transcript)
          if ((it['id']! as int) < (row as int)) it,
      ];
    }

    if (leavesAt case final at? when at == method || at == params['operation']) {
      gateway.leave(history: historyStays);
      asItLeaves?.call();
      return null;
    }
    switch (method) {
      case 'session.resume':
        return {
          'session_id': 'rt-1',
          'stored_session_id': 'stored-1',
          'running': running,
          if (gateway.authority) ...{
            'revision': 5,
            'execution_generation': 2,
            'subscription_id': 'sub-1',
            'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
          },
        };
      case 'session.mutate':
        cut((params['payload'] as Map)['target_message_id']);
        return null;
      case 'prompt.submit':
        if (refusesPrompts) throw const GatewayRefusal(4001, 'refused');
        cut(params['truncate_before_row_id']);
        if (params['queued'] == true && running) {
          waiting.add('${params['text']}');
          return {'status': 'queued', 'admission_id': 'adm-waits'};
        }
        _asks(params['text']);
        return gateway.authority
            ? {'admission_id': 'adm-$_turns'}
            : {'status': 'streaming'};
    }
    return null;
  }

  void _asks(Object? text) {
    running = true;
    _said = '';
    _turns++;
    stored.transcript = [
      ...stored.transcript,
      {'id': ++_row, 'role': 'user', 'content': text},
    ];
  }

  void _tell(String type, Map<String, Object?> payload) => gateway.incoming.add(
    jsonEncode({
      'jsonrpc': '2.0',
      'method': 'event',
      'params': {
        'type': type,
        'session_id': 'rt-1',
        'payload': payload,
        if (gateway.authority) 'admission_id': 'adm-$_turns',
      },
    }),
  );

  void says(String words) {
    if (_said.isEmpty) _tell('message.start', {});
    _said += words;
    _tell('message.delta', {'text': words});
  }

  /// Its turn fails: what was said of it is not stored.
  void breaksOff() {
    running = false;
    _tell('error', {'message': 'Synthetic failure'});
    _tell('session.info', {'running': false});
  }

  void unwinds() => ends(status: 'interrupted');

  /// With [receipt], Hermes names the rows the turn has.
  void ends({String? status, bool receipt = false}) {
    stored.transcript = [
      ...stored.transcript,
      {'id': ++_row, 'role': 'assistant', 'content': _said},
    ];
    running = false;
    _tell('message.complete', {
      'text': _said,
      'status': ?status,
      if (receipt)
        'persisted_turn': {
          'row_ids': [_row - 1, _row],
          'complete': true,
          'user_row_id': _row - 1,
          'final_assistant_row_id': _row,
        },
    });
    _tell('session.info', {'running': false});
    if (waiting.isNotEmpty) _asks(waiting.removeAt(0));
  }

  bool get wasStopped =>
      gateway.methods.any((it) => it == 'session.interrupt' || it == 'prompt.cancel');

  Iterable<Object?> get rows => stored.transcript.map((row) => row['content']);
}

/// Hermes's API server, which makes a session for an edit.
class _ApiServer extends HermesApiService {
  _ApiServer()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
      );

  /// What it was asked, and what was stopped.
  final log = <String>[];
  var turn = StreamController<HermesRunEvent>();
  var _sessions = 0;
  bool refuses = false;

  Never _refuse() => throw DioException.badResponse(
    statusCode: 400,
    requestOptions: RequestOptions(),
    response: Response(requestOptions: RequestOptions(), statusCode: 400),
  );

  /// What each session has: only the turns that were sent to it.
  final stored = <String, List<Map<String, dynamic>>>{
    'stored-1': [
      {'id': 11, 'role': 'user', 'content': 'Snacks?'},
      {'id': 12, 'role': 'assistant', 'content': 'Rolls.'},
      {'id': 13, 'role': 'user', 'content': 'Drinks?'},
      {'id': 14, 'role': 'assistant', 'content': 'Lemonade.'},
    ],
  };

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async {
    await holdRead?.future;
    return stored[id] ?? const [];
  }

  /// Whether its responses say which session they made.
  bool namesSession = true;

  /// When set, the next response begins once it completes.
  Completer<void>? holdResponse;

  /// When set, a session is read once it completes.
  Completer<void>? holdRead;

  @override
  Future<HermesResponseStream> streamResponseWithReasoning(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async {
    if (refuses) _refuse();
    if (holdResponse case final held?) {
      holdResponse = null;
      await held.future;
      return HermesResponseStream(
        sessionId: 'made-late',
        events: const Stream.empty(),
      );
    }
    turn = StreamController<HermesRunEvent>();
    final session = 'made-${++_sessions}';
    return HermesResponseStream(
      sessionId: namesSession ? session : null,
      events: turn.stream,
    );
  }

  /// Ends the turn that made the newest session, which has [words] of it then.
  Future<void> answers(String asked, String words) async {
    stored['made-$_sessions'] = [
      {'id': 11, 'role': 'user', 'content': asked},
      {'id': 12, 'role': 'assistant', 'content': words},
    ];
    turn
      ..add(HermesTokenDelta(words))
      ..add(const HermesRunDone())
      ..close().ignore();
    await pumpEventQueue();
  }

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'made-${++_sessions}';

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    if (refuses) _refuse();
    log.add('$input in $sessionId');
    turn = StreamController<HermesRunEvent>();
    return 'run-$_sessions';
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => turn.stream;

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) async =>
      log.add('$id deleted');

  @override
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async =>
      log.add('$runId stopped');
}

class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

class _Config extends HermesConfigController {
  @override
  HermesConfig build() => HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
    desktopAuthKind: HermesDesktopAuthKind.legacyToken,
    desktopCredentials: HermesDesktopCredentials(legacyToken: 'session-token'),
  );
}

final _model = hermesDesktopModel(
  modelId: 'tides',
  name: 'Tides',
  provider: 'synthetic-provider',
);

class _Models extends Models {
  @override
  Future<List<Model>> build() async => [_model, hermesSyntheticModel()];
}

class _Selected extends SelectedModel {
  @override
  Model build() => _model;
}

class _ApiConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    apiKey: 'key',
  );

  @override
  Future<String> ensureSessionKey() async => 'memory';

  @override
  String documentTrustPrincipalId() => 'principal';
}

class _SelectedAgent extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

/// What is read aloud, where somebody has finished answers read.
class _Speech extends TextToSpeechController {
  final asked = <String>[];

  @override
  TextToSpeechState build() => const TextToSpeechState();

  @override
  Future<void> readShown({
    required String messageId,
    required AnswerOwner owner,
    required String text,
  }) async => asked.add(text);
}

class _ReadsFinished extends ReadFinishedAnswers {
  @override
  bool build() => true;
}

class _Open extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

class _Connection extends Notifier<HermesBackendService?> {
  _Connection(this._first);

  final HermesBackendService _first;

  @override
  HermesBackendService? build() => _first;

  /// As the app does, which closes the one before.
  void use(HermesBackendService other) {
    final before = state;
    state = other;
    before?.close();
  }
}

/// The app's phase, and how many listen to it.
class _Front extends FakeAppLifecycle {
  int listeners = 0;

  @override
  Stream<AppLifecyclePhase> get changes => Stream.multi((listener) {
    listeners++;
    final phases = super.changes.listen(listener.addSync);
    listener.onCancel = () {
      listeners--;
      return phases.cancel();
    };
  }, isBroadcast: true);
}

/// A Hermes chat of two questions with their answers.
class _Chat {
  _Chat({required bool authority, this.api})
    : hermes = _Hermes(authority: authority);

  final _Hermes hermes;

  /// In place of the gateway.
  final _ApiServer? api;

  /// The Hermes it is connected to.
  late final connection = NotifierProvider<_Connection, HermesBackendService?>(
    () => _Connection(
      api ?? desktopGatewayService(hermes.gateway, hermes.stored),
    ),
  );
  final front = _Front();
  late final app = ProviderContainer(
    overrides: [
      appLifecycleProvider.overrideWithValue(front),
      openWebUiDatabaseAccessProvider.overrideWith(_Open.new),
      appDatabaseProvider.overrideWith((ref) {
        final database = AppDatabase(NativeDatabase.memory());
        ref.onDispose(() => unawaited(database.close()));
        return database;
      }),
      directLocalDatabaseProvider.overrideWith((ref) {
        final database = AppDatabase(NativeDatabase.memory());
        ref.onDispose(() => unawaited(database.close()));
        return database;
      }),
      hermesDraftOwnerProvider.overrideWithValue('pier'),
      textToSpeechControllerProvider.overrideWith(_Speech.new),
      readFinishedAnswersProvider.overrideWith(_ReadsFinished.new),
      voiceSamplesAllowedProvider.overrideWithValue(true),
      apiServiceProvider.overrideWithValue(null),
      socketServiceProvider.overrideWithValue(null),
      reviewerModeProvider.overrideWithValue(false),
      hermesConfigProvider.overrideWith(
        api == null ? _Config.new : _ApiConfig.new,
      ),
      hermesApiServiceProvider.overrideWith((ref) => ref.watch(connection)),
      if (api != null)
        hermesCapabilitiesProvider.overrideWith(
          (_) async => const HermesCapabilities(inputImages: true),
        ),
      modelsProvider.overrideWith(_Models.new),
      selectedModelProvider.overrideWith(
        api == null ? _Selected.new : _SelectedAgent.new,
      ),
      activeConversationProvider.overrideWith(_Active.new),
    ],
  );

  int taken = 0;

  /// With [responses], its last answer came by the API server's Responses.
  static Future<_Chat> opened({
    bool authority = false,
    _ApiServer? api,
    bool responses = false,
  }) async {
    final chat = _Chat(authority: authority, api: api);
    addTearDown(chat.app.dispose);
    chat.app.read(hermesConfigProvider);
    await chat.app.read(modelsProvider.future);
    chat.app.listen(chatMessagesProvider, (_, _) {});
    chat.app
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_stored-1',
              title: 'Synthetic picnic',
              createdAt: DateTime(2026, 11, 7),
              updatedAt: DateTime(2026, 11, 7),
              metadata: const {
                'backend': 'hermes',
                'hermesSessionId': 'stored-1',
              },
              messages: [
                for (final (id, words) in [
                  ('u1', 'Snacks?'),
                  ('a1', 'Rolls.'),
                  ('u2', 'Drinks?'),
                  ('a2', 'Lemonade.'),
                ])
                  ChatMessage(
                    id: id,
                    role: id.startsWith('u') ? 'user' : 'assistant',
                    content: words,
                    timestamp: DateTime(2026, 11, 7),
                  ),
              ],
            ),
          ),
        );
    await pumpEventQueue();
    if (responses) {
      chat.app
          .read(chatMessagesProvider.notifier)
          .updateMessageById(
            'a2',
            (it) => it.copyWith(
              metadata: const {'hermesTransportMode': kHermesResponsesMode},
            ),
          );
    }
    return chat;
  }

  /// "Drinks?" edited to "Cake?", whose answer is being written.
  static Future<_Chat> answering({
    bool authority = false,
    _ApiServer? api,
  }) async {
    final chat = await opened(authority: authority, api: api);
    chat.edit('Cake?').ignore();
    await pumpEventQueue();
    api == null
        ? chat.hermes.says('Half a cake')
        : api.turn.add(const HermesTokenDelta('Half a cake'));
    await pumpEventQueue();
    chat.taken = 0;
    return chat;
  }

  /// "Drinks?" had a picture, which goes to the API server by its Responses alone.
  void asksWithPicture() => app
      .read(chatMessagesProvider.notifier)
      .updateMessageById(
        'u2',
        (it) => it.copyWith(
          files: const [
            {
              'type': 'image',
              'name': 'tide.png',
              'url': 'data:image/png;base64,AQID',
            },
          ],
        ),
      );

  String get session =>
      app.read(activeConversationProvider)!.metadata['hermesSessionId']! as String;

  /// What [session] of the API server shows as it is opened here.
  Future<List<Object?>> inSession(String session) async {
    final (:connectionIdentity, endpointIdentity: _) =
        hermesSessionConnectionIdentity(api!, 'principal');
    final rows = await withHermesCopiedHistory(
      hermesCopiedHistoryFor(app, api!, connectionIdentity),
      connectionIdentity,
      session,
      await api!.getSessionMessages(session),
    );
    return [for (final row in rows) row['content']];
  }

  /// [words] sent in this app, and answered.
  Future<void> asks(String words, {required bool receipt}) async {
    final sent = sendMessageWithContainer(app, words, null);
    await pumpEventQueue();
    hermes
      ..says('Happy to help.')
      ..ends(receipt: receipt);
    await sent;
    await pumpEventQueue();
  }

  Future<bool> edit(String words) => resendEditedUserMessage(
    app,
    messageId: 'u2',
    newText: words,
    onTaken: () => taken++,
  );

  Future<void> regenerate() => regenerateHistoricalMessageById(app, 'a2');

  /// Sends [words] behind the answer that is being written.
  Future<bool> sendsNext(String words) => app
      .read(hermesBusyTurnControllerProvider)
      .submit(
        action: HermesBusyTurnAction.sendNext,
        text: words,
        localStreaming: app.read(isChatStreamingProvider),
      );

  List<ChatMessage> get messages => app.read(chatMessagesProvider);

  /// What the chat shows, an answer on its way with `…`, a failed one with `!`.
  List<String> page() => [
    for (final message in app.read(chatMessagesProvider))
      '${message.content}${message.isStreaming ? '…' : ''}'
          '${message.error == null ? '' : '!'}',
  ];
}
