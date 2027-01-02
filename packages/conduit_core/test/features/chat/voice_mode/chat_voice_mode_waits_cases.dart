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
    String language = 'en',
  }) async {
    final call = _QuietCall(bargeIn: bargeIn, language: language);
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

  group('the line that says so, heard back,', () {
    late DateTime now;
    Future<void> at(Future<void> Function() body) {
      now = DateTime.utc(2026, 1, 1, 9);
      return withClock(Clock(() => now), body);
    }

    /// The answer waited, and the line was played behind its first sentence.
    Future<_QuietCall> said([String language = 'en']) async {
      final call = await asked(bargeIn: true, language: language);
      call.tts.emitChunkStarted(0);
      await socketSays(call, 'confirmation');
      call.tts.emitChunkStarted(-1);
      await pumpEventQueue();
      await socketSays(call, 'request:interaction:done');
      return call;
    }

    for (final (moment, over) in [
      ('while the rest of the answer is spoken', false),
      ('once the answer is over', true),
    ]) {
      test('is not the person\'s $moment', () => at(() async {
        final call = await said();
        await call.answer(words: 'I will ask first. The boat is moored.');
        if (over) await call.endSpeech();
        await call.say(line(call));
        check(call.sent).deepEquals(['moor the boat']);
        await call.say('and the small one');
        check(call.sent).deepEquals(['moor the boat', 'and the small one']);
      }));
    }

    for (final language in ['en', 'ja']) {
      test('is not the person\'s sentence by sentence, either: $language', () =>
          at(() async {
            final call = await said(language);
            final sentences = line(call)
                .split(RegExp(r'(?<=[.。])'))
                .where((sentence) => sentence.trim().isNotEmpty);
            check(sentences).length.isGreaterThan(1);
            for (final sentence in sentences) {
              await call.say(sentence.replaceAll(RegExp('[.。]'), '').trim());
            }
            check(call.sent).deepEquals(['moor the boat']);
          }));
    }

    test('is not the person\'s in one caption with the answer around it', () =>
        at(() async {
          final call = await said();
          const rest = ['The boat is moored.', 'It lies well there.'];
          await call.answer(words: 'I will ask first. ${rest.join(' ')}');
          call.tts
            ..emitChunkStarted(1)
            ..emitChunkStarted(2);
          await pumpEventQueue();
          await call.input.completeCurrent(
            'I will ask first. ${line(call)} ${rest.join(' ')}',
            stillCaption: true,
            close: false,
          );
          await pumpEventQueue();
          check(call.sent).deepEquals(['moor the boat']);
        }));

    test('is not the person\'s after a pause in its middle, however long', () =>
        at(() async {
          final call = await said();
          await call.controller.pause();
          now = now.add(const Duration(minutes: 2));
          await call.controller.resume();
          call.tts.emitResumed();
          await pumpEventQueue();
          await call.say(line(call));
          check(call.sent).deepEquals(['moor the boat']);
          now = now.add(const Duration(seconds: 20));
          await call.say('wait');
          check(call.sent).deepEquals(['moor the boat', 'wait']);
        }));

    for (final (moment, later) in [
      ('two sentences after it', false),
      ('long after it, with nothing said since', true),
    ]) {
      test('is the person\'s own word $moment', () => at(() async {
        final call = await said();
        if (later) {
          now = now.add(const Duration(seconds: 20));
        } else {
          await call.answer(
            words: 'I will ask first. The boat is moored. It lies well there.',
          );
          call.tts
            ..emitChunkStarted(1)
            ..emitChunkStarted(2);
          await pumpEventQueue();
        }
        await call.say('wait');
        check(call.sent).deepEquals(['moor the boat', 'wait']);
      }));
    }
  });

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
      // The answer goes on meanwhile.
      await call.answer(
        words: 'I will ask first.${begun ? ' The boat is moored.' : ''}',
        more: true,
      );
      call.tts.emitWordProgress(0, 6);
      await pumpEventQueue();
      check(call.state.spokenResponse).isEmpty();
      check(call.state.spokenWordStart).isNull();

      call.tts.emitChunkStarted(begun ? 1 : 0);
      await pumpEventQueue();
      check(call.state.spokenResponse)
          .equals(begun ? 'The boat is moored.' : 'I will ask first.');
    });
  }

  for (final (where, waits) in [
    (
      'Hermes',
      {
        'transport': kHermesTransport,
        kHermesApprovalMeta: {'state': 'pending', 'approvalId': 'x'},
      },
    ),
    (
      'a Direct connection',
      {
        kDirectMcpApprovalMetadataKey: {'state': 'pending', 'id': 'x'},
      },
    ),
  ]) {
    test('an answer of $where waits until it is stopped in the chat, also where '
        'nobody here writes it any more', () async {
      final call = await asked();
      Future<void> shows({required bool streaming}) async {
        final messages = call.container.read(chatMessagesProvider.notifier);
        messages.updateMessageById(
          'reply',
          (answer) => answer.copyWith(isStreaming: streaming, metadata: waits),
        );
        await pumpEventQueue();
      }

      await shows(streaming: true);
      check(call.state.waitsInChat).isTrue();
      for (final streaming in [false, false, true]) {
        await shows(streaming: streaming);
        check(call.state.waitsInChat).isTrue();
      }
      call.container.read(stoppedAnswersProvider.notifier).add({'reply'});
      await pumpEventQueue();
      check(call.state.waitsInChat).isFalse();
      await shows(streaming: false);
      check(call.state.waitsInChat).isFalse();
      await call.endSpeech();
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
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
