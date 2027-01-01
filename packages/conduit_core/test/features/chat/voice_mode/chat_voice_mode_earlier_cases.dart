part of 'chat_voice_mode_controller_test.dart';

/// Answers what a handover reads of the account.
final class _Harbor implements HttpClientAdapter {
  /// What an answer waits for.
  Completer<void>? gate;
  final asked = Completer<void>();
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (!asked.isCompleted) asked.complete();
    await gate?.future;
    return ResponseBody.fromString(
      '{"ui": {}}',
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// A call on the account's model in a temporary chat a Direct model answered,
/// after the person's yes: it takes the chat along once it listens.
final class _AgreedCall {
  static const chatId = 'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';
  static const _server = ServerConfig(
    id: 'harbor',
    name: 'Harbor',
    url: 'https://harbor.example.test',
  );

  _AgreedCall._();

  final input = _FakeVoiceInputService();
  final harbor = _Harbor();
  final bridge = _RealtimeBridge();
  final sent = <EarlierMessagesYes?>[];

  /// The models a realtime voice was looked for.
  final routed = <Model>[];
  late final ProviderContainer container;
  late final EarlierMessagesYes yes;

  static Future<_AgreedCall> prepared({
    bool realtime = false,
    Duration? deadline,
  }) async {
    final call = _AgreedCall._();
    final api = ApiService(
      serverConfig: _server,
      workerManager: WorkerManager(),
    );
    api.dio
      ..httpClientAdapter = call.harbor
      ..interceptors.clear();
    final container = call.container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        activeServerProvider.overrideWith((_) async => _server),
        serverConfigsProvider.overrideWith((_) async => const [_server]),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        voiceModeInputProvider.overrideWithValue(call.input),
        voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceSendProvider.overrideWithValue((
          ref,
          text, {
          toolIds,
          contextAttachments,
          isVoiceMode = false,
          voice,
          onAssistantPlaceholderCreated,
          agreed,
        }) async {
          call.sent.add(agreed);
        }),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
        if (deadline != null)
          chatVoiceModeServiceLifecycleTimeoutProvider.overrideWithValue(
            deadline,
          ),
        if (realtime) ...[
          realtimePcmAudioFactoryProvider.overrideWithValue(_RealtimeAudio.new),
          realtimeCallRouteResolverProvider.overrideWithValue((
            model, {
            newChat = false,
          }) async {
            call.routed.add(model);
            return (bridge: call.bridge, hermes: null, block: null);
          }),
        ],
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set(_server.id);
    ChatMessage said(String id, String role, String content) => ChatMessage(
      id: id,
      role: role,
      content: content,
      timestamp: DateTime.utc(2026),
      metadata: role == 'user'
          ? null
          : const {'transport': 'direct', 'parentId': 'q1'},
    );
    container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: chatId,
            title: 'Herons',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            messages: [
              said('q1', 'user', 'Any herons?'),
              said('a1', 'assistant', 'Two.'),
            ],
            metadata: const {'backend': 'direct'},
          ),
        );
    call.yes = EarlierMessagesYes(earlierMessagesNotSent(container)!);
    return call;
  }

  ChatVoiceModeController get controller =>
      container.read(chatVoiceModeControllerProvider.notifier);

  Future<ChatVoiceModeStartResult> start({
    Model? admitted,
    bool holdToTalk = false,
    bool oneAnswer = false,
  }) => controller.start(
    startNewConversation: false,
    holdToTalk: holdToTalk,
    admittedModel: admitted ?? _model,
    agreed: yes,
  );

  /// Whether it took the chat along; what was said in it is there either way.
  void checkTook(bool took) {
    final open = container.read(activeConversationProvider)!;
    check(open.id == chatId).equals(!took);
    check(open.messages.map((message) => message.content))
        .deepEquals(['Any herons?', 'Two.']);
    check(earlierMessagesNotSent(container) == null).equals(took);
  }

  void checkOver() {
    check(container.read(recorderOwnershipProvider).use).isNull();
    check(container.read(chatVoiceModeControllerProvider).isActive).isFalse();
  }
}

