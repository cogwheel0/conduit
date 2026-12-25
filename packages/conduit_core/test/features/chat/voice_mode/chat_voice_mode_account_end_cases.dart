part of 'chat_voice_mode_controller_test.dart';

/// Looked up only while the account is there, and it goes meanwhile.
final class _Chats extends Fake implements ChatDatabaseRepository {
  final asked = Completer<void>();
  final found = Completer<ChatDatabaseLocation?>();

  @override
  Future<ChatDatabaseLocation?> resolveChat(
    String chatId, {
    ChatStorageKind? preferred,
  }) {
    asked.complete();
    return found.future;
  }
}

/// Nothing may be written to it.
final class _NoDatabase extends Fake implements AppDatabase {}

/// A call goes on in no kind once it should end, and nothing said in it
/// reaches a chat of the account then.
void _accountEndCases() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  const signedOut = AuthState(status: AuthStatus.unauthenticated);
  void syncs(_AccountCall call, DirectHistoryPolicy policy) =>
      (call.container.read(directHistoryPolicyProvider.notifier) as _History)
          .set(policy);

  test('a call whose words went to an account\'s chat ends with the account, '
      'though it began and is again in a chat of the device', () async {
    final call = _AccountCall(_CallKind.ordinary);
    await call.start(model: hermesSyntheticModel());
    final chats = call.container.read(activeConversationProvider.notifier)
      ..set(_chatIn(ChatStorageKind.openWebUi));
    await call.input.completeCurrent('How deep is the pond?');
    await pumpEventQueue();
    check(call.sent).isNotEmpty();
    chats.set(_chatIn(ChatStorageKind.directLocal, 'rushes'));
    call.publish(signedOut);
    await call.checkEnded();
  });

  test('a call begun for a new chat of the account goes on without it once '
      'its first words went to a chat of the device', () async {
    final call = _AccountCall(
      _CallKind.ordinary,
      directHistory: DirectHistoryPolicy.syncWithOpenWebUI,
    );
    await call.start(model: _directModel(DirectModelSource.device));
    call.container
        .read(activeConversationProvider.notifier)
        .set(_chatIn(ChatStorageKind.directLocal));
    await call.input.completeCurrent('How deep is the pond?');
    await pumpEventQueue();
    check(call.sent).isNotEmpty();
    call.publish(signedOut);
    await pumpEventQueue();
    // Its answer never comes here.
    check(call.phase).equals(ChatVoiceModePhase.sending);
    await call.controller.stop();
  });

  for (final kind in _CallKind.values) {
    final model = _directModel(DirectModelSource.device);

    test('sync switched on before the first words makes a call (${kind.name}) '
        'the account\'s', () async {
      final call = _AccountCall(kind);
      await call.start(model: model);
      syncs(call, DirectHistoryPolicy.syncWithOpenWebUI);
      await pumpEventQueue();
      check(call.listens).isTrue();
      call.publish(signedOut);
      await call.checkEnded();
    });

    test('sync switched off ends a call (${kind.name}) whose words the account '
        'would keep, and no other', () async {
      for (final (chat, ends) in [
        (null, true),
        (_chatIn(ChatStorageKind.openWebUi), true),
        (_chatIn(ChatStorageKind.directLocal), false),
      ]) {
        final call = _AccountCall(
          kind,
          directHistory: DirectHistoryPolicy.syncWithOpenWebUI,
        );
        await call.start(chat: chat, model: model);
        syncs(call, DirectHistoryPolicy.localOnly);
        await (ends ? call.checkEnded() : call.checkGoesOn());
      }
    });

    test('a sign-in known only after a call (${kind.name}) began makes it the '
        'account\'s', () async {
      final call = _AccountCall(
        kind,
        directHistory: DirectHistoryPolicy.syncWithOpenWebUI,
        certifies: false,
      );
      call.container.listen(authStateManagerProvider, (_, _) {});
      await call.container.read(authStateManagerProvider.future);
      call.publish(const AuthState(status: AuthStatus.loading));
      await call.start(model: model);
      call.publish(
        const AuthState(
          status: AuthStatus.authenticated,
          token: 'token-heron',
          user: _heron,
        ),
      );
      await pumpEventQueue();
      check(call.listens).isTrue();
      call.publish(signedOut);
      await call.checkEnded();
    });

    test('no call (${kind.name}) begins while everything is being signed '
        'out', () async {
      final call = _AccountCall(kind);
      final over = Completer<void>();
      call.container.read(endVoiceCallsProvider)(over: over.future);
      check(await call.begin(chat: _chatIn(ChatStorageKind.directLocal)))
          .equals(ChatVoiceModeStartResult.cancelled);
      check(call.input.beginCalls).equals(0);
      check(call.audio.started).isFalse();
      check(call.voice.sent).isEmpty();

      over.complete();
      await pumpEventQueue();
      check(await call.begin(chat: _chatIn(ChatStorageKind.directLocal)))
          .equals(ChatVoiceModeStartResult.started);
      await call.checkGoesOn();
    });
  }

  /// A voice's hold on its chat, and whose the call is.
  ({ChatBridgeCallHost host, VoiceCallAccount account, List<bool> ended}) voice(
    _AccountCall call,
    Conversation? chat,
  ) {
    final ended = <bool>[];
    return call.container.read(
      Provider((ref) {
        final account = VoiceCallAccount(
          ref,
          chat: chat,
          onGone: () => ended.add(true),
        );
        ref.onDispose(account.close);
        return (
          host: ChatBridgeCallHost(ref, account: account, onNotice: (_) {}),
          account: account,
          ended: ended,
        );
      }),
    );
  }

  const exchange = RealtimeVoiceExchange(
    userText: 'How deep is the pond?',
    userVoice: {},
    voiceModel: 'gpt-realtime',
    replyText: 'Two metres.',
    replyVoice: {},
  );

  test('the first words a voice stores or hands on settle whose its call is, '
      'and none are stored once that account is gone', () async {
    for (final hands in [false, true]) {
      final call = _AccountCall(_CallKind.realtime, certifies: false);
      call.container.listen(authStateManagerProvider, (_, _) {});
      await call.container.read(authStateManagerProvider.future);
      final models = call.container.read(selectedModelProvider.notifier)
        ..set(_model);
      final (:host, :account, :ended) = voice(call, null);
      final said = hands
          ? host.delegate(exchange.userText, userVoice: const {})
          : host.recordExchange(exchange);
      // The send of this test places no turn.
      await said.then<void>((_) {}, onError: (Object _) {});
      check(call.sent).deepEquals([exchange.userText]);

      models.set(hermesSyntheticModel());
      check(account.isGone).isFalse();
      call.publish(signedOut);
      await pumpEventQueue();
      check(account.isGone).isTrue();
      check(ended).length.equals(1);
      await check(host.recordExchange(exchange)).throws<StateError>();
      await check(host.delegate('And how wide?', userVoice: const {}))
          .throws<StateError>();
      check(call.sent).length.equals(1);
    }
  });

  test('what a voice said is not added to the account\'s chat once the account '
      'was left, nor when it is left on the way there', () async {
    for (final onTheWay in [false, true]) {
      final chats = _Chats();
      final call = _AccountCall(_CallKind.realtime, chats: chats);
      final chat = _chatIn(ChatStorageKind.openWebUi);
      call.container.listen(chatMessagesProvider, (_, _) {});
      await call.start(chat: chat);
      call.container.read(chatMessagesProvider.notifier).addMessages([
        ChatMessage(
          id: 'answer',
          role: 'assistant',
          content: 'Two metres.',
          timestamp: DateTime.utc(2026),
        ),
      ]);
      final (:host, :account, ended: _) = voice(call, chat);
      check(host.chatId).equals(chat.id);
      void leave() => call.container.read(endAccountCallsProvider)(
        AccountChange.openWebUiSession,
      );
      if (!onTheWay) leave();
      final merged = host.mergeSpeech('answer', {
        'speech': [
          {'transcript': 'Two metres.'},
        ],
      });
      if (onTheWay) {
        await chats.asked.future;
        leave();
        chats.found.complete(
          ChatDatabaseLocation(
            database: _NoDatabase(),
            storage: ChatStorageKind.openWebUi,
          ),
        );
      }
      await pumpEventQueue();
      check(chats.asked.isCompleted).equals(onTheWay);
      await merged;
      check(account.isGone).isTrue();
      check(call.container.read(chatMessagesProvider).single.metadata)
          .isNull();
    }
  });

  test(
    'a start whose account is gone leaves the call that is on alone',
    () async {
      final call = _AccountCall(_CallKind.ordinary);
      await call.start(chat: _chatIn(ChatStorageKind.directLocal));
      await call.controller.start(
        startNewConversation: false,
        admittedModel: _model,
        accounts: const {ChatOwner.device: 'before'},
      );
      await call.checkGoesOn();
    },
  );

  Future<ChatVoiceModeStartResult> stale(_AccountCall call) =>
      call.controller.start(
        startNewConversation: false,
        admittedModel: _model,
        accounts: const {ChatOwner.device: 'before'},
      );

  test('a start whose account is gone leaves the error shown', () async {
    final call = _AccountCall(_CallKind.ordinary);
    final ready = call.input.initializeGate = Completer<bool>();
    final failing = call.begin(chat: _chatIn(ChatStorageKind.directLocal));
    ready.complete(false);
    check(await failing).equals(ChatVoiceModeStartResult.failed);
    check(await stale(call)).equals(ChatVoiceModeStartResult.cancelled);
    await pumpEventQueue();
    check(call.phase).equals(ChatVoiceModePhase.error);
  });

  test('a start whose account is gone leaves one that waits its turn', () async {
    final call = _AccountCall(_CallKind.ordinary);
    await call.start(chat: _chatIn(ChatStorageKind.directLocal));
    await call.controller.stop();
    final wanted = call.controller.start(
      startNewConversation: false,
      admittedModel: _model,
    );
    check(await stale(call)).equals(ChatVoiceModeStartResult.cancelled);
    check(await wanted).equals(ChatVoiceModeStartResult.started);
    await call.checkGoesOn();
  });

  test('a start whose account goes while it waits for the sign-in ends at once, '
      'and the next one begins', () async {
    final call = _AccountCall(_CallKind.ordinary, certifies: false);
    call.container.listen(authStateManagerProvider, (_, _) {});
    await call.container.read(authStateManagerProvider.future);
    call.publish(
      const AuthState(status: AuthStatus.loading, token: 'token-heron'),
    );
    final chats = call.container.read(activeConversationProvider.notifier)
      ..set(_chatIn(ChatStorageKind.openWebUi));
    final results = <ChatVoiceModeStartResult>[];
    unawaited(
      call.controller.start(startNewConversation: false).then(results.add),
    );
    await pumpEventQueue();
    check(call.controller.isWaitingForStartReadiness).isTrue();
    chats.set(_chatIn(ChatStorageKind.directLocal, 'rushes'));
    unawaited(
      call.controller
          .start(startNewConversation: false, admittedModel: _model)
          .then(results.add),
    );

    call.container.read(endAccountCallsProvider)(
      AccountChange.openWebUiSession,
    );
    await pumpEventQueue();
    check(results).deepEquals([
      ChatVoiceModeStartResult.cancelled,
      ChatVoiceModeStartResult.started,
    ]);
    await call.checkGoesOn();
  });

  test('a start waiting behind another asks no more after its account once its '
      'window is closed', () async {
    final call = _AccountCall(_CallKind.ordinary);
    await call.start(chat: _chatIn(ChatStorageKind.openWebUi));
    await call.controller.stop();
    final window = ProviderContainer(
      parent: call.container,
      overrides: [
        chatVoiceModeControllerProvider.overrideWith(
          ChatVoiceModeController.new,
        ),
      ],
    );
    final controller = window.read(chatVoiceModeControllerProvider.notifier);
    final held = call.input.initializeGate = Completer<bool>();
    final starts = [
      for (var i = 0; i < 2; i++)
        controller.start(startNewConversation: false, admittedModel: _model),
    ];
    await pumpEventQueue();
    window.dispose();
    call.publish(signedOut);
    await pumpEventQueue();
    held.complete(true);
    // The listener would throw into this test: the start's own `ref` is gone.
    check(await starts.wait).every(
      (result) => result.equals(ChatVoiceModeStartResult.cancelled),
    );
    check(call.listens).isFalse();
  });
}
