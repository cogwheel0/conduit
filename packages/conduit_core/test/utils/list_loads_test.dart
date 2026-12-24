import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/utils/list_loads.dart';
import 'package:test/test.dart';

void main() {
  test(
    'settles once the newest read finishes, while an older one has not',
    () async {
      final loads = ListLoads();
      final older = loads.start();
      final settled = loads.settled();
      var done = false;
      unawaited(settled.then((_) => done = true));

      final newer = loads.start();
      await pumpEventQueue();
      check(done).isFalse();
      newer.finish();

      // The older read is still under way.
      await settled;
      older.finish();
    },
  );

  group('a start that goes by results', () {
    late ListLoads loads;
    late ListLoad before;
    late ListLoad start;
    setUp(() {
      loads = ListLoads();
      before = loads.start();
      start = loads.sinceNow();
    });

    test('is answered by any read, whenever that began', () async {
      final after = loads.start();
      check(start.isAnswered).isFalse();
      final answered = start.answered();
      after.finish();
      before
        ..gotResult()
        ..finish();
      check(start.isAnswered).isTrue();
      check(await answered).isTrue();
      check(loads.sinceNow().isAnswered).isFalse();
    });

    test('is unanswered once every read ended without one', () async {
      final after = loads.start();
      var known = false;
      final answered = start.answered().whenComplete(() => known = true);
      after.finish();
      await pumpEventQueue();
      check(known).isFalse();
      before.finish();
      check(await answered).isFalse();
    });

    test('waits for no read made for something since gone', () async {
      loads.start(current: () => false);
      before.finish();
      check(await start.answered()).isFalse();
    });
  });

  test('what was asked to be written is written, also after one that fails',
      () async {
    final loads = ListLoads();
    final release = Completer<void>();
    final written = <int>[];
    final load = loads.start();
    load.write(() => throw StateError('disk full')).ignore();
    load.write(() async {
      await release.future;
      written.add(1);
    }).ignore();
    var done = false;
    final all = loads.written.whenComplete(() => done = true);
    await pumpEventQueue();
    check(done).isFalse();
    release.complete();
    await all;
    check(written).deepEquals([1]);
  });
}
