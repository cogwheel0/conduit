part of 'chat_voice_mode_controller_test.dart';

/// The call's answer, which waits for the person in the chat or not.
Future<void> _reply(
  _QuietCall call, {
  required bool waits,
  String words = 'I will ask first.',
}) async {
  call.container.read(chatMessagesProvider.notifier).setMessages([
    ChatMessage(
      id: 'reply',
      role: 'assistant',
      content: words,
      timestamp: DateTime.utc(2026),
      isStreaming: waits,
      metadata: {
        kDirectMcpApprovalMetadataKey: {
          'state': waits ? 'pending' : 'allowOnce',
          'id': 'x',
        },
      },
    ),
  ]);
  await pumpEventQueue();
}

void _talkOverTests() {
  group('words said while the answer waits in the chat', () {
    Future<_QuietCall> waiting() async {
      final call = await _startQuietCall(bargeIn: true);
      await call.say('water the garden');
      await _reply(call, waits: true);
      await call.say('and the roses');
      await call.say('and the herbs');
      check(call.state.waitsInChat).isTrue();
      check(call.sent).deepEquals(['water the garden']);
      return call;
    }

    test('go as one message once that was spoken', () async {
      final call = await waiting();
      await _reply(call, waits: false);
      check(call.sent).deepEquals(['water the garden']);
      await call.endSpeech();
      check(call.sent).deepEquals([
        'water the garden',
        'and the roses and the herbs',
      ]);
    });

    test('go out in a call for one answer, too, which ends after theirs',
        () async {
      final call = _QuietCall(bargeIn: true);
      await call.controller.start(startNewConversation: false, oneAnswer: true);
      await call.say('water the garden');
      await _reply(call, waits: true);
      await call.say('and the roses');
      await _reply(call, waits: false);
      await call.endSpeech();
      check(call.sent).deepEquals(['water the garden', 'and the roses']);
      check(call.state.phase).equals(ChatVoiceModePhase.sending);

      await call.answer(id: 'next', words: 'Both are done.');
      await call.endSpeech();
      check(call.state.phase).equals(ChatVoiceModePhase.ended);
    });

    test('go with those that talk over it afterwards', () async {
      final call = await waiting();
      await _reply(call, waits: false);
      await call.say('but not the pond');
      check(call.sent).deepEquals([
        'water the garden',
        'and the roses and the herbs but not the pond',
      ]);
    });

    test('are not the call\'s own, heard back', () async {
      final call = await _startQuietCall(bargeIn: true);
      await call.say('water the garden');
      await _reply(call, waits: true);
      call.tts.emitChunkStarted(-1);
      await pumpEventQueue();
      await call.say(
        call.container.read(coreStringsProvider).voiceCallChatWaits,
      );
      await _reply(call, waits: false);
      await call.endSpeech();
      check(call.sent).deepEquals(['water the garden']);
    });
  });

  test(
    'a hold leaves an answer that waits in the chat alone',
    () => onFakeTime(() async {
      final call = _QuietCall();
      await call.controller.start(startNewConversation: false, holdToTalk: true);
      await call.controller.beginTalking();
      await call.say('water the garden');
      await call.controller.endTalking(HoldToTalkEnd.send);
      await _settled();
      check(call.sent).deepEquals(['water the garden']);
      await _reply(call, waits: true);

      final begins = call.input.beginCalls;
      await call.controller.beginTalking();
      await Future<void>.delayed(const Duration(seconds: 1));
      check(call.state.waitsInChat).isTrue();
      check(call.input.beginCalls).equals(begins);
      await _stopsAtOnce(call.controller);
    }),
  );

  for (final (kept, notice) in [
    (true, ChatVoiceModeNotice.wordsWait),
    (false, ChatVoiceModeNotice.transcriptNotSaved),
  ]) {
    test('words that did not go out are told of once as ${notice.name}, and '
        'the call listens on', () async {
      final call = await _startQuietCall(bargeIn: true);
      call.refuses = VoiceWordsNotSent(kept: kept);
      await call.say('and the roses');
      check(call.state.notice).equals(notice);
      check(call.state.noticeCount).equals(1);
      check(call.state.phase).equals(ChatVoiceModePhase.listening);

      call.refuses = null;
      await call.say('and the herbs');
      check(call.sent).deepEquals(['and the herbs']);
      check(call.state.noticeCount).equals(1);
    });
  }
}
