import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/providers/unanswered_changes.dart';
import 'package:test/test.dart';

/// A server with one switch, asked and answered by hand.
void main() {
  late UnansweredChanges<String> changes;
  late List<Completer<String>> sent;
  late List<String?> shown;

  Future<String> press(String to) => changes.change<String>(
    over: (_) => to,
    send: () {
      final answer = Completer<String>();
      sent.add(answer);
      return answer.future;
    },
    taken: (_, answer) => answer,
    shows: () => shown.add(changes.shown),
  );

  void start({bool inTurn = true}) {
    changes = UnansweredChanges(inTurn: inTurn)..read('off');
    sent = [];
    shown = [];
  }

  Future<void> refuse(int which) async {
    sent[which].completeError(StateError('refused'));
    await pumpEventQueue();
  }

  Future<void> take(int which, String answer) async {
    sent[which].complete(answer);
    await pumpEventQueue();
  }

  test('a change is shown before it is sent, and stays once it is taken', () async {
    start();
    final pressed = press('on');
    check(shown).deepEquals(['on']);
    check(sent).isEmpty();
    await pumpEventQueue();
    await take(0, 'on');
    check(await pressed).equals('on');
    check((changes.said, changes.shown)).equals(('on', 'on'));
  });

  test('refused, what the server said is shown again', () async {
    start();
    final pressed = check(press('on')).throws<StateError>();
    await pumpEventQueue();
    await refuse(0);
    await pressed;
    check(shown).deepEquals(['on', 'off']);
  });

  // By a read, or by another device's change that the read brings.
  for (final read in ['off', 'dimmed']) {
    test('a read that says $read meanwhile takes nothing back, and is what a '
        'refusal goes back to', () async {
      start();
      final pressed = check(press('on')).throws<StateError>();
      await pumpEventQueue();
      changes.read(read);
      check(changes.shown).equals('on');
      await refuse(0);
      await pressed;
      check(changes.shown).equals(read);
    });
  }

  for (final (first, second, end) in [
    (true, true, 'dimmed'),
    (true, false, 'on'),
    (false, true, 'dimmed'),
    (false, false, 'off'),
  ]) {
    test('pressed twice, the first ${first ? 'taken' : 'refused'} and the last '
        '${second ? 'taken' : 'refused'}: $end', () async {
      start();
      final presses = [press('on'), press('dimmed')];
      for (final press in presses) {
        press.ignore();
      }
      await pumpEventQueue();
      check(changes.shown).equals('dimmed');
      check(because: 'one after the other', sent).length.equals(1);
      first ? await take(0, 'on') : await refuse(0);
      check(because: 'the last press counts', changes.shown).equals('dimmed');
      second ? await take(1, 'dimmed') : await refuse(1);
      check(changes.shown).equals(end);
    });
  }

  test('sent side by side, an older answer says nothing over a newer one',
      () async {
    start(inTurn: false);
    unawaited(press('on'));
    unawaited(press('dimmed'));
    await pumpEventQueue();
    check(sent).length.equals(2);
    await take(1, 'dimmed');
    check(changes.shown).equals('dimmed');
    await take(0, 'on');
    check(changes.shown).equals('dimmed');
  });

  test('before anything is known nothing is shown, but the answer', () async {
    start();
    changes = UnansweredChanges();
    unawaited(press('on'));
    await pumpEventQueue();
    check(changes.shown).isNull();
    await take(0, 'on');
    check(changes.shown).equals('on');
  });
}
