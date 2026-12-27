part of 'chat_voice_mode_controller_test.dart';

Future<_MuteCall> _startHeldCall({
  bool newChat = false,
  _FakeTextToSpeechService? speech,
}) async {
  final input = _FakeVoiceInputService();
  final tts = speech ?? _FakeTextToSpeechService();
  final container = _callContainer(input, null, tts);
  addTearDown(container.dispose);
  final controller = container.read(chatVoiceModeControllerProvider.notifier);
  await controller.start(startNewConversation: newChat, holdToTalk: true);
  return (container: container, input: input, tts: tts, controller: controller);
}

void _holdToTalkTests() {
  for (final (held, onButton, takenAway, end) in const [
    (0, true, false, HoldToTalkEnd.tap),
    (299, true, false, HoldToTalkEnd.tap),
    (300, true, false, HoldToTalkEnd.send),
    (299, false, false, HoldToTalkEnd.undo),
    (300, false, false, HoldToTalkEnd.discard),
    (299, true, true, HoldToTalkEnd.undo),
    (300, true, true, HoldToTalkEnd.discard),
  ]) {
    test('a touch of $held ms, ${onButton ? 'on' : 'off'} the button'
        '${takenAway ? ', taken away' : ''}: ${end.name}', () {
      check(
        holdToTalkEnd(
          held: Duration(milliseconds: held),
          onButton: onButton,
          takenAway: takenAway,
        ),
      ).equals(end);
    });
  }

  test(
    'a call held to talk begins muted; what is said while the button is held '
    'goes as one message, pauses and all, and the call is muted again',
    () => onFakeTime(() async {
      final call = await _startHeldCall();
      check(call.state.phase).equals(ChatVoiceModePhase.muted);
      check(call.state.holdToTalk).isTrue();
      check(call.input.beginCalls).equals(0);

      await call.controller.beginTalking();
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      check(call.input.listensThroughPauses).isTrue();
      await call.input.completeCurrent('When does the ferry', close: false);
      await Future<void>.delayed(const Duration(seconds: 3));
      // One whose recognizer ends at a pause listens again.
      await call.input.completeCurrent('leave');
      await Future<void>.delayed(const Duration(seconds: 3));
      check(call.sent).isEmpty();
      check(call.state.transcript).equals('When does the ferry leave');
      check(call.state.phase).equals(ChatVoiceModePhase.listening);

      call.input.lastWords = Future.value('on Sunday');
      await call.controller.endTalking(HoldToTalkEnd.send);
      check(call.input.isListening).isFalse();
      check(call.input.listensThroughPauses).isFalse();
      await _until(() => call.tts.finishedTexts.isNotEmpty);
      await Future<void>.delayed(const Duration(seconds: 3));
      check(call.sent).deepEquals(['When does the ferry leave on Sunday']);
      check(call.state.phase).equals(ChatVoiceModePhase.muted);
      await _stopsAtOnce(call.controller);
    }),
  );

  test(
    'a call that begins muted in a new chat leaves the open one at once',
    () => onFakeTime(() async {
      final input = _FakeVoiceInputService();
      final container = _callContainer(input);
      addTearDown(container.dispose);
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'local:earlier',
              title: 'Earlier',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
          );
      final controller = container.read(
        chatVoiceModeControllerProvider.notifier,
      );
      await controller.start(startNewConversation: true, holdToTalk: true);
      check(container.read(activeConversationProvider)).isNull();
      await _stopsAtOnce(controller);
    }),
  );

  test(
    'the button let go of before the microphone is open again: what was heard '
    'goes',
    () => onFakeTime(() async {
      final call = await _startHeldCall();
      await call.controller.beginTalking();
      await call.input.completeCurrent('Is the pier open');
      final opening = Completer<void>();
      call.input.nextBeginListeningGate = opening;
      await call.input.closeCurrent();
      await call.controller.endTalking(HoldToTalkEnd.send);
      opening.complete();
      await _until(() => call.sent.isNotEmpty);
      check(call.sent).deepEquals(['Is the pier open']);
      await _stopsAtOnce(call.controller);
    }),
  );

  test(
    'a tap opens the microphone until the next, and then each utterance goes '
    'as it ends',
    () => onFakeTime(() async {
      final call = await _startHeldCall();
      await call.controller.beginTalking();
      await call.controller.endTalking(HoldToTalkEnd.tap);
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      await call.input.completeCurrent('Is the pier open');
      await _until(() => call.tts.finishedTexts.isNotEmpty);
      check(call.sent).deepEquals(['Is the pier open']);
      await _until(() => call.state.phase == ChatVoiceModePhase.listening);

      await call.controller.beginTalking();
      await call.controller.endTalking(HoldToTalkEnd.tap);
      await Future<void>.delayed(const Duration(seconds: 3));
      check(call.state)
        ..has((it) => it.phase, 'phase').equals(ChatVoiceModePhase.muted)
        ..has((it) => it.notice, 'notice').isNull();
      await _stopsAtOnce(call.controller);
    }),
  );

  for (final (end, wasOpen, phase) in const [
    (HoldToTalkEnd.discard, false, ChatVoiceModePhase.muted),
    (HoldToTalkEnd.discard, true, ChatVoiceModePhase.muted),
    (HoldToTalkEnd.undo, false, ChatVoiceModePhase.muted),
    (HoldToTalkEnd.undo, true, ChatVoiceModePhase.listening),
  ]) {
    test(
      'a hold that ends as ${end.name}, the microphone '
      '${wasOpen ? 'open' : 'muted'} before, sends nothing',
      () => onFakeTime(() async {
        final call = await _startHeldCall();
        if (wasOpen) await call.controller.toggleMute();
        await call.controller.beginTalking();
        if (end == HoldToTalkEnd.discard) {
          await call.input.completeCurrent('Never mind', close: false);
        }
        call.input.lastWords = Future.value('at all');
        await call.controller.endTalking(end);
        await Future<void>.delayed(const Duration(seconds: 3));
        check(call.sent).isEmpty();
        check(call.state)
          ..has((it) => it.phase, 'phase').equals(phase)
          ..has((it) => it.transcript, 'transcript').isEmpty()
          ..has((it) => it.notice, 'notice').isNull();

        // Only that once: the next words before a mute go.
        if (!wasOpen) await call.controller.toggleMute();
        if (call.state.isMuted) await call.controller.toggleMute();
        call.input.lastWords = Future.value('Is the pier open');
        await call.controller.toggleMute();
        await _until(() => call.sent.isNotEmpty);
        check(call.sent).deepEquals(['Is the pier open']);
        await _stopsAtOnce(call.controller);
      }),
    );
  }

  test(
    'held while a reply is spoken, the reply stops and the call listens; a tap '
    'then leaves it speaking',
    () => onFakeTime(() async {
      final call = await _startHeldCall(
        speech: _FakeTextToSpeechService()..holdCompletion = true,
      );
      await call.controller.beginTalking();
      call.input.lastWords = Future.value('Is the pier open');
      await call.controller.endTalking(HoldToTalkEnd.send);
      await _until(() => call.state.isSpeaking);

      final stops = call.tts.stopCalls;
      await call.controller.beginTalking();
      await call.controller.endTalking(HoldToTalkEnd.tap);
      await Future<void>.delayed(const Duration(seconds: 1));
      check(call.state.isSpeaking).isTrue();
      check(call.tts.stopCalls).equals(stops);
      await call.controller.toggleMute();

      await call.controller.beginTalking();
      await Future<void>.delayed(const Duration(seconds: 1));
      check(call.state.isSpeaking).isFalse();
      check(call.tts.stopCalls).isGreaterThan(stops);
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      call.input.lastWords = Future.value('And on Sunday');
      await call.controller.endTalking(HoldToTalkEnd.send);
      await _until(() => call.sent.length == 2);
      check(call.sent.last).equals('And on Sunday');
      await _stopsAtOnce(call.controller);
    }),
  );

  test(
    'a pause throws a hold away, and the call rests muted once it is over',
    () => onFakeTime(() async {
      final call = await _startHeldCall();
      await call.controller.beginTalking();
      await call.input.completeCurrent('Never mind', close: false);
      await call.controller.pause();
      await call.controller.endTalking(HoldToTalkEnd.send);
      await call.controller.resume();
      await Future<void>.delayed(const Duration(seconds: 3));
      check(call.sent).isEmpty();
      check(call.input.isListening).isFalse();
      check(call.state)
        ..has((it) => it.phase, 'phase').equals(ChatVoiceModePhase.muted)
        ..has((it) => it.transcript, 'transcript').isEmpty();
      await _stopsAtOnce(call.controller);
    }),
  );

  test(
    'a hold in which no words were heard says so',
    () => onFakeTime(() async {
      final call = await _startHeldCall();
      await call.controller.beginTalking();
      call.input.lastWords = Future.value('Um.');
      await call.controller.endTalking(HoldToTalkEnd.send);
      await Future<void>.delayed(const Duration(seconds: 1));
      check(call.sent).isEmpty();
      check(call.state.notice).equals(ChatVoiceModeNotice.nothingHeard);
      await _stopsAtOnce(call.controller);
    }),
  );

  test(
    'the longest hold ends by itself: what was said goes, and it says so',
    () => onFakeTime(() async {
      final call = await _startHeldCall();
      await call.controller.beginTalking();
      await call.input.completeCurrent('A long story', close: false);
      await Future<void>.delayed(longestHoldToTalk);
      await _until(() => call.sent.isNotEmpty);
      check(call.sent).deepEquals(['A long story']);
      check(call.state.isMuted).isTrue();
      check(call.state.notice).equals(ChatVoiceModeNotice.holdTooLong);
      await call.controller.endTalking(HoldToTalkEnd.send);
      await Future<void>.delayed(const Duration(seconds: 1));
      check(call.sent).length.equals(1);
      await _stopsAtOnce(call.controller);
    }),
  );

  for (final keeps in [true, false]) {
    test(
      'words of one hold recognized only during the next go '
      '${keeps ? 'with it' : 'alone when that is thrown away'}',
      () => onFakeTime(() async {
        final call = await _startHeldCall();
        final recognized = Completer<String>();
        call.input.lastWords = recognized.future;
        await call.controller.beginTalking();
        await call.controller.endTalking(HoldToTalkEnd.send);
        await call.controller.beginTalking();
        recognized.complete('Is the pier open');
        await Future<void>.delayed(const Duration(seconds: 1));
        check(call.sent).isEmpty();
        await call.input.completeCurrent('on Sunday', close: false);
        await call.controller.endTalking(
          keeps ? HoldToTalkEnd.send : HoldToTalkEnd.discard,
        );
        await _until(() => call.sent.isNotEmpty);
        check(call.sent)
            .deepEquals(['Is the pier open${keeps ? ' on Sunday' : ''}']);
        await _stopsAtOnce(call.controller);
      }),
    );
  }
}
