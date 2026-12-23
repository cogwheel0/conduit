part of 'chat_voice_mode_controller_test.dart';

void _fillerSoundTests() {
  for (final isFinal in [true, false]) {
    test('a call goes on listening through coughs written as '
        '${isFinal ? 'final' : 'unfinished'} sounds', () async {
      final fake = FakeAsync();
      // A stream's cancel finishes in the root zone, which the fake clock
      // does not run, so the real event queue turns between its steps.
      Future<void> elapse(Duration duration) async {
        for (var i = 0; i < 10; i++) {
          fake.elapse(duration ~/ 10);
          await pumpEventQueue();
        }
      }

      final input = _FakeVoiceInputService();
      final container = fake.run((_) => _callContainer(input));
      addTearDown(container.dispose);
      ChatVoiceModeSnapshot state() =>
          container.read(chatVoiceModeControllerProvider);
      List<String> userMessages() => [
        for (final message in container.read(chatMessagesProvider))
          if (message.role == 'user') message.content,
      ];
      final controller = fake.run(
        (_) => container.read(chatVoiceModeControllerProvider.notifier),
      );
      fake.run((_) => unawaited(controller.start(startNewConversation: false)));
      await elapse(const Duration(seconds: 1));

      Future<void> hear(String transcript, {required bool isFinal}) async {
        fake.run((_) {
          unawaited(input.completeCurrent(transcript, finalResult: isFinal));
          input.completedTranscriptSendable = true;
        });
        await elapse(const Duration(seconds: 3));
      }

      // More of them than the silences that end in "No speech detected".
      for (var i = 1; i <= 6; i++) {
        check(input.beginCalls).equals(i);
        await hear('Ah.', isFinal: isFinal);
        check(state().phase).equals(ChatVoiceModePhase.listening);
        check(state().transcript).isEmpty();
        check(state().errorKind).isNull();
      }
      check(userMessages()).isEmpty();

      await hear('Um, what time is it?', isFinal: true);
      check(userMessages()).deepEquals(['Um, what time is it?']);

      fake.run((_) => unawaited(controller.stop()));
      await elapse(const Duration(seconds: 5));
    });
  }

  test('a cough does not interrupt the reply', () async {
    final call = await _startBargeInCall();
    await _until(() => call.state.phase == ChatVoiceModePhase.speaking);

    await call.input.completeCurrent('Ah.', close: false);
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.speaking);
    check(call.stopGenerationCalls).equals(0);

    await call.input.completeCurrent('wait, stop there', close: false);
    await _until(() => call.userMessages.length == 2);
    check(call.userMessages.last).equals('wait, stop there');
    await call.controller.stop();
  });
}
