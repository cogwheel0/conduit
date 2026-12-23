part of 'chat_voice_mode_controller_test.dart';

/// A call whose replies and speech are the test's to begin and end.
final class _QuietCall {
  _QuietCall() {
    container = _callContainer(input, null, tts, (
      ref,
      text, {
      toolIds,
      contextAttachments,
      isVoiceMode = false,
      voice,
      onAssistantPlaceholderCreated,
    }) async {
      sent.add(text);
    });
    addTearDown(container.dispose);
  }

  final input = _FakeVoiceInputService();
  final tts = _FakeTextToSpeechService()..holdCompletion = true;
  final sent = <String>[];
  late final ProviderContainer container;

  ChatVoiceModeController get controller =>
      container.read(chatVoiceModeControllerProvider.notifier);
  ChatVoiceModeSnapshot get state =>
      container.read(chatVoiceModeControllerProvider);

  Future<void> say(String words) async {
    await input.completeCurrent(words, close: false);
    await pumpEventQueue();
  }

  /// The whole reply arrives, and its speech begins unless the call holds it.
  Future<void> answer() async {
    container.read(chatMessagesProvider.notifier).addMessage(
          ChatMessage(
            id: 'reply',
            role: 'assistant',
            content: 'The kettle is ready.',
            timestamp: DateTime.utc(2026),
          ),
        );
    await pumpEventQueue();
  }

  Future<void> endSpeech() async {
    tts.emitCompleted();
    await pumpEventQueue();
  }
}

Future<_QuietCall> _startQuietCall() async {
  final call = _QuietCall();
  await call.controller.start(startNewConversation: false);
  return call;
}

