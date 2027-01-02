part of 'chat_voice_mode_controller_test.dart';

/// A call begun by an assistant that has asked its question, and whose answer
/// is [answer], not spoken yet.
Future<_MuteCall> _startOneAnswerCall(
  String answer, {
  bool oneAnswer = true,
  String? model,
}) async {
  final input = _FakeVoiceInputService();
  final tts = _FakeTextToSpeechService()..holdCompletion = true;
  late final ProviderContainer container;
  var turns = 0;
  container = _callContainer(input, null, tts, (
    ref, text, {
    toolIds, contextAttachments, isVoiceMode = false,
    voice, onAssistantPlaceholderCreated, agreed,
  }) async {
    turns++;
    container.read(chatMessagesProvider.notifier)
      ..addMessage(_said('q$turns', 'user', text))
      ..addMessage(_said('a$turns', 'assistant', answer, model));
  });
  addTearDown(container.dispose);
  final controller = container.read(chatVoiceModeControllerProvider.notifier);
  await controller.start(startNewConversation: false, oneAnswer: oneAnswer);
  await input.completeCurrent('When does the ferry leave');
  await _until(() => tts.finishedTexts.isNotEmpty);
  return (container: container, input: input, tts: tts, controller: controller);
}

ChatMessage _said(
  String id,
  String role,
  String content, [
  String? model,
]) => ChatMessage(
  id: id,
  role: role,
  content: content,
  timestamp: DateTime.utc(2026),
  model: model,
);

