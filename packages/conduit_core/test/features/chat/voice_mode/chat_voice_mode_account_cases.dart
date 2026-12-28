part of 'chat_voice_mode_controller_test.dart';

const _heron = User(
  id: 'heron',
  username: 'heron',
  email: 'heron@example.test',
  role: 'user',
);

final class _Session extends AuthStateManager {
  _Session(this.token);

  final String token;

  @override
  Future<AuthState> build() async =>
      AuthState(status: AuthStatus.authenticated, token: token, user: _heron);

  void publish(AuthState value) => state = AsyncData(value);
}

final class _OwnerMarkers implements OpenWebUiAccountOwnerMarkerStore {
  final markers = {
    'marsh': openWebUiAccountOwnerMarker(
      token: 'token-heron',
      userId: _heron.id,
    )!,
  };

  @override
  OpenWebUiAccountOwnerMarker? read(String serverId) => markers[serverId];

  @override
  Future<void> remove(String serverId) async => markers.remove(serverId);

  @override
  Future<void> write(
    String serverId,
    OpenWebUiAccountOwnerMarker marker,
  ) async => markers[serverId] = marker;
}

final class _Primary extends Notifier<PrimaryAccountRef> {
  _Primary(this.kind);

  final PrimaryAccountKind kind;

  @override
  PrimaryAccountRef build() => PrimaryAccountRef(kind, 'marsh');

  void set(PrimaryAccountRef next) => state = next;
}

final class _History extends DirectHistoryPolicyController {
  _History(this.policy);

  final DirectHistoryPolicy policy;

  @override
  DirectHistoryPolicy build() => policy;

  void set(DirectHistoryPolicy next) => state = next;
}

/// A Direct model of the device's own connections, or of the account's, which
/// Open WebUI relays.
Model _directModel(DirectModelSource source) => DirectModelRegistry()
    .replaceProfileModels(
      _directProfile,
      [DirectRemoteModel(id: 'reed')],
      source: source,
      openWebUiUrlIndex: source == DirectModelSource.openWebUi ? 0 : null,
    )
    .single;

final class _LibreChat extends LibreChatSessionController {
  static const _account = LibreChatAccount(
    id: 'marsh',
    server: LibreChatServer(baseUrl: 'https://marsh.invalid'),
    userId: 'heron',
  );

  @override
  Future<LibreChatSessionState> build() async => const LibreChatNoAccount();

  void end() => state = const AsyncData(LibreChatNeedsSignIn(_account));
}

/// Keeps what the app tells the person.
final class _Person extends NullUiRequestPort {
  final told = <String>[];

  @override
  void notify(UiNoticeLevel level, String message) => told.add(message);
}

enum _CallKind { ordinary, realtime, gptLive }

/// A call under a signed-in Open WebUI account (or, with [kind], a LibreChat
/// one), whose storage barrier is the app's own.
final class _AccountCall {
  _AccountCall(
    this.call, {
    PrimaryAccountKind kind = PrimaryAccountKind.openWebUi,
    this.directHistory = DirectHistoryPolicy.localOnly,
    this.certifies = true,
    this.token = 'token-heron',
    this.chats,
    this.store,
    this.sends,
    this.plainDrafts = false,
  }) : primary = NotifierProvider(() => _Primary(kind)) {
    addTearDown(container.dispose);
    addTearDown(callKit.dispose);
  }

  final _CallKind call;
  final DirectHistoryPolicy directHistory;

  /// Whether the account's database opens.
  final bool certifies;
  final String token;
  final ChatDatabaseRepository? chats;

  /// The account's database, which closes with its session.
  final AppDatabase? store;

  /// How a message goes out; at once without it.
  final Future<void> Function()? sends;

  /// The message each send shows, once it does.
  ChatSendPlaceholderHandle Function(dynamic ref)? shows;
  final bool plainDrafts;
  final person = _Person();
  final NotifierProvider<_Primary, PrimaryAccountRef> primary;
  final callKit = _AvailableCallKitService();
  final background = _FakeChatVoiceBackgroundCoordinator();
  final input = _FakeVoiceInputService();
  final audio = _RealtimeAudio();
  final bridge = _RealtimeBridge();
  final voice = _VoiceMedia();
  final sent = <String>[];

