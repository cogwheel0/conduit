part of 'chat_voice_mode_controller_test.dart';

/// A Realtime call the system can take the audio of.
final class _HeldCall {
  _HeldCall() {
    addTearDown(container.dispose);
    addTearDown(callKit.dispose);
  }

  final callKit = _AvailableCallKitService();
  final bridge = _RealtimeBridge();
  final audio = _RealtimeAudio();
  final session = _FakeChatVoiceAudioSessionCoordinator();

  late final container = ProviderContainer(
    overrides: [
      appSettingsProvider.overrideWithValue(const AppSettings()),
      voiceModeInputProvider.overrideWithValue(_FakeVoiceInputService()),
      voiceModeSpeechProvider.overrideWithValue(_FakeTextToSpeechService()),
      voiceCallKitProvider.overrideWithValue(callKit),
      chatVoiceModeBackgroundCoordinatorProvider.overrideWithValue(
        _FakeChatVoiceBackgroundCoordinator(),
      ),
      voiceAudioSessionProvider.overrideWithValue(session),
      realtimePcmAudioFactoryProvider.overrideWithValue(() => audio),
      realtimeCallRouteResolverProvider.overrideWithValue(
        (_, {newChat = false}) async =>
            (bridge: bridge, hermes: null, block: null),
      ),
    ],
  );

  ChatVoiceModeController get controller =>
      container.read(chatVoiceModeControllerProvider.notifier);
  ChatVoiceModePhase get phase =>
      container.read(chatVoiceModeControllerProvider).phase;

  Future<ChatVoiceModeStartResult> start() =>
      controller.start(startNewConversation: false, admittedModel: _model);

  Future<void> hold(bool isOnHold) async {
    callKit.emit(VoiceCallKitHoldChanged('call-1', isOnHold: isOnHold));
    await pumpEventQueue();
  }

  Future<void> interrupt(bool began) async {
    session.interruptionEvents.add(began);
    await pumpEventQueue();
  }
}

