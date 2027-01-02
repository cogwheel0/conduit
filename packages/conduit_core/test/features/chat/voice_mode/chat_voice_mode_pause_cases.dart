part of 'chat_voice_mode_controller_test.dart';

/// A call whose replies and speech are the test's to begin and end.
final class _QuietCall {
  _QuietCall({bool bargeIn = false, String language = 'en'}) {
    input
      ..nativeLocalStt = bargeIn
      ..willUseNativeLocalSttOverride = bargeIn;
    container = _callContainer(
      input,
      null,
      tts,
      (
        ref,
        text, {
        toolIds,
        contextAttachments,
        isVoiceMode = false,
        voice,
        onAssistantPlaceholderCreated,
        agreed,
      }) async {
        if (refuses case final error?) throw error;
        sent.add(text);
      },
      AppSettings(voiceBargeInEnabled: bargeIn),
      null,
      language,
    );
    addTearDown(container.dispose);
  }

  final input = _FakeVoiceInputService();
  final tts = _FakeTextToSpeechService()..holdCompletion = true;
  final sent = <String>[];

  /// What the next send throws instead.
  Object? refuses;
  late final ProviderContainer container;

  _FakeChatVoiceAudioSessionCoordinator get audio =>
      container.read(voiceAudioSessionProvider)
          as _FakeChatVoiceAudioSessionCoordinator;
  ChatVoiceModeController get controller =>
      container.read(chatVoiceModeControllerProvider.notifier);
  ChatVoiceModeSnapshot get state =>
      container.read(chatVoiceModeControllerProvider);

  Future<void> say(String words) async {
    await input.completeCurrent(words, close: false);
    await pumpEventQueue();
  }

  /// The whole reply arrives, and its speech begins unless the call holds it.
  Future<void> answer({
    String id = 'reply',
    String words = 'The kettle is ready.',
    bool more = false,
  }) async {
    final messages = container.read(chatMessagesProvider.notifier);
    messages.setMessages([
      for (final message in container.read(chatMessagesProvider))
        if (message.id != id) message,
      ChatMessage(
        id: id,
        role: 'assistant',
        content: words,
        timestamp: DateTime.utc(2026),
        isStreaming: more,
      ),
    ]);
    await pumpEventQueue();
  }

  Future<void> endSpeech() async {
    tts.emitCompleted();
    await pumpEventQueue();
  }
}

Future<_QuietCall> _startQuietCall({bool bargeIn = false}) async {
  final call = _QuietCall(bargeIn: bargeIn);
  await call.controller.start(startNewConversation: false);
  return call;
}

