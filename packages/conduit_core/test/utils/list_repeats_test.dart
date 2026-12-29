import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/utils/list_repeats.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

void main() {
  test('a try still under way as another start came leaves that one alone', () {
    fakeAsync((time) {
      final repeats = ListRepeats();
      final asked = <String>[];
      Duration? retry(int tries, Object error) {
        asked.add('$error $tries');
        return tries < 2 ? const Duration(seconds: 1) : null;
      }

      final old = Completer<Object?>();
      repeats.start(
        'old',
        missing: () => true,
        read: () => old.future,
        retry: retry,
      );
      time.elapse(const Duration(seconds: 1));
      repeats.start(
        'new',
        missing: () => true,
        read: () async => null,
        retry: retry,
      );
      old.complete('late');
      time.elapse(const Duration(minutes: 1));
      check(asked).deepEquals(['old 0', 'new 0', 'new 1', 'new 2']);
    });
  });
}
