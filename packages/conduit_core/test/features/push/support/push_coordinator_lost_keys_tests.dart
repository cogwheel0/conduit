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

    /// Has the platform fail to list the keys the next time.
    void failNextList(_Harness h) => h.platform.listGate = Completer<void>()
      ..future.ignore()
      ..completeError(StateError('locked'));

    // A loss noticed in the minute after a recovery waits for that minute to
    // end, then is set up; another in the same minute adds no second setup.
    for (final fails in [false, true]) {
      test(
        'a key lost again within the minute is set up once the minute '
        'ends${fails ? ', when the keys cannot be listed then too' : ''}',
        () {
          _onFakeClock((async, run) {
            final h = run(
              _Harness.start(targets: [_owui, _hermes], clock: _clockOf(async)),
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
            if (fails) failNextList(h);

            async.elapse(_Harness.timings.resumeRetryInterval);
            async.flushMicrotasks();
            check(h.record(_hermes.scope).sid)
                .not((it) => it.equals(recovered));
            check(h.status(_hermes.scope)).equals(PushStatus.on);
            check(hermesCreates()).equals(3);
          });
        },
      );
    }

    // The accounts the user keeps are still set up. The one signed out is not,
    // though its session ends only after its push.
    for (final (over, fails) in [
      (true, false),
      (false, false),
      (false, true),
    ]) {
      test('a key lost before a sign-out is not set up again '
          '${over ? 'after it' : 'while it runs'}'
          '${fails ? ', when the keys cannot be listed' : ''}', () {
        _onFakeClock((async, run) {
          final h = run(
            _Harness.start(
              targets: [_owui, _owui2, _hermes],
              // So that a removal can still run when the minute ends.
              timings: const PushTimings(
                testTimeout: Duration(milliseconds: 300),
                testPollInterval: Duration(milliseconds: 10),
              ),
              clock: _clockOf(async),
            ),
          );
          run(h.coordinator.setEnabled(true));
          int creates(PushTarget target) =>
              h.log.where((line) => line == 'create ${target.scope}').length;
          // Twice within the minute: the second waits for it to end.
          for (var loss = 0; loss < 2; loss++) {
            h.platform.subscriptions.clear();
            run(h.coordinator.retry(_hermes.scope));
          }
          final (kept, left) = (creates(_owui), creates(_owui2));

          final gate = Completer<void>();
          if (!over) {
            async.elapse(
              _Harness.timings.resumeRetryInterval - const Duration(seconds: 4),
            );
            h.server(_owui2).unsubscribeGate = gate;
          }
          final leaving = h.coordinator.releaseOpenWebUiAccounts([
            _owui2.accountId,
          ]);
          if (over) {
            run(leaving);
          } else {
            async.elapse(const Duration(seconds: 1));
            if (fails) failNextList(h);
            async.elapse(const Duration(seconds: 2));
            check(h.log).any((it) => it.startsWith('unsubscribe-waiting'));
            // The minute has ended, and the removal has not.
            check(creates(_owui)).equals(kept + 1);
            check(h.record(_owui2.scope).sid).isNotNull();
            h.server(_owui2).unsubscribeGate = null;
            gate.complete();
          }
          async.elapse(_Harness.timings.resumeRetryInterval);
          async.flushMicrotasks();

          check(creates(_owui)).equals(kept + 1);
          check(creates(_owui2)).equals(left);
          check(h.record(_owui2.scope).sid).isNull();
        });
      });
    }

    test('a key lost while a setup waits is set up too, though the account it '
        'waited for has signed out', () {
      _onFakeClock((async, run) {
        final h = run(
          _Harness.start(
            targets: [_owui, _owui2, _hermes],
            clock: _clockOf(async),
          ),
        );
        run(h.coordinator.setEnabled(true));
        void lose(PushTarget target) =>
            h.platform.subscriptions.remove(h.record(target.scope).sid);
        for (var loss = 0; loss < 2; loss++) {
          lose(_owui2);
          run(h.coordinator.retry(_hermes.scope));
        }
        lose(_owui);
        final lost = h.record(_owui.scope).sid;
        run(h.coordinator.releaseOpenWebUiAccounts([_owui2.accountId]));

        async.elapse(_Harness.timings.resumeRetryInterval);
        async.flushMicrotasks();
        check(h.record(_owui.scope).sid)
            .isNotNull()
            .not((it) => it.equals(lost!));
        check(h.status(_owui.scope)).equals(PushStatus.on);
      });
    });
  });

  test('an account whose push was taken for a sign-out that did not happen is '
      'set up again', () async {
    final h = await _Harness.start(targets: [_owui]);
    await h.coordinator.setEnabled(true);
    await h.coordinator.releaseOpenWebUiAccounts([_owui.accountId]);
    check(h.server(_owui).subscriptions).isEmpty();

    await h.coordinator.setUpAgain(_owui.scope);
    check(h.server(_owui).subscriptions).length.equals(1);
    check(h.status(_owui.scope)).equals(PushStatus.on);
  });
}
