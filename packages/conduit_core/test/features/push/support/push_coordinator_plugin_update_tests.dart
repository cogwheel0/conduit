part of '../push_coordinator_test.dart';

/// Conduit updates the push plugin of an account with push on by itself,
/// during that account's setup.
void _pluginUpdateTests() {
  group('plugin updates', () {
    const older = PushProbe.ready(
      updateAvailable: true,
      pluginVersion: '1.4.0',
      bundledVersion: '1.5.1',
      pluginUpdatable: true,
    );
    const current = PushProbe.ready(
      pluginVersion: '1.5.1',
      bundledVersion: '1.5.1',
    );
    PushPluginUpdateState updates(_Harness h) =>
        h.container.read(pushPluginUpdatesProvider);

    /// Runs [body] on fake time, with the push clock on it.
    void onFakeClock(
      void Function(FakeAsync async, T Function<T>(Future<T>) run) body,
    ) {
      fakeAsync((async) {
        T run<T>(Future<T> future) {
          T? result;
          future.then((value) => result = value);
          async.elapse(const Duration(seconds: 1));
          return result as T;
        }

        body(async, run);
      });
    }

    DateTime Function() clockOf(FakeAsync async) =>
        () => async.getClock(DateTime(2026, 12, 22)).now();

    test('an older function an admin may replace is updated as push is set '
        'up, and says so', () {
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [_owui], clock: clockOf(async)));
        h.server(_owui)
          ..probe = older
          ..probeAfterInstall = current;
        run(h.coordinator.setEnabled(true));

        check(h.server(_owui).installs).equals(1);
        check(h.status(_owui.scope)).equals(PushStatus.on);
        check(updates(h).updatedTo).deepEquals({_owui.scope: '1.5.1'});
        check(updates(h).failures).isEmpty();
      });
    });

    test('with automatic updates off, push stays on the installed one and '
        'offers the update, as before', () {
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [_owui], clock: clockOf(async)));
        run(
          h.container
              .read(pushPluginUpdatesProvider.notifier)
              .setAutomatic(false),
        );
        h.server(_owui).probe = older;
        run(h.coordinator.setEnabled(true));

        check(h.server(_owui).installs).equals(0);
        check(h.status(_owui.scope)).equals(PushStatus.updateAvailable);
        check(updates(h).updatedTo).isEmpty();
      });
    });

    test('one that did not finish keeps the installed one, is stored, and '
        'is tried again a day later or in the next app run', () {
      onFakeClock((async, run) {
        var h = run(_Harness.start(targets: [_owui], clock: clockOf(async)));
        h.server(_owui)
          ..probe = older
          ..installError = const PushBackendException(
            PushFailure(PushFailureReason.installFailed, detail: 'boom'),
          );
        run(h.coordinator.setEnabled(true));
        check(h.server(_owui).installs).equals(1);
        check(h.status(_owui.scope)).equals(PushStatus.updateAvailable);
        check(updates(h).failures[_owui.scope]).equals(
          const PushPluginUpdateFailure(version: '1.5.1', installed: '1.4.0'),
        );

        // Not on every return to the app.
        run(h.coordinator.retry(_owui.scope));
        check(h.server(_owui).installs).equals(1);
        async.elapse(const Duration(days: 1));
        run(h.coordinator.retry(_owui.scope));
        check(h.server(_owui).installs).equals(2);

        // The next app run tries once more, and this time it takes.
        h.dispose();
        h = run(
          _Harness.start(
            targets: [_owui],
            keepPreferences: true,
            clock: clockOf(async),
          ),
        );
        check(updates(h).failures).isNotEmpty();
        h.server(_owui)
          ..probe = older
          ..probeAfterInstall = current;
        run(h.coordinator.setEnabled(true));
        check(h.server(_owui).installs).equals(1);
        check(updates(h).failures).isEmpty();
        check(updates(h).updatedTo).deepEquals({_owui.scope: '1.5.1'});
      });
    });

    test('a check that fails right after the update leaves push on', () {
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [_owui], clock: clockOf(async)));
        h.server(_owui)
          ..probe = older
          ..updateAnswers = '1.5.1'
          ..probeAfterInstall = const PushProbe(PushProbeOutcome.failed);
        run(h.coordinator.setEnabled(true));
        check(h.status(_owui.scope)).equals(PushStatus.on);
        check(updates(h).updatedTo).deepEquals({_owui.scope: '1.5.1'});
      });
    });

    test('an update that did not finish is forgotten once the server runs a '
        'version as new, whoever installed it', () {
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [_owui], clock: clockOf(async)));
        h.server(_owui)
          ..probe = older
          ..installError = const PushBackendException(
            PushFailure(PushFailureReason.installFailed, detail: 'boom'),
          );
        run(h.coordinator.setEnabled(true));
        check(updates(h).failures).isNotEmpty();

        // The admin installed 1.6.0 by hand: no longer this app's to update.
        h.server(_owui).probe = const PushProbe.ready(
          pluginVersion: '1.6.0',
          bundledVersion: '1.5.1',
        );
        async.elapse(const Duration(days: 1));
        run(h.coordinator.retry(_owui.scope));
        check(updates(h).failures).isEmpty();
      });
    });

    test('the next app run tries an unfinished update even with push working '
        'and no full check due', () {
      onFakeClock((async, run) {
        var h = run(_Harness.start(targets: [_owui], clock: clockOf(async)));
        h.server(_owui)
          ..probe = older
          ..installError = const PushBackendException(
            PushFailure(PushFailureReason.installFailed, detail: 'boom'),
          );
        run(h.coordinator.setEnabled(true));
        check(h.status(_owui.scope)).equals(PushStatus.updateAvailable);
        final platform = h.platform;
        h.dispose();

        // The same device: its keys are still there, push works.
        h = run(
          _Harness.start(
            targets: [_owui],
            keepPreferences: true,
            platform: platform,
            startCoordinator: false,
            clock: clockOf(async),
          ),
        );
        h.server(_owui)
          ..probe = older
          ..probeAfterInstall = current;
        h.container.listen(pushCoordinatorProvider, (_, _) {});
        async.elapse(const Duration(seconds: 5));
        check(h.server(_owui).installs).equals(1);
        check(updates(h).updatedTo).deepEquals({_owui.scope: '1.5.1'});
      });
    });

    test('one Hermes refused is not tried again by itself', () {
      onFakeClock((async, run) {
        final h = run(
          _Harness.start(targets: [_hermes], clock: clockOf(async)),
        );
        h.server(_hermes)
          ..probe = older
          ..installError = const PushBackendException(
            PushFailure(
              PushFailureReason.installFailed,
              detail: 'update_refused',
            ),
          );
        run(h.coordinator.setEnabled(true));
        check(updates(h).failures[_hermes.scope])
            .isNotNull()
            .has((it) => it.refused, 'refused')
            .isTrue();

        async.elapse(const Duration(days: 2));
        run(h.coordinator.retry(_hermes.scope));
        check(h.server(_hermes).installs).equals(1);
      });
    });

    test('a Hermes connection with a watch out waits for the next check', () {
      onFakeClock((async, run) {
        final h = run(
          _Harness.start(targets: [_hermes], clock: clockOf(async)),
        );
        h.container
            .read(hermesPushWatchesProvider)
            .record('conn-1', 'turn', ttl: const Duration(hours: 6));
        h.server(_hermes)
          ..probe = older
          ..probeAfterInstall = current;
        run(h.coordinator.setEnabled(true));
        check(h.server(_hermes).installs).equals(0);
        check(updates(h).failures).isEmpty();
      });
    });
  });
}
