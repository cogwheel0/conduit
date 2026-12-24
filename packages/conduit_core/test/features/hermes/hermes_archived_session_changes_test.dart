import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:drift/native.dart';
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

  /// While set, no list can be read.
  bool gone = false;

  List<Map<String, dynamic>> _list({required bool archived}) => gone
      ? throw StateError('gone')
      : [
          for (final row in rows.values)
            if ((row['archived'] == true) == archived) row,
        ];

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async => _list(archived: false);

  @override
  Future<List<Map<String, dynamic>>?> listArchivedSessions() async =>
      _list(archived: true);

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) async =>
      rows.remove(id);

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

  // A change Hermes confirmed goes into both lists, also where the reads
  // after it fail and the rows from before it are all there is to show.
  for (final (name, change, sessions, archived) in [
    ('deleting', (HermesSessionsController c, HermesSessionSummary open, _) => c.delete(open.id), <String>[], ['old*']),
    ('deleting an archived one', (HermesSessionsController c, _, HermesSessionSummary old) => c.delete(old.id), ['open'], <String>[]),
    ('archiving', (HermesSessionsController c, HermesSessionSummary open, _) => c.setArchived(open, true), <String>[], ['old*', 'open']),
    ('hiding an archived one', (HermesSessionsController c, _, HermesSessionSummary old) => c.setHidden(old, true), ['open'], <String>[]),
    ('unarchiving', (HermesSessionsController c, _, HermesSessionSummary old) => c.setArchived(old, false), ['old*', 'open'], <String>[]),
    ('marking an archived one read', (HermesSessionsController c, _, HermesSessionSummary old) => c.setUnread(old, false), ['open'], ['old']),
  ]) {
    test('$name shows in both lists though they cannot be read', () async {
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final server = _Server({
        'open': {'id': 'open', 'title': 'Tide tables'},
        'old': {
          'id': 'old',
          'title': 'Boat shed plans',
          'archived': true,
          'unread': true,
        },
      });
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(server),
          directLocalDatabaseProvider.overrideWithValue(database),
          deliveredNotificationsPortProvider.overrideWithValue(_Delivered()),
        ],
      );
      addTearDown(container.dispose);
      container
        ..listen(hermesSessionsProvider, (_, _) {})
        ..listen(hermesArchivedSessionsProvider, (_, _) {});
      final open = (await container.read(hermesSessionsProvider.future)).single;
      final old = (await container.read(
        hermesArchivedSessionsProvider.future,
      )).single;

      Future<void> readsFail() async {
        // A read mark alone does not read the active list again.
        container
          ..invalidate(hermesSessionsProvider)
          ..invalidate(hermesArchivedSessionsProvider);
        for (final list in [
          hermesSessionsProvider.future,
          hermesArchivedSessionsProvider.future,
        ]) {
          await check(container.read(list)).throws<StateError>();
        }
      }

      /// Their ids, a star behind the unread.
      List<String> kept({required bool archived}) => [
        for (final row in hermesSessionRowsOf(
          server,
          container.read(
            archived ? hermesArchivedSessionsProvider : hermesSessionsProvider,
          ),
          archived: archived,
        ))
          row.unread == true ? '${row.id}*' : row.id,
      ]..sort();

      server.gone = true;
      await change(container.read(hermesSessionsProvider.notifier), open, old);
      await readsFail();
      check(kept(archived: false)).deepEquals(sessions);
      check(kept(archived: true)).deepEquals(archived);

      // A second change, now that the reads have failed.
      if (sessions.contains('open')) {
        await container.read(hermesSessionsProvider.notifier).delete('open');
        await readsFail();
        check(kept(archived: false)).not((it) => it.contains('open'));
      }

      // Read again, the lists are the server's.
      server.gone = false;
      container
        ..invalidate(hermesSessionsProvider)
        ..invalidate(hermesArchivedSessionsProvider);
      await container.read(hermesSessionsProvider.future);
      await container.read(hermesArchivedSessionsProvider.future);
      check(kept(archived: true)).deepEquals(archived);
    });
  }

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

    final listing = delivered.listing = Completer<void>();
    final marking = c
        .read(hermesSessionsProvider.notifier)
        .setUnread(session, false);
    // Asked in the turn of the press: a switch right after it finds the
    // request made, not one to be made on the connection left behind.
    check(delivered.shown).containsKey('late');
    await marking;
    listing.complete();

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

  /// While set, what was listed is answered only once this completes.
  Completer<void>? listing;

  @override
  Future<List<({String id, String thread})>> delivered() async {
    final listed = [
      for (final MapEntry(key: id, value: thread) in shown.entries)
        (id: id, thread: thread),
    ];
    await listing?.future;
    return listed;
  }

  @override
  Future<void> cancel(List<String> ids) async =>
      shown.removeWhere((id, _) => ids.contains(id));
}
