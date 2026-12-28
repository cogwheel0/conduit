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

/// Long enough on fake time for a message, its reply and the listen after it.
Future<void> _settled() => Future<void>.delayed(const Duration(seconds: 6));

typedef _Act = Future<void> Function(_MuteCall call);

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
      await _settled();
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
      await _settled();
      check(call.sent).deepEquals(['Is the pier open']);
      await _stopsAtOnce(call.controller);
    }),
  );

  for (final end in [HoldToTalkEnd.send, HoldToTalkEnd.discard]) {
    test(
      'a second hold, over (${end.name}) while the microphone still closes '
      'after the first, leaves the first one\'s words',
      () => onFakeTime(() async {
        final call = await _startHeldCall();
        await call.controller.beginTalking();
        await call.input.completeCurrent('Is the pier open');
        call.input.nextBeginListeningGate = Completer<void>();
        await call.input.closeCurrent();
        final closing = Completer<void>();
        call.input.nextStopListeningGate = closing;
        // Each waits for the microphone, which is held here.
        final done = [
          call.controller.endTalking(HoldToTalkEnd.send),
          call.controller.beginTalking(),
          call.controller.endTalking(end),
        ];
        await Future<void>.delayed(const Duration(milliseconds: 10));
        closing.complete();
        await done.wait;
        await _settled();
        check(call.sent).deepEquals(['Is the pier open']);
        check(call.state.notice).isNull();
        await _stopsAtOnce(call.controller);
      }),
    );
  }

  test(
    'a tap opens the microphone until the next, and then each utterance goes '
    'as it ends',
    () => onFakeTime(() async {
      final call = await _startHeldCall();
      await call.controller.beginTalking();
      await call.controller.endTalking(HoldToTalkEnd.tap);
      check(call.state.phase).equals(ChatVoiceModePhase.listening);
      await call.input.completeCurrent('Is the pier open');
      await _settled();
      check(call.sent).deepEquals(['Is the pier open']);
      await _settled();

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
        await _settled();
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
      await _settled();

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
      await _settled();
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
    'words a hold has heard go though a phone call comes before its last ones '
    'are recognized',
    () => onFakeTime(() async {
      final call = await _startHeldCall();
      await call.controller.beginTalking();
      await call.input.completeCurrent('Is the pier open', close: false);
      final recognized = Completer<String>();
      call.input.lastWords = recognized.future;
      await call.controller.endTalking(HoldToTalkEnd.send);
      call.audio.interruptionEvents.add(true);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      recognized.complete('on Sunday');
      await _settled();
      check(call.sent).deepEquals(['Is the pier open']);
      call.audio.interruptionEvents.add(false);
      await _settled();
      check(call.sent).length.equals(1);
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
      check(call.state.isHeld).isTrue();
      await Future<void>.delayed(longestHoldToTalk);
      await _settled();
      check(call.state.isHeld).isFalse();
      check(call.sent).deepEquals(['A long story']);
      check(call.state.isMuted).isTrue();
      check(call.state.notice).equals(ChatVoiceModeNotice.holdTooLong);
      await call.controller.endTalking(HoldToTalkEnd.send);
      await Future<void>.delayed(const Duration(seconds: 1));
      check(call.sent).length.equals(1);
      await _stopsAtOnce(call.controller);
    }),
  );

  for (final (what, end, sent) in <(String, _Act, List<String>)>[
    (
      'is sent',
      (call) => call.controller.endTalking(HoldToTalkEnd.send),
      ['Is the pier open on Sunday'],
    ),
    (
      'turns out to be a tap',
      (call) => call.controller.endTalking(HoldToTalkEnd.tap),
      ['Is the pier open on Sunday'],
    ),
    (
      'is thrown away',
      (call) => call.controller.endTalking(HoldToTalkEnd.discard),
      ['Is the pier open'],
    ),
    (
      'is taken back',
      (call) => call.controller.endTalking(HoldToTalkEnd.undo),
      ['Is the pier open'],
    ),
    (
      'is cut off by a pause',
      (call) => call.controller.pause(),
      ['Is the pier open'],
    ),
    (
      'is cut off by a phone call',
      (call) async => call.audio.interruptionEvents.add(true),
      ['Is the pier open'],
    ),
  ]) {
    test(
      'words of one hold recognized only during the next go when that $what',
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
        await end(call);
        await _settled();
        check(call.sent).deepEquals(sent);
        if (what.startsWith('is cut off')) {
          await call.controller.resume();
          await _settled();
          check(call.sent).deepEquals(sent);
          check(call.state.phase).equals(ChatVoiceModePhase.muted);
        }
        await _stopsAtOnce(call.controller);
      }),
    );
  }

  for (final (first, second) in [
    (true, true),
    (true, false),
    (false, true),
    (false, false),
  ]) {
    for (final (what, order, together) in const [
      ('the first over first', [0, 1], false),
      ('the second over first', [1, 0], false),
      ('both over at once', [0, 1], true),
      ('both over at once, the second first', [1, 0], true),
    ]) {
      final known = [first, second];
      const words = ['Is the pier open', 'on Sunday'];
      final sent = [
        for (final (hold, isKnown) in known.indexed)
          if (isKnown) words[hold],
      ].join(' ');
      test(
        'two holds let go of before either is recognized, the first '
        '${first ? 'known' : 'failing'}, the second '
        '${second ? 'known' : 'failing'}, $what: sends "$sent"',
        () => onFakeTime(() async {
          final call = await _startHeldCall();
          final recognized = [Completer<String>(), Completer<String>()];
          for (final words in recognized) {
            call.input.lastWords = words.future;
            await call.controller.beginTalking();
            await call.controller.endTalking(HoldToTalkEnd.send);
          }
          for (final hold in order) {
            known[hold]
                ? recognized[hold].complete(words[hold])
                : recognized[hold].completeError(StateError('noise'));
            if (!together) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
          }
          await _settled();
          check(call.sent).deepEquals([if (sent.isNotEmpty) sent]);
          check(call.state.phase).equals(
            first && second
                ? ChatVoiceModePhase.muted
                : ChatVoiceModePhase.error,
          );
          await _stopsAtOnce(call.controller);
        }),
      );
    }
  }

  for (final disposed in [true, false]) {
    test(
      'a call ${disposed ? 'disposed of' : 'hung up'} during a hold leaves the '
      'microphone to end at pauses again',
      () => onFakeTime(() async {
        final call = await _startHeldCall();
        await call.controller.beginTalking();
        check(call.input.listensThroughPauses).isTrue();
        if (disposed) {
          call.container.dispose();
        } else {
          await _stopsAtOnce(call.controller);
        }
        await _settled();
        check(call.input.listensThroughPauses).isFalse();
      }),
    );
  }

  test(
    'let go before the reply gave way, a hold leaves it speaking and opens no '
    'microphone',
    () => onFakeTime(() async {
      final call = await _startHeldCall(
        speech: _FakeTextToSpeechService()..holdCompletion = true,
      );
      await call.controller.beginTalking();
      call.input.lastWords = Future.value('Is the pier open');
      await call.controller.endTalking(HoldToTalkEnd.send);
      await _settled();
      check(call.state.isSpeaking).isTrue();
      final listens = call.input.beginCalls;

      await call.controller.beginTalking();
      await call.controller.endTalking(HoldToTalkEnd.send);
      await _settled();
      check(call.state.isSpeaking).isTrue();
      check(call.input.beginCalls).equals(listens);
      await _stopsAtOnce(call.controller);
    }),
  );
}
