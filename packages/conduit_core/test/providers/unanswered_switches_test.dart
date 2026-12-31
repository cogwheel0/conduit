import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/providers/unanswered_switches.dart';
import 'package:test/test.dart';

/// A server with switches that are off, asked and answered by hand.
void main() {
  late UnansweredSwitches<String> switches;
  late List<(String, bool, Completer<bool>)> sent;
  late List<(String, bool)> shown;

  setUp(() {
    switches = UnansweredSwitches();
    sent = [];
    shown = [];
  });

  Future<bool> press(String key, bool on) => switches.press(
    key,
    on,
    said: false,
    send: (on) {
      final answer = Completer<bool>();
      sent.add((key, on, answer));
      return answer.future;
    },
    shows: (on) => shown.add((key, on)),
  );

  Future<void> take(int which, bool side) async {
    sent[which].$3.complete(side);
    await pumpEventQueue();
  }

  Future<void> refuse(int which) async {
    sent[which].$3.completeError(StateError('refused'));
    await pumpEventQueue();
  }

  Iterable<(String, bool)> asked() => sent.map((it) => (it.$1, it.$2));

  test(
    'a press shows at once, over what is read, until it is answered',
    () async {
      final pressed = press('a', true);
      check(shown).deepEquals([('a', true)]);
      check(switches.shown('a', false)).isTrue();
      await take(0, true);
      check(await pressed).isTrue();
      check(switches.shown('a', false)).isFalse();
      check(shown).length.equals(1);
    },
  );

  test('presses end where the last one says, one request at a time', () async {
    final first = press('a', true);
    final second = press('a', false);
    check(asked()).deepEquals([('a', true)]);
    await take(0, true);
    check(asked()).deepEquals([('a', true), ('a', false)]);
    await take(1, false);
    check((await first, await second)).equals((false, true));
    check(shown).deepEquals([('a', true), ('a', false)]);

    // Where it is already, nothing more is asked.
    unawaited(press('a', true));
    unawaited(press('a', false));
    unawaited(press('a', true));
    await take(2, true);
    check(sent).length.equals(3);
  });

  test('one on its way does not hold up another', () async {
    unawaited(press('a', true));
    unawaited(press('b', true));
    check(asked()).deepEquals([('a', true), ('b', true)]);
    await take(1, true);
    await take(0, true);
  });

  test(
    'refused, the side the server has is shown again, as it was read last',
    () async {
      var refused = check(press('a', true)).throws<StateError>();
      await refuse(0);
      await refused;
      check(shown).deepEquals([('a', true), ('a', false)]);

      refused = check(press('a', true)).throws<StateError>();
      // Another device turned it on meanwhile.
      switches.shown('a', true);
      await refuse(1);
      await refused;
      check(shown.last).equals(('a', true));
    },
  );

  test(
    'a refusal of an older press says nothing, the last one is asked still',
    () async {
      final first = press('a', true);
      final second = press('a', false);
      await refuse(0);
      check(asked().last).equals(('a', false));
      await take(1, false);
      check((await first, await second)).equals((false, true));
    },
  );

  test('a server with another side is asked once more for each press, and its '
      'side stands then', () async {
    unawaited(press('a', true));
    await take(0, false);
    check(sent).length.equals(2);
    unawaited(press('a', true));
    await take(1, false);
    await take(2, false);
    check(shown.last).equals(('a', true));
    await take(3, false);
    check(sent).length.equals(4);
    check(shown.last).equals(('a', false));
  });
}
