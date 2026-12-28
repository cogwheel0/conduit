part of 'chat_voice_mode_controller_test.dart';

/// What the user said to a voice, and is not in the chat as the account goes,
/// waits there until they send it, in the account it was said in.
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
  const waits =
      "What you said last waits in the chat. It isn't sent until you send it.";
  const lost = 'Part of the call could not be saved to the chat.';

  /// What waits in the chats, by their ids.
  Map<String, List<String>> waiting(_AccountCall call) => {
    for (final queue in call.container.read(chatDraftQueueProvider))
      queue.chatId: [for (final draft in queue.drafts) draft.text],
  };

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
    Conversation? chat,
    Future<void> Function()? sends,
    _CallKind kind = _CallKind.realtime,
    bool begun = true,
    bool inScope = false,
  }) async {
    final call = _AccountCall(
      kind,
      inScope: inScope,
      sends: sends ?? () => Completer<void>().future,
    );
    await call.start(
      chat: begun ? chat ?? _chatIn(ChatStorageKind.openWebUi) : null,
    );
    return call;
  }

  for (final (who, next) in [('nobody', signedOut), ('another', another)]) {
    test('they wait there in the order they were said, with $who signed in '
        'after', () async {
      final call = await talking();
      await say(call, 'one', 'How deep is the pond?');
      await reply(call, 'one');
      await say(call, 'two', 'And how wide?');
      await reply(call, 'two');
      check(call.sent).deepEquals(['How deep is the pond?']);

      call.publish(next);
      unawaited(call.controller.stop());
      await pumpEventQueue();
      check(call.listens).isFalse();
      check(call.person.told).deepEquals([waits]);
      check(waiting(call)).deepEquals({
        'reeds': ['How deep is the pond?', 'And how wide?'],
      });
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
      check(call.person.told).deepEquals([waits]);
      check(waiting(call)).deepEquals({
        'reeds': ['How deep is the pond?'],
      });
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
      check(call.person.told).deepEquals([waits]);
      check(waiting(call)).deepEquals({
        'reeds': ['How deep is the pond?'],
      });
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
    check(waiting(call)).deepEquals({
      'reeds': ['How deep is the pond?', 'And how wide?'],
    });
  });

  test('signing out of everything keeps and says nothing, from its first '
      'moment on', () async {
    final call = await talking();
    await say(call, 'one', 'How deep is the pond?');
    call.container.read(endVoiceCallsProvider)(over: Completer<void>().future);
    await call.checkEnded();
    check(call.person.told).isEmpty();
    check(waiting(call)).isEmpty();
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
    check(call.person.told).deepEquals([waits]);
    check(waiting(call)).deepEquals({
        'reeds': ['How deep is the pond?'],
      });
  });

  for (final (where, inScope) in [('the app', false), ('a window', true)]) {
    for (final (outcome, through) in [('goes through', true), ('is given up', false)]) {
      test('what fails to be stored while the user signs out of everything, '
          'after the session had ended, ${through ? 'is not told' : 'is told'} once that $outcome, '
          'in $where', () async {
        final sending = Completer<void>();
        final call = await talking(
          sends: () => sending.future,
          inScope: inScope,
        );
        call.shows = (ref) => chatSendPlaceholderHandleForTest(
          ref: ref,
          userMessageId: 'question',
          assistantMessageId: 'answer',
          owner: _chatIn(ChatStorageKind.openWebUi),
          storing: true,
        );
        await say(call, 'one', 'How deep is the pond?');
        await reply(call, 'one');
        call.publish(signedOut);
        await pumpEventQueue();
        call.container.read(fullSignOutsProvider).begin();
        sending.completeError(StateError('The disk is full.'));
        await pumpEventQueue();
        check(call.person.told).isEmpty();
        if (through) forgetWaitingMessages(call.container);
        fullSignOutOver(call.container);
        await pumpEventQueue();
        check(call.person.told)
            .deepEquals([if (!through) inScope ? lost : waits]);
        check(waiting(call)).deepEquals({
          if (!through && !inScope) 'reeds': ['How deep is the pond?'],
        });
      });
    }
    test('what fails to be stored once the user has signed out of everything, '
        'after the session had ended, is neither kept nor told in $where',
        () async {
      final sending = Completer<void>();
      final call = await talking(sends: () => sending.future, inScope: inScope);
      call.shows = (ref) => chatSendPlaceholderHandleForTest(
        ref: ref,
        userMessageId: 'question',
        assistantMessageId: 'answer',
        owner: _chatIn(ChatStorageKind.openWebUi),
        storing: true,
      );
      await say(call, 'one', 'How deep is the pond?');
      await reply(call, 'one');
      call.publish(signedOut);
      await pumpEventQueue();
      check(call.person.told).isEmpty();
      forgetWaitingMessages(call.container);
      sending.completeError(StateError('The disk is full.'));
      await pumpEventQueue();
      check(call.person.told).isEmpty();
      check(waiting(call)).isEmpty();
    });
  }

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
        check(call.person.told).deepEquals([if (!stored) waits]);
        check(waiting(call)).deepEquals({
          if (!stored) 'reeds': ['How deep is the pond?'],
        });
      },
    );
  }

  test('nothing waits in a temporary chat, and they are said to be lost',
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
    check(waiting(call)).isEmpty();
  });

  test('nothing waits in a chat whose queue goes with the account, as in a '
      "window's, and they are said to be lost", () async {
    final call = await talking(inScope: true);
    await say(call, 'one', 'How deep is the pond?');
    call.publish(signedOut);
    await pumpEventQueue();
    check(call.person.told).deepEquals([lost]);
    check(waiting(call)).isEmpty();
  });

  test('nothing waits for a call that has begun no chat, and they are said to '
      'be lost', () async {
    final call = await talking(begun: false);
    await say(call, 'one', 'How deep is the pond?');
    call.publish(signedOut);
    await pumpEventQueue();
    check(call.person.told).deepEquals([lost]);
    check(waiting(call)).isEmpty();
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
    check(waiting(call)).isEmpty();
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
    check(call.person.told).deepEquals([waits]);
    check(waiting(call)).deepEquals({
        'reeds': ['How deep is the pond?'],
      });
  });

  test('a call whose chat closes has them wait at once, before it hears of '
      'the account itself', () async {
    final call = await talking();
    await say(call, 'one', 'How deep is the pond?');
    unawaited(call.controller.chatCloses());
    check(waiting(call)).deepEquals({
      'reeds': ['How deep is the pond?'],
    });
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
