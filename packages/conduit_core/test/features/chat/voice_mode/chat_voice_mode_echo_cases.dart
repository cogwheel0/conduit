part of 'chat_voice_mode_controller_test.dart';

void _replyEchoTests() {
  for (final (:after, :stillCaption, :sent) in const [
    (after: Duration(milliseconds: 1500), stillCaption: false, sent: false),
    (after: Duration(milliseconds: 3500), stillCaption: false, sent: true),
    (after: Duration(milliseconds: 3500), stillCaption: true, sent: false),
    (after: Duration(seconds: 4), stillCaption: true, sent: true),
  ]) {
    fakeTimeTest('barge-in ${sent ? 'sends' : 'ignores'} the reply\'s last '
        'sentence heard ${after.inMilliseconds} ms after it played out'
        '${stillCaption ? ', as a still caption' : ''}', () async {
      var now = DateTime.utc(2026, 1, 1, 9);
      await withClock(Clock(() => now), () async {
        final call = await _startBargeInCall();
        final chunks = call.replyChunks;
        for (var i = 0; i < chunks.length; i++) {
          call.tts.emitChunkStarted(i);
        }
        call.tts.emitCompleted();
        await _until(() => call.state.phase == ChatVoiceModePhase.listening);

        // The recognizer listened through playback, and finalizes the last
        // sentence it heard after the silence that follows (#900). Only a
        // recent echo is ignored: later, the caller may say it themselves.
        final lastSentence = _words(chunks.last).join(' ');
        now = now.add(after);
        await call.input.completeCurrent(
          lastSentence,
          stillCaption: stillCaption,
          close: false,
        );
        if (sent) {
          await _until(() => call.userMessages.length == 2);
          check(call.userMessages.last).equals(lastSentence);
        } else {
          await call.input.completeCurrent(
            'and what about tomorrow',
            close: false,
          );
          await _until(() => call.userMessages.length == 2);
          check(call.userMessages).deepEquals(<String>[
            'first assistant turn',
            'and what about tomorrow',
          ]);
        }
        await call.controller.stop();
      });
    });
  }

  fakeTimeTest('barge-in sends a short interruption that repeats words from '
      'the middle of the reply', () async {
    final call = await _startBargeInCall();
    final chunks = call.replyChunks;
    final index = chunks.indexWhere((chunk) => _words(chunk).length >= 5);
    check(index).isGreaterOrEqual(0);
    for (var i = 0; i <= index; i++) {
      call.tts.emitChunkStarted(i);
    }
    await _until(() => call.state.spokenResponse == chunks[index]);

    // Two words from inside the sentence being spoken, which no sentence
    // just spoken ends with: the caller saying them, not their echo.
    final words = _words(chunks[index]);
    final previous = index > 0 ? _words(chunks[index - 1]) : <String>[];
    final repeat = [
      for (var start = 1; start + 2 < words.length; start++)
        words.sublist(start, start + 2),
    ].firstWhere((pair) => !_endsWith(previous, pair)).join(' ');
    await call.input.completeCurrent(repeat, close: false);
    await _until(() => call.userMessages.length == 2);

    check(call.userMessages.last).equals(repeat);
    check(call.stopGenerationCalls).equals(1);
    await call.controller.stop();
  });

  fakeTimeTest(
    'barge-in ignores the last words of the sentence that just played',
    () async {
      final call = await _startBargeInCall();
      final chunks = call.replyChunks;
      check(chunks.length).isGreaterOrEqual(2);
      call.tts
        ..emitChunkStarted(0)
        ..emitChunkStarted(1);
      await _until(() => call.state.spokenResponse == chunks[1]);

      // The recognizer finalizes the end of a sentence after the pause that
      // follows it, while the next one plays.
      final words = _words(chunks[0]);
      final echo = words.sublist(words.length < 2 ? 0 : words.length - 2);
      await call.input.completeCurrent(echo.join(' '), close: false);
      await call.input.completeCurrent(
        'wait, what about penguins',
        close: false,
      );
      await _until(() => call.userMessages.length == 2);

      check(call.userMessages).deepEquals(<String>[
        'first assistant turn',
        'wait, what about penguins',
      ]);
      check(call.stopGenerationCalls).equals(1);
      await call.controller.stop();
    },
  );

  fakeTimeTest('barge-in ignores a still caption of the reply, a few words '
      'from its middle or all of it', () async {
    final call = await _startBargeInCall();
    final chunks = call.replyChunks;
    check(chunks.length).isGreaterOrEqual(3);
    final index = chunks.indexWhere((chunk) => _words(chunk).length >= 5);
    for (var i = 0; i <= index; i++) {
      call.tts.emitChunkStarted(i);
    }
    await _until(() => call.state.spokenResponse == chunks[index]);
    // The caption stopped while the reply went on.
    await call.input.completeCurrent(
      _words(chunks[index]).take(2).join(' '),
      stillCaption: true,
      close: false,
    );
    for (var i = index + 1; i < chunks.length; i++) {
      call.tts.emitChunkStarted(i);
    }
    call.tts.emitCompleted();
    await _until(() => call.state.phase == ChatVoiceModePhase.listening);
    // One request can hear a reply from its first word to its last.
    await call.input.completeCurrent(
      _words(chunks.join(' ')).join(' '),
      stillCaption: true,
      close: false,
    );
    // Once the reply is over, a few words from it are more likely an answer.
    final answer = _words(chunks.last).take(2).join(' ');
    await call.input.completeCurrent(
      answer,
      stillCaption: true,
      close: false,
    );
    await _until(() => call.userMessages.length == 2);

    check(call.userMessages).deepEquals(<String>[
      'first assistant turn',
      answer,
    ]);
    check(call.stopGenerationCalls).equals(0);
    await call.controller.stop();
  });

  test('a still caption is compared with the reply as far back as it can reach',
      () {
    const spoken = [
      'The first train leaves at nine.',
      'It stops in three towns on the way.',
      'Tickets are sold on board.',
      'Bring a coat because the hall is cold.',
      'Lunch is served at noon.',
    ];
    bool echo(String heard, {bool stillCaption = true}) => isReplyEcho(
      heard,
      spoken,
      playing: false,
      stillCaption: stillCaption,
    );

    check(echo(spoken.join(' '))).isTrue();
    check(echo('sold on board bring a coat because the hall is cold '
        'lunch is served at noon')).isTrue();
    // A question about the opening, one word off it.
    check(echo('the last train leaves at nine')).isFalse();
    check(echo('lunch is served at noon', stillCaption: false)).isTrue();
  });
}

/// [text]'s words as a recognizer writes them: lower case, no punctuation.
List<String> _words(String text) =>
    RegExp(r"[\w']+")
        .allMatches(text.toLowerCase())
        .map((match) => match[0]!)
        .toList();

bool _endsWith(List<String> words, List<String> tail) =>
    words.length >= tail.length &&
    Iterable<int>.generate(tail.length)
        .every((i) => words[words.length - tail.length + i] == tail[i]);
