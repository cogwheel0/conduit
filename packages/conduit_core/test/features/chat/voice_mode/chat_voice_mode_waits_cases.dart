part of 'chat_voice_mode_controller_test.dart';

/// Dialogs that nobody answers.
final class _OpenDialogs extends NullUiRequestPort {
  @override
  Future<String?> promptForText({
    required String title,
    String message = '',
    String? placeholder,
    String? initialValue,
    UiTextInputType inputType = UiTextInputType.text,
    List<UiSelectOption> options = const [],
    String? confirmLabel,
    String? cancelLabel,
    String? chatId,
    Future<void>? until,
  }) async {
    await until;
    return null;
  }
}

const _asks = <String, Map<String, dynamic>>{
  'confirmation': {'title': 'Close the lock?', 'message': 'Now'},
  'request:user_input': {
    'questions': [
      {
        'id': 'berth',
        'header': 'Berth',
        'question': 'Which berth?',
        'options': [
          {'label': 'North', 'description': 'By the lock'},
          {'label': 'South', 'description': 'By the pier'},
        ],
      },
    ],
  },
  'request:elicitation': {
    'mode': 'form',
    'message': 'Which berth?',
    'server_name': 'harbour',
    'requestedSchema': {
      'type': 'object',
      'properties': {
        'berth': {'type': 'string'},
      },
    },
  },
  'input': {'title': 'Which berth?'},
};

void _waitsTests() {
  Future<void> socketSays(
    _QuietCall call,
    String type, {
    String chat = 'harbour',
  }) async {
    call.container.read(openWebUiLivePromptProvider.notifier)
        .handleSocketRequest(
      conversationId: chat,
      type: type,
      data: {...?_asks[type], 'interaction_id': 'i-1'},
      acknowledge: (_) {},
    );
    await pumpEventQueue();
  }

  Future<_QuietCall> asked({
    bool bargeIn = false,
    String words = 'I will ask first.',
  }) async {
    final call = _QuietCall(bargeIn: bargeIn);
    call.container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'harbour',
            title: 'Harbour',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
          ),
        );
    await call.controller.start(startNewConversation: false);
    await call.say('moor the boat');
    await call.answer(words: words, more: true);
    return call;
  }

  String line(_QuietCall call) =>
      call.container.read(coreStringsProvider).voiceCallChatWaits;

  for (final type in _asks.keys) {
    test('an answer waits for as long as Open WebUI asks over the socket: '
        '$type', () async {
      final call = await asked();
      check(call.state.waitsInChat).isFalse();
      await socketSays(call, type);
      check(call.state.waitsInChat).isTrue();
      check(call.tts.asides).deepEquals([line(call)]);

      await socketSays(call, 'request:interaction:done');
      check(call.state.waitsInChat).isFalse();
      await call.answer(words: 'I will ask first. Done.');
      check(call.tts.finishedTexts).deepEquals(['I will ask first. Done.']);
    });

    test('what Open WebUI asks in another chat is not the call\'s: $type',
        () async {
      final call = await asked();
      await socketSays(call, type, chat: 'orchard');
      check(call.state.waitsInChat).isFalse();
      check(call.tts.asides).isEmpty();
    });
  }

  for (final (moment, over) in [
    ('while the rest of the answer is spoken', false),
    ('once the answer is over', true),
  ]) {
    test('the line that says so is not the person\'s, heard back $moment',
        () async {
      final call = await asked(bargeIn: true);
      await socketSays(call, 'confirmation');
      await socketSays(call, 'request:interaction:done');
      await call.answer(words: 'I will ask first. The boat is moored.');
      if (over) await call.endSpeech();
      await call.say(line(call));
      check(call.sent).deepEquals(['moor the boat']);
      await call.say('and the small one');
      check(call.sent).deepEquals(['moor the boat', 'and the small one']);
    });
  }

  for (final begun in [true, false]) {
    test('while it is said, no sentence of the answer is shown as spoken, '
        '${begun ? 'after one was' : 'before any was'}', () async {
      final call = await asked(words: begun ? 'I will ask first.' : '');
      if (begun) {
        call.tts
          ..emitChunkStarted(0)
          ..emitStarted();
        await pumpEventQueue();
        check(call.state.spokenResponse).equals('I will ask first.');
      }
      await socketSays(call, 'confirmation');
      call.tts
        ..emitChunkStarted(-1)
        ..emitStarted();
      await pumpEventQueue();
      check(call.state.spokenResponse).isEmpty();
      // The first words come meanwhile.
      if (begun) return;
      await call.answer(words: 'I will ask first.', more: true);
      check(call.state.spokenResponse).isEmpty();
    });
  }

  test('a call that is over waits for nothing, nor does the next one', () async {
    final call = await asked();
    await socketSays(call, 'confirmation');
    check(call.state.waitsInChat).isTrue();
    await call.controller.stop();
    check(call.state.phase).equals(ChatVoiceModePhase.ended);
    check(call.state.waitsInChat).isFalse();
    await call.controller.start(startNewConversation: false);
    check(call.state.waitsInChat).isFalse();
  });
}
