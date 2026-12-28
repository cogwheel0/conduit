part of 'chat_voice_mode_controller_test.dart';

/// What the user said to a voice, and is not in the chat as the account goes,
/// is kept as a draft of that chat, in the account it was said in.
void _keptWordsCases() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  const signedOut = AuthState(status: AuthStatus.unauthenticated);
  const another = AuthState(
    status: AuthStatus.authenticated,
    token: 'token-egret',
    user: User(
      id: 'egret',
      username: 'egret',
      email: 'egret@example.test',
      role: 'user',
    ),
  );
  const kept =
      'Your last words did not get into the chat. They are in its message box.';
  const lost = 'Part of the call could not be saved to the chat.';
  String draft(String text) => jsonEncode({'v': 1, 'text': text});

  late File file;
  setUp(() {
    final folder = Directory.systemTemp.createTempSync('kept-words');
    addTearDown(() => folder.deleteSync(recursive: true));
    file = File('${folder.path}/account.sqlite');
  });

  /// What the box of the chat holds once the account is opened again.
  Future<String> row({String chatId = 'reeds'}) async {
    final store = AppDatabase(NativeDatabase(file));
    try {
      return await ComposerDraftStore(store).read('chat', chatId) ?? '';
    } finally {
      await store.close();
    }
  }

  Future<String> box({String chatId = 'reeds'}) async {
    final stored = await row(chatId: chatId);
    return stored.isEmpty ? '' : '${(jsonDecode(stored) as Map)['text']}';
  }

  void receive(_AccountCall call, Map<String, Object?> event) =>
      call.bridge.inbox.add(event);

  /// The user says [text].
  Future<void> say(_AccountCall call, String n, String text) async {
    receive(call, {'type': 'input_audio_buffer.speech_started', 'item_id': n});
    receive(call, {'type': 'input_audio_buffer.speech_stopped', 'item_id': n});
    receive(call, {
      'type': 'conversation.item.input_audio_transcription.completed',
      'item_id': n,
      'transcript': text,
    });
    await pumpEventQueue();
  }

  /// The voice answers what was said as [n] itself, or begins to.
  Future<void> reply(_AccountCall call, String n, {bool done = true}) async {
    receive(call, {
      'type': 'response.created',
      'response': {
        'id': 'reply-$n',
        'metadata': {'input_item_id': n},
      },
    });
    receive(call, {
      'type': 'response.output_audio_transcript.done',
      'response_id': 'reply-$n',
      'item_id': 'said-$n',
      'transcript': 'Two metres.',
    });
    if (done) {
      receive(call, {
        'type': 'response.done',
        'response': {'id': 'reply-$n', 'status': 'completed'},
      });
    }
    await pumpEventQueue();
  }

  /// A call in the chat, whose messages stay on their way without [sends].
  Future<_AccountCall> talking({
    String? typed,
    Conversation? chat,
    bool plain = false,
    Future<void> Function()? sends,
    _CallKind kind = _CallKind.realtime,
    bool begun = true,
  }) async {
    final store = AppDatabase(NativeDatabase(file));
    addTearDown(store.close);
    await store
        .into(store.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'reeds',
            title: 'Reeds',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    if (typed != null) {
      await ComposerDraftStore(store)
          .save('chat', 'reeds', plain ? typed : draft(typed));
    }
    final call = _AccountCall(
      kind,
      store: store,
      plainDrafts: plain,
      sends: sends ?? () => Completer<void>().future,
    );
    call.container.listen(appDatabaseProvider, (_, _) {});
    await call.start(
      chat: begun ? chat ?? _chatIn(ChatStorageKind.openWebUi) : null,
    );
    return call;
  }

  for (final (who, next) in [('nobody', signedOut), ('another', another)]) {
    test('they go below what is typed there, once, with $who signed in '
        'after', () async {
      final call = await talking(typed: 'Ask about the reeds.');
      await say(call, 'one', 'How deep is the pond?');
      await reply(call, 'one');
      await say(call, 'two', 'And how wide?');
      await reply(call, 'two');
      check(call.sent).deepEquals(['How deep is the pond?']);

      call.publish(next);
      unawaited(call.controller.stop());
      await pumpEventQueue();
      check(call.listens).isFalse();
      check(call.person.told).deepEquals([kept]);
      check(await box())
          .equals('Ask about the reeds.\nHow deep is the pond?\nAnd how wide?');
    });
  }

  for (final (moment, speaks) in [
    ('before the voice has begun to answer', false),
    ('in the middle of its answer', true),
  ]) {
    test('they are kept when the account goes $moment', () async {
      final call = await talking();
      await say(call, 'one', 'How deep is the pond?');
      if (speaks) await reply(call, 'one', done: false);
      call.publish(signedOut);
      await pumpEventQueue();
      check(call.sent).isEmpty();
      check(call.person.told).deepEquals([kept]);
      check(await box()).equals('How deep is the pond?');
    });
  }

  for (final (moment, asked) in [
    ('that nobody has answered', false),
    ('that the voice hands to the chat\'s model', true),
  ]) {
    test('words said to GPT Live $moment are kept, too', () async {
      final call = await talking(kind: _CallKind.gptLive);
      void live(Map<String, Object?> event) =>
          call.voice.inbox.add(jsonEncode(event));
      live({
        'type': 'session.input_transcript.delta',
        'delta': 'How deep is the pond?',
      });
      if (asked) {
        live({
          'type': 'session.delegation.created',
          'delegation': {'id': 'del-1'},
        });
      }
      await pumpEventQueue();
      call.publish(signedOut);
      await call.checkEnded();
      check(call.person.told).deepEquals([kept]);
      check(await box()).equals('How deep is the pond?');
    });
  }

  test('they go to the chat that the call has begun meanwhile', () async {
    final call = await talking(begun: false);
    call.shows = (ref) => chatSendPlaceholderHandleForTest(
      ref: ref,
      userMessageId: 'question',
      assistantMessageId: 'answer',
      owner: null,
    );
    await say(call, 'one', 'How deep is the pond?');
    await reply(call, 'one');
    await say(call, 'two', 'And how wide?');
    call.container
        .read(activeConversationProvider.notifier)
        .set(
          _chatIn(ChatStorageKind.openWebUi).copyWith(
            messages: [
              ChatMessage(
                id: 'question',
                role: 'user',
                content: 'How deep is the pond?',
                timestamp: DateTime(2026),
              ),
            ],
          ),
        );
    await pumpEventQueue();
    check(call.listens).isTrue();
    call.publish(signedOut);
    await pumpEventQueue();
    check(await box()).equals('How deep is the pond?\nAnd how wide?');
  });

  test('signing out of everything keeps and says nothing, from its first '
      'moment on', () async {
    final call = await talking();
    await say(call, 'one', 'How deep is the pond?');
    call.container.read(endVoiceCallsProvider)(over: Completer<void>().future);
    await call.checkEnded();
    check(call.person.told).isEmpty();
    check(await row()).isEmpty();
  });

  test('what fails of the call after that says nothing against it', () async {
    final sending = Completer<void>();
    final call = await talking(sends: () => sending.future);
    await say(call, 'one', 'How deep is the pond?');
    await reply(call, 'one');
    call.publish(signedOut);
    await pumpEventQueue();
    sending.completeError(StateError('The conversation changed.'));
    await pumpEventQueue();
    check(call.person.told).deepEquals([kept]);
    check(await box()).equals('How deep is the pond?');
  });

  test('they go below a draft kept as plain text, as plain text', () async {
    final call = await talking(typed: 'Ask about reeds.', plain: true);
    await say(call, 'one', 'How deep is the pond?');
    call.publish(signedOut);
    await pumpEventQueue();
    check(await row()).equals('Ask about reeds.\nHow deep is the pond?');
  });

  for (final stored in [true, false]) {
    test(
      'a message on its way is ${stored ? 'left alone once the chat has it' : 'taken back, and its words kept'}',
      () async {
        final call = await talking();
        late ChatSendPlaceholderHandle shown;
        call.shows = (ref) => shown = chatSendPlaceholderHandleForTest(
          ref: ref,
          userMessageId: 'question',
          assistantMessageId: 'answer',
          owner: _chatIn(ChatStorageKind.openWebUi),
        );
        await say(call, 'one', 'How deep is the pond?');
        await reply(call, 'one');
        if (stored) shown.accepted = true;
        call.publish(signedOut);
        await pumpEventQueue();
        check(shown.withdraw()).equals(!stored);
        check(call.person.told).deepEquals([if (!stored) kept]);
        check(await box()).equals(stored ? '' : 'How deep is the pond?');
      },
    );
  }

  test('a temporary chat keeps no draft, and they are said to be lost',
      () async {
    final call = await talking(
      chat: Conversation(
        id: 'local:reeds',
        title: 'Reeds',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ),
    );
    await say(call, 'one', 'How deep is the pond?');
    call.publish(signedOut);
    await pumpEventQueue();
    check(call.person.told).deepEquals([lost]);
    check(await row(chatId: 'local:reeds')).isEmpty();
  });

  test('a draft that cannot be written is not said to be there', () async {
    final call = await talking();
    await say(call, 'one', 'How deep is the pond?');
    await call.store!.close();
    call.publish(signedOut);
    await pumpEventQueue();
    check(call.person.told).deepEquals([lost]);
    check(await row()).isEmpty();
  });

  test('signing out, which deletes the chats, keeps and says nothing',
      () async {
    final call = await talking();
    await say(call, 'one', 'How deep is the pond?');
    call.container.read(endAccountCallsProvider)(
      AccountChange.openWebUiSession,
      deletes: true,
    );
    call.publish(signedOut);
    await call.checkEnded();
    check(call.person.told).isEmpty();
    check(await row()).isEmpty();
  });

  test('an account that goes after the call, while its words are still on '
      'their way, keeps them too', () async {
    final call = await talking();
    await say(call, 'one', 'How deep is the pond?');
    await reply(call, 'one');
    unawaited(call.controller.stop());
    await pumpEventQueue();
    check(call.person.told).isEmpty();
    call.publish(signedOut);
    await pumpEventQueue();
    check(call.person.told).deepEquals([kept]);
    check(await box()).equals('How deep is the pond?');
  });

  test('a call whose chat closes keeps them at once, before it hears of the '
      'account itself', () async {
    final store = AppDatabase(NativeDatabase(file));
    addTearDown(store.close);
    final call = _AccountCall(
      _CallKind.realtime,
      store: store,
      plainDrafts: true,
    );
    String? added;
    late ComposerDraftContext draft;
    call.container
      ..listen(appDatabaseProvider, (_, _) {})
      ..listen(authStateManagerProvider, (_, next) {
        if (next.value?.status != AuthStatus.unauthenticated) return;
        unawaited(call.controller.chatCloses());
        added = call.container.read(addedDraftWordsProvider).take(draft);
      });
    final chat = _chatIn(ChatStorageKind.openWebUi);
    await call.start(chat: chat);
    await say(call, 'one', 'How deep is the pond?');
    draft = resolveComposerDraftContext(
      call.container.read,
      active: chat,
      selected: null,
      pendingFolderId: null,
      temporaryEnabled: false,
    );
    call.publish(signedOut);
    check(added).equals('How deep is the pond?');
    await call.checkEnded();
  });

  test('a call whose app closes in the middle of an answer still lets go of '
      'the microphone and the connection', () async {
    final call = await talking();
    await say(call, 'one', 'How deep is the pond?');
    await reply(call, 'one', done: false);
    call.container.dispose();
    await pumpEventQueue();
    check(call.audio.stopped).isTrue();
    check(call.bridge.wasClosed).isTrue();
  });
}