void _realtimeHoldCases() {
  for (final how in ['a phone call', 'an interruption']) {
    test('$how pauses it, and it goes on once given back', () async {
      final call = _HeldCall();
      final take = how == 'a phone call' ? call.hold : call.interrupt;
      await call.start();
      check(call.audio.open).isTrue();

      await take(true);
      check(call.phase).equals(ChatVoiceModePhase.paused);
      check(call.audio.open).isFalse();
      check(call.bridge.wasClosed).isFalse();

      final configured = call.session.bargeInSpeakingCalls;
      await take(false);
      check(call.phase).equals(ChatVoiceModePhase.listening);
      check(call.audio.open).isTrue();
      // The phone call left the session in a mode of its own.
      check(call.session.bargeInSpeakingCalls).equals(configured + 1);
      await call.controller.stop();
    });
  }

  test('Resume takes back a call nobody says is given back', () async {
    final call = _HeldCall();
    await call.start();
    await call.interrupt(true);
    await call.controller.resume();
    await pumpEventQueue();
    check(call.phase).equals(ChatVoiceModePhase.listening);
    check(call.audio.open).isTrue();
    await call.controller.stop();
  });

  test('unmuting takes a held call back too', () async {
    final call = _HeldCall();
    await call.start();
    await call.controller.toggleMute();
    await call.hold(true);
    check(call.phase).equals(ChatVoiceModePhase.muted);
    check(call.audio.open).isFalse();
    await call.controller.toggleMute();
    await pumpEventQueue();
    check(call.phase).equals(ChatVoiceModePhase.listening);
    check(call.audio.open).isTrue();
    await call.controller.stop();
  });

  for (final during in [false, true]) {
    test(
      'muted ${during ? 'during' : 'before'} a hold, it stays so after it',
      () async {
        final call = _HeldCall();
        await call.start();
        if (!during) await call.controller.toggleMute();
        await call.hold(true);
        if (during) await call.controller.toggleMute();
        await call.hold(false);
        check(call.phase).equals(ChatVoiceModePhase.muted);
        check(call.audio.captureEnabled).equals(false);
        await call.controller.stop();
      },
    );

    test('a pause pressed before a hold outlasts it, its turn coming '
        '${during ? 'during' : 'before'} it', () async {
      final call = _HeldCall();
      await call.start();
      final route = call.session.speakerphoneGate = Completer<void>();
      final switching = call.controller.toggleSpeakerphone();
      await pumpEventQueue();
      final pausing = call.controller.pause();
      if (during) await call.hold(true);
      route.complete();
      await switching;
      await pausing;
      if (!during) await call.hold(true);
      await call.hold(false);
      check(call.phase).equals(ChatVoiceModePhase.muted);
      check(call.audio.captureEnabled).equals(false);
      await call.controller.stop();
    });
  }

  for (final muted in [false, true]) {
    test('Resume that gets no microphone leaves a held call as it was'
        '${muted ? ', muted' : ''}', () async {
      final call = _HeldCall();
      await call.start();
      if (muted) await call.controller.toggleMute();
      await call.hold(true);
      final held = muted ? ChatVoiceModePhase.muted : ChatVoiceModePhase.paused;
      check(call.phase).equals(held);
      call.audio.startError = StateError('in use');
      await call.controller.resume();
      await pumpEventQueue();
      check(call.phase).equals(held);
      check(call.bridge.wasClosed).isFalse();

      call.audio.startError = null;
      await call.hold(false);
      check(call.audio.open).isTrue();
      check(
        call.phase,
      ).equals(muted ? ChatVoiceModePhase.muted : ChatVoiceModePhase.listening);
      await call.controller.stop();
    });
  }

  test('given back without a microphone, it ends and says why', () async {
    final call = _HeldCall();
    await call.start();
    await call.hold(true);
    call.audio.startError = StateError('in use');
    await call.hold(false);
    final state = call.container.read(chatVoiceModeControllerProvider);
    check(state.phase).equals(ChatVoiceModePhase.error);
    check(state.errorMessage).equals('Could not start the microphone.');
    check(call.bridge.wasClosed).isTrue();
  });

  test('held while it connects, it is up without a microphone', () async {
    final call = _HeldCall();
    final opening = call.bridge.opening = Completer<void>();
    final starting = call.start();
    await call.audio.startedEvent.future;
    await call.hold(true);
    check(call.phase).equals(ChatVoiceModePhase.paused);
    check(call.audio.open).isFalse();

    opening.complete();
    check(await starting).equals(ChatVoiceModeStartResult.started);
    await pumpEventQueue();
    check(call.phase).equals(ChatVoiceModePhase.paused);
    check(call.audio.open).isFalse();

    await call.hold(false);
    check(call.phase).equals(ChatVoiceModePhase.listening);
    check(call.audio.open).isTrue();
    await call.controller.stop();
  });

  test('held anew as it is given back, it stays paused until that hold is over '
      'too', () async {
    final call = _HeldCall();
    await call.start();
    await call.hold(true);
    final configuring = call.session.bargeInModeGate = Completer<void>();
    await call.hold(false);
    await call.interrupt(true);
    configuring.complete();
    await pumpEventQueue();
    check(call.phase).equals(ChatVoiceModePhase.paused);
    check(call.audio.open).isFalse();

    await call.interrupt(false);
    check(call.phase).equals(ChatVoiceModePhase.listening);
    check(call.audio.open).isTrue();
    await call.controller.stop();
  });

  test('hung up as it is given back, it opens no microphone', () async {
    final call = _HeldCall();
    await call.start();
    await call.hold(true);
    final configuring = call.session.bargeInModeGate = Completer<void>();
    await call.hold(false);
    final stopping = call.controller.stop();
    configuring.complete();
    await stopping;
    check(call.audio.open).isFalse();
    check(call.bridge.wasClosed).isTrue();
  });

  test('a connection lost during a hold ends the call and says why', () async {
    final call = _HeldCall();
    await call.start();
    await call.hold(true);
    call.bridge.drop('Voice connection closed.');
    await pumpEventQueue();
    final state = call.container.read(chatVoiceModeControllerProvider);
    check(state.phase).equals(ChatVoiceModePhase.error);
    check(state.errorMessage).equals('Voice connection closed.');
    check(call.callKit.endedCallIds).deepEquals(['call-1']);
  });
}
