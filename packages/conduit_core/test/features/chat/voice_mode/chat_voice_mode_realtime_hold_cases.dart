part of 'chat_voice_mode_controller_test.dart';

/// A Realtime call the system can take the audio of.
final class _HeldCall {
  _HeldCall({this.voice}) {
    addTearDown(container.dispose);
    addTearDown(callKit.dispose);
  }

  /// The voice of a Hermes call, in place of [bridge].
  final _VoiceMedia? voice;
  /// The paths of what the Hermes gateway was asked.
  final asked = <String>[];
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
      realtimeWebRtcMediaFactoryProvider.overrideWithValue(() => voice),
      realtimeCallRouteResolverProvider.overrideWithValue(
        (_, {newChat = false}) async => voice == null
            ? (bridge: bridge, hermes: null, block: null)
            : (bridge: null, hermes: _voiceGateway(asked), block: null),
      ),
      hermesConfigProvider.overrideWith(_SwitchedHermes.new),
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
  for (final kind in [
    ChatVoiceModeError.callCutOff,
    ChatVoiceModeError.callRefused,
  ]) {
    test('a call that ends by itself says why ($kind)', () async {
      final call = _HeldCall()..bridge.endKind = kind;
      await call.start();
      call.bridge.drop('Voice connection closed.');
      await pumpEventQueue();
      check(call.phase).equals(ChatVoiceModePhase.error);
      check(
        call.container.read(chatVoiceModeControllerProvider).errorKind,
      ).equals(kind);
    });
  }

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

