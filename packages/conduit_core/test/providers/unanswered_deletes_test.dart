import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/providers/unanswered_deletes.dart';
import 'package:test/test.dart';

void main() {
  for (final (refused, read, after) in [
    (['a', 'b'], null, 'a b c'),
    (['b', 'a'], null, 'a b c'),
    // A read meanwhile has a row more on top, and one that stood between is gone.
    (['a', 'b'], ['n', 'a', 'b', 'c'], 'n a b c'),
    (['b'], ['n', 'b'], 'n b'),
  ]) {
    test('rows deleted one after the other and refused (${refused.join(', ')}) '
        'stand as they did, read $read', () async {
      final deletes = UnansweredDeletes<String, String>((row) => row);
      var rows = ['a', 'b', 'c'];
      final answers = <String, Completer<void>>{};
      for (final key in ['a', 'b']) {
        final answer = answers[key] = Completer<void>();
        deletes
            .press(
              key,
              send: () => answer.future,
              shows: () => rows = deletes.back(key, deletes.left(rows)),
            )
            .ignore();
      }
      check(rows).deepEquals(['c']);
      if (read != null) rows = deletes.left(read);
      for (final key in refused) {
        answers[key]!.completeError(StateError('no'));
        await pumpEventQueue();
      }
      check(rows.join(' ')).equals(after);
    });
  }
}