void _oneAnswerTests() {
  for (final (name, answer, model, over) in [
    (
      'goes on when Hermes asks in a line of its own',
      '::confirm{title="Set a reminder"}',
      '${kHermesModelIdPrefix}agent:default',
      false,
    ),
    (
      'ends when another backend writes such a line',
      '::confirm{title="Set a reminder"}',
      'demo-large',
      true,
    ),
  ]) {
    test('a call for one answer $name', () => onFakeTime(() async {
      final call = await _startOneAnswerCall(answer, model: model);
      call.tts.emitCompleted();
      await Future<void>.delayed(const Duration(seconds: 1));
      check(call.state.isActive).equals(!over);
      await _stopsAtOnce(call.controller);
    }));
  }

  for (final (name, answer, one, ending, over) in [
    ('ends once the answer was spoken', 'At six.', true, 'spoken', true),
    ('goes on where nobody asked for that', 'At six.', false, 'spoken', false),
    ('goes on when the answer asks back', 'Which pier?', true, 'spoken', false),
    ('ends when the answer is stopped', 'Which pier?', true, 'stopped', true),
    ('ends also when it is muted', 'At six.', true, 'muted', true),
  ]) {
    test('a call for one answer $name', () => onFakeTime(() async {
      final call = await _startOneAnswerCall(answer, oneAnswer: one);
      check(call.state.isActive).isTrue();
      if (ending == 'muted') await call.controller.toggleMute();
      if (ending == 'stopped') {
        await call.controller.cancelSpeaking();
      } else {
        call.tts.emitCompleted();
      }
      await Future<void>.delayed(const Duration(seconds: 1));

      check(call.state.isActive).equals(!over);
      check(call.state.errorMessage).isNull();
      check(call.input.isListening).equals(!over);
      // The next answer can end it.
      if (one && !over) {
        call.tts.finishedTexts.clear();
        await call.input.completeCurrent('The north one');
        await _until(() => call.tts.finishedTexts.isNotEmpty);
        await call.controller.cancelSpeaking();
        await Future<void>.delayed(const Duration(seconds: 1));
        check(call.state.isActive).isFalse();
      }
      await _stopsAtOnce(call.controller);
    }));
  }

  test('a call for one answer that can\'t be spoken ends and says why',
      () => onFakeTime(() async {
    final call = await _startOneAnswerCall('At six.');
    call.tts.emitError('No voice.');
    await Future<void>.delayed(const Duration(seconds: 1));
    check(call.state.phase).equals(ChatVoiceModePhase.error);
    check(call.state.errorMessage).equals('No voice.');
    check(call.input.isListening).isFalse();
    await _stopsAtOnce(call.controller);
  }));

  for (final (name, words, then, over) in [
    ('ends after two quiet seconds', 'At six.', null, true),
    ('goes on when the voice asks back', 'Which pier?', null, false),
    ('goes on when the person speaks again', 'At six.', 'speaks', false),
  ]) {
    test('a realtime call for one answer $name', () => fakeAsync((time) {
      final call = _HeldCall();
      unawaited(call.controller.start(
        startNewConversation: false,
        admittedModel: _model,
        oneAnswer: true,
      ));
      time.elapse(const Duration(milliseconds: 1));
      void hear(List<Map<String, dynamic>> events) {
        events.forEach(call.bridge.inbox.add);
        time.elapse(const Duration(milliseconds: 1));
      }

      bool active() =>
          call.container.read(chatVoiceModeControllerProvider).isActive;
      // Nothing was asked yet: silence ends nothing.
      time.elapse(const Duration(seconds: 10));
      check(active()).isTrue();

      hear([
        {
          'type': 'conversation.item.input_audio_transcription.completed',
          'item_id': 'i', 'transcript': 'When does it leave?',
        },
        {
          'type': 'response.created',
          'response': {'id': 'r', 'metadata': {'input_item_id': 'i'}},
        },
        {
          'type': 'response.output_audio_transcript.done',
          'response_id': 'r', 'item_id': 's', 'transcript': words,
        },
        {'type': 'response.done', 'response': {'id': 'r', 'status': 'completed'}},
      ]);
      time.elapse(const Duration(seconds: 1));
      check(active()).isTrue();
      if (then != null) {
        hear([
          {'type': 'input_audio_buffer.speech_started', 'item_id': 'i2'},
        ]);
      }
      time.elapse(const Duration(seconds: 2));
      check(active()).equals(!over);
      unawaited(call.controller.stop());
      time.elapse(const Duration(seconds: 1));
    }));
  }

  test('speech that is lost ends its turn: the call listens on', () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    await call.answer(words: 'The kettle is', more: true);
    check(call.state.phase).equals(ChatVoiceModePhase.speaking);
    // Another reading's stop is not this.
    call.tts._events.add(const TtsCancelled());
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.speaking);

    call.tts._events.add(const TtsCancelled(unasked: true));
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.listening);
    await call.say('and the tea');
    check(call.sent).deepEquals(['is the kettle ready', 'and the tea']);
  });

  for (final (where, waits, answered) in [
    (
      'Hermes',
      {
        'transport': kHermesTransport,
        kHermesApprovalMeta: {'state': 'pending', 'approvalId': 'x'},
      },
      {
        'transport': kHermesTransport,
        kHermesApprovalMeta: {'state': 'approved', 'approvalId': 'x'},
      },
    ),
    (
      'a Direct connection',
      {
        kDirectMcpApprovalMetadataKey: {'state': 'pending', 'id': 'x'},
      },
      {
        kDirectMcpApprovalMetadataKey: {'state': 'allowOnce', 'id': 'x'},
      },
    ),
  ]) {
    test('an answer of $where that waits in the chat: the call says so once, '
        'and shows it for as long', () async {
      final call = await _startQuietCall();
      await call.say('water the garden');
      Future<void> answer(
        Map<String, dynamic> metadata, {
        String words = 'I will ask first.',
        bool more = true,
      }) async {
        call.container.read(chatMessagesProvider.notifier).setMessages([
          ChatMessage(
            id: 'reply',
            role: 'assistant',
            content: words,
            timestamp: DateTime.utc(2026),
            isStreaming: more,
            metadata: metadata,
          ),
        ]);
        await pumpEventQueue();
      }

      await answer(waits);
      await answer(waits);
      check(call.state.waitsInChat).isTrue();
      check(call.state.showsWaiting).isTrue();
      await call.controller.pause();
      check(call.state.showsWaiting).isFalse();
      await call.controller.resume();
      check(call.state.showsWaiting).isTrue();
      check(call.tts.fedTexts).deepEquals(['I will ask first.']);
      final said = call.container.read(coreStringsProvider).voiceCallChatWaits;
      check(call.tts.asides).deepEquals([said]);

      await answer(answered);
      check(call.state.waitsInChat).isFalse();
      await answer(waits);
      check(call.tts.asides).deepEquals([said, said]);
      await answer(answered, words: 'I will ask first. Done.', more: false);
      check(call.tts.finishedTexts).deepEquals(['I will ask first. Done.']);
      await call.endSpeech();
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      check(call.state.waitsInChat).isFalse();
    });
  }

  test('a call stopped while its answer waits in the chat listens', () async {
    final call = await _startQuietCall();
    await call.say('water the garden');
    call.container.read(chatMessagesProvider.notifier).setMessages([
      ChatMessage(
        id: 'reply',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026),
        isStreaming: true,
        metadata: const {
          kDirectMcpApprovalMetadataKey: {'state': 'pending', 'id': 'x'},
        },
      ),
    ]);
    await pumpEventQueue();
    check(call.state.waitsInChat).isTrue();
    await call.controller.cancelSpeaking();
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.listening);
    check(call.state.waitsInChat).isFalse();
  });
}
