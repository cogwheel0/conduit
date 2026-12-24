part of '../push_coordinator_test.dart';

/// A Hermes connection's watches go through one client, kept across turns
/// and closed on every path that ends the connection's push: a dashboard
/// client holds the connection's sign-in.
void _hermesWatchClientTests() {
  group('Hermes watch client', () {
    for (final mode in HermesBackendMode.values) {
      test('a started reply is watched on a $mode connection', () async {
        final target = HermesPushTarget(
          connectionId: 'conn-1',
          label: 'Home',
          baseUrl: 'https://hermes.test',
          mode: mode,
          credentialsRevision: 'r',
        );
        final h = await _Harness.start(targets: [target], realHermes: true);
        await h.coordinator.setEnabled(true);
        final watches = h.container.read(hermesPushWatchesProvider);
        h.container.read(pushHermesSessionWatchProvider)('conn-1', 'session-7');
        await h.until(() => watches.isWatched('conn-1', 'session-7'));
        final opened = h.factory.opens;
        h.container.read(pushHermesSessionWatchProvider)('conn-1', 'session-8');
        await h.until(() => watches.isWatched('conn-1', 'session-8'));
        check(h.factory.opens).equals(opened);
      });
    }

    test('a voice call ends a watch through the same client, on every '
        'turn', () async {
      const target = HermesPushTarget(
        connectionId: 'conn-1',
        label: 'Home',
        baseUrl: 'https://hermes.test',
        mode: HermesBackendMode.responsesApi,
        credentialsRevision: 'r',
      );
      final h = await _Harness.start(targets: [target], realHermes: true);
      await h.coordinator.setEnabled(true);
      final watches = h.container.read(hermesPushWatchesProvider);
      await h.container.read(pushHermesSessionWatchProvider)('conn-1', 's-1');
      check(watches.isWatched('conn-1', 's-1')).isTrue();
      final opened = h.factory.opens;
      final unwatch = h.container.read(pushHermesSessionUnwatchProvider);
      await unwatch('conn-1', 's-1');
      check(watches.isWatched('conn-1', 's-1')).isFalse();
      check(h.factory.gateway.bodies.last).deepEquals({
        'op': 'unwatch',
        'session_id': 's-1',
      });
      check(h.factory.opens).equals(opened);
      await unwatch('conn-1', 's-1');
      check(
        h.factory.gateway.ops.where((op) => op == 'unwatch'),
      ).length.equals(2);
    });

    // The connection moved to another server while its old one answered.
    test('a late unwatch answer from a moved connection leaves the new '
        'server alone', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      final held = Completer<void>();
      h.factory.gateway
        ..unwatchError = 'unknown_op'
        ..unwatchHeld = held.future;
      final unwatch = h.container.read(pushHermesSessionUnwatchProvider);
      final arrived = h.factory.gateway.next('unwatch');
      final answered = unwatch('conn-1', 's-1');
      await arrived;
      const moved = HermesPushTarget(
        connectionId: 'conn-1',
        label: 'Home Hermes',
        baseUrl: 'https://hermes-new.test',
        mode: HermesBackendMode.responsesApi,
        credentialsRevision: 'rev-1',
      );
      h.setTargets([moved]);
      await _stateWhere(h, (s) {
        final now = s.targets[_hermes.scope]!;
        return now.target == moved && now.status == PushStatus.on;
      });
      held.complete();
      await answered;
      h.factory.gateway.unwatchError = null;
      check(unwatch('conn-1', 's-1')).isNotNull();
    });

    test('reads the plugin version again from a turn, every ten minutes '
        'at most', () async {
      var now = DateTime(2026, 12, 17, 9);
      final h = await _Harness.start(
        targets: [_hermes],
        realHermes: true,
        clock: () => now,
      );
      await h.coordinator.setEnabled(true);
      final watches = h.container.read(hermesPushWatchesProvider);
      String? version() => h.state.targets[_hermes.scope]!.pluginVersion;
      Future<void> turn(String sessionId) async {
        h.coordinator.watchHermesSession('conn-1', sessionId);
        await h.until(() => watches.isWatched('conn-1', sessionId));
      }

      check(version()).equals('1.0.0');
      // Upgraded, and Hermes restarted: the next turn reads it, and the
      // subscription asks the new plugin for `waiting`.
      h.gateway.pluginVersion = '1.1.1';
      final subscribed = h.gateway.next('subscribe');
      await turn('session-1');
      await _stateWhere(h, (_) => version() == '1.1.1');
      await subscribed;
      check(
        jsonEncode(h.gateway.bodies.lastWhere((b) => b['op'] == 'subscribe')),
      ).contains('"waiting"');
      // Rolled back: not read again within ten minutes, then read.
      h.gateway.pluginVersion = '1.1.0';
      now = now.add(const Duration(minutes: 9));
      await turn('session-2');
      check(version()).equals('1.1.1');
      now = now.add(const Duration(minutes: 1));
      await turn('session-3');
      await _stateWhere(h, (_) => version() == '1.1.0');
    });

    // The page's read leaves the subscription to the turns, so one that found
    // it running has not had its own.
    test('a turn while the page reads the version leaves the read to the next '
        'turn, not to ten minutes later', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      final watches = h.container.read(hermesPushWatchesProvider);
      final held = Completer<void>();
      h.gateway
        ..pluginVersion = '1.1.2'
        ..helloHeld = held.future;
      final asked = h.gateway.next('hello');
      final page = h.coordinator.readPluginVersions(_hermes.scope);
      await asked;
      await h.coordinator.watchHermesSession('conn-1', 's-1');
      check(watches.isWatched('conn-1', 's-1')).isTrue();
      held.complete();
      await page;
      check(h.target(_hermes.scope).events)
          .not((it) => it.contains('waiting'));

      h.coordinator.watchHermesSession('conn-1', 's-2');
      await _stateWhere(
        h,
        (s) => s.targets[_hermes.scope]!.events.contains('waiting'),
      );
    });

    // The plugin holds a watch per session, not per subscription: one sent
    // while the subscription that was on is set up again still counts.
    test('a turn while the subscription is set up again still sends its '
        'watch', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      final watches = h.container.read(hermesPushWatchesProvider);
      // Upgraded: the first turn's version read sets the subscription up
      // again, to ask the new plugin for `waiting`, and that is held.
      h.gateway.pluginVersion = '1.1.1';
      final held = Completer<void>();
      h.gateway.subscribeHeld = held.future;
      final subscribing = h.gateway.next('subscribe');
      await h.coordinator.watchHermesSession('conn-1', 'session-1');
      await subscribing;
      check(h.status(_hermes.scope)).equals(PushStatus.settingUp);

      final second = h.coordinator.watchHermesSession('conn-1', 'session-2');
      check(second).isNotNull();
      await second;
      check(watches.isWatched('conn-1', 'session-2')).isTrue();
      held.complete();
      await _stateWhere(
        h,
        (s) => s.targets[_hermes.scope]!.status == PushStatus.on,
      );
    });

    // Every setup that takes a connection that was on out of on and back
    // keeps its turns' watches going (the plugin holds them per session); a
    // first setup, and one that ended failed, send none.
    test('a connection that was on keeps sending watches through each '
        're-setup; a first or failed one sends none', () async {
      const long = PushTimings(
        testTimeout: Duration(hours: 1),
        testPollInterval: Duration(milliseconds: 10),
        releaseWait: Duration(milliseconds: 50),
      );
      // A setup started and held in [window]; `test` holds the test push's
      // delivery (verifying), `subscribe` the subscription (setting up).
      final cases =
          <
            String,
            (
              String,
              PushStatus,
              Future<void> Function(_Harness, void Function(DateTime)),
            )
          >{
            'a plugin upgrade a turn reads': (
              'subscribe',
              PushStatus.settingUp,
              (h, _) async {
                h.gateway.pluginVersion = '1.1.1';
                await h.coordinator.watchHermesSession('conn-1', 'opener');
              },
            ),
            'a renewal on resume': (
              'subscribe',
              PushStatus.settingUp,
              (h, advance) async {
                advance(DateTime(2026, 12, 20));
                h.lifecycle.resume();
              },
            ),
            'a forced test': (
              'test',
              PushStatus.verifying,
              (h, _) async {
                unawaited(h.coordinator.sendTest(_hermes.scope));
              },
            ),
            'a retry': (
              'test',
              PushStatus.verifying,
              (h, _) async {
                unawaited(h.coordinator.retry(_hermes.scope));
              },
            ),
            'a new token': (
              'test',
              PushStatus.verifying,
              (h, _) async {
                h.platform.token = 'bb' * 32;
                h.platform.emit(
                  PushTokenEvent(
                    PushDeviceToken(
                      transport: PushTransport.apns,
                      token: 'bb' * 32,
                      app: 'app.test',
                      env: 'dev',
                    ),
                  ),
                );
              },
            ),
            'its endpoint gone': (
              'test',
              PushStatus.verifying,
              (h, _) async {
                h.platform.emit(
                  PushUnregisteredEvent(h.record(_hermes.scope).sid!),
                );
              },
            ),
          };
      final sent = <String, bool>{};
      for (final MapEntry(key: name, value: (hold, window, start))
          in cases.entries) {
        var now = DateTime(2026, 12, 17, 9);
        final h = await _Harness.start(
          targets: [_hermes],
          realHermes: true,
          timings: long,
          clock: () => now,
        );
        // After every row: a pass still sweeping must not meet a disposed one.
        addTearDown(h.dispose);
        await h.coordinator.setEnabled(true);
        final held = Completer<void>();
        if (hold == 'subscribe') h.gateway.subscribeHeld = held.future;
        if (hold == 'test') h.gateway.testDeliveryHeld = held.future;
        // Verifying waits for the test push once the test was sent, its
        // record no longer verified.
        final tested = h.gateway.next('test');
        await start(h, (to) => now = to);
        await _stateWhere(h, (s) => s.targets[_hermes.scope]!.status == window);
        if (hold == 'test') {
          await tested;
          await pumpEventQueue();
          check(h.record(_hermes.scope).verifiedAt).isNull();
        }
        final watch = h.coordinator.watchHermesSession('conn-1', 'turn');
        await watch;
        sent[name] =
            watch != null &&
            h.container
                .read(hermesPushWatchesProvider)
                .isWatched('conn-1', 'turn');
        held.complete();
        await _stateWhere(
          h,
          (s) => s.targets[_hermes.scope]!.status == PushStatus.on,
        );
      }
      // A first setup, and one that ended failed.
      final first = await _Harness.start(targets: [_hermes], realHermes: true);
      addTearDown(first.dispose);
      final heldFirst = Completer<void>();
      first.gateway.subscribeHeld = heldFirst.future;
      final enabling = first.coordinator.setEnabled(true);
      await _stateWhere(
        first,
        (s) => s.targets[_hermes.scope]!.status == PushStatus.settingUp,
      );
      sent['a first setup'] =
          first.coordinator.watchHermesSession('conn-1', 'turn') != null;
      heldFirst.complete();
      await enabling;
      final failed = await _Harness.start(targets: [_hermes], realHermes: true);
      await failed.coordinator.setEnabled(true);
      failed.gateway.helloFails = true;
      await failed.coordinator.sendTest(_hermes.scope);
      sent['a re-setup that failed'] =
          failed.coordinator.watchHermesSession('conn-1', 'turn') != null;
      check(sent).deepEquals({
        for (final name in cases.keys) name: true,
        'a first setup': false,
        'a re-setup that failed': false,
      });
    });

    // An accepted watch can always be ended: a call's unwatch goes whatever
    // setup the connection is in.
    test("a call's unwatch ends a watch taken while a test push is "
        'awaited', () async {
      final h = await _Harness.start(
        targets: [_hermes],
        realHermes: true,
        timings: const PushTimings(
          testTimeout: Duration(hours: 1),
          testPollInterval: Duration(milliseconds: 10),
        ),
      );
      await h.coordinator.setEnabled(true);
      final watches = h.container.read(hermesPushWatchesProvider);
      final subscribing = Completer<void>();
      final delivering = Completer<void>();
      h.gateway
        ..subscribeHeld = subscribing.future
        ..testDeliveryHeld = delivering.future;
      final testing = h.coordinator.sendTest(_hermes.scope);
      await _stateWhere(
        h,
        (s) => s.targets[_hermes.scope]!.status == PushStatus.settingUp,
      );
      await h.coordinator.watchHermesSession('conn-1', 'typed');
      check(watches.isWatched('conn-1', 'typed')).isTrue();
      final tested = h.gateway.next('test');
      subscribing.complete();
      await tested;
      await pumpEventQueue();
      check(h.status(_hermes.scope)).equals(PushStatus.verifying);
      check(h.record(_hermes.scope).verifiedAt).isNull();
      final unwatch = h.coordinator.unwatchHermesSession('conn-1', 'typed');
      check(unwatch).isNotNull();
      await unwatch;
      check(watches.isWatched('conn-1', 'typed')).isFalse();
      delivering.complete();
      check(await testing).isTrue();
    });

    // The plugin may push a reply before a subscription set up again is
    // live: a turn started meanwhile keeps the app's own alert.
    test('a turn started while the subscription is set up again does not '
        'count as watched', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      final watches = h.container.read(hermesPushWatchesProvider);
      final held = Completer<void>();
      h.gateway.subscribeHeld = held.future;
      final testing = h.coordinator.sendTest(_hermes.scope);
      await _stateWhere(
        h,
        (s) => s.targets[_hermes.scope]!.status == PushStatus.settingUp,
      );
      await h.coordinator.watchHermesSession('conn-1', 'during');
      watches.startTurn('conn-1', 'during');
      held.complete();
      await _stateWhere(
        h,
        (s) => s.targets[_hermes.scope]!.status == PushStatus.on,
      );
      await h.coordinator.watchHermesSession('conn-1', 'after');
      watches.startTurn('conn-1', 'after');
      check(watches.watchedForTurn('conn-1', 'during')).isFalse();
      check(watches.watchedForTurn('conn-1', 'after')).isTrue();
      check(await testing).isTrue();
    });

    // A retry's old endpoint may be dead from its first step, which asks the
    // platform for a token while the connection still says on.
    test('a turn started while a retry still reads the token does not count '
        'as watched', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      final watches = h.container.read(hermesPushWatchesProvider);
      await h.coordinator.watchHermesSession('conn-1', 'turn');
      final reading = h.platform.tokenGate = Completer<void>();
      final retrying = h.coordinator.retry(_hermes.scope);
      await h.until(() => h.log.any((line) => line.startsWith('token-waiting')));
      check(h.status(_hermes.scope)).equals(PushStatus.on);
      watches.startTurn('conn-1', 'turn');
      check(watches.watchedForTurn('conn-1', 'turn')).isFalse();
      reading.complete();
      await retrying;
      watches.startTurn('conn-1', 'turn');
      check(watches.watchedForTurn('conn-1', 'turn')).isTrue();
    });

    // A pass reads its targets, then the token: a connection moved meanwhile
    // is set up again before the pass gets to the target it was.
    test('a setup of a connection as it was before it moved leaves its new '
        'one\'s replies counted', () {
      _onFakeClock((async, run) {
        final h = run(
          _Harness.start(
            targets: [_hermes],
            realHermes: true,
            clock: _clockOf(async),
          ),
        );
        run(h.coordinator.setEnabled(true));
        async.elapse(const Duration(minutes: 11));
        // A token the platform replaced, so the pass takes the target up.
        h.platform.token = 'token-replaced';
        final reading = h.platform.tokenGate = Completer<void>();
        h.lifecycle.resume();
        async.elapse(const Duration(seconds: 1));
        check(h.log.where((line) => line.startsWith('token-waiting')))
            .isNotEmpty();
        h.setTargets(const [
          HermesPushTarget(
            connectionId: 'conn-1',
            label: 'Home Hermes',
            baseUrl: 'https://hermes-moved.test',
            mode: HermesBackendMode.responsesApi,
            credentialsRevision: 'rev-2',
          ),
        ]);
        async.elapse(const Duration(seconds: 1));
        reading.complete();
        async.elapse(const Duration(seconds: 5));
        check(h.status(_hermes.scope)).equals(PushStatus.on);
        final watches = h.container.read(hermesPushWatchesProvider);
        unawaited(h.coordinator.watchHermesSession('conn-1', 'turn'));
        async.elapse(const Duration(seconds: 1));
        watches.startTurn('conn-1', 'turn');
        check(watches.watchedForTurn('conn-1', 'turn')).isTrue();
      });
    });

    // Only the setup that began while push was on ends its watches: an
    // install that fails meanwhile (a stale confirmation) leaves them.
    test('an install that fails while a setup runs leaves that setup its '
        'watches', () async {
      const dashboard = HermesPushTarget(
        connectionId: 'conn-2',
        label: 'Desk Hermes',
        baseUrl: 'https://hermes-desk.test',
        mode: HermesBackendMode.desktopGateway,
        credentialsRevision: 'rev-1',
      );
      final h = await _Harness.start(targets: [dashboard]);
      h.server(dashboard).probe = const PushProbe(
        PushProbeOutcome.ready,
        pluginVersion: '1.1.1',
        canInstallHermesPlugin: true,
      );
      await h.coordinator.setEnabled(true);
      check(h.status(dashboard.scope)).equals(PushStatus.on);
      // A retry registers a new endpoint, held, while setting up.
      final registering = h.relay.registerGate = Completer<void>();
      final subscribing = h.server(dashboard).subscribeGate = Completer<void>();
      final retrying = h.coordinator.retry(dashboard.scope);
      await _stateWhere(
        h,
        (s) => s.targets[dashboard.scope]!.status == PushStatus.settingUp,
      );
      h.server(dashboard).installError = const PushBackendException(
        PushFailure(PushFailureReason.installFailed, detail: 'not_admin'),
      );
      check(await h.coordinator.installHermesPlugin(dashboard.scope)).isFalse();
      check(h.coordinator.watchHermesSession('conn-2', 'early')).isNotNull();
      registering.complete();
      await _stateWhere(
        h,
        (s) => s.targets[dashboard.scope]!.status == PushStatus.verifying,
      );
      check(h.coordinator.watchHermesSession('conn-2', 'turn')).isNotNull();
      subscribing.complete();
      await retrying;
    });

    // Opted out, this device sends its connection's gateway nothing more
    // about watches: a call's unwatch included, and a watch still queued.
    test("an opted-out connection takes no call's unwatch", () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      await h.coordinator.watchHermesSession('conn-1', 'turn');
      await h.coordinator.setTargetOptedOut(_hermes.scope, true);
      final sent = h.gateway.ops.length;
      check(h.coordinator.unwatchHermesSession('conn-1', 'turn')).isNull();
      check(h.gateway.ops.skip(sent)).not((it) => it.contains('unwatch'));
    });

    test('a watch queued behind a request still out is dropped when the '
        'connection opts out', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      await h.coordinator.watchHermesSession('conn-1', 'turn');
      final held = Completer<void>();
      h.gateway.unwatchHeld = held.future;
      final unwatching = h.gateway.next('unwatch');
      final unwatch = h.coordinator.unwatchHermesSession('conn-1', 'turn');
      await unwatching;
      // Asked again while the unwatch is out: it waits behind it.
      final queued = h.coordinator.watchHermesSession('conn-1', 'turn');
      await h.coordinator.setTargetOptedOut(_hermes.scope, true);
      final sent = h.gateway.ops.length;
      held.complete();
      await unwatch;
      await queued;
      check(h.gateway.ops.skip(sent)).not((it) => it.contains('watch'));
    });

    // A request already sent still orders the session's next one, even
    // across push ending and coming back: the plugin applies them in order.
    test("a watch after push comes back waits for a call's unwatch still "
        'out', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      await h.coordinator.watchHermesSession('conn-1', 'turn');
      final held = Completer<void>();
      h.gateway.unwatchHeld = held.future;
      final unwatching = h.gateway.next('unwatch');
      final unwatch = h.coordinator.unwatchHermesSession('conn-1', 'turn');
      await unwatching;
      await h.coordinator.setEnabled(false);
      await h.coordinator.setEnabled(true);
      final sent = h.gateway.ops.length;
      final watch = h.coordinator.watchHermesSession('conn-1', 'turn');
      await pumpEventQueue(times: 200);
      check(h.gateway.ops.skip(sent)).not((it) => it.contains('watch'));
      held.complete();
      await unwatch;
      await watch;
      check(h.gateway.ops.skip(sent)).contains('watch');
    });

    // Any setup in progress, however it began, keeps a turn's own alert.
    test('a turn while a setup runs again after one failed does not count '
        'as watched', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      final watches = h.container.read(hermesPushWatchesProvider);
      await h.coordinator.watchHermesSession('conn-1', 'turn');
      h.gateway.helloFails = true;
      await h.coordinator.sendTest(_hermes.scope);
      check(h.status(_hermes.scope)).not((it) => it.equals(PushStatus.on));
      h.gateway.helloFails = false;
      final held = Completer<void>();
      h.gateway.subscribeHeld = held.future;
      final retrying = h.coordinator.retry(_hermes.scope);
      await _stateWhere(
        h,
        (s) => s.targets[_hermes.scope]!.status == PushStatus.settingUp,
      );
      watches.startTurn('conn-1', 'turn');
      held.complete();
      await retrying;
      check(h.status(_hermes.scope)).equals(PushStatus.on);
      check(watches.watchedForTurn('conn-1', 'turn')).isFalse();
    });

    // Whether a watch may go is asked again as it is about to be sent.
    test(
      'a watch waiting for its client sends nothing once push ends',
      () async {
        final h = await _Harness.start(targets: [_hermes], realHermes: true);
        await h.coordinator.setEnabled(true);
        final opening = h.factory.openGate = Completer<void>();
        final sent = h.gateway.ops.length;
        final watch = h.coordinator.watchHermesSession('conn-1', 'turn');
        await pumpEventQueue();
        await h.coordinator.setTargetOptedOut(_hermes.scope, true);
        opening.complete();
        await watch;
        check(h.gateway.ops.skip(sent)).not((it) => it.contains('watch'));
      },
    );

    test(
      'a connection whose push is being removed takes no new watch',
      () async {
        final h = await _Harness.start(targets: [_hermes], realHermes: true);
        await h.coordinator.setEnabled(true);
        final held = Completer<void>();
        h.gateway.unsubscribeHeld = held.future;
        final unsubscribing = h.gateway.next('unsubscribe');
        final removing = h.coordinator.releaseHermesConnection('conn-1');
        await unsubscribing;
        check(h.status(_hermes.scope)).equals(PushStatus.on);
        check(h.coordinator.watchHermesSession('conn-1', 'turn')).isNull();
        held.complete();
        await removing;
      },
    );

    test('a setup for a connection that moved meanwhile lets no watch go to '
        'its new server', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      final token = h.platform.tokenGate = Completer<void>();
      final registering = h.relay.registerGate = Completer<void>();
      final retrying = h.coordinator.retry(_hermes.scope);
      await pumpEventQueue();
      const moved = HermesPushTarget(
        connectionId: 'conn-1',
        label: 'Home Hermes',
        baseUrl: 'https://hermes-moved.test',
        mode: HermesBackendMode.responsesApi,
        credentialsRevision: 'rev-1',
      );
      h.setTargets([moved]);
      await _stateWhere(h, (s) => s.targets[_hermes.scope]!.target == moved);
      token.complete();
      await _stateWhere(
        h,
        (s) => s.targets[_hermes.scope]!.status == PushStatus.settingUp,
      );
      check(h.coordinator.watchHermesSession('conn-1', 'turn')).isNull();
      registering.complete();
      await retrying;
    });

    test('a watch queued during a setup that then fails is not sent', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      await h.coordinator.watchHermesSession('conn-1', 'turn');
      await pumpEventQueue(times: 200);
      final unwatchHeld = Completer<void>();
      h.gateway.unwatchHeld = unwatchHeld.future;
      final unwatching = h.gateway.next('unwatch');
      final unwatch = h.coordinator.unwatchHermesSession('conn-1', 'turn');
      await unwatching;
      final helloHeld = Completer<void>();
      h.gateway.helloHeld = helloHeld.future;
      final probing = h.gateway.next('hello');
      final testing = h.coordinator.sendTest(_hermes.scope);
      await probing;
      // Admitted while the setup runs, behind the unwatch still out.
      final queued = h.coordinator.watchHermesSession('conn-1', 'turn');
      check(queued).isNotNull();
      h.gateway.helloFails = true;
      helloHeld.complete();
      await testing;
      check(h.status(_hermes.scope)).not((it) => it.equals(PushStatus.on));
      final sent = h.gateway.ops.length;
      unwatchHeld.complete();
      await unwatch;
      await queued;
      check(h.gateway.ops.skip(sent)).not((it) => it.contains('watch'));
    });

    // Waited for only when the plugin will act on it and none is held yet.
    test('a first watch is worth waiting for; a held one is not', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      final first = h.coordinator.watchHermesSession('conn-1', 'session-1');
      check(first).isNotNull();
      await first;
      check(
        h.container
            .read(hermesPushWatchesProvider)
            .isWatched('conn-1', 'session-1'),
      ).isTrue();
      check(h.coordinator.watchHermesSession('conn-1', 'session-1')).isNull();
      check(h.coordinator.watchHermesSession('conn-1', 'session-2'))
          .isNotNull();
    });

    test(
      'nothing to wait for while push is off or the connection opted out',
      () async {
        final h = await _Harness.start(targets: [_hermes], realHermes: true);
        check(h.coordinator.watchHermesSession('conn-1', 'session-1')).isNull();
        await h.coordinator.setEnabled(true);
        await h.coordinator.setTargetOptedOut(_hermes.scope, true);
        check(h.coordinator.watchHermesSession('conn-1', 'session-1')).isNull();
      },
    );

    test('a dashboard waits only where the plugin acts on the watch', () async {
      const desk = HermesPushTarget(
        connectionId: 'conn-1',
        label: 'Home Hermes',
        baseUrl: 'https://hermes.test',
        mode: HermesBackendMode.desktopGateway,
        credentialsRevision: 'rev-1',
      );
      final h = await _Harness.start(targets: [desk], realHermes: true);
      await h.coordinator.setEnabled(true);
      // Plugin 1.0.0 answers a watch but pushes no `local` session for it.
      check(h.coordinator.watchHermesSession('conn-1', 'session-1')).isNull();
      h.gateway.pluginVersion = '1.1.1';
      await h.coordinator.setTargetOptedOut(desk.scope, true);
      await h.coordinator.setTargetOptedOut(desk.scope, false);
      check(h.state.targets[desk.scope]!.pluginVersion).equals('1.1.1');
      check(h.coordinator.watchHermesSession('conn-1', 'session-2'))
          .isNotNull();
      // A dashboard without a session authority pushes Conduit's chats anyway.
      h.container
          .read(hermesPushWatchesProvider)
          .sessionAuthority('conn-1', live: false);
      check(h.coordinator.watchHermesSession('conn-1', 'session-3')).isNull();
    });

    // A reply ending while the plugin's version is read already counts as
    // watched, and a first turn's wait doesn't include that read.
    test('a watch counts as held while the version is still read', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      final watches = h.container.read(hermesPushWatchesProvider);
      final held = Completer<void>();
      h.gateway.helloHeld = held.future;
      final hello = h.gateway.next('hello');
      final acknowledged = h.coordinator.watchHermesSession('conn-1', 's-1');
      await hello;
      check(watches.isWatched('conn-1', 's-1')).isTrue();
      await acknowledged;
      held.complete();
    });

    // A plugin rolled back below 1.1.1 still answers a watch: a turn that
    // starts its run while the version is read again doesn't count on it.
    test('a turn started while the version is read again does not count on '
        'it', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      final watches = h.container.read(hermesPushWatchesProvider);
      final held = Completer<void>();
      h.gateway
        ..pluginVersion = '1.1.1'
        ..helloHeld = held.future;
      final hello = h.gateway.next('hello');
      await h.coordinator.watchHermesSession('conn-1', 's-1');
      watches.startTurn('conn-1', 's-1');
      check(watches.versionSettledForTurn('conn-1', 's-1')).isFalse();
      await hello;
      held.complete();
      await _stateWhere(
        h,
        (s) => s.targets[_hermes.scope]!.pluginVersion == '1.1.1',
      );
      // Not due again for ten minutes: the next turn counts on it.
      check(h.coordinator.watchHermesSession('conn-1', 's-1')).isNull();
      watches.startTurn('conn-1', 's-1');
      check(watches.versionSettledForTurn('conn-1', 's-1')).isTrue();
    });

    // What the retired server said never counts for the one an edit put in
    // its place, however late it answers.
    test('an address edit mid-read keeps the old plugin version out', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      String? version() => h.state.targets[_hermes.scope]!.pluginVersion;
      check(version()).equals('1.0.0');
      final held = Completer<void>();
      h.gateway
        ..pluginVersion = '1.1.1'
        ..helloHeld = held.future;
      final hello = h.gateway.next('hello');
      await h.coordinator.watchHermesSession('conn-1', 's-1');
      await hello;
      check(
        h.container.read(hermesPushWatchesProvider).isWatched('conn-1', 's-1'),
      ).isTrue();
      // The new address can't be reached, so nothing learns its version.
      h.factory.openErrors[_hermes.scope] = const PushBackendException(
        PushFailure(PushFailureReason.serverUnreachable),
      );
      h.setTargets([
        const HermesPushTarget(
          connectionId: 'conn-1',
          label: 'Home Hermes',
          baseUrl: 'https://hermes-new.test',
          mode: HermesBackendMode.responsesApi,
          credentialsRevision: 'rev-1',
        ),
      ]);
      await _stateWhere(
        h,
        (s) => s.targets[_hermes.scope]!.status == PushStatus.failed,
      );
      check(version()).isNull();
      check(
        h.container.read(hermesPushWatchesProvider).isWatched('conn-1', 's-1'),
      ).isFalse();
      held.complete();
      await pumpEventQueue();
      check(version()).isNull();
    });

    test('an address edit mid-setup keeps the old server out', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      await h.coordinator.setTargetOptedOut(_hermes.scope, true);
      final held = Completer<void>();
      h.gateway
        ..pluginVersion = '1.1.1'
        ..helloHeld = held.future;
      final hello = h.gateway.next('hello');
      unawaited(h.coordinator.setTargetOptedOut(_hermes.scope, false));
      await hello;
      // The new address can't be reached, so nothing learns its version.
      h.factory.openErrors[_hermes.scope] = const PushBackendException(
        PushFailure(PushFailureReason.serverUnreachable),
      );
      const moved = HermesPushTarget(
        connectionId: 'conn-1',
        label: 'Home Hermes',
        baseUrl: 'https://hermes-new.test',
        mode: HermesBackendMode.responsesApi,
        credentialsRevision: 'rev-1',
      );
      h.setTargets([moved]);
      held.complete();
      await _stateWhere(h, (s) {
        final now = s.targets[_hermes.scope]!;
        return now.target == moved && now.status == PushStatus.failed;
      });
      check(h.target(_hermes.scope).pluginVersion).isNull();
    });

    test('an edit from a legacy dashboard forgets its wire', () async {
      const legacy = HermesPushTarget(
        connectionId: 'conn-1',
        label: 'Home Hermes',
        baseUrl: 'https://hermes.test',
        mode: HermesBackendMode.desktopGateway,
        credentialsRevision: 'rev-1',
      );
      final h = await _Harness.start(targets: [legacy], realHermes: true);
      h.gateway.pluginVersion = '1.1.1';
      await h.coordinator.setEnabled(true);
      final watches = h.container.read(hermesPushWatchesProvider);
      watches.sessionAuthority('conn-1', live: false);
      // The version read due after the watch starts once it is recorded.
      final hello = h.gateway.next('hello');
      check(h.coordinator.watchHermesSession('conn-1', 's-1')).isNull();
      await hello;
      check(watches.isWatched('conn-1', 's-1')).isTrue();

      const gateway = HermesPushTarget(
        connectionId: 'conn-1',
        label: 'Home Hermes',
        baseUrl: 'https://hermes-gateway.test',
        mode: HermesBackendMode.desktopGateway,
        credentialsRevision: 'rev-1',
      );
      h.setTargets([gateway]);
      await _stateWhere(h, (s) {
        final now = s.targets[legacy.scope]!;
        return now.target == gateway &&
            now.status == PushStatus.on &&
            now.pluginVersion == '1.1.1';
      });
      check(watches.sessionAuthority('conn-1')).isNull();
      check(watches.isWatched('conn-1', 's-1')).isFalse();
      // Its first turn waits for its watch, as on any session authority.
      check(h.coordinator.watchHermesSession('conn-1', 's-1')).isNotNull();
    });

    const moved = HermesPushTarget(
      connectionId: 'conn-1',
      label: 'Home Hermes',
      baseUrl: 'https://hermes.test',
      mode: HermesBackendMode.responsesApi,
      credentialsRevision: 'rev-2',
    );
    final ends = <String, Future<void> Function(_Harness h)>{
      'push is turned off': (h) => h.coordinator.setEnabled(false),
      'the connection is opted out': (h) =>
          h.coordinator.setTargetOptedOut(_hermes.scope, true),
      'everything is released (sign-out)': (h) => h.coordinator.releaseAll(),
      'the keys are reset': (h) => h.coordinator.resetKeys(),
      'the connection is removed': (h) async => h.setTargets([]),
      'its sign-in changes': (h) async => h.setTargets([moved]),
    };
    for (final MapEntry(key: event, value: end) in ends.entries) {
      test('is closed when $event', () async {
        final h = await _Harness.start(targets: [_hermes], realHermes: true);
        await h.coordinator.setEnabled(true);
        final watches = h.container.read(hermesPushWatchesProvider);
        final before = h.factory.adapters.length;
        h.coordinator.watchHermesSession('conn-1', 'session-7');
        await h.until(() => watches.isWatched('conn-1', 'session-7'));
        check(h.factory.adapters.length).equals(before + 1);
        final client = h.factory.adapters[before];
        check(client.closed).isFalse();

        await end(h);
        await h.until(() => client.closed);
      });
    }
  });
}

/// Completes once [h]'s push state passes [test]: on the change that makes
/// it so, not by polling.
Future<void> _stateWhere(_Harness h, bool Function(PushState state) test) {
  if (test(h.state)) return Future<void>.value();
  final reached = Completer<void>();
  late final ProviderSubscription<PushState> subscription;
  subscription = h.container.listen(pushCoordinatorProvider, (_, next) {
    if (reached.isCompleted || !test(next)) return;
    reached.complete();
    subscription.close();
  });
  return reached.future;
}