/// Moves [clock] on by [time] and lets what follows happen. The end of a
/// stream's subscription completes in the root zone, so both zones take turns.
Future<void> _elapse(FakeAsync clock, [Duration time = Duration.zero]) async {
  clock.elapse(time);
  for (var turn = 0; turn < 20; turn++) {
    await pumpEventQueue(times: 2);
    clock.flushMicrotasks();
  }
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
      final call = await _startQuietCall(bargeIn: true);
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
      check(call.audio.responseWaitCapturing).equals(!paused);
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

  test('a pause silences the reply whatever the microphone does', () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    await call.answer();
    check(call.state.phase).equals(ChatVoiceModePhase.speaking);
    final gate = call.input.nextStopListeningGate = Completer<void>();
    call.audio.throwOnResponseWaitEnd = true;

    final pausing = call.controller.pause();
    await pumpEventQueue();
    check(call.input.nextStopListeningGate).isNull();
    check(call.tts.pauseCalls).equals(1);

    gate.complete();
    await pausing;
    check(call.state.phase).equals(ChatVoiceModePhase.paused);
    call.audio.throwOnResponseWaitEnd = false;
    await call.controller.stop();
  });

  for (final asked in [false, true]) {
    test(
        asked
            ? 'hearing nothing under a reply only ends Barge In for it'
            : 'a call that paused itself, having heard nothing, says why until '
                  'it is resumed', () async {
      final clock = FakeAsync();
      late final _QuietCall call;
      clock.run(
        (_) =>
            unawaited(_startQuietCall(bargeIn: true).then((it) => call = it)),
      );
      await _elapse(clock);
      if (asked) {
        clock.run((_) => unawaited(call.say('is the kettle ready')));
        await _elapse(clock);
      }
      // It listens again after each, at most 2 s later, four times.
      for (var empty = 0; empty < 5; empty++) {
        clock.run((_) => unawaited(call.input.completeCurrent('')));
        await _elapse(clock, const Duration(seconds: 2));
      }
      check(call.input.isListening).isFalse();
      if (asked) {
        check(call.state.phase).equals(ChatVoiceModePhase.sending);
        check(call.state.errorKind).isNull();
        check(call.audio.responseWaitCapturing).isTrue();
        clock.run((_) => unawaited(call.answer()));
        await _elapse(clock);
        check(call.tts.finishedTexts).deepEquals(['The kettle is ready.']);
        clock.run((_) => unawaited(call.endSpeech()));
      } else {
        check(call.state.phase).equals(ChatVoiceModePhase.paused);
        check(call.state.errorKind).equals(ChatVoiceModeError.noSpeech);
        clock.run((_) => unawaited(call.controller.resume()));
      }
      await _elapse(clock);
      check(call.state.errorKind).isNull();
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      check(call.input.isListening).isTrue();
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
    final clock = FakeAsync();
    late final _QuietCall call;
    clock.run((_) => unawaited(_startQuietCall().then((it) => call = it)));
    await _elapse(clock);
    final begins = call.input.beginCalls;
    // Nothing heard: the call listens again after 250 ms.
    clock.run((_) => unawaited(call.input.completeCurrent('')));
    await _elapse(clock, const Duration(milliseconds: 100));
    final gate = call.input.nextStopListeningGate = Completer<void>();
    clock.run((_) => unawaited(call.controller.pause()));
    await _elapse(clock, const Duration(milliseconds: 500));
    gate.complete();
    await _elapse(clock);

    check(call.state.phase).equals(ChatVoiceModePhase.paused);
    check(call.input.beginCalls).equals(begins);
    check(call.input.isListening).isFalse();
  });

  test('a stream that ends under a reply opens again, for Barge In', () async {
    final clock = FakeAsync();
    late final _QuietCall call;
    clock.run(
      (_) => unawaited(_startQuietCall(bargeIn: true).then((it) => call = it)),
    );
    await _elapse(clock);
    clock.run((_) => unawaited(call.say('is the kettle ready')));
    await _elapse(clock);
    clock.run((_) => unawaited(call.answer()));
    await _elapse(clock);
    check(call.state.phase).equals(ChatVoiceModePhase.speaking);

    clock.run((_) => unawaited(call.input.completeCurrent('')));
    await _elapse(clock, const Duration(milliseconds: 250));
    check(call.input.isListening).isTrue();
    check(call.state.phase).equals(ChatVoiceModePhase.speaking);

    clock.run((_) => unawaited(call.say('and the teapot')));
    await _elapse(clock);
    check(call.sent).deepEquals(['is the kettle ready', 'and the teapot']);
  });

  test('a reply that ends as a mute hands the microphone over captures nothing',
      () async {
    final call = await _startQuietCall(bargeIn: true);
    await call.say('is the kettle ready');
    await call.answer();
    final gate = call.input.nextResponseWaitHandoffGate = Completer<void>();
    final muting = call.controller.toggleMute();
    await pumpEventQueue();
    check(call.input.nextResponseWaitHandoffGate).isNull();

    await call.endSpeech();
    gate.complete();
    await muting;
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.muted);
    check(call.audio.responseWaitCapturing).isFalse();
    check(call.input.isListening).isFalse();
    await call.controller.stop();
  });

  for (final (name, act, phase) in [
    (
      'Pause',
      (ChatVoiceModeController c) => c.pause(),
      ChatVoiceModePhase.paused,
    ),
    (
      'Mute',
      (ChatVoiceModeController c) => c.toggleMute(),
      ChatVoiceModePhase.muted,
    ),
    (
      'hanging up',
      (ChatVoiceModeController c) => c.stop(),
      ChatVoiceModePhase.ended,
    ),
  ]) {
    test('$name does not wait for the microphone Resume is opening', () async {
      final call = await _startQuietCall(bargeIn: true);
      await call.say('is the kettle ready');
      await call.answer();
      await call.controller.pause();
      final gate = call.input.nextBeginListeningGate = Completer<void>();
      final resuming = call.controller.resume();
      await pumpEventQueue();
      check(call.input.nextBeginListeningGate).isNull();

      await act(call.controller);
      check(call.state.phase).equals(phase);
      gate.complete();
      await resuming;
      await pumpEventQueue();
      check(call.input.isListening).isFalse();
      await call.controller.stop();
    });
  }

  for (final muted in [false, true]) {
    test(
        'a call the system interrupts${muted ? ', muted,' : ''} waits, and goes '
        'on when it is given back', () async {
      final call = await _startQuietCall(bargeIn: true);
      await call.say('is the kettle ready');
      await call.answer();
      if (muted) await call.controller.toggleMute();
      final begins = call.input.beginCalls;

      call.audio.interruptionEvents.add(true);
      await pumpEventQueue();
      check(call.state.phase).equals(
        muted ? ChatVoiceModePhase.muted : ChatVoiceModePhase.paused,
      );
      check(call.tts.pauseCalls).equals(1);
      check(call.input.isListening).isFalse();
      check(call.audio.responseWaitCapturing).isFalse();
      check(call.input.beginCalls).equals(begins);

      call.audio.interruptionEvents.add(false);
      await pumpEventQueue();
      check(call.tts.resumeCalls).equals(1);
      check(call.input.isListening).equals(!muted);
      check(call.audio.responseWaitCapturing).equals(muted);
      check(call.state.phase).equals(
        muted ? ChatVoiceModePhase.muted : ChatVoiceModePhase.speaking,
      );
      check(call.state.errorMessage).isNull();
      await call.controller.stop();
    });
  }

  test('a mute while a stuck player stops for Barge In closes the microphone',
      () async {
    final call = await _startQuietCall(bargeIn: true);
    await call.say('is the kettle ready');
    await call.answer();
    final gate = call.tts.firstStopStreamingGate = Completer<void>();
    await call.say('and the teapot');
    check(call.tts.stopStreamingCalls).equals(1);
    await call.controller.toggleMute();
    gate.complete();
    await pumpEventQueue();
    check(call.input.isListening).isFalse();
    check(call.audio.responseWaitCapturing).isFalse();
    await call.controller.stop();
  });

  for (final bargeIn in [false, true]) {
    test('hanging up closes the microphone though the player is stuck'
        '${bargeIn ? ', with Barge In' : ''}', () async {
      final call = await _startQuietCall(bargeIn: bargeIn);
      await call.say('is the kettle ready');
      await call.answer();
      check(call.input.isListening || call.audio.responseWaitCapturing)
          .isTrue();
      final gate = call.tts.firstStopStreamingGate = Completer<void>();
      final stopping = call.controller.stop();
      await pumpEventQueue();
      check(call.input.isListening).isFalse();
      check(call.audio.responseWaitCapturing).isFalse();
      gate.complete();
      await stopping;
    });
  }

  test('a reply that ends while the microphone opens under it shows listening',
      () async {
    final call = await _startQuietCall(bargeIn: true);
    await call.say('is the kettle ready');
    await call.answer();
    await call.controller.toggleMute();
    final gate = call.input.nextBeginListeningGate = Completer<void>();
    final unmuting = call.controller.toggleMute();
    await pumpEventQueue();
    await call.endSpeech();
    gate.complete();
    await unmuting;
    await pumpEventQueue();
    check(call.input.isListening).isTrue();
    check(call.state.phase).equals(ChatVoiceModePhase.listening);
    await call.controller.stop();
  });

  test('a call held by the system as it starts opens no microphone until it is '
      'given back', () async {
    final call = _QuietCall();
    final gate = call.input.nextBeginListeningGate = Completer<void>();
    final starting = call.controller.start(startNewConversation: false);
    for (var turn = 0; turn < 5; turn++) {
      await pumpEventQueue();
    }
    check(call.input.nextBeginListeningGate).isNull();
    call.audio.interruptionEvents.add(true);
    await pumpEventQueue();
    // The first listen is still opening, and may fail for it.
    gate.completeError(StateError('the microphone is taken'));
    check(await starting).equals(ChatVoiceModeStartResult.started);
    check(call.state.phase).equals(ChatVoiceModePhase.paused);
    check(call.state.errorMessage).isNull();
    check(call.input.isListening).isFalse();

    call.audio.interruptionEvents.add(false);
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.listening);
    check(call.input.isListening).isTrue();
    await call.controller.stop();
  });

  test('a call goes on when interruptions cannot be watched', () async {
    final call = await _startQuietCall();
    call.audio.interruptionEvents.addError(StateError('no audio session'));
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.listening);
    await call.controller.stop();
  });

  test('a reply held again on its way back stays quiet', () async {
    final call = await _startQuietCall(bargeIn: true);
    await call.say('is the kettle ready');
    call.tts.emitStarted();
    await pumpEventQueue();
    await call.controller.pause();
    await call.answer();
    final gate = call.tts.nextFinishGate = Completer<void>();
    final resuming = call.controller.resume();
    await pumpEventQueue();
    check(call.tts.nextFinishGate).isNull();

    call.audio.interruptionEvents.add(true);
    await pumpEventQueue();
    gate.complete();
    await resuming;
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.paused);
    check(call.tts.resumeCalls).equals(0);
    await call.controller.stop();
  });

  test('hanging up as the words wait to go sends and says nothing', () async {
    final call = await _startQuietCall();
    final gate = call.input.nextResponseWaitHandoffGate = Completer<void>();
    await call.say('is the kettle ready');
    check(call.input.nextResponseWaitHandoffGate).isNull();
    // The call waits behind a speaker change that never ends.
    final route = call.audio.speakerphoneGate = Completer<void>();
    final switching = call.controller.toggleSpeakerphone();
    await pumpEventQueue();

    final stopping = call.controller.stop();
    await pumpEventQueue();
    gate.complete();
    await pumpEventQueue();
    check(call.sent).isEmpty();
    check(call.tts.startedStreaming).isFalse();
    route.complete();
    await switching;
    await stopping;
    check(call.sent).isEmpty();
    check(call.state.phase).equals(ChatVoiceModePhase.ended);
  });

  test('the call keeps its audio until a hung up reply has stopped', () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    await call.answer();
    final stopped = call.tts.stopGate = Completer<void>();
    final stopping = call.controller.stop();
    await pumpEventQueue();
    check(call.audio.deactivateCalls).equals(0);
    stopped.complete();
    await stopping;
    check(call.audio.deactivateCalls).equals(1);
  });

  test('hanging up stops the reply though the call is still busy', () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    await call.answer();
    final route = call.audio.speakerphoneGate = Completer<void>();
    final switching = call.controller.toggleSpeakerphone();
    await pumpEventQueue();
    final stops = call.tts.stopCalls;
    final stopping = call.controller.stop();
    await pumpEventQueue();
    check(call.tts.stopCalls).equals(stops + 1);
    check(call.audio.responseWaitCapturing).isFalse();
    route.complete();
    await switching;
    await stopping;
  });

  test('Pause on a muted call leaves the reply speaking', () async {
    final call = await _startQuietCall(bargeIn: true);
    await call.say('is the kettle ready');
    await call.answer();
    await call.controller.toggleMute();
    final pauses = call.tts.pauseCalls;
    await call.controller.pause();
    await pumpEventQueue();
    check(call.tts.pauseCalls).equals(pauses);
    check(call.state.phase).equals(ChatVoiceModePhase.muted);
    await call.controller.stop();
  });

  test('a reply on its way back as the call fails is not resumed', () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    call.tts.emitStarted();
    await pumpEventQueue();
    await call.controller.pause();
    await call.answer();
    final gate = call.tts.nextFinishGate = Completer<void>();
    final resuming = call.controller.resume();
    await pumpEventQueue();
    check(call.tts.nextFinishGate).isNull();
    call.audio.responseCaptureFailureEvents.add(StateError('route lost'));
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.error);
    gate.complete();
    await resuming;
    await pumpEventQueue();
    check(call.tts.resumeCalls).equals(0);
  });

  test('a call given back shows the reply that goes on, though it is busy',
      () async {
    final call = await _startQuietCall();
    await call.say('is the kettle ready');
    await call.answer();
    call.audio.interruptionEvents.add(true);
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.paused);
    final route = call.audio.speakerphoneGate = Completer<void>();
    final switching = call.controller.toggleSpeakerphone();
    await pumpEventQueue();
    call.audio.interruptionEvents.add(false);
    await pumpEventQueue();
    check(call.tts.resumeCalls).equals(1);
    check(call.state.phase).equals(ChatVoiceModePhase.speaking);
    route.complete();
    await switching;
    await call.controller.stop();
  });

  test('words sent once are not sent again when their listen ends', () async {
    final call = await _startQuietCall(bargeIn: true);
    await call.say('is the kettle ready');
    await call.answer();
    // The listen ends just as the reply does, before it is listened on.
    call.input.completedTranscriptSendable = true;
    call.tts.emitCompleted();
    unawaited(call.input.closeCurrent());
    await pumpEventQueue();
    check(call.sent).deepEquals(['is the kettle ready']);
    await call.controller.stop();
  });

  test('an interruption nobody says is over ends with Resume', () async {
    final call = await _startQuietCall();
    call.audio.interruptionEvents.add(true);
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.paused);

    await call.controller.resume();
    check(call.state.phase).equals(ChatVoiceModePhase.listening);
    check(call.input.isListening).isTrue();
    await call.controller.stop();
  });

  test('a call paused by the person stays paused after an interruption',
      () async {
    final call = await _startQuietCall();
    await call.controller.pause();
    call.audio.interruptionEvents
      ..add(true)
      ..add(false);
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.paused);
    check(call.input.isListening).isFalse();
    await call.controller.stop();
  });

  test('a call on hold is given back whole, whatever else was interrupted',
      () async {
    final input = _FakeVoiceInputService();
    final callKit = _AvailableCallKitService();
    final container = _callContainer(input, callKit);
    addTearDown(container.dispose);
    final audio = container.read(voiceAudioSessionProvider)
        as _FakeChatVoiceAudioSessionCoordinator;
    ChatVoiceModePhase phase() =>
        container.read(chatVoiceModeControllerProvider).phase;
    await container
        .read(chatVoiceModeControllerProvider.notifier)
        .start(startNewConversation: false);

    callKit.emit(const VoiceCallKitHoldChanged('call-1', isOnHold: true));
    audio.interruptionEvents.add(true);
    await pumpEventQueue();
    check(phase()).equals(ChatVoiceModePhase.paused);
    check(input.isListening).isFalse();

    callKit.emit(const VoiceCallKitHoldChanged('call-1', isOnHold: false));
    await pumpEventQueue();
    check(phase()).equals(ChatVoiceModePhase.listening);
    check(input.isListening).isTrue();
    await container.read(chatVoiceModeControllerProvider.notifier).stop();
  });

  for (final muted in [false, true]) {
    for (final spoke in [true, false]) {
      test(
          'with barge-in, ${muted ? 'unmute' : 'Resume'} '
          '${spoke ? 'during speech' : 'before speech'} listens through the '
          'reply again', () async {
        final call = await _startQuietCall(bargeIn: true);
        await call.say('is the kettle ready');
        if (spoke) await call.answer();
        final phase = call.state.phase;
        check(phase).equals(
          spoke ? ChatVoiceModePhase.speaking : ChatVoiceModePhase.sending,
        );
        check(call.input.isListening).isTrue();
        final before = call.state;

        if (muted) {
          await call.controller.toggleMute();
        } else {
          await call.controller.pause();
        }
        check(call.input.isListening).isFalse();
        if (muted) {
          await call.controller.toggleMute();
        } else {
          await call.controller.resume();
        }

        check(call.state.phase).equals(phase);
        check(call.state.isSpeaking).equals(before.isSpeaking);
        check(call.state.assistantPreview).equals(before.assistantPreview);
        check(call.state.spokenResponse).equals(before.spokenResponse);
        check(call.input.isListening).isTrue();

        await call.say('and the teapot');
        check(call.sent).deepEquals(['is the kettle ready', 'and the teapot']);
        await call.controller.stop();
      });
    }
  }

  for (final bargeIn in [false, true]) {
    final barge = bargeIn ? ', with barge-in' : '';
    // Barge-in keeps the microphone, so its words have only this wait.
    Future<(_QuietCall, Completer<void>)> sayAndHold() async {
      final call = await _startQuietCall(bargeIn: bargeIn);
      final gate = call.tts.startStreamingGate = Completer<void>();
      await call.say('is the kettle ready');
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      return (call, gate);
    }

    test('Pause then Resume while the words are on their way$barge', () async {
      final (call, gate) = await sayAndHold();
      await call.controller.pause();
      await call.controller.resume();
      check(call.state.phase).equals(ChatVoiceModePhase.sending);

      gate.complete();
      await pumpEventQueue();
      check(call.state.phase).equals(ChatVoiceModePhase.sending);
      check(call.input.isListening).equals(bargeIn);
      await call.answer();
      check(call.state.phase).equals(ChatVoiceModePhase.speaking);
      check(call.input.isListening).equals(bargeIn);

      await call.endSpeech();
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      check(call.input.isListening).isTrue();
      await call.controller.stop();
    });

    test('Pause then Mute while the words are on their way$barge', () async {
      final (call, gate) = await sayAndHold();
      await call.controller.pause();
      await call.controller.toggleMute();
      gate.complete();
      await pumpEventQueue();
      await call.answer();

      check(call.sent).deepEquals(['is the kettle ready']);
      check(call.state.phase).equals(ChatVoiceModePhase.muted);
      check(call.tts.fedTexts).isEmpty();
      check(call.input.isListening).isFalse();

      await call.controller.toggleMute();
      check(call.tts.finishedTexts).deepEquals(['The kettle is ready.']);
      check(call.input.isListening).equals(bargeIn);
      await call.controller.stop();
    });

    test('Mute then unmute while the words are on their way$barge', () async {
      final (call, gate) = await sayAndHold();
      await call.controller.toggleMute();
      await call.controller.toggleMute();
      gate.complete();
      await pumpEventQueue();

      check(call.state.phase).equals(ChatVoiceModePhase.sending);
      check(call.input.isListening).equals(bargeIn);
      await call.answer();
      check(call.state.phase).equals(ChatVoiceModePhase.speaking);
      await call.controller.stop();
    });
  }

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
      'a pause and a resume',
      (ChatVoiceModeController c) => c.pause().then((_) => c.resume()),
      ChatVoiceModePhase.sending,
    ),
  ]) {
    test('$name as the wait for the reply starts keeps the call', () async {
      final call = await _startQuietCall();
      final gate = call.audio.nextResponseWaitGate = Completer<void>();
      await call.say('is the kettle ready');
      check(call.audio.nextResponseWaitGate).isNull();

      await act(call.controller);
      gate.complete();
      await pumpEventQueue();

      check(call.state.errorMessage).isNull();
      check(call.state.phase).equals(phase);
      check(call.sent).deepEquals(['is the kettle ready']);
      await call.controller.stop();
    });
  }

  // Each begins a new turn in another of Resume's waits.
  for (final (name, bargeIn, later) in [
    ('the held words are handed over', true, true),
    ('the wait for a reply starts, the reply just over', false, false),
  ]) {
    test('words said while Resume takes hold end the held reply, as $name',
        () async {
      final call = await _startQuietCall(bargeIn: bargeIn);
      await call.say('is the kettle ready');
      if (later) {
        call.tts.emitStarted();
        await pumpEventQueue();
      } else {
        await call.answer();
      }
      await call.controller.pause();
      if (later) await call.answer();
      final gate = Completer<void>();
      if (later) {
        call.tts.nextFinishGate = gate;
      } else {
        call.audio.nextResponseWaitGate = gate;
      }
      final resuming = call.controller.resume();
      await pumpEventQueue();
      check(call.tts.nextFinishGate).isNull();
      check(call.audio.nextResponseWaitGate).isNull();

      if (!later) await call.endSpeech();
      await call.say('and the teapot');
      check(call.sent).deepEquals(['is the kettle ready', 'and the teapot']);
      gate.complete();
      await resuming;
      await pumpEventQueue();

      check(call.tts.finishedTexts).deepEquals(['The kettle is ready.']);
      // A reply that had begun goes on at once; one still held is dropped.
      check(call.tts.resumeCalls).equals(later ? 0 : 1);
      check(call.state.phase).equals(ChatVoiceModePhase.sending);

      await call.answer(id: 'reply-2', words: 'So is the teapot.');
      check(call.tts.finishedTexts).deepEquals([
        'The kettle is ready.',
        'So is the teapot.',
      ]);
      check(call.state.phase).equals(ChatVoiceModePhase.speaking);
      await call.controller.stop();
    });
  }

  for (final spoke in [true, false]) {
    test('Resume lets the reply go on before the microphone is open, and words '
        'said once it is end it, ${spoke ? 'mid-speech' : 'before speech'}',
        () async {
      final call = await _startQuietCall(bargeIn: true);
      await call.say('is the kettle ready');
      if (spoke) await call.answer();
      await call.controller.pause();
      if (!spoke) await call.answer();
      final gate = call.input.nextBeginListeningGate = Completer<void>();
      final resuming = call.controller.resume();
      await pumpEventQueue();
      check(call.input.nextBeginListeningGate).isNull();
      check(call.state.phase).equals(
        spoke ? ChatVoiceModePhase.speaking : ChatVoiceModePhase.sending,
      );
      check(call.tts.finishedTexts).deepEquals(['The kettle is ready.']);
      check(call.tts.resumeCalls).equals(spoke ? 1 : 0);
      final stops = call.tts.stopCalls;

      gate.complete();
      await resuming;
      await call.say('and the teapot');
      check(call.tts.stopCalls).equals(stops + 1);
      check(call.sent).deepEquals(['is the kettle ready', 'and the teapot']);
      check(call.state.phase).equals(ChatVoiceModePhase.sending);

      await call.answer(id: 'reply-2', words: 'So is the teapot.');
      check(call.tts.finishedTexts).deepEquals([
        'The kettle is ready.',
        'So is the teapot.',
      ]);
      check(call.tts.resumeCalls).equals(spoke ? 1 : 0);
      await call.controller.stop();
    });
  }

  Future<void> pause(ChatVoiceModeController c) => c.pause();
  Future<void> resume(ChatVoiceModeController c) => c.resume();
  Future<void> toggleMute(ChatVoiceModeController c) => c.toggleMute();
  for (final (name, hold, release, opens) in [
    ('Resume', pause, resume, false),
    ('Resume, once open', pause, resume, true),
    ('unmute', toggleMute, toggleMute, false),
    ('unmute, once open', toggleMute, toggleMute, true),
  ]) {
    for (final comesBack in [true, false]) {
      test('a microphone that fails under the reply after $name leaves it '
          'speaking; after it the call '
          '${comesBack ? 'listens' : 'says what failed'}', () async {
        final call = await _startQuietCall(bargeIn: true);
        await call.say('is the kettle ready');
        await call.answer();
        await hold(call.controller);
        final failure = StateError('no recognizer');
        if (!opens) call.input.beginListeningError = failure;
        await release(call.controller);
        if (opens) {
          call.input.beginListeningError = failure;
          call.input.emitError(failure);
        }
        await pumpEventQueue();

        check(call.state.phase).equals(ChatVoiceModePhase.speaking);
        check(call.state.errorMessage).isNull();
        check(call.state.assistantPreview).equals('The kettle is ready.');
        check(call.input.isListening).isFalse();
        check(call.audio.responseWaitCapturing).isTrue();

        if (comesBack) call.input.beginListeningError = null;
        await call.endSpeech();
        check(call.state.phase).equals(
          comesBack ? ChatVoiceModePhase.listening : ChatVoiceModePhase.error,
        );
        await call.controller.stop();
      });
    }
  }

  test('a mute as spoken words stop a reply listens again at unmute', () async {
    final call = await _startQuietCall(bargeIn: true);
    await call.say('is the kettle ready');
    final gate = call.tts.firstStopStreamingGate = Completer<void>();
    await call.say('and the teapot');
    check(call.tts.stopStreamingCalls).equals(1);
    await call.controller.toggleMute();
    gate.complete();
    await pumpEventQueue();
    check(call.sent).deepEquals(['is the kettle ready']);

    await call.controller.toggleMute();
    check(call.state.phase).equals(ChatVoiceModePhase.listening);
    check(call.input.isListening).isTrue();
    await call.controller.stop();
  });

  test('Pause and Resume while spoken words stop a reply leave it stopped',
      () async {
    final call = await _startQuietCall(bargeIn: true);
    await call.say('is the kettle ready');
    await call.answer(words: 'The kettle', more: true);
    check(call.tts.fedTexts).deepEquals(['The kettle']);
    final gate = call.tts.firstStopStreamingGate = Completer<void>();
    await call.say('and the teapot');
    check(call.tts.stopStreamingCalls).equals(1);

    await call.controller.pause();
    await call.answer(words: 'The kettle is ready.', more: true);
    await call.controller.resume();
    check(call.tts.fedTexts).deepEquals(['The kettle']);
    check(call.tts.resumeCalls).equals(0);

    gate.complete();
    await pumpEventQueue();
    check(call.sent).deepEquals(['is the kettle ready', 'and the teapot']);
    await call.answer(id: 'reply-2', words: 'So is the teapot.');
    check(call.tts.finishedTexts).deepEquals(['So is the teapot.']);
    await call.controller.stop();
  });

  test('words that go out while Resume takes hold keep the call', () async {
    final call = await _startQuietCall();
    final handoff = call.input.nextResponseWaitHandoffGate = Completer<void>();
    await call.say('is the kettle ready');
    await call.controller.pause();
    final wait = call.audio.nextResponseWaitGate = Completer<void>();
    final resuming = call.controller.resume();
    await pumpEventQueue();
    check(call.audio.nextResponseWaitGate).isNull();

    handoff.complete();
    await pumpEventQueue();
    wait.complete();
    await resuming;
    await pumpEventQueue();

    check(call.state.errorMessage).isNull();
    check(call.state.phase).equals(ChatVoiceModePhase.sending);
    check(call.sent).deepEquals(['is the kettle ready']);
    await call.controller.stop();
  });

  test('a mute as the reply is asked for keeps the call alive', () async {
    final call = await _startQuietCall();
    // Muted with no reply under way, nothing is captured.
    await call.controller.toggleMute();
    check(call.audio.responseWaitCapturing).isFalse();
    await call.controller.toggleMute();

    final gate = call.tts.startStreamingGate = Completer<void>();
    await call.say('is the kettle ready');
    check(call.audio.responseWaitCapturing).isTrue();
    await call.controller.toggleMute();
    check(call.state.phase).equals(ChatVoiceModePhase.muted);
    check(call.input.isListening).isFalse();
    check(call.audio.responseWaitCapturing).isTrue();

    await call.controller.toggleMute();
    gate.complete();
    await pumpEventQueue();
    check(call.state.phase).equals(ChatVoiceModePhase.sending);
    check(call.audio.responseWaitCapturing).isTrue();
    await call.controller.stop();
  });

  test('a wait for the reply that cannot start still ends the call', () async {
    final call = await _startQuietCall();
    call.audio.throwOnResponseWaitBegin = true;
    await call.say('is the kettle ready');
    check(call.state.phase).equals(ChatVoiceModePhase.error);
    check(call.sent).isEmpty();
  });

  for (final heldLonger in [true, false]) {
    test('a pause asked for before the system took the audio outlasts it, given '
        'back ${heldLonger ? 'after' : 'before'} its turn', () async {
      final call = await _startQuietCall();
      final route = call.audio.speakerphoneGate = Completer<void>();
      final switching = call.controller.toggleSpeakerphone();
      await pumpEventQueue();
      final pausing = call.controller.pause();
      call.audio.interruptionEvents.add(true);
      await pumpEventQueue();
      final opening = Completer<void>();
      if (!heldLonger) {
        // The microphone is only about to open again as the pause has its turn.
        call.input.nextStopListeningGate = opening;
        call.audio.interruptionEvents.add(false);
        await pumpEventQueue();
        check(call.state.phase).equals(ChatVoiceModePhase.starting);
      }
      route.complete();
      await switching;
      await pausing;
      opening.complete();

      if (heldLonger) call.audio.interruptionEvents.add(false);
      await pumpEventQueue();
      check(call.state.phase).equals(ChatVoiceModePhase.paused);
      check(call.input.isListening).isFalse();
      await call.controller.resume();
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      await call.controller.stop();
    });
  }

  test('the end of a reply is not taken for words though the microphone was '
      'still opening under it', () async {
    final call = await _startQuietCall(bargeIn: true);
    await call.say('is the kettle ready');
    await call.answer();
    call.tts.emitChunkStarted(0);
    await call.controller.toggleMute();
    final gate = call.audio.nextResponseWaitEndGate = Completer<void>();
    final unmuting = call.controller.toggleMute();
    await pumpEventQueue();
    check(call.audio.nextResponseWaitEndGate).isNull();
    check(call.input.isListening).isTrue();
    await call.endSpeech();
    gate.complete();
    await unmuting;
    await pumpEventQueue();

    await call.say('the kettle is ready');
    check(call.sent).deepEquals(['is the kettle ready']);
    await call.say('and where are the cups');
    check(call.sent).length.equals(2);
    await call.controller.stop();
  });

  test('CallKit mute from the system UI follows the call mute state', () async {
    final callKit = _AvailableCallKitService();
    final input = _FakeVoiceInputService();
    final container = ProviderContainer(
      overrides: [
        appSettingsProvider.overrideWithValue(const AppSettings()),
        voiceModeInputProvider.overrideWithValue(input),
        voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
        voiceCallKitProvider.overrideWithValue(callKit),
        chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
          _FakeChatVoiceBackgroundCoordinator(),
        ),
        voiceAudioSessionProvider.overrideWithValue(
          _FakeChatVoiceAudioSessionCoordinator(),
        ),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(callKit.dispose);

    final controller = container.read(chatVoiceModeControllerProvider.notifier);
    await controller.start(startNewConversation: false, admittedModel: _model);

    callKit.emit(const VoiceCallKitMuteToggled('call-1', isMuted: true));
    await _until(() => container.read(chatVoiceModeControllerProvider).isMuted);
    check(container.read(chatVoiceModeControllerProvider).phase)
        .equals(ChatVoiceModePhase.muted);
    check(input.listening).isFalse();

    // A repeat of the state it is already in changes nothing.
    callKit.emit(const VoiceCallKitMuteToggled('call-1', isMuted: true));
    await pumpEventQueue();
    check(container.read(chatVoiceModeControllerProvider).isMuted).isTrue();

    callKit.emit(const VoiceCallKitMuteToggled('call-1', isMuted: false));
    await _until(
      () =>
          container.read(chatVoiceModeControllerProvider).phase ==
          ChatVoiceModePhase.listening,
    );
    check(input.listening).isTrue();
    await controller.stop();
  });

  test('the system mute is followed as it says, however often', () async {
    final input = _FakeVoiceInputService();
    final callKit = _AvailableCallKitService();
    final container = _callContainer(input, callKit);
    addTearDown(container.dispose);
    final audio = container.read(voiceAudioSessionProvider)
        as _FakeChatVoiceAudioSessionCoordinator;
    final controller = container.read(chatVoiceModeControllerProvider.notifier);
    await controller.start(startNewConversation: false);
    for (final (events, muted) in [
      ([true, true], true),
      ([false, false], false),
      ([true, false], false),
      ([true, false, true], true),
      ([true], true),
    ]) {
      // They arrive while the call is still busy with something else.
      final route = audio.speakerphoneGate = Completer<void>();
      final switching = controller.toggleSpeakerphone();
      await pumpEventQueue();
      for (final isMuted in events) {
        callKit.emit(VoiceCallKitMuteToggled('call-1', isMuted: isMuted));
      }
      await pumpEventQueue();
      route.complete();
      await switching;
      await pumpEventQueue();
      final state = container.read(chatVoiceModeControllerProvider);
      check(because: '$events', state.isMuted).equals(muted);
      check(because: '$events', input.isListening).equals(!muted);
    }
    await controller.stop();
  });
}
