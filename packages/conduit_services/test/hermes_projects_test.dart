@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/fake_hermes_gateway.dart';

/// The Hermes list by project, as the windows get it.
void main() {
  late FakeHermesGateway gateway;
  late ProviderContainer container;
  late HermesService hermes;
  late CoreSettingsService settings;
  late StreamController<void> told;
  late Completer<Object?> tree;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    gateway.rest['GET /api/sessions'] = (uri, _) => (
      200,
      {
        'sessions': [
          if (uri.queryParameters['archived'] != 'only')
            for (final (index, (id, pinned, unread)) in const [
              ('tides', true, true),
              ('map', false, false),
              ('seeds', false, true),
              ('moss', false, false),
            ].indexed)
              {
                'id': id,
                'title': id,
                'pinned': pinned,
                'unread': unread,
                'last_active': 90000 - index,
              },
        ],
      },
    );
    tree = Completer();
    gateway.answers['projects.tree'] = (_) => tree.future;
  });

  void start({HermesBackendMode mode = HermesBackendMode.desktopGateway}) {
    final config = HermesConfig(
      enabled: true,
      baseUrl: gateway.baseUrl,
      mode: mode,
      desktopAuthKind: HermesDesktopAuthKind.legacyToken,
      desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
    );
    final service = mode == HermesBackendMode.desktopGateway
        ? HermesDesktopApiService(config: config)
        : HermesApiService(config: config);
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) {
          ref.onDispose(service.close);
          return service;
        }),
      ],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    told = StreamController.broadcast(sync: true);
    addTearDown(
      events.tap((event, _, _) {
        if (event == ConduitEventSpecs.hermesChanged.name) told.add(null);
      }),
    );
    hermes = HermesService(container, events: events);
    addTearDown(hermes.dispose);
    settings = CoreSettingsService(container);
  }

  int trees() => gateway.calls.where((c) => c.$1 == 'projects.tree').length;

  test('a window gets the list at once, and is told when it has projects', () async {
    start();
    final before = await hermes.sessions();
    check(before.projects).isNull();
    check(before.canGroupByProject).isTrue();
    check(trees()).equals(0);

    await settings.set(const AppSettingsPatch(hermesGroupByProject: true));
    check(settings.get().hermesGroupByProject).isTrue();
    final waiting = await hermes.sessions();
    check(waiting.sessions.map((s) => s.id))
        .deepEquals(['tides', 'map', 'seeds', 'moss']);
    check(waiting.projects).isNull();

    final heard = told.stream.first;
    tree.complete({
      'projects': [
        {
          'id': 'p1',
          'label': 'Harbour',
          'color': '#3b82f6',
          'sessionIds': ['tides', 'map'],
        },
        {
          'id': '/srv/orchard',
          'label': 'orchard',
          'isAuto': true,
          'sessionIds': ['seeds'],
        },
      ],
    });
    await heard;
    final grouped = await hermes.sessions();
    check(grouped.sessions).deepEquals(waiting.sessions);
    // A pinned chat stands under Pinned, and its news are not its project's.
    check(grouped.projects).isNotNull().deepEquals(const [
      HermesProjectGroupDto(
        id: 'p1',
        name: 'Harbour',
        color: '#3b82f6',
        sessionIds: ['map'],
      ),
      HermesProjectGroupDto(
        id: '/srv/orchard',
        name: 'orchard',
        unread: true,
        sessionIds: ['seeds'],
      ),
      HermesProjectGroupDto(sessionIds: ['moss']),
    ]);
    check(trees()).equals(1);

    await settings.set(const AppSettingsPatch(hermesGroupByProject: false));
    check((await hermes.sessions()).projects).isNull();
  });

  test('an API server, which has no projects, offers none', () async {
    start(mode: HermesBackendMode.responsesApi);
    await settings.set(const AppSettingsPatch(hermesGroupByProject: true));
    final list = await hermes.sessions();
    check(list.canGroupByProject).isFalse();
    check(list.projects).isNull();
    check(gateway.calls).isEmpty();
  });
}
