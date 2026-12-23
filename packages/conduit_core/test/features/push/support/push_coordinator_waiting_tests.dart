part of '../push_coordinator_test.dart';

/// A Hermes connection asks its plugin for `waiting` pushes while Waiting
/// for You is on, only from the plugin version that sends them: an older
/// plugin drops a kind it doesn't know.
void _hermesWaitingTests() {
  group('waiting pushes', () {
    List<String> events(_Harness h, PushTarget target) =>
        h.server(target).subscriptions.values.single.events;

    _test('a Hermes connection subscribes them only where its plugin pushes '
        'them', () async {
      final h = await _Harness.start(targets: [_owui, _hermes]);
      h.server(_hermes).probe = _ready('1.1.0');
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
    _test('a connection not checked since a restart keeps its waiting pushes '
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
        h.server(target).probe = _ready('1.1.2');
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
      h.server(_hermes).probe = _ready('1.1.2');
      await h.coordinator.retry(_hermes.scope);
      await pumpEventQueue();
      check(h.target(desk.scope).pluginVersion).isNull();
      check(
        h.platform.config!.scopeDisabledKinds[desk.scope] ?? const <String>[],
      ).not((it) => it.contains('waiting'));
    });

    // Hermes fires the hooks the plugin pushes them from since 0.21.6; the
    // plugin installs on 0.21.2.
    _test('a Hermes too old to fire the prompt hooks is not asked for '
        'them', () async {
      final h = await _Harness.start(targets: [_hermes]);
      h.server(_hermes).probe = _ready('1.1.2', hermes: '0.21.4');
      await h.coordinator.setEnabled(true);
      check(events(h, _hermes)).not((it) => it.contains('waiting'));
      check(h.target(_hermes.scope).events).not((it) => it.contains('waiting'));
      // The plugin is current: the page asks to update Hermes.
      check(
        pushHermesWaitingUpdate(h.target(_hermes.scope), waitingEnabled: true),
      ).equals(HermesWaitingUpdate.hermes);
    });

    _test('an older plugin is not asked for them', () async {
      final h = await _Harness.start(targets: [_hermes]);
      h.server(_hermes).probe = const PushProbe.ready(pluginVersion: '1.0.4');
      await h.coordinator.setEnabled(true);
      check(events(h, _hermes)).not((it) => it.contains('waiting'));
      check(h.target(_hermes.scope).events).not((it) => it.contains('waiting'));
    });

    _test('turning Waiting for You off and on resubscribes', () async {
      final h = await _Harness.start(targets: [_hermes]);
      h.server(_hermes).probe = _ready('1.1.2');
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

    // The plugin may no longer send them: a turn's version read that shows
    // a rollback, or that fails, counts at once, not once the subscription
    // is set up again.
    _test(
      'a rollback stops a waiting chat counting as pushed at once',
      () async {
        final h = await _Harness.start(targets: [_hermes], realHermes: true);
        h.gateway.pluginVersion = '1.1.2';
        await h.coordinator.setEnabled(true);
        check(h.target(_hermes.scope).events).contains('waiting');
        h.gateway.pluginVersion = '1.0.4';
        await h.coordinator.watchHermesSession('conn-1', 's-1');
        await _stateWhere(
          h,
          (s) => s.targets[_hermes.scope]!.pluginVersion == '1.0.4',
        );
        check(h.target(_hermes.scope).events)
            .not((it) => it.contains('waiting'));
      },
    );

    // A plugin version read is kept whatever Hermes's own read does: replies
    // count on it (a session authority's from 1.1.1). Only `waiting` needs
    // Hermes's version too.
    _test(
      'a plugin version is kept when Hermes\'s own can\'t be read',
      () async {
        var now = DateTime(2026, 12, 17, 9);
        final h = await _Harness.start(
          targets: [_hermes],
          realHermes: true,
          clock: () => now,
        );
        h.gateway.pluginVersion = '1.1.2';
        await h.coordinator.setEnabled(true);
        check(h.target(_hermes.scope).events).contains('waiting');
        h.gateway
          ..healthFails = true
          ..pluginVersion = '1.0.4';
        await h.coordinator.watchHermesSession('conn-1', 's-1');
        await _stateWhere(
          h,
          (s) => s.targets[_hermes.scope]!.pluginVersion == '1.0.4',
        );
        check(h.target(_hermes.scope).events)
            .not((it) => it.contains('waiting'));
        // A version it couldn't read is unknown now, not the last one seen.
        check(h.target(_hermes.scope).serverVersion).isNull();
        check(
          hermesPushCovers(
            mode: HermesBackendMode.desktopGateway,
            watched: true,
            pluginVersion: h.target(_hermes.scope).pluginVersion,
            sessionAuthority: true,
          ),
        ).isFalse();
        // Upgraded again: read on the next turn due, still without `waiting`.
        h.gateway.pluginVersion = '1.1.2';
        now = now.add(const Duration(minutes: 10));
        await h.coordinator.watchHermesSession('conn-1', 's-2');
        await _stateWhere(
          h,
          (s) => s.targets[_hermes.scope]!.pluginVersion == '1.1.2',
        );
        check(h.target(_hermes.scope).events)
            .not((it) => it.contains('waiting'));
      },
    );

    _test(
      'a setup that can\'t read Hermes\'s version stores it as unknown',
      () async {
        final h = await _Harness.start(targets: [_hermes], realHermes: true);
        h.gateway.pluginVersion = '1.1.2';
        await h.coordinator.setEnabled(true);
        check(h.target(_hermes.scope).serverVersion).equals('0.23.6');
        h.gateway.healthFails = true;
        await h.coordinator.retry(_hermes.scope);
        check(h.target(_hermes.scope).serverVersion).isNull();
        check(h.target(_hermes.scope).pluginVersion).equals('1.1.2');
        check(h.target(_hermes.scope).events)
            .not((it) => it.contains('waiting'));
      },
    );

    _test('a version read that fails stops it too', () async {
      final h = await _Harness.start(targets: [_hermes], realHermes: true);
      h.gateway.pluginVersion = '1.1.2';
      await h.coordinator.setEnabled(true);
      check(h.target(_hermes.scope).events).contains('waiting');
      h.gateway.helloFails = true;
      await h.coordinator.watchHermesSession('conn-1', 's-1');
      await _stateWhere(
        h,
        (s) => !s.targets[_hermes.scope]!.events.contains('waiting'),
      );
      check(h.target(_hermes.scope).pluginVersion).equals('1.1.2');
    });
  });
}

/// A ready probe of a Hermes plugin [plugin] on Hermes [hermes].
PushProbe _ready(String plugin, {String hermes = '0.23.6'}) =>
    PushProbe.ready(pluginVersion: plugin, serverVersion: hermes);
