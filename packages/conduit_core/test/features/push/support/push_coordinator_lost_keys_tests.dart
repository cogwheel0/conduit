part of '../push_coordinator_test.dart';

/// Keys the platform no longer lists, while their accounts' records still
/// name them: the iOS ledger repairs an unreadable removal list by deleting
/// every key, during one account's setup.
void _lostKeysTests() {
  group('keys the platform lost', () {
    test('every account whose key went is set up again, not only the one '
        'whose setup found it', () async {
      final h = await _Harness.start(targets: [_owui, _hermes]);
      await h.coordinator.setEnabled(true);
      final hermesSid = h.record(_hermes.scope).sid;

      h.platform.subscriptions.clear();
      await h.coordinator.retry(_owui.scope);

      await h.until(
        () =>
            h.record(_hermes.scope).sid != hermesSid &&
            h.status(_hermes.scope) == PushStatus.on,
        timeout: const Duration(seconds: 1),
      );
      check(h.platform.subscriptions.values.map((keys) => keys.scope).toSet())
          .deepEquals({_owui.scope, _hermes.scope});
    });

    test('a sweep whose list comes after the coordinator is gone does '
        'nothing', () async {
      final platform = _Platform([]);
      await platform.createSubscription(
        _owui.scope,
        age: const Duration(minutes: 5),
      );
      final listing = platform.listGate = Completer<void>();
      final h = await _Harness.start(targets: [_owui], platform: platform);
      await h.until(() => h.log.contains('list-waiting'));
      h.dispose();
      listing.complete();
      await pumpEventQueue();
      check(platform.subscriptions).length.equals(1);
    });

    // A loss noticed in the minute after a recovery waits for that minute to
    // end, then is set up; another in the same minute adds no second setup.
    test('a key lost again within the minute is set up once the minute '
        'ends', () {
      fakeAsync((async) {
        T run<T>(Future<T> future) {
          T? result;
          future.then((value) => result = value);
          async.elapse(const Duration(seconds: 1));
          return result as T;
        }

        final h = run(
          _Harness.start(
            targets: [_owui, _hermes],
            clock: () => async.getClock(DateTime(2026, 12, 22)).now(),
          ),
        );
        run(h.coordinator.setEnabled(true));
        int hermesCreates() =>
            h.log.where((line) => line == 'create ${_hermes.scope}').length;

        h.platform.subscriptions.clear();
        run(h.coordinator.retry(_owui.scope));
        final recovered = h.record(_hermes.scope).sid;
        check(hermesCreates()).equals(2);

        for (var loss = 0; loss < 2; loss++) {
          h.platform.subscriptions.clear();
          run(h.coordinator.retry(_owui.scope));
        }
        check(h.record(_hermes.scope).sid).equals(recovered);

        async.elapse(_Harness.timings.resumeRetryInterval);
        async.flushMicrotasks();
        check(h.record(_hermes.scope).sid).not((it) => it.equals(recovered));
        check(h.status(_hermes.scope)).equals(PushStatus.on);
        check(hermesCreates()).equals(3);
      });
    });
  });
}
