part of '../push_coordinator_test.dart';

/// What a new run of the app asks of the servers that push was on for.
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

  // The app reads the coordinator as it starts and may have nobody listen.
  test('the device gets the strings of a language just chosen, with no screen '
      'following push', () async {
    final language = NotifierProvider<_Session, String?>(_Session.new);
    final h = await _Harness.start(
      targets: [_owui],
      startCoordinator: false,
      strings: (ref) => {'cronTitle': ref.watch(language) ?? 'Scheduled task'},
    );
    h.container.read(pushCoordinatorProvider);
    await h.until(() => h.platform.config != null);
    check(h.platform.config!.strings['cronTitle']).equals('Scheduled task');

    h.container.read(language.notifier).set('Geplante Aufgabe');
    await pumpEventQueue();

    check(h.platform.config!.strings['cronTitle']).equals('Geplante Aufgabe');
  });
}
