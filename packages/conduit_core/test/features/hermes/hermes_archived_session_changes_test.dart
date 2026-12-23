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

  /// Called as a change is asked for, before it is answered.
  void Function()? onFlags;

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
    onFlags?.call();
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

  test('an archived session marked read reads as read in Archived, and '
      'takes with it the notifications there when it was asked', () async {
    final delivered = _Delivered()
      ..shown.addAll({
        'seen': 'hermes:conn-1|hermes:arch-1',
        'other-session': 'hermes:conn-1|hermes:s2',
      });
    final server = archivedUnread();
    // A reply arrives while the gateway is asked.
    server.onFlags = () =>
        delivered.shown['late'] = 'hermes:conn-1|hermes:arch-1';
    final c = container(server, delivered: delivered);
    final session = (await c.read(hermesArchivedSessionsProvider.future))
        .single;

    await c.read(hermesSessionsProvider.notifier).setUnread(session, false);

    final after = await c.read(hermesArchivedSessionsProvider.future);
    check(after.single.unread).equals(false);
    await pumpEventQueue();
    check(delivered.shown.keys).unorderedEquals(['other-session', 'late']);

    // Marked unread again, it keeps whatever comes next.
    await c.read(hermesSessionsProvider.notifier).setUnread(session, true);
    await pumpEventQueue();
    check(delivered.shown.keys).unorderedEquals(['other-session', 'late']);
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
}

final class _Delivered implements DeliveredNotificationsPort {
  /// What the system shows: each notification's thread, by its id.
  final shown = <String, String>{};

  @override
  Future<void> cancelThreads(List<String> threads) async =>
      shown.removeWhere((_, thread) => threads.contains(thread));

  @override
  Future<List<({String id, String thread})>> delivered() async => [
    for (final MapEntry(key: id, value: thread) in shown.entries)
      (id: id, thread: thread),
  ];

  @override
  Future<void> cancel(List<String> ids) async =>
      shown.removeWhere((id, _) => ids.contains(id));
}
