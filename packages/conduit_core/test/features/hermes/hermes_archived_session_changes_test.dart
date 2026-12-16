import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A Hermes server that lists archived sessions and keeps each change.
final class _Server extends HermesApiService {
  _Server(this.rows)
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'synthetic-key',
          connectionId: 'conn-1',
        ),
      );

  final Map<String, Map<String, dynamic>> rows;

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async => [
    for (final row in rows.values)
      if (row['archived'] != true) row,
  ];

  @override
  Future<List<Map<String, dynamic>>?> listArchivedSessions() async => [
    for (final row in rows.values)
      if (row['archived'] == true) row,
  ];

  @override
  Future<Map<String, dynamic>?> getSession(String id) async => rows[id];

  @override
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) async {
    rows[id] = {
      ...?rows[id],
      'pinned': ?pinned,
      'archived': ?archived,
      'hidden': ?hidden,
      'unread': ?unread,
    };
  }

  @override
  Future<void> renameSession(String id, String title) async {
    rows[id] = {...?rows[id], 'title': title};
  }
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  ProviderContainer container(_Server server, {_Delivered? delivered}) {
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(server),
        deliveredNotificationsPortProvider.overrideWithValue(
          delivered ?? _Delivered(),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  _Server archivedUnread() => _Server({
    'arch-1': {
      'id': 'arch-1',
      'title': 'Synthetic picnic plan',
      'archived': true,
      'unread': true,
    },
  });

  test('an archived session marked read reads as read in Archived', () async {
    final c = container(archivedUnread());
    final session = (await c.read(hermesArchivedSessionsProvider.future))
        .single;

    await c.read(hermesSessionsProvider.notifier).setUnread(session, false);

    final after = await c.read(hermesArchivedSessionsProvider.future);
    check(after.single.unread).equals(false);
  });

  test('an archived session renamed has its new title in Archived', () async {
    final c = container(archivedUnread());
    final session = (await c.read(hermesArchivedSessionsProvider.future))
        .single;

    await c
        .read(hermesSessionsProvider.notifier)
        .rename(session.id, 'Lakeside lunch');

    final after = await c.read(hermesArchivedSessionsProvider.future);
    check(after.single.title).equals('Lakeside lunch');
  });

  test('a session marked read takes its notifications with it; one marked '
      'unread keeps them', () async {
    final delivered = _Delivered();
    final c = container(
      _Server({
        's1': {'id': 's1', 'title': 'Synthetic tide table', 'unread': true},
      }),
      delivered: delivered,
    );
    final session = (await c.read(hermesSessionsProvider.future)).single;

    await c.read(hermesSessionsProvider.notifier).setUnread(session, false);
    check(delivered.cleared).deepEquals([
      ['hermes:conn-1|hermes:s1'],
    ]);

    await c.read(hermesSessionsProvider.notifier).setUnread(session, true);
    check(delivered.cleared).length.equals(1);
  });
}

final class _Delivered implements DeliveredNotificationsPort {
  final cleared = <List<String>>[];

  @override
  Future<void> cancelThreads(List<String> threads) async =>
      cleared.add(threads);
}
