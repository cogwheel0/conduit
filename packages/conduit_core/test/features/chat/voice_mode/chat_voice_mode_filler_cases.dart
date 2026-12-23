part of 'chat_voice_mode_controller_test.dart';

/// Runs [body] on fake time. A stream's cancel finishes in the root zone,
/// which the fake clock does not run, so the real event queue turns between
/// its steps.
Future<void> _onFakeTime(Future<void> Function() body) async {
  final fake = FakeAsync();
  var done = false;
  (Object, StackTrace)? failed;
  fake.run((_) {
    body().then<void>(
      (_) => done = true,
      onError: (Object error, StackTrace stack) {
        failed = (error, stack);
        done = true;
      },
    );
  });
  while (!done && fake.elapsed < const Duration(minutes: 2)) {
    fake.elapse(const Duration(milliseconds: 100));
    await pumpEventQueue();
  }
  if (failed case (final error, final stack)) {
    Error.throwWithStackTrace(error, stack);
  }
  check(because: 'finished within two minutes', done).isTrue();
}

void _fillerSoundTests() {
  for (final isFinal in [true, false]) {
    test('a call goes on listening through coughs written as '
        '${isFinal ? 'final' : 'unfinished'} sounds, and then allows as many '
        'silences as ever', () => _onFakeTime(() async {
      final input = _FakeVoiceInputService();
      final container = _callContainer(input);
      addTearDown(container.dispose);
      ChatVoiceModeSnapshot state() =>
          container.read(chatVoiceModeControllerProvider);
      Future<void> hear(String transcript, {required bool isFinal}) async {
        await input.completeCurrent(transcript, finalResult: isFinal);
        await Future<void>.delayed(const Duration(seconds: 3));
      }

      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );
      await controller.start(startNewConversation: false);

      // More of them than the silences that end in "No speech detected".
      for (var i = 1; i <= 6; i++) {
        check(input.beginCalls).equals(i);
        await hear('Ah.', isFinal: isFinal);
        check(state().phase).equals(ChatVoiceModePhase.listening);
        check(state().transcript).isEmpty();
      }
      for (var i = 1; i <= 4; i++) {
        await hear('', isFinal: false);
        check(because: 'silence $i', state().phase)
            .equals(ChatVoiceModePhase.listening);
      }
      check(
        container.read(chatMessagesProvider).where((m) => m.role == 'user'),
      ).isEmpty();

      await hear('', isFinal: false);
      check(state().errorKind).equals(ChatVoiceModeError.noSpeech);
      await controller.stop();
    }));
  }

  test('a cough does not interrupt the reply, and words after it do',
      () => _onFakeTime(() async {
    final call = await _startBargeInCall();
    await _until(() => call.state.phase == ChatVoiceModePhase.speaking);

    await call.input.completeCurrent('Ah.', close: false);
    await Future<void>.delayed(const Duration(seconds: 1));
    check(call.state.phase).equals(ChatVoiceModePhase.speaking);
    check(call.stopGenerationCalls).equals(0);

    await call.input.completeCurrent('Um, stop there', close: false);
    await _until(() => call.userMessages.length == 2);
    check(call.userMessages.last).equals('Um, stop there');
    await call.controller.stop();
  }));
}
