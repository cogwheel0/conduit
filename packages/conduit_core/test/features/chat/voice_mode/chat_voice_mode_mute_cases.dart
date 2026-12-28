part of 'chat_voice_mode_controller_test.dart';

typedef _MuteCall = ({
  ProviderContainer container,
  _FakeVoiceInputService input,
  _FakeTextToSpeechService tts,
  ChatVoiceModeController controller,
});

Future<_MuteCall> _startMuteCall() async {
  final input = _FakeVoiceInputService();
  final tts = _FakeTextToSpeechService();
  final container = _callContainer(input, null, tts);
  addTearDown(container.dispose);
  final controller = container.read(chatVoiceModeControllerProvider.notifier);
  await controller.start(startNewConversation: false);
  return (container: container, input: input, tts: tts, controller: controller);
}

extension on _MuteCall {
  _FakeChatVoiceAudioSessionCoordinator get audio =>
      container.read(voiceAudioSessionProvider)
          as _FakeChatVoiceAudioSessionCoordinator;
  ChatVoiceModeSnapshot get state =>
      container.read(chatVoiceModeControllerProvider);
  List<String> get sent => [
    for (final message in container.read(chatMessagesProvider))
      if (message.role == 'user') message.content,
  ];
}

void _muteTests() {
  test(
    'what was said before a mute is sent once it is recognized, and the '
    'call stays muted through its reply',
    () => onFakeTime(() async {
      final call = await _startMuteCall();
      final recognized = Completer<String>();
      call.input.lastWords = recognized.future;

      await call.controller.toggleMute();
      check(call.input.isListening).isFalse();
      check(call.state.phase).equals(ChatVoiceModePhase.muted);
      check(call.sent).isEmpty();

      recognized.complete('When does the ferry leave');
      await _until(() => call.tts.finishedTexts.isNotEmpty);
      await Future<void>.delayed(const Duration(seconds: 3));
      check(call.sent).deepEquals(['When does the ferry leave']);
      check(call.state.phase).equals(ChatVoiceModePhase.muted);
      check(call.input.beginCalls).equals(1);
      await _stopsAtOnce(call.controller);
    }),
  );

  test(
    'a second press listens at once, and what was said before the first '
    'still goes',
    () => onFakeTime(() async {
      final call = await _startMuteCall();
      final recognized = Completer<String>();
      call.input.lastWords = recognized.future;

      await call.controller.toggleMute();
      await call.controller.toggleMute();
      check(call.input.isListening).isTrue();
      check(call.state.phase).equals(ChatVoiceModePhase.listening);

      recognized.complete('When does the ferry leave');
      await _until(() => call.sent.isNotEmpty);
      await Future<void>.delayed(const Duration(seconds: 3));
      check(call.sent).deepEquals(['When does the ferry leave']);
      await _stopsAtOnce(call.controller);
    }),
  );

  test(
    'what was said before a mute is not sent once something newer was, also '
    'when that has its reply',
    () => onFakeTime(() async {
      final call = await _startMuteCall();
      final recognized = Completer<String>();
      call.input.lastWords = recognized.future;

      await call.controller.toggleMute();
      await call.controller.toggleMute();
      await call.input.completeCurrent('Is the pier open');
      await _until(() => call.tts.finishedTexts.isNotEmpty);
      await _until(() => call.state.phase == ChatVoiceModePhase.listening);
      recognized.complete('When does the ferry leave');
      await Future<void>.delayed(const Duration(seconds: 3));
      check(call.sent).deepEquals(['Is the pier open']);
      await _stopsAtOnce(call.controller);
    }),
  );

  for (final (what, words, then) in [
    ('a cough', 'Um.', (ChatVoiceModeController call) async {}),
    ('silence', '', (ChatVoiceModeController call) async {}),
    (
      'words before a pause',
      'When does the ferry leave',
      (ChatVoiceModeController call) async {
        await call.toggleMute();
        await call.pause();
      },
    ),
    (
      'words before a pause that is over',
      'When does the ferry leave',
      (ChatVoiceModeController call) async {
        await call.toggleMute();
        await call.pause();
        await call.resume();
      },
    ),
    (
      'words before the call ended',
      'When does the ferry leave',
      (ChatVoiceModeController call) => call.stop(),
    ),
  ]) {
    test(
      'after a mute, $what is not sent',
      () => onFakeTime(() async {
        final call = await _startMuteCall();
        final recognized = Completer<String>();
        call.input.lastWords = recognized.future;
        await call.controller.toggleMute();
        await then(call.controller);
        final phase = call.state.phase;

        recognized.complete(words);
        await Future<void>.delayed(const Duration(seconds: 3));
        check(call.sent).isEmpty();
        check(call.state.phase).equals(phase);
        await _stopsAtOnce(call.controller);
      }),
    );
  }

  test(
    'a mute under a reply keeps nothing',
    () => onFakeTime(() async {
      final call = await _startBargeInCall();
      await _until(() => call.state.phase == ChatVoiceModePhase.speaking);
      call.input
        ..willUseNativeLocalSttOverride = true
        ..lastWords = Future.value('Stop there');
      await call.controller.toggleMute();
      await Future<void>.delayed(const Duration(seconds: 3));
      check(call.userMessages).length.equals(1);
      await _stopsAtOnce(call.controller);
    }),
  );

  test(
    'a server that cannot say what was said before a mute ends the call '
    'with the reason, as it does while the call listens',
    () => onFakeTime(() async {
      final call = await _startMuteCall();
      final recognized = Completer<String>();
      call.input.lastWords = recognized.future;
      await call.controller.toggleMute();
      recognized.completeError(StateError('the harbour is closed'));
      await _until(() => call.state.phase == ChatVoiceModePhase.error);
      check(call.state.errorMessage).isNotNull().contains('harbour is closed');
    }),
  );
}