void _earlierMessagesCases() {
  test('a call that listens takes the temporary chat it was agreed to for, and '
      'its first words go with the yes', () async {
    final call = await _AgreedCall.prepared();
    check(await call.start()).equals(ChatVoiceModeStartResult.started);
    call.checkTook(true);
    await call.input.completeCurrent('And egrets?', close: false);
    await pumpEventQueue();
    check(call.sent).deepEquals([call.yes]);
  });

  test('a call held to talk takes the temporary chat along as it begins, and '
      'its first words go with the yes', () async {
    final call = await _AgreedCall.prepared();
    check(await call.start(holdToTalk: true))
        .equals(ChatVoiceModeStartResult.started);
    call.checkTook(true);
    check(call.input.beginCalls).equals(0);

    await call.controller.beginTalking();
    await call.input.completeCurrent('And egrets?', close: false);
    await call.controller.endTalking(HoldToTalkEnd.send);
    await pumpEventQueue();
    check(call.sent).deepEquals([call.yes]);
  });

  for (final (what, refuse) in <(String, void Function(_AgreedCall))>[
    (
      'does not get the microphone, which dictation has',
      (call) => call.container
          .read(recorderOwnershipProvider)
          .acquire(RecorderUse.dictation, Object()),
    ),
    (
      'may not use the microphone',
      (call) => call.input.permissionsGranted = false,
    ),
  ]) {
    test('a call that $what leaves the temporary chat it was agreed to '
        'for', () async {
      final call = await _AgreedCall.prepared();
      refuse(call);
      check(await call.start())
          .not((it) => it.equals(ChatVoiceModeStartResult.started));
      call.checkTook(false);
    });
  }

  test('a call hung up while the server has not answered yet leaves the '
      'temporary chat it was agreed to for', () async {
    final call = await _AgreedCall.prepared();
    final gate = call.harbor.gate = Completer<void>();
    final starting = call.start();
    await call.harbor.asked.future;
    await call.controller.stop();
    check(await starting).equals(ChatVoiceModeStartResult.cancelled);
    gate.complete();
    await pumpEventQueue();
    call
      ..checkOver()
      ..checkTook(false);
  });

  test(
    'a call whose time to start is up starts no more once the server answers, '
    'and leaves the temporary chat it was agreed to for',
    () {
      fakeAsync((time) {
        late final _AgreedCall call;
        // Well before the server is given up on.
        const deadline = Duration(seconds: 2);
        unawaited(
          _AgreedCall.prepared(deadline: deadline).then((it) => call = it),
        );
        time.elapse(Duration.zero);
        final gate = call.harbor.gate = Completer<void>();
        ChatVoiceModeStartResult? result;
        unawaited(call.start().then((it) => result = it));
        time.elapse(const Duration(seconds: 1));
        check(call.harbor.asked.isCompleted).isTrue();
        check(result).isNull();
        time.elapse(deadline);
        check(result).equals(ChatVoiceModeStartResult.failed);
        gate.complete();
        time.elapse(const Duration(seconds: 1));
        call
          ..checkOver()
          ..checkTook(false);
      });
    },
  );

  test('a call goes by the model it was agreed to on, though another is picked '
      'by the time it starts', () async {
    final call = await _AgreedCall.prepared(realtime: true);
    final other = Model(id: 'harbor-later', name: 'Later');
    check(await call.start(admitted: other))
        .equals(ChatVoiceModeStartResult.started);
    check(call.routed).deepEquals([_model]);
    await call.controller.stop();
  });

  test('a first reply cut off by hanging up is saved with the yes of its '
      'call', () async {
    final call = await _AgreedCall.prepared(realtime: true);
    check(await call.start()).equals(ChatVoiceModeStartResult.started);
    [
      {
        'type': 'conversation.item.input_audio_transcription.completed',
        'item_id': 'item-1',
        'transcript': 'And egrets?',
      },
      {
        'type': 'response.created',
        'response': {
          'id': 'resp-1',
          'metadata': {'input_item_id': 'item-1'},
        },
      },
      {
        'type': 'response.output_audio.delta',
        'response_id': 'resp-1',
        'item_id': 'speech-1',
        'content_index': 0,
        'delta': base64.encode(List.filled(4800, 0)),
      },
      {
        'type': 'response.output_audio_transcript.done',
        'response_id': 'resp-1',
        'item_id': 'speech-1',
        'content_index': 0,
        'transcript': 'There are',
      },
    ].forEach(call.bridge.inbox.add);
    await pumpEventQueue();
    check(call.sent).isEmpty();
    await call.controller.stop();
    await pumpEventQueue();
    check(call.sent).deepEquals([call.yes]);
  });
}
