@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_session_news.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/fake_hermes_gateway.dart';

/// A Desktop Gateway tells that its sessions changed, as when a chat was
/// begun on another device: the windows are told once the list they have is
/// no longer what they would read.
void main() {
  late FakeHermesGateway gateway;
  late List<Map<String, Object?>> rows;
  late List<Map<String, Object?>> archived;
  late ProviderContainer container;
  late HermesService hermes;
  late List<String> told;
  late HermesDesktopApiService service;

  // One clock for all: a callback keeps the one it was made under.
  var ahead = Duration.zero;
  final time = Clock(() => DateTime.now().add(ahead));

  setUp(() async {
    ahead = Duration.zero;
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    rows = [
      {'id': 'stored-1', 'title': 'Ferry times', 'message_count': 2},
    ];
    archived = [
      {'id': 'stored-9', 'title': 'Old maps', 'archived': true},
    ];
    gateway.rest['GET /api/sessions'] = (uri, _) => (
      200,
      {'sessions': uri.queryParameters['archived'] == 'only' ? archived : rows},
    );
    service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: gateway.baseUrl,
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.legacyToken,
        desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
      ),
    );
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) {
          followHermesSessionNews(ref, service);
          ref.onDispose(service.close);
          return service;
        }),
      ],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    told = [];
    addTearDown(events.tap((event, _, _) => told.add(event)));
    hermes = withClock(time, () => HermesService(container, events: events));
    addTearDown(hermes.dispose);
  });

  int listReads() => gateway.restCalls
      .where(
        (call) =>
            call.$2.path == '/api/sessions' &&
            call.$2.queryParameters['archived'] != 'only',
      )
      .length;

  /// The gateway tells that sessions changed, and what follows here is over.
  Future<void> tell([Map<String, Object?> payload = const {}]) async {
    final heard = Completer<void>();
    final watch = container.listen(
      hermesSessionNewsProvider,
      (_, _) => heard.complete(),
    );
    gateway.frame({'type': 'sessions.changed', 'payload': payload});
    await heard.future;
    watch.close();
    if (container.read(hermesSessionsProvider.exists)) {
      await container.read(hermesSessionsProvider.future);
    }
    await pumpEventQueue();
  }

  int hermesTold() =>
      told.where((e) => e == ConduitEventSpecs.hermesChanged.name).length;

  Future<void> connected() async {
    await service.pendingDecisionsForSession('stored-1');
    check(service.rpc.isReady).isTrue();
  }

  test('a chat begun elsewhere: the windows are told, and list it', () async {
    await hermes.sessions();
    await connected();
    final before = hermesTold();
    rows = [
      {'id': 'stored-2', 'title': 'Tide tables', 'message_count': 1},
      ...rows,
    ];
    await tell();
    check(hermesTold()).equals(before + 1);
    check((await hermes.sessions()).sessions.map((s) => s.id))
        .deepEquals(['stored-2', 'stored-1']);
  });

  for (final (what, changed) in [
    ('renamed', {'title': 'Ferry timetable'}),
    ('unread', {'unread': true}),
  ]) {
    test('a chat $what elsewhere: the windows are told', () async {
      await hermes.sessions();
      await connected();
      final before = hermesTold();
      rows = [
        {...rows.single, ...changed},
      ];
      await tell();
      check(hermesTold()).equals(before + 1);
    });
  }

  for (final (day, at, isTold) in [
    ('the same day', DateTime(2026, 3, 9, 23, 30), 0),
    ('the next day', DateTime(2026, 3, 10, 0, 10), 1),
  ]) {
    test('a chat gone on with $day: the windows are '
        '${isTold == 0 ? 'left alone' : 'told'}', () async {
      double seconds(DateTime at) => at.millisecondsSinceEpoch / 1000;
      rows = [
        {...rows.single, 'last_active': seconds(DateTime(2026, 3, 9, 21))},
      ];
      await hermes.sessions();
      await connected();
      final before = hermesTold();
      rows = [
        {...rows.single, 'last_active': seconds(at)},
      ];
      await tell();
      check(hermesTold()).equals(before + isTold);
    });
  }

  test('an archived chat deleted elsewhere: the windows are told', () async {
    await hermes.sessions();
    await connected();
    final before = hermesTold();
    archived = [];
    await tell({
      'changes': [
        {
          'profile': 'default',
          'seq': 1,
          'deleted_ids': ['stored-9'],
        },
      ],
    });
    check(hermesTold()).equals(before + 1);
    check((await hermes.sessions()).archived).isEmpty();
  });

  test('a step of an answer elsewhere: the list is read, and the windows are '
      'left alone', () async {
    await hermes.sessions();
    await connected();
    final before = (told: hermesTold(), reads: listReads());
    rows = [
      {...rows.single, 'message_count': 9},
    ];
    await tell();
    check(listReads()).equals(before.reads + 1);
    check(hermesTold()).equals(before.told);
  });

  test(
    'a window that is told has the list just read, and later a new one',
    () async {
      await hermes.sessions();
      await connected();
      final before = listReads();
      rows = [
        {'id': 'stored-2', 'title': 'Tide tables', 'message_count': 1},
        ...rows,
      ];
      await tell();
      check((await hermes.sessions()).sessions).length.equals(2);
      check(listReads()).equals(before + 1);
      // Anything after that asks Hermes.
      await hermes.sessions();
      check(listReads()).equals(before + 2);
    },
  );

  test('a window that asks long after it was told has a new one', () async {
    await hermes.sessions();
    await connected();
    rows = [
      {...rows.single, 'title': 'Ferry timetable'},
    ];
    await tell();
    final before = listReads();
    final later = DateTime.now().add(const Duration(minutes: 1));
    await withClock(Clock.fixed(later), hermes.sessions);
    check(listReads()).equals(before + 1);
  });

  test(
    'a window that is told has the list just read, though that took long',
    () async {
      await withClock(time, () async {
        await hermes.sessions();
        await connected();
        final before = listReads();
        final held = (
          matches: (Object? _) => true,
          arrived: Completer<void>(),
          release: Completer<void>(),
        );
        gateway.holds['GET /api/sessions'] = held;
        rows = [
          {...rows.single, 'title': 'Ferry timetable'},
        ];
        final over = tell();
        await held.arrived.future;
        ahead = const Duration(seconds: 8);
        held.release.complete();
        await over;
        check((await hermes.sessions()).sessions.single.title)
            .equals('Ferry timetable');
        check(listReads()).equals(before + 1);
      });
    },
  );

  test('a window that asks long after it was told has a new list, though that '
      'took long, and was read again since', () async {
    await withClock(time, () async {
      await hermes.sessions();
      await connected();
      final held = (
        matches: (Object? _) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      gateway.holds['GET /api/sessions'] = held;
      rows = [
        {...rows.single, 'title': 'Ferry timetable'},
      ];
      final over = tell();
      await held.arrived.future;
      ahead = const Duration(seconds: 8);
      held.release.complete();
      await over;
      ahead = const Duration(seconds: 20);
      container.invalidate(hermesSessionsProvider);
      await container.read(hermesSessionsProvider.future);
      final before = listReads();
      ahead = const Duration(seconds: 30);
      await hermes.sessions();
      check(listReads()).equals(before + 1);
    });
  });

  test('a read that has failed since is made again for the window', () async {
    await hermes.sessions();
    await connected();
    rows = [
      {...rows.single, 'title': 'Ferry timetable'},
    ];
    await tell();
    final works = gateway.rest['GET /api/sessions']!;
    gateway.rest['GET /api/sessions'] = (_, _) =>
        (503, {'detail': 'Gateway away'});
    container.invalidate(hermesSessionsProvider);
    await check(container.read(hermesSessionsProvider.future)).throws<Object>();
    gateway.rest['GET /api/sessions'] = works;
    check((await hermes.sessions()).sessions).length.equals(1);
  });

  test('no window asked for the list: it is not read', () async {
    await connected();
    await tell();
    check(listReads()).equals(0);
  });
}
