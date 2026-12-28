part of 'chat_voice_mode_controller_test.dart';

/// What the user said in a call and is not in the chat as the session ends is
/// kept as a draft of that chat, in the account it was said in.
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
  String draft(String text) => jsonEncode({'v': 1, 'text': text});

  late File file;
  setUp(() {
    final folder = Directory.systemTemp.createTempSync('kept-words');
    addTearDown(() => folder.deleteSync(recursive: true));
    file = File('${folder.path}/account.sqlite');
  });

  /// What the box of the chat holds once the account is opened again.
  Future<String> box({String chatId = 'reeds'}) async {
    final store = AppDatabase(NativeDatabase(file));
    addTearDown(store.close);
    final row = await ComposerDraftStore(store).read('chat', chatId);
    if (row == null || row.isEmpty) return '';
    return '${(jsonDecode(row) as Map)['text']}';
  }

  /// The user says [text], and the voice answers it itself.
  Future<void> exchange(_AccountCall call, String n, String text) async {
    void receive(Map<String, Object?> event) => call.bridge.inbox.add(event);
    receive({'type': 'input_audio_buffer.speech_started', 'item_id': n});
    receive({'type': 'input_audio_buffer.speech_stopped', 'item_id': n});
    receive({
      'type': 'conversation.item.input_audio_transcription.completed',
      'item_id': n,
      'transcript': text,
    });
    await pumpEventQueue();
    receive({
      'type': 'response.created',
      'response': {
        'id': 'reply-$n',
        'metadata': {'input_item_id': n},
      },
    });
    receive({
      'type': 'response.output_audio_transcript.done',
      'response_id': 'reply-$n',
      'item_id': 'said-$n',
      'transcript': 'Two metres.',
    });
    receive({
      'type': 'response.done',
      'response': {'id': 'reply-$n', 'status': 'completed'},
    });
    await pumpEventQueue();
  }

  List<ChatVoiceModeNotice> noticesOf(_AccountCall call) {
    final told = <ChatVoiceModeNotice>[];
    call.container.listen(
      chatVoiceModeControllerProvider.select((call) => call.noticeCount),
      (before, now) {
        if (now > (before ?? 0)) {
          told.add(
            call.container.read(chatVoiceModeControllerProvider).notice!,
          );
        }
      },
    );
    return told;
  }

  /// A call whose messages stay on their way.
  Future<(_AccountCall, List<ChatVoiceModeNotice>)> talking({
    String? typed,
    Conversation? chat,
    bool plain = false,
    Future<void> Function()? sends,
  }) async {
    final store = AppDatabase(NativeDatabase(file));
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
      _CallKind.realtime,
      store: store,
      plainDrafts: plain,
      sends: sends ?? () => Completer<void>().future,
    );
    call.container.listen(appDatabaseProvider, (_, _) {});
    await call.start(chat: chat ?? _chatIn(ChatStorageKind.openWebUi));
    return (call, noticesOf(call));
  }

  for (final (who, next) in [('nobody', signedOut), ('another', another)]) {
    test('they go below what is typed there, once, with $who signed in '
        'after', () async {
      final (call, told) = await talking(typed: 'Ask about the reeds.');
      await exchange(call, 'one', 'How deep is the pond?');
      await exchange(call, 'two', 'And how wide?');
      check(call.sent).deepEquals(['How deep is the pond?']);

      call.publish(next);
      unawaited(call.controller.stop());
      call.container.read(endVoiceCallsProvider)();
      await pumpEventQueue();
      check(call.listens).isFalse();

      check(told).deepEquals([ChatVoiceModeNotice.wordsKeptAsDraft]);
      check(await box())
          .equals('Ask about the reeds.\nHow deep is the pond?\nAnd how wide?');
    });
  }

  test('what fails of the call after that says nothing against it', () async {
    final sending = Completer<void>();
    final (call, told) = await talking(sends: () => sending.future);
    await exchange(call, 'one', 'How deep is the pond?');
    call.publish(signedOut);
    await pumpEventQueue();
    sending.completeError(StateError('The conversation changed.'));
    await pumpEventQueue();
    check(told).deepEquals([ChatVoiceModeNotice.wordsKeptAsDraft]);
    check(await box()).equals('How deep is the pond?');
  });

  test('they go below a draft kept as plain text, as plain text', () async {
    final (call, told) = await talking(typed: 'Ask about reeds.', plain: true);
    await exchange(call, 'one', 'How deep is the pond?');
    call.publish(signedOut);
    await pumpEventQueue();
    check(told).deepEquals([ChatVoiceModeNotice.wordsKeptAsDraft]);
    final store = AppDatabase(NativeDatabase(file));
    addTearDown(store.close);
    check(await ComposerDraftStore(store).read('chat', 'reeds'))
        .equals('Ask about reeds.\nHow deep is the pond?');
  });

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

  for (final stored in [true, false]) {
    test(
      'a message on its way is ${stored ? 'left alone once the chat has it' : 'taken back, and its words kept'}',
      () async {
        final (call, told) = await talking();
        late ChatSendPlaceholderHandle shown;
        call.shows = (ref) => shown = chatSendPlaceholderHandleForTest(
          ref: ref,
          userMessageId: 'question',
          assistantMessageId: 'answer',
          owner: _chatIn(ChatStorageKind.openWebUi),
        );
        await exchange(call, 'one', 'How deep is the pond?');
        shown.accepted = stored;
        call.publish(signedOut);
        await pumpEventQueue();
        // Taken back, it is not stored after all.
        check(shown.withdraw()).equals(!stored);
        check(told)
            .deepEquals([if (!stored) ChatVoiceModeNotice.wordsKeptAsDraft]);
        check(await box()).equals(stored ? '' : 'How deep is the pond?');
      },
    );
  }

  test('a temporary chat keeps no draft, and the call says that they are not '
      'saved', () async {
    final (call, told) = await talking(
      chat: Conversation(
        id: 'local:reeds',
        title: 'Reeds',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ),
    );
    await exchange(call, 'one', 'How deep is the pond?');
    call.publish(signedOut);
    await pumpEventQueue();
    check(told).deepEquals([ChatVoiceModeNotice.transcriptNotSaved]);
    check(await box(chatId: 'local:reeds')).isEmpty();
  });

  test('a draft that cannot be written is not said to be there', () async {
    final (call, told) = await talking();
    await exchange(call, 'one', 'How deep is the pond?');
    await call.store!.close();
    call.publish(signedOut);
    await pumpEventQueue();
    check(told).deepEquals([ChatVoiceModeNotice.transcriptNotSaved]);
    check(await box()).isEmpty();
  });

  test('words the chat has are not kept again', () async {
    final store = AppDatabase(NativeDatabase(file));
    final call = _AccountCall(_CallKind.realtime, store: store);
    call.container.listen(appDatabaseProvider, (_, _) {});
    await call.start(chat: _chatIn(ChatStorageKind.openWebUi));
    final told = noticesOf(call);
    await exchange(call, 'one', 'How deep is the pond?');
    call.publish(signedOut);
    await call.checkEnded();
    check(told).isEmpty();
    check(await box()).isEmpty();
  });
}
