import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/realtime_call/call_words.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

final class _Send implements CallWordsSend {
  _Send({this.withdraws = true});

  final bool withdraws;
  final done = Completer<bool>();
  var takenBack = false;

  @override
  Future<bool> get stored => done.future;

  @override
  bool withdraw() => withdraws && (takenBack = true);
}

/// What the user said in a call is in one place once its account is gone.
void main() {
  late CallWords words;
  late List<List<String>> kept;
  late List<bool> told;
  late bool keeps;

  setUp(() {
    words = CallWords();
    kept = [];
    told = [];
    keeps = true;
  });

  Future<void> leave({bool deleted = false}) => words.leave(
    keep: deleted
        ? null
        : (said) {
            kept.add(said);
            return keeps;
          },
    tell: ({required kept}) => told.add(kept),
  );

  test('words only heard are kept in the order they were said, before the '
      'account closes, and told once', () async {
    words
      ..heard('one', 'How deep is the pond?')
      ..heard('two', 'And how')
      ..heard('two', 'And how wide?');
    final left = leave();
    check(kept).deepEquals([
      ['How deep is the pond?', 'And how wide?'],
    ]);
    await left;
    check(told).deepEquals([true]);
    await leave();
    check(told).length.equals(1);
  });

  test('words let go, or that the chat has, are kept nowhere', () async {
    final send = _Send();
    words
      ..heard('one', 'Never mind.')
      ..letGo('one')
      ..heard('two', 'How wide?')
      ..sending('two', send);
    send.done.complete(true);
    await pumpEventQueue();
    await leave();
    check(kept).isEmpty();
    check(told).isEmpty();
  });

  test('a send that can be taken back is, and its words are kept', () async {
    final send = _Send();
    words
      ..heard('one', 'How wide?')
      ..sending('one', send);
    await leave();
    check(send.takenBack).isTrue();
    check(kept).deepEquals([
      ['How wide?'],
    ]);
  });

  for (final stored in [true, false]) {
    test('one being stored is waited for, and its words are kept only if '
        'that fails: ${stored ? 'stored' : 'failed'}', () async {
      final send = _Send(withdraws: false);
      words
        ..heard('one', 'How deep?')
        ..sending('one', send)
        ..heard('two', 'How wide?');
      final left = leave();
      await pumpEventQueue();
      check(kept).isEmpty();
      send.done.complete(stored);
      await left;
      // In the order they were said.
      check(kept).deepEquals([
        [if (!stored) 'How deep?', 'How wide?'],
      ]);
      check(told).deepEquals([true]);
    });
  }

  test('one that takes too long to store does not hold up the others, and '
      'follows them should it fail', () {
    fakeAsync((time) {
      final send = _Send(withdraws: false);
      words
        ..heard('one', 'How deep?')
        ..sending('one', send)
        ..heard('two', 'How wide?');
      unawaited(leave());
      time.elapse(const Duration(seconds: 4));
      check(kept).deepEquals([
        ['How wide?'],
      ]);
      send.done.complete(false);
      time.flushMicrotasks();
      check(kept).deepEquals([
        ['How wide?'],
        ['How deep?'],
      ]);
      check(told).deepEquals([true]);
    });
  });

  test('words that could not be kept are not said to be', () async {
    keeps = false;
    words.heard('one', 'How wide?');
    await leave();
    check(told).deepEquals([false]);
  });

  test('with the account\'s chats deleted nothing is kept or told', () async {
    final send = _Send();
    words
      ..heard('one', 'How wide?')
      ..sending('one', send)
      ..heard('two', 'How deep?');
    await leave(deleted: true);
    check(kept).isEmpty();
    check(told).isEmpty();
  });

  test('a call that is over waits for its sends, and lets the rest go', () async {
    final send = _Send(withdraws: false);
    words
      ..heard('one', 'How wide?')
      ..sending('one', send)
      ..heard('two', 'Never mind.');
    var over = false;
    unawaited(words.over().then((_) => over = true));
    await pumpEventQueue();
    check(over).isFalse();
    send.done.complete(false);
    await pumpEventQueue();
    check(over).isTrue();
    await leave();
    check(kept).isEmpty();
  });
}
