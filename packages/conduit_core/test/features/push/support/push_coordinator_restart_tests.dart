part of '../push_coordinator_test.dart';

/// What a new run of the app asks of the servers that push was on for.
void _restartTests() {
  group('a restart', () {
    late _Harness h;
    test('kinds the server took as the app was stopped are taken back once '
        'they are off', () async {
      h = await _Harness.start(targets: [_owui]);
      await PreferencesStore.put(PreferenceKeys.activeServerId, 'acct-1');
      await h.coordinator.setEnabled(true);
      final before = h.record(_owui.scope).events!;
      final sent = h.server(_owui).subscribeGate = Completer<void>();
      await h.settings.setNotificationOpenWebUiScheduledEnabled(true);
      await h.until(() => h.log.last.startsWith('subscribe-waiting'));

      // Stopped before the answer: the new kinds are the server's only.
      final platform = h.platform;
      h.dispose();
      sent.complete();
      await SettingsService.setNotificationOpenWebUiScheduledEnabled(false);
      h = await _Harness.start(
        targets: [_owui],
        keepPreferences: true,
        platform: platform,
      );

      await h.until(() => h.server(_owui).subscriptions.isNotEmpty);
      check(h.server(_owui).subscriptions.values.single.events)
          .deepEquals(before);
    });

    test('within a day checks only what is not on', () async {
      h = await _Harness.start(targets: [_owui, _owui2]);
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
}