void _pauseTests() {
  for (final (name, act, undo, phase) in [
    (
      'a pause',
      (ChatVoiceModeController c) => c.pause(),
      (ChatVoiceModeController c) => c.resume(),
      ChatVoiceModePhase.paused,
    ),
    (
      'a mute',
      (ChatVoiceModeController c) => c.toggleMute(),
      (ChatVoiceModeController c) => c.toggleMute(),
      ChatVoiceModePhase.muted,
    ),
  ]) {
    test('a reply that ends while $name takes hold opens no microphone',
        () async {
      final call = await _startQuietCall();
      await call.say('is the kettle ready');
      await call.answer();
      check(call.state.phase).equals(ChatVoiceModePhase.speaking);
      final begins = call.input.beginCalls;
      final gate = call.input.nextStopListeningGate = Completer<void>();
      final acting = act(call.controller);
      await pumpEventQueue();
      check(call.input.nextStopListeningGate).isNull();

      await call.endSpeech();
      gate.complete();
      await acting;
      await pumpEventQueue();

      check(call.state.phase).equals(phase);
      check(call.input.beginCalls).equals(begins);
      check(call.input.isListening).isFalse();

      await undo(call.controller);
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      check(call.input.isListening).isTrue();
      await call.controller.stop();
    });

    test('$name while the words are on their way stays', () async {
      final call = await _startQuietCall();
      final gate = call.input.nextResponseWaitHandoffGate = Completer<void>();
      await call.say('is the kettle ready');
      check(call.input.nextResponseWaitHandoffGate).isNull();
      check(call.state.phase).equals(ChatVoiceModePhase.listening);

      await act(call.controller);
      gate.complete();
      await pumpEventQueue();

      check(call.sent).deepEquals(['is the kettle ready']);
      check(call.state.phase).equals(phase);
      check(call.input.isListening).isFalse();

      // A mute closes only the microphone. A pause holds the reply too.
      final paused = phase == ChatVoiceModePhase.paused;
      final audio = call.container.read(voiceAudioSessionProvider)
          as _FakeChatVoiceAudioSessionCoordinator;
      check(audio.responseWaitCallIds).length.equals(paused ? 0 : 1);
      await call.answer();
      check(call.state.phase).equals(phase);
      check(call.tts.fedTexts.isEmpty).equals(paused);
      check(call.tts.finishedTexts.isEmpty).equals(paused);

      await undo(call.controller);
      await pumpEventQueue();
      check(call.tts.finishedTexts).deepEquals(['The kettle is ready.']);
      await call.endSpeech();
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      await call.controller.stop();
    });
  }

  for (final during in [true, false]) {
    test(
        'speech that begins ${during ? 'while a pause takes hold' : 'in a '
            'paused call'} is held until Resume', () async {
      final call = await _startQuietCall();
      await call.say('is the kettle ready');
      check(call.state.phase).equals(ChatVoiceModePhase.sending);
      final gate = Completer<void>();
      if (during) call.input.nextStopListeningGate = gate;
      final pausing = call.controller.pause();
      await pumpEventQueue();
      if (!during) {
        await pausing;
        check(call.tts.pauseCalls).equals(1);
      }

      call.tts.emitStarted();
      await pumpEventQueue();
      if (during) gate.complete();
      await pausing;

      check(call.state.phase).equals(ChatVoiceModePhase.paused);
      check(call.state.isSpeaking).isFalse();
      // The engine began after the first pause, so it is told again.
      if (!during) check(call.tts.pauseCalls).equals(2);

      await call.controller.resume();
      check(call.tts.resumeCalls).equals(1);
      check(call.state.phase).equals(ChatVoiceModePhase.speaking);
      await call.controller.stop();
    });
  }

  test('a paused call that is also muted holds the reply', () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    await call.controller.pause();
    await call.controller.toggleMute();

    await call.answer();

    check(call.state.phase).equals(ChatVoiceModePhase.muted);
    check(call.tts.fedTexts).isEmpty();
    check(call.tts.finishedTexts).isEmpty();

    await call.controller.toggleMute();
    check(call.tts.finishedTexts).deepEquals(['The kettle is ready.']);
    await call.controller.stop();
  });

  test('Resume in a call only muted leaves the reply speaking', () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    await call.answer();
    await call.controller.toggleMute();
    check(call.state.canResume).isTrue();
    final begins = call.input.beginCalls;

    await call.controller.resume();

    check(call.state.phase).equals(ChatVoiceModePhase.speaking);
    check(call.state.isMuted).isFalse();
    check(call.input.beginCalls).equals(begins);
    await call.endSpeech();
    check(call.state.phase).equals(ChatVoiceModePhase.listening);
    await call.controller.stop();
  });

  test('a reply that ended in a paused call is not waited for', () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    await call.answer();
    await call.controller.pause();
    await call.endSpeech();
    check(call.state.phase).equals(ChatVoiceModePhase.paused);
    check(call.input.isListening).isFalse();

    await call.controller.resume();

    check(call.state.phase).equals(ChatVoiceModePhase.listening);
    check(call.input.isListening).isTrue();
    await call.controller.stop();
  });

  test('a reply that ends while Resume takes hold is listened after', () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    await call.answer();
    await call.controller.pause();
    final gate = call.tts.resumeGate = Completer<void>();
    final resuming = call.controller.resume();
    await pumpEventQueue();
    check(call.tts.resumeCalls).equals(1);

    await call.endSpeech();
    gate.complete();
    await resuming;
    await pumpEventQueue();

    check(call.state.phase).equals(ChatVoiceModePhase.listening);
    check(call.state.isSpeaking).isFalse();
    check(call.input.isListening).isTrue();
    await call.controller.stop();
  });

  test('Stop Speaking as the reply ends listens once', () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    await call.answer();
    final begins = call.input.beginCalls;
    final gate = call.input.nextStopListeningGate = Completer<void>();
    await call.endSpeech();
    check(call.state.canStopSpeaking).isTrue();

    final skipping = call.controller.cancelSpeaking();
    await pumpEventQueue();
    gate.complete();
    await skipping;
    await pumpEventQueue();

    check(call.state.phase).equals(ChatVoiceModePhase.listening);
    check(call.input.isListening).isTrue();
    check(call.input.beginCalls).equals(begins + 1);
    await call.controller.stop();
  });

  for (final (name, act, phase) in [
    (
      'a pause',
      (ChatVoiceModeController c) => c.pause(),
      ChatVoiceModePhase.paused,
    ),
    (
      'a mute',
      (ChatVoiceModeController c) => c.toggleMute(),
      ChatVoiceModePhase.muted,
    ),
    (
      'hanging up',
      (ChatVoiceModeController c) => c.stop(),
      ChatVoiceModePhase.ended,
    ),
  ]) {
    test('$name while the microphone opens after a reply closes it', () async {
      final call = await _startQuietCall();
      await call.say('is the kettle ready');
      await call.answer();
      final gate = call.input.nextBeginListeningGate = Completer<void>();
      await call.endSpeech();
      check(call.input.nextBeginListeningGate).isNull();

      final acting = act(call.controller);
      await pumpEventQueue();
      gate.complete();
      await acting;
      await pumpEventQueue();

      check(call.state.phase).equals(phase);
      check(call.input.isListening).isFalse();
      await call.controller.stop();
    });
  }

  test('hanging up while the words are on their way sends nothing', () async {
    final call = await _startQuietCall();
    final gate = call.input.nextResponseWaitHandoffGate = Completer<void>();
    await call.say('is the kettle ready');

    final ending = call.controller.stop();
    await pumpEventQueue();
    gate.complete();
    await ending;
    await pumpEventQueue();

    check(call.state.phase).equals(ChatVoiceModePhase.ended);
    check(call.sent).isEmpty();
    check(call.tts.startedStreaming).isFalse();
    check(call.input.isListening).isFalse();
  });

  test('hanging up as the reply ends opens no microphone', () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    await call.answer();
    final begins = call.input.beginCalls;
    final gate = call.input.nextStopListeningGate = Completer<void>();
    await call.endSpeech();

    final ending = call.controller.stop();
    await pumpEventQueue();
    gate.complete();
    await ending;
    await pumpEventQueue();

    check(call.state.phase).equals(ChatVoiceModePhase.ended);
    check(call.input.beginCalls).equals(begins);
    check(call.input.isListening).isFalse();
  });

  test('a pause while the microphone waits to try again keeps it closed',
      () async {
    void Function()? tryAgain;
    await runZoned(
      () async {
        final call = await _startQuietCall();
        final begins = call.input.beginCalls;
        // Nothing heard: the call listens again after a moment.
        await call.input.completeCurrent('');
        await pumpEventQueue();
        final gate = call.input.nextStopListeningGate = Completer<void>();
        final pausing = call.controller.pause();
        await pumpEventQueue();

        tryAgain!();
        await pumpEventQueue();
        gate.complete();
        await pausing;
        await pumpEventQueue();

        check(call.state.phase).equals(ChatVoiceModePhase.paused);
        check(call.input.beginCalls).equals(begins);
        check(call.input.isListening).isFalse();
        await call.controller.stop();
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, run) {
          if (duration != const Duration(milliseconds: 250)) {
            return parent.createTimer(zone, duration, run);
          }
          tryAgain = run;
          return parent.createTimer(zone, Duration.zero, () {});
        },
      ),
    );
  });
}
