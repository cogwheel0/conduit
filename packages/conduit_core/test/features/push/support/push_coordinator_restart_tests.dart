part of '../push_coordinator_test.dart';

/// What a new run of the app, or another person in an account, asks of the
/// servers that push was on for.
void _restartTests() {
  group('a restart', () {
    test('kinds the server took as the app was stopped are taken back once '
        'they are off', () {
      _onFakeClock((async, run) {
        final clock = _clockOf(async);
        var h = run(_Harness.start(targets: [_owui], clock: clock));
        run(PreferencesStore.put(PreferenceKeys.activeServerId, 'acct-1'));
        run(h.coordinator.setEnabled(true));
        final server = h.server(_owui);
        List<String> held() => server.subscriptions.values.single.events;
        final before = held();
        final sent = server.subscribeGate = Completer<void>();
        run(h.settings.setNotificationOpenWebUiScheduledEnabled(true));
        check(h.log.last).startsWith('subscribe-waiting');

        // Stopped before the answer: only the server knows the new kinds.
        h.dispose();
        sent.complete();
        run(SettingsService.setNotificationOpenWebUiScheduledEnabled(false));
        check(held()).contains('cron');

        h = run(
          _Harness.start(
            targets: [_owui],
            keepPreferences: true,
            platform: h.platform,
            servers: h.factory.servers,
            clock: clock,
          ),
        );
        check(held()).deepEquals(before);
      });
    });

    test('within a day checks only what is not on', () async {
      var h = await _Harness.start(targets: [_owui, _owui2]);
      h.server(_owui2).probe = const PushProbe(
        PushProbeOutcome.needsAdminSetup,
      );
      await h.coordinator.setEnabled(true);
      h.dispose();

      final platform = h.platform;
      h = await _Harness.start(
        targets: [_owui, _owui2],
        keepPreferences: true,
        platform: platform,
      );
      await h.until(() => h.log.contains('probe ${_owui2.scope}'));
      await pumpEventQueue();
      check(h.log).not((it) => it.contains('probe ${_owui.scope}'));
      check(h.status(_owui.scope)).equals(PushStatus.on);
    });
  });

  test('an account that somebody else has now gets a subscription of its own, '
      'and the one before ends', () async {
    OpenWebUiPushTarget of(String person) => OpenWebUiPushTarget(
      accountId: 'acct-1',
      label: '$person@example.com',
      userId: person,
    );
    final h = await _Harness.start(targets: [of('linnet')]);
    await h.coordinator.setEnabled(true);
    final before = h.platform.subscriptions.keys.single;

    // Another name for the same person changes nothing.
    h.setTargets([
      const OpenWebUiPushTarget(
        accountId: 'acct-1',
        label: 'Linnet',
        userId: 'linnet',
      ),
    ]);
    await pumpEventQueue();
    check(h.platform.subscriptions.keys).deepEquals([before]);

    h.setTargets([of('wren')]);
    await h.until(
      () =>
          h.status(_owui.scope) == PushStatus.on &&
          !h.platform.subscriptions.containsKey(before),
    );
    check(h.platform.subscriptions).length.equals(1);
  });

  for (final serverHas in [true, false]) {
    test(
      'push is on for somebody else who has the account now, whatever the '
      'one before chose, ${serverHas ? 'unless their server says off' : 'and their switch too'}',
      () async {
        OpenWebUiPushTarget of(String person) => OpenWebUiPushTarget(
          accountId: 'acct-1',
          label: '$person@example.com',
          userId: person,
        );
        final key = accountScopedPreferenceKey(
          PreferenceKeys.notificationsEnabled,
          'acct-1',
        );
        final h = await _Harness.start(targets: [of('linnet')]);
        await h.coordinator.setEnabled(true);
        await h.coordinator.setOrigin(_owui.scope, PushOrigin.any);
        await h.coordinator.setTargetOptedOut(_owui.scope, true);
        check(h.status(_owui.scope)).equals(PushStatus.off);
        h.factory.notificationWrites.clear();

        // What was chosen for the account goes with the one before.
        await PreferencesStore.putChecked(key, null);
        if (serverHas) await PreferencesStore.put(key, false);
        h.setTargets([of('wren')]);
        await h.until(() => h.status(_owui.scope) == PushStatus.on);
        await pumpEventQueue();
        check(h.target(_owui.scope).optedOut).isFalse();
        check(h.target(_owui.scope).origin).equals(PushOrigin.conduit);
        check(PreferencesStore.getBool(key)).equals(!serverHas);
        check(h.factory.notificationWrites)
            .deepEquals([if (!serverHas) 'acct-1 true if unset']);
      },
    );
  }
}
