import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_open.dart';
import 'package:conduit_core/features/hermes/services/hermes_set_aside_session_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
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

  /// While set, no list can be read, or not this one.
  bool gone = false;
  bool activeGone = false;
  bool archivedGone = false;

  /// While set, a list read is answered only after it, as it was before.
  Future<void>? held;

  List<Map<String, dynamic>> _list({required bool archived}) =>
      gone || (archived ? archivedGone : activeGone)
      ? throw StateError('gone')
      : [
          for (final row in rows.values)
            if ((row['archived'] == true) == archived) row,
        ];

  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) => _answer(archived: false);

  @override
  Future<List<Map<String, dynamic>>?> listArchivedSessions() =>
      _answer(archived: true);

  Future<List<Map<String, dynamic>>> _answer({required bool archived}) async {
    final rows = _list(archived: archived);
    await held;
    return rows;
  }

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

  test('a deleted chat takes along the words left in its message box, and no '
      "other chat's", () async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final server = _Server({
      for (final id in ['open', 'other', 'third'])
        id: {'id': id, 'title': id},
    });
    late final String principal;
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(server),
        directLocalDatabaseProvider.overrideWithValue(database),
        appDatabaseProvider.overrideWithValue(null),
        currentUserProvider2.overrideWithValue(null),
        deliveredNotificationsPortProvider.overrideWithValue(_Delivered()),
        hermesActiveConnectionIdProvider.overrideWithValue('conn-1'),
        hermesConnectionsProvider.overrideWith(
          (_) => [
            HermesConnectionProfile(
              id: 'conn-1',
              name: 'Shed',
              documentTrustPrincipalId: principal,
              baseUrl: server.config.baseUrl,
            ),
          ],
        ),
      ],
    );
    addTearDown(container.dispose);
    principal = container
        .read(hermesConfigProvider.notifier)
        .documentTrustPrincipalId();
    container.listen(hermesSessionsProvider, (_, _) {});
    await container.read(hermesSessionsProvider.future);
    Future<String?> words(String id, [String? save]) async {
      final draft = resolveComposerDraftContext(
        container.read,
        active: markNativeHermesConversation(
          Conversation(
            id: 'local:hermes_$id',
            title: id,
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
          ),
        ),
        selected: null,
        pendingFolderId: null,
        temporaryEnabled: false,
      );
      if (save != null) await draft.store!.save(draft.scope, draft.chatId, save);
      return draft.store!.read(draft.scope, draft.chatId);
    }

    final identity = hermesSessionConnectionIdentity(
      server,
      principal,
    ).connectionIdentity;
    await words('open', 'Half a thought');
    await words('other', 'Another one');
    // Something else writes to it at once, and it is opened again while the rest
    // of the delete still runs.
    await words('third', 'A third');
    await HermesSetAsideSessionStore.remember(
      HermesSetAsideSession(
        scope: hermesSetAsideScope(server.config),
        sessionId: 'third',
        title: 'Third',
        kind: HermesSetAsideKind.values.first,
      ),
    );
    PreferencesStore.debugOverride(
      PreferencesStore.instance,
      writeInterceptor: (_, _, _) async {
        final deletes = hermesSessionDeletes(container, identity, 'third');
        if (deletes > 0) {
          hermesSessionOpened(container, identity, 'third', deletes: deletes);
        }
        return null;
      },
    );
    await container.read(hermesSessionsProvider.notifier).delete('third');
    check(await words('third', 'Written anew')).equals('Written anew');

    check(await container.read(hermesSessionsProvider.notifier).delete('open'))
        .isTrue();
    check(await words('open')).isNull();
    check(await words('other')).equals('Another one');

    // A save that was still on its way, or an edit since, leaves nothing.
    await check(words('open', 'Written late')).throws<StateError>();
    check(await words('open')).isNull();
    check(await words('other', 'Goes on')).equals('Goes on');

    // The server has a chat again that something else still wrote to: a read
    // begun before the delete doesn't say so, one begun after does.
    check(hermesSessionOpened(container, identity, 'open', deletes: 0))
        .isFalse();
    await check(words('open', 'Written late')).throws<StateError>();
    final deletes = hermesSessionDeletes(container, identity, 'open');
    check(hermesSessionOpened(container, identity, 'open', deletes: deletes))
        .isTrue();
    check(await words('open', 'Written anew')).equals('Written anew');
  });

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

  group('while the archived list cannot be read,', () {
    late _Server server;
    late ProviderContainer lists;
    late HermesSessionsController chats;
    late HermesSessionSummary open;

    List<HermesSessionSummary> shown({required bool archived}) =>
        hermesSessionRowsOf(
          server,
          lists.read(
            archived ? hermesArchivedSessionsProvider : hermesSessionsProvider,
          ),
          archived: archived,
        );

    Future<void> readAgain() async {
      lists
        ..invalidate(hermesSessionsProvider)
        ..invalidate(hermesArchivedSessionsProvider);
      for (final list in [
        hermesSessionsProvider.future,
        hermesArchivedSessionsProvider.future,
      ]) {
        await lists.read(list).then<void>((_) {}, onError: (_) {});
      }
    }

    /// Both lists read, the archived one only when [archivedRead].
    Future<void> start({bool archivedRead = true}) async {
      server = _Server({
        'open': {'id': 'open', 'title': 'Tide tables', 'unread': true},
      })..archivedGone = !archivedRead;
      lists = container(server)
        ..listen(hermesSessionsProvider, (_, _) {})
        ..listen(hermesArchivedSessionsProvider, (_, _) {});
      await readAgain();
      open = shown(archived: false).single;
      server.archivedGone = true;
      chats = lists.read(hermesSessionsProvider.notifier);
    }

    test('a chat archived, marked read and renamed is one row, with all of '
        'it', () async {
      await start();
      await chats.setArchived(open, true);
      await readAgain();
      // Asked with the row from before it was archived.
      await chats.setUnread(open, false);
      await chats.rename('open', 'Harbour tides');
      await readAgain();
      check(shown(archived: false)).isEmpty();
      check(shown(archived: true)).single
        ..has((s) => s.unread, 'unread').equals(false)
        ..has((s) => s.title, 'title').equals('Harbour tides');
    });

    test('what was confirmed ends with the next read of that list', () async {
      await start();
      await chats.setArchived(open, true);
      server
        ..archivedGone = false
        ..rows['open'] = {'id': 'open', 'title': 'Tide tables'};
      await readAgain();
      server.gone = true;
      await readAgain();
      check(shown(archived: false)).single.has((s) => s.id, 'id').equals('open');
      check(shown(archived: true)).isEmpty();
    });

    test('a list never read has no rows of its own, but the open chat knows '
        'what was confirmed of it', () async {
      await start(archivedRead: false);
      await chats.setArchived(open, true);
      await readAgain();
      await chats.setUnread(open, false);
      await chats.rename('open', 'Harbour tides');
      check(shown(archived: false)).isEmpty();
      check(shown(archived: true)).isEmpty();
      HermesSessionSummary? ofOpen() => hermesOpenSession(
        'open',
        server,
        sessions: lists.read(hermesSessionsProvider),
        archived: lists.read(hermesArchivedSessionsProvider),
      );
      check(ofOpen()).isNotNull()
        ..has((s) => s.archived, 'archived').isTrue()
        ..has((s) => s.unread, 'unread').equals(false)
        ..has((s) => s.title, 'title').equals('Harbour tides');

      // Both lists read: they say it, also that it is gone.
      server
        ..archivedGone = false
        ..rows.remove('open');
      await readAgain();
      check(ofOpen()).isNull();
      server.gone = true;
      await readAgain();
      check(ofOpen()).isNull();
    });

    for (final archived in [false, true]) {
      test('a read of the ${archived ? 'archived' : 'other'} list that a newer '
          'one replaced says nothing of what became of a chat', () async {
        // Moved to a list that was never read.
        server = _Server({
          'open': {'id': 'open', 'title': 'Tide tables', 'archived': !archived},
        });
        void gone(bool gone) => archived
            ? server.archivedGone = gone
            : server.activeGone = gone;
        gone(true);
        lists = container(server)
          ..listen(hermesSessionsProvider, (_, _) {})
          ..listen(hermesArchivedSessionsProvider, (_, _) {});
        await readAgain();
        await lists
            .read(hermesSessionsProvider.notifier)
            .setArchived(shown(archived: !archived).single, archived);
        await readAgain();

        // A read of it that ends well, but after the one that replaced it
        // has failed.
        final end = Completer<void>();
        gone(false);
        server.held = end.future;
        void readIt() => archived
            ? (lists..invalidate(hermesArchivedSessionsProvider))
                  .read(hermesArchivedSessionsProvider)
            : (lists..invalidate(hermesSessionsProvider))
                  .read(hermesSessionsProvider);
        readIt();
        gone(true);
        server.held = null;
        readIt();
        await pumpEventQueue();
        end.complete();
        await pumpEventQueue();

        // The other list, where it no longer is, is read.
        await readAgain();
        check(
          hermesOpenSession(
            'open',
            server,
            sessions: lists.read(hermesSessionsProvider),
            archived: lists.read(hermesArchivedSessionsProvider),
          ),
        ).isNotNull().has((s) => s.archived, 'archived').equals(archived);
      });
    }

    // Another client renamed it in the list it leaves, read since; the list
    // it goes to could not be, and holds an older row or change.
    for (final (name, archiving, byUs) in [
      ('archived', true, false),
      ('unarchived', false, true),
      ('unarchived, archived elsewhere,', false, false),
    ]) {
      test('a chat $name moves as the list it leaves has it', () async {
        await start();
        server.archivedGone = false;
        await chats.setArchived(open, archiving);
        await readAgain();
        if (byUs) await chats.setArchived(open, true);
        server
          ..archivedGone = archiving
          ..activeGone = !archiving
          ..rows['open'] = {
            'id': 'open',
            'title': 'Harbour tides',
            'archived': !archiving,
          };
        await readAgain();
        await chats.setArchived(
          shown(archived: !archiving).single,
          archiving,
        );
        server.gone = true;
        await readAgain();
        check(shown(archived: !archiving)).isEmpty();
        check(shown(archived: archiving)).single
            .has((s) => s.title, 'title')
            .equals('Harbour tides');
      });
    }
  });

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

final class _Delivered extends NoDeliveredNotifications {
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