  for (final last in ['a phone call', 'an interruption']) {
    test('held twice over, it stays paused until $last is over too', () async {
      final call = _HeldCall();
      await call.start();
      await call.hold(true);
      await call.interrupt(true);
      final (first, second) = last == 'a phone call'
          ? (call.interrupt, call.hold)
          : (call.hold, call.interrupt);
      // The system still has the audio, and would not give a microphone.
      call.audio.startError = StateError('in use');
      await first(false);
      check(call.phase).equals(ChatVoiceModePhase.paused);
      check(call.audio.open).isFalse();
      check(call.bridge.wasClosed).isFalse();

      call.audio.startError = null;
      await second(false);
      check(call.phase).equals(ChatVoiceModePhase.listening);
      check(call.audio.open).isTrue();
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
        // It hears nothing, and its answers are heard.
        check(call.audio.captureEnabled).equals(false);
        check(call.audio.open).isTrue();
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
      check(call.audio.open).isFalse();

      await call.controller.resume();
      await pumpEventQueue();
      check(call.phase).equals(ChatVoiceModePhase.listening);
      check(call.audio.open).isTrue();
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
    check(state.errorKind).equals(ChatVoiceModeError.inputUnavailable);
    check(call.bridge.wasClosed).isTrue();
  });

  test('started without a microphone, it says why', () async {
    final call = _HeldCall();
    call.audio.startError = StateError('in use');
    await call.start();
    final state = call.container.read(chatVoiceModeControllerProvider);
    check(state.phase).equals(ChatVoiceModePhase.error);
    check(state.errorKind).equals(ChatVoiceModeError.inputUnavailable);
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

  for (final again in [true, false]) {
    test('Resume that gets no microphone as the phone call ends is tried once '
        'more, and ${again ? 'goes on' : 'then ends the call'}', () async {
      final call = _HeldCall();
      await call.start();
      await call.hold(true);
      final gate = call.audio.startGate = Completer<void>();
      call.audio.startError = StateError('in use');
      await call.controller.resume();
      await pumpEventQueue();
      final starts = call.audio.starts;
      await call.hold(false);
      if (again) call.audio.failsOnce = true;
      gate.complete();
      await pumpEventQueue();
      check(call.audio.starts).equals(starts + 1);
      check(call.phase).equals(
        again ? ChatVoiceModePhase.listening : ChatVoiceModePhase.error,
      );
      check(call.audio.open).equals(again);
      await call.controller.stop();
    });
  }

  // The audio session, or the microphone, is slow to come back.
  for (final slow in ['session', 'microphone']) {
    Completer<void> hold(_HeldCall call) {
      final gate = Completer<void>();
      slow == 'session'
          ? call.session.bargeInModeGate = gate
          : call.audio.startGate = gate;
      return gate;
    }

    test('two holds while the $slow comes back end with the last', () async {
      final call = _HeldCall();
      await call.start();
      await call.hold(true);
      final gate = hold(call);
      await call.hold(false);
      await call.interrupt(true);
      await call.interrupt(false);
      check(call.phase).equals(ChatVoiceModePhase.paused);
      gate.complete();
      await pumpEventQueue();
      check(call.phase).equals(ChatVoiceModePhase.listening);
      check(call.audio.open).isTrue();
      await call.controller.stop();
    });

    for (final (what, press, phase) in [
      (
        'a new hold',
        (_HeldCall call) => call.interrupt(true),
        ChatVoiceModePhase.paused,
      ),
      (
        'Mute',
        (_HeldCall call) => call.controller.toggleMute(),
        ChatVoiceModePhase.muted,
      ),
    ]) {
      test('$what counts over a Resume whose $slow is still to come', () async {
        final call = _HeldCall();
        await call.start();
        await call.hold(true);
        final gate = hold(call);
        await call.controller.resume();
        await pumpEventQueue();
        await press(call);
        gate.complete();
        await pumpEventQueue();
        check(call.phase).equals(phase);
        check(call.audio.open).isFalse();
        await call.controller.stop();
      });
    }

    test('hung up while the $slow never comes back, it ends', () async {
      final call = _HeldCall();
      await call.start();
      await call.hold(true);
      final gate = hold(call);
      await call.hold(false);
      await call.controller.stop();
      check(call.bridge.wasClosed).isTrue();
      check(call.audio.stopped).isTrue();
      gate.complete();
      await pumpEventQueue();
      check(call.phase).equals(ChatVoiceModePhase.ended);
      if (slow == 'session') check(call.audio.open).isFalse();
    });
  }

  for (final fails in [false, true]) {
    test('held while its first microphone opens'
        '${fails ? ' and fails' : ''}, it connects without it', () async {
      final call = _HeldCall();
      final gate = call.audio.startGate = Completer<void>();
      final starting = call.start();
      await pumpEventQueue();
      await call.hold(true);
      if (fails) call.audio.startError = StateError('in use');
      check(await starting).equals(ChatVoiceModeStartResult.started);
      gate.complete();
      await pumpEventQueue();
      check(call.phase).equals(ChatVoiceModePhase.paused);
      check(call.audio.open).isFalse();

      call.audio.startError = null;
      await call.hold(false);
      check(call.phase).equals(ChatVoiceModePhase.listening);
      check(call.audio.open).isTrue();
      await call.controller.stop();
    });
  }

  test('a phone call over while it starts leaves it to an interruption that '
      'goes on', () async {
    final call = _HeldCall();
    // Held up after the system is listened to, before there is a voice.
    final preparing = call.session.bargeInModeGate = Completer<void>();
    final starting = call.start();
    await pumpEventQueue();
    await call.interrupt(true);
    await call.hold(true);
    await call.hold(false);
    preparing.complete();
    await pumpEventQueue();
    check(call.audio.open).isFalse();

    await call.interrupt(false);
    await starting;
    check(call.audio.open).isTrue();
    check(call.phase).equals(ChatVoiceModePhase.listening);
    await call.controller.stop();
  });

  test('hung up behind a slow speaker change, a live call ends at once',
      () async {
    final call = _HeldCall();
    await call.start();
    final route = call.session.speakerphoneGate = Completer<void>();
    final switching = call.controller.toggleSpeakerphone();
    await pumpEventQueue();
    final stopping = call.controller.stop();
    await pumpEventQueue();
    check(call.audio.stopped).isTrue();
    route.complete();
    await switching;
    await stopping;
    check(call.phase).equals(ChatVoiceModePhase.ended);
  });

  test("a Hermes call gives the system's call and audio back before its "
      'session has closed', () async {
    final voice = _VoiceMedia();
    final call = _HeldCall(voice: voice);
    await call.start();
    check(voice.open).isTrue();
    final stopping = call.controller.stop();
    await pumpEventQueue();
    check(voice.open).isFalse();
    check(call.session.deactivateCalls).equals(1);
    check(call.callKit.endedCallIds).deepEquals(['call-1']);
    // It still waits for the session.
    check(voice.sent.last).contains('session.close');
    check(voice.closed).isFalse();

    voice.inbox.add('{"type":"session.closed"}');
    await stopping;
    check(voice.closed).isTrue();
    check(call.phase).equals(ChatVoiceModePhase.ended);
  });

  test('another Hermes connection in use while the call is set up: neither '
      'gateway is asked for a voice', () async {
    final voice = _VoiceMedia();
    final call = _HeldCall(voice: voice);
    voice.beforeOffer = () =>
        (call.container.read(hermesConfigProvider.notifier) as _SwitchedHermes)
            .use('harbour');
    check(await call.start()).equals(ChatVoiceModeStartResult.failed);
    check(call.phase).equals(ChatVoiceModePhase.error);
    check(call.asked).isEmpty();
    check(voice.closed).isTrue();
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

final _voiceGatewayConfig = HermesConfig(
  enabled: true,
  mode: HermesBackendMode.desktopGateway,
  baseUrl: 'https://hermes.example',
  desktopAuthKind: HermesDesktopAuthKind.legacyToken,
  desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
);

/// A gateway whose voice session opens at once.
HermesDesktopApiService _voiceGateway([List<String>? asked]) =>
    HermesDesktopApiService(
  config: _voiceGatewayConfig,
  dio: Dio()
    ..interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          asked?.add(options.path);
          handler.resolve(
            Response(
              requestOptions: options,
              statusCode: 200,
              data: utf8.encode(
                '{"auth_required":false,"transport":{"sdp":"answer"}}',
              ),
            ),
          );
        },
      ),
    ),
);

final class _SwitchedHermes extends HermesConfigController {
  @override
  HermesConfig build() => _voiceGatewayConfig;

  void use(String connectionId) =>
      state = HermesConfig(connectionId: connectionId);
}

final class _VoiceMedia extends Fake implements RealtimeWebRtcMediaPort {
  final inbox = StreamController<String>.broadcast();
  final sent = <String>[];
  var open = false;
  var released = false;
  var closed = false;
  void Function()? beforeOffer;

  @override
  Stream<String> get messages => inbox.stream;

  @override
  Stream<RealtimeMediaState> get states => const Stream.empty();

  @override
  Stream<RealtimeMediaLevels> get levels => const Stream.empty();

  @override
  Future<String> createOffer({String dataChannel = 'oai-events'}) async {
    beforeOffer?.call();
    return 'offer';
  }

  @override
  Future<void> acceptAnswer(String sdp) async =>
      inbox.add('{"type":"session.started"}');

  @override
  void send(String message) => sent.add(message);

  @override
  void setMicrophoneEnabled(bool enabled) {}

  @override
  Future<void> openMicrophone() async => open = true;

  @override
  Future<void> releaseMicrophone() async {
    open = false;
    released = true;
  }

  @override
  Future<void> close() async => closed = true;
}

final class _RealtimeBridge implements RealtimeBridgeTransport {
  final inbox = StreamController<Map<String, Object?>>();
  final _closed = Completer<String?>();
  String? refusal;
  var opened = false;
  final sent = <Map<String, Object?>>[];

  /// Holds the connection open until it completes, or the call closes it.
  Completer<void>? opening;

  bool get wasClosed => _closed.isCompleted;

  void drop(String why) => _closed.complete(why);

  @override
  ChatVoiceModeError endKind = ChatVoiceModeError.callCutOff;

  @override
  Future<RealtimeBridgeReady> open() async {
    opened = true;
    final refusal = this.refusal;
    if (refusal != null) {
      if (!_closed.isCompleted) _closed.complete(refusal);
      throw RealtimeBridgeException(refusal, kind: ChatVoiceModeError.message);
    }
    final opening = this.opening;
    if (opening != null) {
      await Future.any([opening.future, _closed.future]);
      if (_closed.isCompleted) {
        throw const RealtimeBridgeException('The call ended.');
      }
    }
    return (model: 'gpt-realtime', voice: 'marin');
  }

  @override
  Stream<Map<String, Object?>> get events => inbox.stream;

  @override
  void send(Map<String, Object?> command) => sent.add(command);

  @override
  Future<String?> get closed => _closed.future;

  @override
  Future<void> close() async {
    if (!_closed.isCompleted) _closed.complete(null);
  }
}

final class _RealtimeAudio implements RealtimePcmAudioPort {
  var started = false;
  var stopped = false;
  bool? captureEnabled;

  /// Completes once the call's audio has started.
  final startedEvent = Completer<void>();

  @override
  Future<void> start() async {
    ++starts;
    final release = _releases;
    await startGate?.future;
    if (startError case final error?) {
      if (failsOnce) startError = null;
      throw error;
    }
    started = true;
    open = release == _releases;
    if (!startedEvent.isCompleted) startedEvent.complete();
  }

  Completer<void>? startGate;
  var _releases = 0;

  /// Whether the microphone and the speaker are open now.
  var open = false;

  Object? startError;

  /// Whether [startError] is gone once it was met.
  var failsOnce = false;
  var starts = 0;

  @override
  Future<List<RealtimeRenderedItem>> release() async {
    ++_releases;
    open = false;
    return const [];
  }

  @override
  Stream<Uint8List> get captureFrames => const Stream.empty();

  @override
  Stream<RealtimePlaybackReport> get reports => const Stream.empty();

  @override
  Stream<String> get failures => const Stream.empty();

  @override
  void setCaptureEnabled(bool enabled) => captureEnabled = enabled;

  @override
  void enqueue({
    required String responseId,
    required String itemId,
    required int contentIndex,
    required Uint8List pcm,
  }) {}

  @override
  void endResponse(String responseId) {}

  @override
  void setPlaybackPaused(bool paused) {}

  @override
  Future<List<RealtimeRenderedItem>> clear(int clearId) async => const [];

  @override
  Duration get outputLatency => Duration.zero;

  @override
  Future<void> stop() async => stopped = true;
}