  late final container = ProviderContainer(
    overrides: [
      appSettingsProvider.overrideWithValue(const AppSettings()),
      reviewerModeProvider.overrideWithValue(false),
      activeServerProvider.overrideWith(
        (ref) async => const ServerConfig(
          id: 'marsh',
          name: 'Marsh',
          url: 'https://marsh.invalid',
        ),
      ),
      apiServiceProvider.overrideWithValue(null),
      libreChatSessionProvider.overrideWith(_LibreChat.new),
      appDatabaseProvider.overrideWith((ref) {
        final store = this.store;
        if (store == null ||
            ref.watch(authStateManagerProvider).value?.token != token) {
          return null;
        }
        ref.onDispose(store.close);
        return store;
      }),
      uiRequestPortProvider.overrideWithValue(person),
      if (plainDrafts) draftsArePlainTextProvider.overrideWithValue(true),
      if (chats case final chats?)
        chatDatabaseRepositoryProvider.overrideWithValue(chats),
      socketServiceProvider.overrideWithValue(null),
      selectedModelProvider.overrideWith(_NullSelectedModel.new),
      authStateManagerProvider.overrideWith(() => _Session(token)),
      directHistoryPolicyProvider.overrideWith(() => _History(directHistory)),
      primaryAccountKindProvider.overrideWith((ref) => ref.watch(primary).kind),
      primaryAccountProvider.overrideWith((ref) => ref.watch(primary)),
      openWebUiAccountOwnerMarkerStoreProvider.overrideWithValue(
        _OwnerMarkers(),
      ),
      openWebUiAccountCacheClearProvider.overrideWithValue(() async {}),
      openWebUiCertifiedUserPersistProvider.overrideWithValue((_) async {}),
      openWebUiAccountUserBindProvider.overrideWithValue((_, _) async {}),
      openWebUiAccountPrivateDataClearProvider.overrideWithValue((_) async {}),
      openWebUiPostCertificationSyncKickoffProvider.overrideWithValue(() {}),
      openWebUiDatabasePurgeProvider.overrideWithValue((_) async {}),
      voiceModeInputProvider.overrideWithValue(input),
      voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
      voiceCallKitProvider.overrideWithValue(callKit),
      chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(background),
      messagesOnTheirWayProvider.overrideWithValue(
        MessagesOnTheirWay(pause: (_) => Completer<void>().future),
      ),
      voiceAudioSessionProvider.overrideWithValue(
        _FakeChatVoiceAudioSessionCoordinator(),
      ),
      realtimePcmAudioFactoryProvider.overrideWithValue(() => audio),
      realtimeWebRtcMediaFactoryProvider.overrideWithValue(() => voice),
      hermesConfigProvider.overrideWithBuild((_, _) => _voiceGatewayConfig),
      realtimeCallRouteResolverProvider.overrideWithValue(
        (_, {newChat = false}) async => switch (call) {
          _CallKind.ordinary => (
            bridge: null,
            hermes: null,
            block: RealtimeCallBlock.standardChosen,
          ),
          _CallKind.realtime => (bridge: bridge, hermes: null, block: null),
          _CallKind.gptLive => (
            bridge: null,
            hermes: _voiceGateway(),
            block: null,
          ),
        },
      ),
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
        sent.add(text);
        if (shows?.call(ref) case final shown?) {
          onAssistantPlaceholderCreated?.call(shown);
        }
        await sends?.call();
      }),
    ],
  );

  ChatVoiceModeController get controller =>
      container.read(chatVoiceModeControllerProvider.notifier);
  ChatVoiceModePhase get phase =>
      container.read(chatVoiceModeControllerProvider).phase;
  bool get listens => switch (call) {
    _CallKind.ordinary => input.isListening,
    _CallKind.realtime => audio.open && !audio.stopped,
    _CallKind.gptLive => !voice.released,
  };
  _LibreChat get libreChat =>
      container.read(libreChatSessionProvider.notifier) as _LibreChat;
  OpenWebUiAccountStorageIsolation get isolation =>
      container.read(openWebUiAccountStorageIsolationProvider.notifier);

  Future<ChatVoiceModeStartResult> begin({
    Conversation? chat,
    Model model = _model,
    ChatAccounts? accounts,
  }) async {
    if (certifies) {
      container.listen(openWebUiAccountStorageIsolationProvider, (_, _) {});
    }
    await container.read(activeServerProvider.future);
    await container.read(authStateManagerProvider.future);
    await pumpEventQueue();
    if (chat != null) {
      container.read(activeConversationProvider.notifier).set(chat);
    }
    return controller.start(
      startNewConversation: false,
      admittedModel: model,
      accounts: accounts,
    );
  }

  Future<void> start({Conversation? chat, Model model = _model}) async {
    check(await begin(chat: chat, model: model))
        .equals(ChatVoiceModeStartResult.started);
    check(listens).isTrue();
  }

  void publish(AuthState state) =>
      (container.read(authStateManagerProvider.notifier) as _Session).publish(
        state,
      );

  Future<void> checkEnded() async {
    await pumpEventQueue();
    check(listens).isFalse();
    // Its server confirms the end, which the rest of a GPT-Live call waits for.
    voice.inbox.add('{"type":"session.closed"}');
    await pumpEventQueue();
    check(phase).equals(ChatVoiceModePhase.ended);
    check(callKit.endedCallIds).isNotEmpty();
  }

  Future<void> checkGoesOn() async {
    await pumpEventQueue();
    check(phase).equals(ChatVoiceModePhase.listening);
    check(listens).isTrue();
    unawaited(controller.stop());
    await checkEnded();
  }
}

