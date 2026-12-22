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

    // The dashboard answers with the copy it loaded until Hermes restarts.
    test('a Hermes connection goes by the plugin version it runs, not by a '
        'newer one on its disk', () {
      onFakeClock((async, run) {
        final h = run(
          _Harness.start(targets: [_hermes], clock: clockOf(async)),
        );
        h.server(_hermes).probe = const PushProbe.ready(
          serverVersion: '1.0.4',
          pluginVersion: '1.0.0',
          installedPluginVersion: '1.2.0',
          bundledVersion: '1.2.0',
        );
        run(h.coordinator.setEnabled(true));
        // 1.0.0 takes no `waiting` subscription; 1.2.0 does.
        check(h.server(_hermes).subscriptions.values.single.events)
            .not((it) => it.contains('waiting'));
        check(h.target(_hermes.scope))
          ..has((it) => it.pluginVersion, 'running').equals('1.0.0')
          ..has((it) => it.installedPluginVersion, 'on disk').equals('1.2.0');
      });
    });

    const desk = HermesPushTarget(
      connectionId: 'conn-2',
      label: 'Desk Hermes',
      baseUrl: 'https://desk.example',
      mode: HermesBackendMode.desktopGateway,
    );
    PushProbe hermesRuns(String version, {String? onDisk}) => PushProbe.ready(
      serverVersion: '1.0.4',
      pluginVersion: version,
      installedPluginVersion: onDisk,
      bundledVersion: '1.2.0',
    );
    void openPage(FakeAsync async, _Harness h) => async
      ..run((_) => unawaited(h.coordinator.readPluginVersions(desk.scope)))
      ..elapse(const Duration(seconds: 1));

    test('opening its page reads the versions of a Hermes dashboard: known '
        'after a relaunch, kept when not read, with the subscription left '
        'alone', () {
      onFakeClock((async, run) {
        var h = run(_Harness.start(targets: [desk], clock: clockOf(async)));
        h.server(desk).probe = hermesRuns('1.0.0', onDisk: '1.2.0');
        run(h.coordinator.setEnabled(true));
        final platform = h.platform;
        h.dispose();
        h = run(
          _Harness.start(
            targets: [desk],
            keepPreferences: true,
            platform: platform,
            clock: clockOf(async),
          ),
        );
        check(h.target(desk.scope).installedPluginVersion).isNull();

        h.server(desk).probe = hermesRuns('1.0.0', onDisk: '1.2.0');
        openPage(async, h);
        check(h.target(desk.scope))
          ..has((it) => it.pluginVersion, 'running').equals('1.0.0')
          ..has((it) => it.installedPluginVersion, 'on disk').equals('1.2.0')
          ..has((it) => it.bundledVersion, 'carried').equals('1.2.0');

        // The disk not read, then nothing read.
        for (final answer in [
          hermesRuns('1.0.0'),
          const PushProbe(PushProbeOutcome.failed),
        ]) {
          h.server(desk).probe = answer;
          openPage(async, h);
          check(h.target(desk.scope))
            ..has((it) => it.status, 'status').equals(PushStatus.on)
            ..has((it) => it.installedPluginVersion, 'on disk').equals('1.2.0');
        }

        // Nor does a setup that can't read the disk forget it.
        h.server(desk).probe = hermesRuns('1.0.0');
        run(h.coordinator.retry(desk.scope));
        check(h.target(desk.scope).installedPluginVersion).equals('1.2.0');

        // Hermes restarted: it runs the new one, which pushes `waiting`. The
        // subscription asks for it at the next check, not from the page.
        h.server(desk).probe = hermesRuns('1.2.0', onDisk: '1.2.0');
        openPage(async, h);
        check(h.target(desk.scope).pluginVersion).equals('1.2.0');
        check(h.server(desk).subscriptions.values.single.events)
            .not((it) => it.contains('waiting'));
        check(h.target(desk.scope).events)
            .not((it) => it.contains('waiting'));
        async.elapse(const Duration(hours: 25));
        h.lifecycle.resume();
        async.elapse(const Duration(seconds: 5));
        check(h.server(desk).subscriptions.values.single.events)
            .contains('waiting');
      });
    });

    test('opening the page of a gateway the app cannot update reads its '
        'version after a relaunch, and offers the update until it is made', () {
      onFakeClock((async, run) {
        const old = PushProbe.ready(
          pluginVersion: '1.0.0',
          bundledVersion: '1.2.0',
          hermesUpdateCommand: 'hermes plugins install x',
        );
        var h = run(_Harness.start(targets: [_hermes], clock: clockOf(async)));
        h.server(_hermes).probe = old;
        run(h.coordinator.setEnabled(true));
        check(h.target(_hermes.scope).hermesUpdateCommand).isNotNull();
        final platform = h.platform;
        h.dispose();
        h = run(
          _Harness.start(
            targets: [_hermes],
            keepPreferences: true,
            platform: platform,
            clock: clockOf(async),
          ),
        );
        void open() => async
          ..run(
            (_) => unawaited(h.coordinator.readPluginVersions(_hermes.scope)),
          )
          ..elapse(const Duration(seconds: 1));

        h.server(_hermes).probe = old;
        open();
        check(h.target(_hermes.scope))
          ..has((it) => it.pluginVersion, 'version').equals('1.0.0')
          ..has((it) => it.bundledVersion, 'carried').equals('1.2.0')
          ..has((it) => it.hermesUpdateCommand, 'command')
              .equals('hermes plugins install x');

        // Gone with an answer that can't tell, or that says it was made.
        for (final answer in const [
          PushProbe(PushProbeOutcome.failed),
          PushProbe(PushProbeOutcome.signInNeeded),
          PushProbe.ready(),
          PushProbe.ready(pluginVersion: '1.2.0', bundledVersion: '1.2.0'),
        ]) {
          h.server(_hermes).probe = old;
          open();
          check(h.target(_hermes.scope).hermesUpdateCommand).isNotNull();
          h.server(_hermes).probe = answer;
          open();
          check(h.target(_hermes.scope).hermesUpdateCommand).isNull();
          check(h.target(_hermes.scope).status).equals(PushStatus.on);
        }
      });
    });

    test('versions are read once at a time, and a turn counts on them only '
        'once that read ends', () {
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [desk], clock: clockOf(async)));
        h.server(desk).probe = hermesRuns('1.1.2', onDisk: '1.1.2');
        run(h.coordinator.setEnabled(true));
        final watches = h.container.read(hermesPushWatchesProvider);
        bool settled() {
          watches.startTurn('conn-2', 's-1');
          return watches.versionSettledForTurn('conn-2', 's-1');
        }

        String? onDisk() => h.target(desk.scope).installedPluginVersion;

        check(settled()).isTrue();
        final held = Completer<void>();
        h.server(desk).probeGate = held;
        openPage(async, h);
        // The page opened again, and a turn with a read due of its own.
        h.server(desk)
          ..probeGate = null
          ..probe = hermesRuns('1.1.2', onDisk: '1.2.0');
        openPage(async, h);
        async
          ..run((_) => h.coordinator.watchHermesSession('conn-2', 's-1'))
          ..elapse(const Duration(seconds: 1));
        check(onDisk()).equals('1.1.2');
        check(settled()).isFalse();

        held.complete();
        async.elapse(const Duration(seconds: 1));
        check(settled()).isTrue();
        openPage(async, h);
        check(onDisk()).equals('1.2.0');
      });
    });

    // Hermes doesn't run the plugin: the page says what it needs, from the
    // one answer it got, and no version counts for a reply.
    for (final (probe, status, onDisk) in const [
      (
        PushProbe(
          PushProbeOutcome.restartHermes,
          installedPluginVersion: '1.2.0',
        ),
        PushStatus.restartHermes,
        '1.2.0',
      ),
      (
        PushProbe(
          PushProbeOutcome.needsHermesPlugin,
          hermesInstallCommand: 'hermes plugins install x',
          canInstallHermesPlugin: true,
        ),
        PushStatus.needsHermesPlugin,
        null,
      ),
    ]) {
      final name = probe.outcome.name;
      test('$name as its page opens shows, stays when a later check says '
          'nothing, and ends once Hermes runs the plugin again', () {
        onFakeClock((async, run) {
          final h = run(_Harness.start(targets: [desk], clock: clockOf(async)));
          h.server(desk).probe = hermesRuns('1.1.2', onDisk: '1.1.2');
          run(h.coordinator.setEnabled(true));

          void shows() => check(h.target(desk.scope))
            ..has((it) => it.status, 'status').equals(status)
            ..has((it) => it.canInstallHermesPlugin, 'one tap')
                .equals(probe.canInstallHermesPlugin)
            ..has((it) => it.hermesInstallCommand, 'command')
                .equals(probe.hermesInstallCommand)
            ..has((it) => it.pluginVersion, 'running').isNull()
            ..has((it) => it.installedPluginVersion, 'on disk').equals(onDisk);

          final asked = h.server(desk).probes;
          h.server(desk).probe = probe;
          openPage(async, h);
          shows();
          check(h.server(desk).probes).equals(asked + 1);

          for (final silent in const [
            PushProbe(PushProbeOutcome.failed),
            PushProbe(PushProbeOutcome.signInNeeded),
          ]) {
            h.server(desk).probe = silent;
            openPage(async, h);
            shows();
          }

          // Restarted, or installed by hand, with the app left open.
          // It may have lost the subscription: On takes a new test.
          void comesBack(void Function() notice) {
            final tested = h.server(desk).tests;
            h.server(desk)
              ..subscriptions.clear()
              ..probe = hermesRuns('1.1.2', onDisk: '1.1.2');
            notice();
            async.elapse(const Duration(seconds: 5));
            check(h.target(desk.scope))
              ..has((it) => it.status, 'status').equals(PushStatus.on)
              ..has((it) => it.pluginVersion, 'running').equals('1.1.2');
            check(h.server(desk).subscriptions).length.equals(1);
            check(h.server(desk).tests).equals(tested + 1);
          }

          comesBack(() => openPage(async, h));

          // First noticed by a setup, and over once the app is back.
          h.server(desk).probe = probe;
          run(h.coordinator.retry(desk.scope));
          shows();
          async.elapse(const Duration(minutes: 2));
          comesBack(h.lifecycle.resume);
        });
      });
    }

    // What the page asked before the person did something is not shown over
    // it.
    test('an install or an opt-out begun while the page reads stands', () {
      const needs = PushProbe(
        PushProbeOutcome.needsHermesPlugin,
        canInstallHermesPlugin: true,
      );
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [desk], clock: clockOf(async)));
        h.server(desk)
          ..probe = needs
          ..probeAfterInstall = const PushProbe(PushProbeOutcome.restartHermes);
        run(h.coordinator.setEnabled(true));
        check(h.status(desk.scope)).equals(PushStatus.needsHermesPlugin);

        final held = Completer<void>();
        h.server(desk).probeGate = held;
        openPage(async, h);
        h.server(desk).probeGate = null;
        async
          ..run(
            (_) => unawaited(h.coordinator.installHermesPlugin(desk.scope)),
          )
          ..elapse(const Duration(milliseconds: 50));
        held.complete();
        async.elapse(const Duration(milliseconds: 50));
        check(h.status(desk.scope)).equals(PushStatus.restartHermes);
      });
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [desk], clock: clockOf(async)));
        h.server(desk).probe = needs;
        run(h.coordinator.setEnabled(true));

        // The page's client is still opening as the install begins. It then
        // asks before the plugin is there, and is answered after.
        final opening = Completer<void>();
        final answering = Completer<void>();
        h.factory.openGate = opening;
        openPage(async, h);
        async
          ..run(
            (_) => unawaited(h.coordinator.installHermesPlugin(desk.scope)),
          )
          ..flushMicrotasks();
        h.server(desk).probeGate = answering;
        opening.complete();
        async.flushMicrotasks();
        h.server(desk)
          ..probeGate = null
          ..probe = const PushProbe(PushProbeOutcome.restartHermes);
        async.elapse(const Duration(milliseconds: 50));
        check(h.status(desk.scope)).equals(PushStatus.restartHermes);
        answering.complete();
        async.elapse(const Duration(milliseconds: 50));
        check(h.status(desk.scope)).equals(PushStatus.restartHermes);
      });
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [desk], clock: clockOf(async)));
        h.server(desk).probe = hermesRuns('1.1.2', onDisk: '1.1.2');
        run(h.coordinator.setEnabled(true));
        h.server(desk).probe = needs;
        openPage(async, h);

        // An answer to the page that comes as the opt-out is being stored.
        final late = Completer<void>();
        h.server(desk)
          ..probe = const PushProbe(PushProbeOutcome.restartHermes)
          ..probeGate = late;
        openPage(async, h);
        h.server(desk).probeGate = null;
        final seen = <PushStatus>[];
        final listening = h.container.listen(
          pushCoordinatorProvider,
          (_, next) => seen.add(next.targets[desk.scope]!.status),
        );
        late.complete();

        // The page opened again while the opt-out is still being cleaned up.
        final removing = Completer<void>();
        h.server(desk).unsubscribeGate = removing;
        async
          ..run(
            (_) => unawaited(h.coordinator.setTargetOptedOut(desk.scope, true)),
          )
          ..elapse(const Duration(milliseconds: 50));
        final asked = h.server(desk).probes;
        openPage(async, h);
        check(h.server(desk).probes).equals(asked);
        removing.complete();
        async.elapse(const Duration(seconds: 1));
        check(h.status(desk.scope)).equals(PushStatus.off);
        check(seen).not((it) => it.contains(PushStatus.restartHermes));
        listening.close();
      });
    });

    test('a Hermes too old for the plugin runs none', () {
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [desk], clock: clockOf(async)));
        h.server(desk).probe = hermesRuns('1.1.2', onDisk: '1.1.2');
        run(h.coordinator.setEnabled(true));
        h.server(desk).probe = const PushProbe(PushProbeOutcome.serverTooOld);
        openPage(async, h);
        check(h.target(desk.scope))
          ..has((it) => it.status, 'status').equals(PushStatus.serverTooOld)
          ..has((it) => it.pluginVersion, 'running').isNull();
        // Hermes was upgraded, from a backup without the subscription: its
        // page finds out as it opens, subscribes and tests again.
        final tests = h.server(desk).tests;
        h.server(desk)
          ..subscriptions.clear()
          ..probe = hermesRuns('1.1.2', onDisk: '1.1.2');
        openPage(async, h);
        check(h.target(desk.scope))
          ..has((it) => it.status, 'status').equals(PushStatus.on)
          ..has((it) => it.pluginVersion, 'running').equals('1.1.2');
        check(h.server(desk).subscriptions).length.equals(1);
        check(h.server(desk).tests).equals(tests + 1);
      });
      // Open WebUI's function goes on running there.
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [_owui], clock: clockOf(async)));
        h.server(_owui).probe = const PushProbe.ready(pluginVersion: '1.5.1');
        run(h.coordinator.setEnabled(true));
        h.server(_owui).probe = const PushProbe(PushProbeOutcome.serverTooOld);
        run(h.coordinator.retry(_owui.scope));
        check(h.target(_owui.scope))
          ..has((it) => it.status, 'status').equals(PushStatus.serverTooOld)
          ..has((it) => it.pluginVersion, 'running').equals('1.5.1');
      });
    });

    // It gave no answer about the plugin, which may well still push.
    for (final outcome in [
      PushProbeOutcome.failed,
      PushProbeOutcome.signInNeeded,
    ]) {
      test('${outcome.name} as its page opens leaves push on', () {
        onFakeClock((async, run) {
          final h = run(_Harness.start(targets: [desk], clock: clockOf(async)));
          h.server(desk).probe = hermesRuns('1.1.2', onDisk: '1.1.2');
          run(h.coordinator.setEnabled(true));
          h.server(desk).probe = PushProbe(outcome);
          openPage(async, h);
          check(h.target(desk.scope))
            ..has((it) => it.status, 'status').equals(PushStatus.on)
            ..has((it) => it.pluginVersion, 'running').equals('1.1.2');
        });
      });
    }

    test('a read a setup overlapped gives way to the setup', () {
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [desk], clock: clockOf(async)));
        h.server(desk).probe = hermesRuns('1.1.2', onDisk: '1.1.2');
        run(h.coordinator.setEnabled(true));

        final held = Completer<void>();
        h.server(desk).probeGate = held;
        openPage(async, h);
        h.server(desk)
          ..probeGate = null
          ..probe = hermesRuns('1.1.2', onDisk: '1.2.0');
        run(h.coordinator.retry(desk.scope));
        held.complete();
        async.elapse(const Duration(seconds: 1));
        check(h.target(desk.scope).installedPluginVersion).equals('1.2.0');
        check(h.target(desk.scope).events).contains('waiting');
      });
    });

    // Switched off, opted out: the write is still to come.
    for (final (name, stop) in <(String, Future<void> Function(_Harness))>[
      (
        'automatic updates turned off',
        (h) => h.container
            .read(pushPluginUpdatesProvider.notifier)
            .setAutomatic(false),
      ),
      (
        "the account's push turned off",
        (h) => h.coordinator.setTargetOptedOut(_owui.scope, true),
      ),
    ]) {
      test('$name while it reads stops it before the write', () {
        onFakeClock((async, run) {
          final h = run(
            _Harness.start(targets: [_owui], clock: clockOf(async)),
          );
          final held = Completer<void>();
          h.server(_owui)
            ..probe = older
            ..probeAfterInstall = current
            ..updateGate = held;
          async
            ..run((_) => unawaited(h.coordinator.setEnabled(true)))
            ..elapse(const Duration(seconds: 1))
            ..run((_) => unawaited(stop(h)))
            ..elapse(const Duration(seconds: 1));
          held.complete();
          async.elapse(const Duration(seconds: 5));
          check(h.server(_owui).installs).equals(0);
          check(updates(h).failures).isEmpty();
          check(updates(h).updatedTo).isEmpty();
        });
      });
    }

    // The server's word after a try stands, whatever came of the try.
    for (final (outcome, status) in [
      (PushProbeOutcome.signInNeeded, PushStatus.signInNeeded),
      (PushProbeOutcome.pluginsDisabled, PushStatus.pluginsDisabled),
      (PushProbeOutcome.canInstall, PushStatus.canInstall),
      (PushProbeOutcome.needsAdminSetup, PushStatus.needsAdminSetup),
      // It gave none: push goes on with what is known.
      (PushProbeOutcome.failed, null),
    ]) {
      for (final tried in ['updated', 'declined', 'failed']) {
        test('${outcome.name} right after an update that $tried', () {
          onFakeClock((async, run) {
            final h = run(
              _Harness.start(targets: [_owui], clock: clockOf(async)),
            );
            final held = Completer<void>();
            h.server(_owui)
              ..probe = older
              ..updateGate = held
              ..updateAnswers = '1.5.1'
              ..updateDeclines = tried == 'declined'
              ..installError = tried == 'failed'
                  ? const PushBackendException(
                      PushFailure(PushFailureReason.installFailed),
                    )
                  : null;
            async
              ..run((_) => unawaited(h.coordinator.setEnabled(true)))
              ..elapse(const Duration(seconds: 1));
            h.server(_owui).probe = PushProbe(outcome);
            held.complete();
            async.elapse(const Duration(seconds: 1));
            check(h.status(_owui.scope)).equals(
              status ??
                  (tried == 'updated'
                      ? PushStatus.on
                      : PushStatus.updateAvailable),
            );
          });
        });
      }
    }

    test('nothing about its plugin updates follows a connection moved to '
        'another server', () {
      const moved = HermesPushTarget(
        connectionId: 'conn-2',
        label: 'Desk Hermes',
        baseUrl: 'https://other.example',
        mode: HermesBackendMode.desktopGateway,
      );
      for (final refused in [false, true]) {
        onFakeClock((async, run) {
          final h = run(_Harness.start(targets: [desk], clock: clockOf(async)));
          h.server(desk)
            ..probe = const PushProbe.ready(
              pluginVersion: '1.1.2',
              bundledVersion: '1.2.0',
              pluginUpdatable: true,
            )
            ..updateAnswers = '1.2.0'
            ..installError = refused
                ? const PushBackendException(
                    PushFailure(
                      PushFailureReason.installFailed,
                      detail: 'update_refused',
                    ),
                  )
                : null;
          run(h.coordinator.setEnabled(true));
          check(
            updates(h).failures.containsKey(desk.scope) ||
                updates(h).updatedTo.containsKey(desk.scope),
          ).isTrue();

          h.setTargets([moved]);
          async.elapse(const Duration(seconds: 1));
          check(updates(h).failures).isEmpty();
          check(updates(h).updatedTo).isEmpty();
          check(const PushSettingsStore().pluginUpdateFailures()).isEmpty();
          check(h.target(desk.scope).installedPluginVersion).isNull();
        });
      }
    });

    // Neither server can refuse a write by version, so an older app's update
    // read before can land after a newer app's.
    test('a newer version an older app overwrote is put back at the next '
        'daily check', () {
      onFakeClock((async, run) {
        final h = run(_Harness.start(targets: [_owui], clock: clockOf(async)));
        const mine = PushProbe.ready(
          pluginVersion: '1.6.0',
          bundledVersion: '1.6.0',
        );
        h.server(_owui)
          ..probe = const PushProbe.ready(
            updateAvailable: true,
            pluginVersion: '1.4.0',
            bundledVersion: '1.6.0',
            pluginUpdatable: true,
          )
          ..probeAfterInstall = mine;
        run(h.coordinator.setEnabled(true));
        check(updates(h).updatedTo).deepEquals({_owui.scope: '1.6.0'});

        h.server(_owui).probe = const PushProbe.ready(
          updateAvailable: true,
          pluginVersion: '1.5.1',
          bundledVersion: '1.6.0',
          pluginUpdatable: true,
        );
        async.elapse(const Duration(hours: 25));
        h.lifecycle.resume();
        async.elapse(const Duration(seconds: 5));
        check(h.server(_owui).installs).equals(2);
        check(h.server(_owui).probe).equals(mine);
      });
    });
  });
}
