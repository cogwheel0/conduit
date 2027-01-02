part of 'chat_voice_mode_controller_test.dart';

/// [source], whose cancel finishes in the zone that cancels. A broadcast
/// stream's own finishes in the root zone, which fake time does not run.
Stream<T> _cancelledInZone<T>(Stream<T> source) => Stream.multi((listener) {
  final subscription = source.listen(
    listener.addSync,
    onError: listener.addErrorSync,
    onDone: listener.closeSync,
  );
  listener.onCancel = () async => unawaited(subscription.cancel());
});

/// Ends the call, which waits for every stream it listened to. One that never
/// finished would hold it up until a timeout.
Future<void> _stopsAtOnce(ChatVoiceModeController controller) async {
  final from = clock.now();
  await controller.stop();
  check(clock.now()).equals(from);
}

extension on _FakeVoiceInputService {
  /// [text] from this device's recognizer, listening in [language].
  Future<void> hearOnDevice(String text, String language) async {
    _transcriptController!.add(
      VoiceTranscriptEvent(text: text, isFinal: true, language: language),
    );
    await Future<void>.delayed(const Duration(seconds: 1));
  }
}

void _fillerSoundTests() {
  test('a sound in the language of the device\'s recognizer neither interrupts '
      'the reply nor is sent, also when it ends the listen',
      () => onFakeTime(() async {
    final call = await _startBargeInCall();
    await _until(() => call.state.phase == ChatVoiceModePhase.speaking);

    await call.input.hearOnDevice('Oh.', 'en-US');
    await call.input.hearOnDevice('Ähm.', 'de-DE');
    call.input
      ..completedTranscriptSendable = true
      ..willUseNativeLocalSttOverride = true;
    await call.input.closeCurrent();
    await Future<void>.delayed(const Duration(seconds: 3));
    check(call.state.phase).equals(ChatVoiceModePhase.speaking);
    check(call.stopGenerationCalls).equals(0);
    check(call.userMessages).length.equals(1);

    // No sound in German, and a turn as a server's words are.
    await call.input.hearOnDevice('Eh.', 'de-DE');
    await _until(() => call.userMessages.length == 2);
    check(call.userMessages.last).equals('Eh.');
    await _stopsAtOnce(call.controller);
  }));

  for (final isFinal in [true, false]) {
    test('a call goes on listening through coughs written as '
        '${isFinal ? 'final' : 'unfinished'} sounds, and then allows as many '
        'silences as ever', () => onFakeTime(() async {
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
      await _stopsAtOnce(controller);
    }));
  }

  test('a cough before the microphone is muted still ends the silences '
      'counted before it', () => onFakeTime(() async {
    final input = _FakeVoiceInputService();
    final container = _callContainer(input);
    addTearDown(container.dispose);
    final controller = container.read(chatVoiceModeControllerProvider.notifier);
    Future<ChatVoiceModePhase> afterSilence() async {
      await input.completeCurrent('', finalResult: false);
      await Future<void>.delayed(const Duration(seconds: 3));
      return container.read(chatVoiceModeControllerProvider).phase;
    }

    await controller.start(startNewConversation: false);
    for (var i = 1; i <= 4; i++) {
      check(await afterSilence()).equals(ChatVoiceModePhase.listening);
    }
    await input.completeCurrent('Ah.', close: false);
    await Future<void>.delayed(const Duration(seconds: 1));
    await controller.toggleMute();
    await controller.toggleMute();

    check(await afterSilence()).equals(ChatVoiceModePhase.listening);
  }));

  test('a cough does not interrupt the reply, and words after it do',
      () => onFakeTime(() async {
    final call = await _startBargeInCall();
    await _until(() => call.state.phase == ChatVoiceModePhase.speaking);

    await call.input.completeCurrent('Ah.', close: false);
    await Future<void>.delayed(const Duration(seconds: 1));
    check(call.state.phase).equals(ChatVoiceModePhase.speaking);
    check(call.stopGenerationCalls).equals(0);

    // Also when each ends its listen, and more often than silences may.
    call.input.willUseNativeLocalSttOverride = true;
    for (var i = 0; i < 6; i++) {
      await call.input.completeCurrent('Ah.', finalResult: i.isEven);
      await Future<void>.delayed(const Duration(seconds: 3));
      check(because: 'cough $i', call.input.isListening).isTrue();
    }
    check(call.state.phase).equals(ChatVoiceModePhase.speaking);
    check(call.stopGenerationCalls).equals(0);

    await call.input.completeCurrent('Um, stop there', close: false);
    await _until(() => call.userMessages.length == 2);
    check(call.userMessages.last).equals('Um, stop there');
    await _stopsAtOnce(call.controller);
  }));

  test('a cough under the reply is no silence either when its listen ends only '
      'after the reply', () => onFakeTime(() async {
    final call = await _startBargeInCall();
    await _until(() => call.state.phase == ChatVoiceModePhase.speaking);
    await call.input.completeCurrent('Ah.', close: false);
    call.tts.emitCompleted();
    await _until(() => call.state.phase == ChatVoiceModePhase.listening);
    call.input.completedTranscriptSendable = false;
    await call.input.closeCurrent();
    await Future<void>.delayed(const Duration(seconds: 3));

    for (var i = 1; i <= 4; i++) {
      await call.input.completeCurrent('', finalResult: false);
      await Future<void>.delayed(const Duration(seconds: 3));
      check(because: 'silence $i', call.state.phase)
          .equals(ChatVoiceModePhase.listening);
    }
    await _stopsAtOnce(call.controller);
  }));

  test('a call whose recognizer no longer begins does not say that nobody '
      'spoke', () => onFakeTime(() async {
    final call = await _startQuietCall();
    for (var listen = 0; listen < 5; listen++) {
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      call.input.lastListenFailure = const VoiceInputDeviceFailedException(
        'synthetic',
        serverTakesSpeech: false,
      );
      await call.input.closeCurrent();
      await Future<void>.delayed(const Duration(seconds: 3));
    }
    check(call.state.phase).equals(ChatVoiceModePhase.paused);
    check(call.state.errorKind).equals(ChatVoiceModeError.onDeviceSttFailed);
    await _stopsAtOnce(call.controller);
  }));

  test('a cough before words that were sent does not excuse the silences '
      'after them', () => onFakeTime(() async {
    final call = await _startBargeInCall();
    await _until(() => call.state.phase == ChatVoiceModePhase.speaking);
    await call.input.completeCurrent('Ah.', close: false);
    await Future<void>.delayed(const Duration(seconds: 1));
    await call.input.completeCurrent('Um, stop there', close: false);
    await _until(() => call.userMessages.length == 2);
    await _until(() => call.tts.finishedTexts.length == 2);
    call.tts.emitCompleted();
    await _until(() => call.state.phase == ChatVoiceModePhase.listening);

    for (var i = 1; i <= 5; i++) {
      check(because: 'silence $i', call.state.phase)
          .equals(ChatVoiceModePhase.listening);
      await call.input.completeCurrent('', finalResult: false);
      await Future<void>.delayed(const Duration(seconds: 3));
    }
    check(call.state.errorKind).equals(ChatVoiceModeError.noSpeech);
    await _stopsAtOnce(call.controller);
  }));
}

void _answerErrorTests() {
  test('a reply that fails is told without what the server said', () => onFakeTime(() async {
    final call = await _startBargeInCall();
    await call.input.hearOnDevice('Is the kettle on?', 'en-US');
    await _until(() => call.userMessages.length == 2);
    call.container
        .read(chatMessagesProvider.notifier)
        .updateLastMessageWithFunction(
          (message) => message.copyWith(
            error: const ChatMessageError(content: 'No model for that key.'),
          ),
        );
    await _until(() => call.state.errorKind != null);
    check(call.state.errorKind).equals(ChatVoiceModeError.message);
    check(call.state.errorMessage)
        .equals(call.container.read(coreStringsProvider).answerErrorUnknown);
    await _stopsAtOnce(call.controller);
  }));
}
