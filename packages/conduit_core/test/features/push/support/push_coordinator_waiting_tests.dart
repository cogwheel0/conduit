part of '../push_coordinator_test.dart';

/// A Hermes connection asks its plugin for `waiting` pushes while Waiting
/// for You is on, only from the plugin version that sends them: an older
/// plugin drops a kind it doesn't know.
void _hermesWaitingTests() {
  group('waiting pushes', () {
    List<String> events(_Harness h, PushTarget target) =>
        h.server(target).subscriptions.values.single.events;

    test('a Hermes connection subscribes them only where its plugin pushes '
        'them', () async {
      final h = await _Harness.start(targets: [_owui, _hermes]);
      h.server(_hermes).probe = const PushProbe.ready(pluginVersion: '1.1.0');
      h.server(_owui).probe = const PushProbe.ready(pluginVersion: '1.1.0');
      await h.coordinator.setEnabled(true);
      check(
        events(h, _hermes),
      ).deepEquals(['reply', 'reply_failed', 'cron', 'cron_failed', 'waiting']);
      check(h.target(_hermes.scope).events).contains('waiting');
      // Open WebUI has no waiting push: its chats alert from the app.
      check(events(h, _owui)).not((it) => it.contains('waiting'));
    });

    // Its version is learned again only when it is checked: until then the
    // device keeps taking the pushes its subscription asked for.
    test('a connection not checked since a restart keeps its waiting pushes '
        'on the device', () async {
      const desk = HermesPushTarget(
        connectionId: 'conn-2',
        label: 'Desk Hermes',
        baseUrl: 'https://desk.example',
        mode: HermesBackendMode.responsesApi,
        credentialsRevision: 'rev-1',
      );
      var h = await _Harness.start(targets: [_hermes, desk]);
      for (final target in [_hermes, desk]) {
        h.server(target).probe = const PushProbe.ready(pluginVersion: '1.1.2');
      }
      await h.coordinator.setEnabled(true);
      check(events(h, desk)).contains('waiting');
      h.dispose();

      final platform = h.platform;
      h = await _Harness.start(
        targets: [_hermes, desk],
        keepPreferences: true,
        platform: platform,
      );
      await pumpEventQueue();
      h.server(_hermes).probe = const PushProbe.ready(pluginVersion: '1.1.2');
      await h.coordinator.retry(_hermes.scope);
      await pumpEventQueue();
      check(h.target(desk.scope).pluginVersion).isNull();
      check(
        h.platform.config!.scopeDisabledKinds[desk.scope] ?? const <String>[],
      ).not((it) => it.contains('waiting'));
    });

    test('an older plugin is not asked for them', () async {
      final h = await _Harness.start(targets: [_hermes]);
      h.server(_hermes).probe = const PushProbe.ready(pluginVersion: '1.0.4');
      await h.coordinator.setEnabled(true);
      check(events(h, _hermes)).not((it) => it.contains('waiting'));
      check(h.target(_hermes.scope).events).not((it) => it.contains('waiting'));
    });

    test('turning Waiting for You off and on resubscribes', () async {
      final h = await _Harness.start(targets: [_hermes]);
      h.server(_hermes).probe = const PushProbe.ready(pluginVersion: '1.1.2');
      await h.coordinator.setEnabled(true);
      h.settings.set(
        h.settings.state.copyWith(notificationWaitingEnabled: false),
      );
      await _stateWhere(
        h,
        (s) => !s.targets[_hermes.scope]!.events.contains('waiting'),
      );
      check(events(h, _hermes)).not((it) => it.contains('waiting'));
      h.settings.set(
        h.settings.state.copyWith(notificationWaitingEnabled: true),
      );
      await _stateWhere(
        h,
        (s) => s.targets[_hermes.scope]!.events.contains('waiting'),
      );
      check(events(h, _hermes)).contains('waiting');
    });

    // An upgrade shows in the version a turn's watch reads again.
    test('a plugin upgraded since is asked for them once its version is '
        'read', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      await h.coordinator.setEnabled(true);
      check(h.target(_hermes.scope).events).not((it) => it.contains('waiting'));
      h.gateway.pluginVersion = '1.1.0';
      final subscribed = h.gateway.next('subscribe');
      await h.coordinator.watchHermesSession('conn-1', 's-1');
      await subscribed;
      await _stateWhere(
        h,
        (s) => s.targets[_hermes.scope]!.events.contains('waiting'),
      );
      final subscribe = h.gateway.bodies.lastWhere(
        (body) => body['op'] == 'subscribe',
      );
      check(jsonEncode(subscribe)).contains('"waiting"');
    });
  });
}