Conversation _chatIn(ChatStorageKind storage, [String id = 'reeds']) =>
    withChatStorageProvenance(
      Conversation(
        id: id,
        title: 'Reeds',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
        messages: const [],
      ),
      storage,
    );

/// Says who each reply was begun for.
final class _SpeakerTts extends _FakeTextToSpeechService {
  final speakers = <String?>[];
  final fed = Completer<void>();

  @override
  Future<void> startStreamingTts({bool again = false, Object? speaker}) {
    final Enum? source = (speaker as dynamic)?.source;
    speakers.add(source?.name);
    return super.startStreamingTts(again: again, speaker: speaker);
  }

  @override
  Future<void> feedStreamingText(String accumulatedText) {
    if (!fed.isCompleted) fed.complete();
    return super.feedStreamingText(accumulatedText);
  }

  @override
  Future<void> finishStreamingTts({String? finalText}) {
    if (!fed.isCompleted) fed.complete();
    return super.finishStreamingTts(finalText: finalText);
  }
}

void _accountCases() {
  _earlierMessagesCases();
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  final ways = <String, FutureOr<void> Function(_AccountCall call)>{
    'signing out': (call) =>
        call.publish(const AuthState(status: AuthStatus.unauthenticated)),
    'a session the server ends': (call) =>
        call.publish(const AuthState(status: AuthStatus.tokenExpired)),
    // As AuthStateManager does both: tokenless first, then the barrier.
    'a switch to another account': (call) {
      call.publish(const AuthState(status: AuthStatus.loading));
      call.isolation.beginAccountSwitch();
    },
    'removing the account': (call) {
      call.publish(const AuthState(status: AuthStatus.loading));
      call.isolation.beginAccountSwitch();
      return call.isolation.purgeAccount('marsh');
    },
  };
  for (final kind in _CallKind.values) {
    for (final MapEntry(key: way, value: leave) in ways.entries) {
      for (final chat in [null, _chatIn(ChatStorageKind.openWebUi)]) {
        test('$way ends a call (${kind.name}) in '
            '${chat == null ? 'a chat not begun' : 'its chat'}', () async {
          final call = _AccountCall(kind);
          await call.start(chat: chat);
          await leave(call);
          await call.checkEnded();
        });
      }
    }

    test('a call (${kind.name}) in a chat kept on the device goes on when the '
        'account goes', () async {
      final call = _AccountCall(kind);
      await call.start(chat: _chatIn(ChatStorageKind.directLocal));
      call.publish(const AuthState(status: AuthStatus.unauthenticated));
      await call.checkGoesOn();
    });
  }

  test('words of an ordinary call are on their way while the call still gets '
      'ready to send them', () async {
    final call = _AccountCall(_CallKind.ordinary);
    await call.start(chat: _chatIn(ChatStorageKind.openWebUi));
    final onTheirWay = call.container.read(messagesOnTheirWayProvider);
    check(onTheirWay.sent).isNull();
    final ready = call.background.keepingAlive = Completer<void>();
    await call.input.completeCurrent('How deep is the pond?');
    await pumpEventQueue();
    check(call.sent).isEmpty();
    check(onTheirWay.sent).isNotNull();
    ready.complete();
    await pumpEventQueue();
    check(call.sent).deepEquals(['How deep is the pond?']);
    check(onTheirWay.sent).isNull();
    await call.controller.stop();
  });

  test(
    'a call with a Hermes agent goes on before its chat has begun',
    () async {
      final call = _AccountCall(_CallKind.ordinary);
      await call.start(model: hermesSyntheticModel());
      call.publish(const AuthState(status: AuthStatus.unauthenticated));
      await call.checkGoesOn();
    },
  );

  for (final (what, source, history, ends) in [
    (
      'a device model whose chats stay on the device goes on',
      DirectModelSource.device,
      DirectHistoryPolicy.localOnly,
      false,
    ),
    (
      'a device model whose chats sync with the account ends',
      DirectModelSource.device,
      DirectHistoryPolicy.syncWithOpenWebUI,
      true,
    ),
    (
      'a model of the account\'s own connections ends',
      DirectModelSource.openWebUi,
      DirectHistoryPolicy.localOnly,
      true,
    ),
  ]) {
    test('before its chat has begun, a call with $what', () async {
      final call = _AccountCall(_CallKind.ordinary, directHistory: history);
      await call.start(model: _directModel(source));
      call.publish(const AuthState(status: AuthStatus.unauthenticated));
      await (ends ? call.checkEnded() : call.checkGoesOn());
    });
  }

  test('a session that ends before the account\'s database opened ends the '
      'call', () async {
    final call = _AccountCall(_CallKind.ordinary, certifies: false);
    await call.start();
    call.publish(const AuthState(status: AuthStatus.tokenExpired));
    await call.checkEnded();
  });

  test('a call asked for under one account does not open the microphone under '
      'the next', () async {
    for (final kind in _CallKind.values) {
      final call = _AccountCall(kind);
      final result = await call.begin(
        accounts: {ChatOwner.openWebUi: 'token-bittern'},
      );
      check(result).equals(ChatVoiceModeStartResult.cancelled);
      check(call.input.beginCalls).equals(0);
      check(call.audio.started).isFalse();
      check(call.voice.sent).isEmpty();
    }
  });

  test('a chat only looked at is not the call\'s: one begun in no chat goes on '
      'in a chat kept on the device', () async {
    final call = _AccountCall(_CallKind.ordinary);
    await call.start(model: hermesSyntheticModel());
    final chats = call.container.read(activeConversationProvider.notifier);
    chats
      ..set(_chatIn(ChatStorageKind.openWebUi))
      ..set(_chatIn(ChatStorageKind.directLocal, 'rushes'));
    call.publish(const AuthState(status: AuthStatus.unauthenticated));
    await call.checkGoesOn();
  });

  test('a call whose words went to the account stays the account\'s, though a '
      'device\'s model and chat are open now', () async {
    final call = _AccountCall(_CallKind.ordinary);
    await call.start();
    await call.input.completeCurrent('How deep is the pond?');
    await pumpEventQueue();
    check(call.sent).isNotEmpty();
    call.container.read(activeConversationProvider.notifier)
      ..set(_chatIn(ChatStorageKind.openWebUi))
      ..set(_chatIn(ChatStorageKind.directLocal, 'rushes'));
    call.container
        .read(selectedModelProvider.notifier)
        .set(hermesSyntheticModel());
    call.publish(const AuthState(status: AuthStatus.unauthenticated));
    await call.checkEnded();
  });

  test('a call that goes on while LibreChat takes over ends with the LibreChat '
      'session of the chat it is in then', () async {
    final call = _AccountCall(_CallKind.ordinary);
    await call.start(chat: _chatIn(ChatStorageKind.directLocal));
    call.container
        .read(call.primary.notifier)
        .set(const PrimaryAccountRef(PrimaryAccountKind.libreChat, 'marsh'));
    await pumpEventQueue();
    call.container
        .read(activeConversationProvider.notifier)
        .set(_chatIn(ChatStorageKind.libreChat, 'rushes'));
    check(call.listens).isTrue();
    call.libreChat.end();
    await call.checkEnded();
  });

  test('a reply is spoken by the service of the model that writes it, though '
      'another was chosen as the words went out', () async {
    final hermes = hermesDesktopModel(
      modelId: 'gull',
      name: 'Gull',
      provider: 'synthetic',
    );
    final gateway = HermesDesktopApiService(
      config: const HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
      ),
    );
    addTearDown(gateway.close);
    final input = _FakeVoiceInputService();
    final tts = _SpeakerTts();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        reviewerModeProvider.overrideWithValue(true),
        apiServiceProvider.overrideWithValue(
          ApiService(
            serverConfig: _AgreedCall._server,
            workerManager: WorkerManager(),
          ),
        ),
        hermesApiServiceProvider.overrideWithValue(gateway),
        modelsProvider.overrideWith(() => _FixedModels([_model, hermes])),
        selectedModelProvider.overrideWithValue(_model),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(tts),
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
          final ChatMessagesNotifier page = ref.read(
            chatMessagesProvider.notifier,
          );
          page.addMessage(
            ChatMessage(
              id: 'reply',
              role: 'assistant',
              content: 'Two gulls.',
              timestamp: DateTime(2026),
              model: hermes.id,
            ),
          );
        }),
        voiceCallKitProvider.overrideWithValue(_UnavailableCallKitService()),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(modelsProvider.future);
    final call = container.read(chatVoiceModeControllerProvider.notifier);
    await call.start(startNewConversation: false);
    await input.completeCurrent('What flies there?', close: false);
    await tts.fed.future;
    check(tts.speakers).deepEquals(['openWebUi', 'hermes']);
    await call.stop();
  });

  test('a renewed token leaves the call on', () async {
    final call = _AccountCall(
      _CallKind.ordinary,
      certifies: false,
      token: sessionToken(user: 'heron', session: 's1'),
    );
    await call.start(chat: _chatIn(ChatStorageKind.openWebUi));
    call.publish(
      AuthState(
        status: AuthStatus.authenticated,
        token: sessionToken(user: 'heron', session: 's1', exp: 4102448400),
        user: _heron,
      ),
    );
    await call.checkGoesOn();
  });

  // Riverpod pauses what a provider listens to while nobody watches it.
  test('a call whose page is not on screen follows its account too', () async {
    final call = _AccountCall(
      _CallKind.ordinary,
      kind: PrimaryAccountKind.libreChat,
    );
    final page = call.container.listen(
      chatVoiceModeControllerProvider,
      (_, _) {},
    );
    await call.start(chat: _chatIn(ChatStorageKind.libreChat));
    page.pause();
    await pumpEventQueue();
    call.container
        .read(call.primary.notifier)
        .set(const PrimaryAccountRef(PrimaryAccountKind.libreChat, 'fen'));
    await pumpEventQueue();
    check(call.listens).isFalse();
    page.resume();
    await call.checkEnded();
  });

  test('a call goes on while the server is only out of reach', () async {
    final call = _AccountCall(_CallKind.ordinary);
    await call.start(chat: _chatIn(ChatStorageKind.openWebUi));
    call.publish(
      const AuthState(
        status: AuthStatus.error,
        token: 'token-heron',
        user: _heron,
      ),
    );
    await call.checkGoesOn();
  });

  test('a call started in an account\'s chat ends with the account, though a '
      'chat kept on the device is open now, and the other way round', () async {
    for (final (from, to) in [
      (ChatStorageKind.openWebUi, ChatStorageKind.directLocal),
      (ChatStorageKind.directLocal, ChatStorageKind.openWebUi),
    ]) {
      final call = _AccountCall(_CallKind.ordinary);
      await call.start(chat: _chatIn(from));
      call.container
          .read(activeConversationProvider.notifier)
          .set(_chatIn(to, 'rushes'));
      call.publish(const AuthState(status: AuthStatus.unauthenticated));
      await call.checkEnded();
    }
  });

  for (final chat in [null, _chatIn(ChatStorageKind.libreChat)]) {
    final where = chat == null ? 'a chat not begun' : 'its chat';
    test('a LibreChat account that goes ends a call in $where', () async {
      final call = _AccountCall(
        _CallKind.ordinary,
        kind: PrimaryAccountKind.libreChat,
      );
      await call.start(chat: chat);
      call.container
          .read(call.primary.notifier)
          .set(const PrimaryAccountRef(PrimaryAccountKind.libreChat, 'fen'));
      await call.checkEnded();
    });

    test('a LibreChat session that ends ends a call in $where', () async {
      final call = _AccountCall(
        _CallKind.ordinary,
        kind: PrimaryAccountKind.libreChat,
      );
      await call.start(chat: chat);
      call.libreChat.end();
      await call.checkEnded();
    });
  }

  for (final kind in _CallKind.values) {
    test('signing out of everything ends a call (${kind.name}) in a chat kept '
        'on the device too', () async {
      final call = _AccountCall(kind);
      await call.start(chat: _chatIn(ChatStorageKind.directLocal));
      call.container.read(endVoiceCallsProvider)();
      await call.checkEnded();
    });
  }

  test('leaving an account ends its call before the account is gone, and not '
      'one in a chat kept on the device', () async {
    for (final (storage, change, ends) in [
      (ChatStorageKind.openWebUi, AccountChange.openWebUiSession, true),
      (ChatStorageKind.openWebUi, AccountChange.chatsAccount, true),
      (ChatStorageKind.directLocal, AccountChange.openWebUiSession, false),
      (ChatStorageKind.directLocal, AccountChange.chatsAccount, false),
    ]) {
      final call = _AccountCall(_CallKind.ordinary);
      await call.start(chat: _chatIn(storage));
      call.container.read(endAccountCallsProvider)(change);
      await (ends ? call.checkEnded() : call.checkGoesOn());
    }
  });

  test('leaving an account cancels a call that is still starting, though its '
      'server has not answered yet', () async {
    for (final before in [true, false]) {
      final call = _AccountCall(_CallKind.ordinary);
      final gate = call.input.initializeGate = Completer<bool>();
      call.container.listen(authStateManagerProvider, (_, _) {});
      await call.container.read(authStateManagerProvider.future);
      final accounts = chatAccountsNow(call.container.read);
      void leave() => call.container.read(endAccountCallsProvider)(
        AccountChange.openWebUiSession,
      );
      // Between the press and the start, or while it starts.
      if (before) leave();
      final starting = call.begin(accounts: accounts);
      await pumpEventQueue();
      if (!before) leave();
      gate.complete(true);
      check(await starting).equals(ChatVoiceModeStartResult.cancelled);
      check(call.input.beginCalls).equals(0);
    }
  });

  test(
    'a new chat that turns out not to be a temporary one is the account\'s',
    () async {
      final call = _AccountCall(
        _CallKind.ordinary,
        directHistory: DirectHistoryPolicy.syncWithOpenWebUI,
      );
      void temporary(bool on) =>
          call.container.read(temporaryChatEnabledProvider.notifier).set(on);
      call.container.listen(temporaryChatEnabledProvider, (_, _) {});
      temporary(true);
      await call.start(model: _directModel(DirectModelSource.device));
      temporary(false);
      call.publish(const AuthState(status: AuthStatus.unauthenticated));
      await call.checkEnded();
    },
  );

  test('an account that goes while the call starts ends the start', () async {
    final call = _AccountCall(_CallKind.realtime);
    final connecting = call.bridge.opening = Completer<void>();
    final starting = call.begin();
    await call.audio.startedEvent.future;
    call.publish(const AuthState(status: AuthStatus.unauthenticated));
    check(await starting).equals(ChatVoiceModeStartResult.cancelled);
    connecting.complete();
    await pumpEventQueue();
    check(call.phase).equals(ChatVoiceModePhase.ended);
    check(call.listens).isFalse();
  });

  test('words said to a voice just before the account goes start no chat in '
      'the next one', () async {
    for (final goes in [false, true]) {
      final call = _AccountCall(_CallKind.realtime);
      await call.start();
      call.bridge.inbox
        ..add({'type': 'input_audio_buffer.speech_started', 'item_id': 'said'})
        ..add({'type': 'input_audio_buffer.speech_stopped', 'item_id': 'said'})
        ..add({
          'type': 'conversation.item.input_audio_transcription.completed',
          'item_id': 'said',
          'transcript': 'How deep is the pond?',
        });
      await pumpEventQueue();
      call.bridge.inbox
        ..add({
          'type': 'response.created',
          'response': {
            'id': 'r1',
            'metadata': {'input_item_id': 'said'},
          },
        })
        ..add({
          'type': 'response.output_audio_transcript.done',
          'response_id': 'r1',
          'item_id': 'spoken',
          'content_index': 0,
          'transcript': 'Two metres.',
        });
      await pumpEventQueue();
      if (goes) {
        call.publish(const AuthState(status: AuthStatus.unauthenticated));
      } else {
        await call.controller.stop();
      }
      await pumpEventQueue();
      check(call.sent).deepEquals([if (!goes) 'How deep is the pond?']);
    }
  });
}
