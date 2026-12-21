@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/fake_hermes_gateway.dart';

/// A Desktop Gateway's sessions changed while the lists are read, or when
/// the list read after a change fails.
void main() {
  late FakeHermesGateway gateway;
  late HermesDesktopApiService current;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    current = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: gateway.baseUrl,
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.legacyToken,
        desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
      ),
    );
    addTearDown(current.close);
  });

  /// The gateway's list: [rows], each read or not.
  void listing(List<Map<String, Object?>> rows) {
    gateway.rest['GET /api/sessions'] = (uri, _) => (
      200,
      {
        'sessions': uri.queryParameters['archived'] == 'only'
            ? <Object?>[]
            : rows,
      },
    );
  }

  /// The PATCH bodies session [id] was sent.
  List<Map<String, dynamic>> patches(String id) => [
    for (final (method, uri, body) in gateway.restCalls)
      if (method == 'PATCH' && uri.path == '/api/sessions/$id')
        Map<String, dynamic>.from(body as Map),
  ];

  /// The gateway makes a change, then the list read after it fails: the
  /// change is answered as made, with the last list it changed, and only
  /// the list's own read says it failed. In both hosts' shapes: the
  /// daemon's own container, and the phone's, whose list watches the
  /// sessions.
  group('a change made when the list read after it fails', () {
    Iterable<String> ids(List<HermesSessionDto> listed) =>
        listed.map((s) => s.id);

    /// A service whose list read gives up at once (not after Riverpod's
    /// retries), its list read once; the phone's list watches it in
    /// [phone]'s shape.
    Future<(ProviderContainer, HermesService)> listedOnce({
      required bool phone,
    }) async {
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          hermesApiServiceProvider.overrideWith((ref) => current),
          // A delete drops what this device kept of the session.
          directLocalDatabaseProvider.overrideWithValue(database),
        ],
      );
      addTearDown(container.dispose);
      if (phone) {
        final watched = container.listen(hermesSessionsProvider, (_, _) {});
        addTearDown(watched.close);
      }
      final hermes = HermesService(container, events: EventBus());
      addTearDown(hermes.dispose);
      await hermes.sessions();
      return (container, hermes);
    }

    void listFails() =>
        gateway.rest['GET /api/sessions'] = (_, _) =>
            (503, {'detail': 'Gateway away'});

    /// What a window that takes [answer] as its whole list shows: the
    /// conversations' ids and the archived ones'.
    List<List<String>> halves(HermesSessions answer) {
      expect(answer.archivedFailed, isFalse);
      return [ids(answer.sessions).toList(), ids(answer.archived).toList()];
    }

    for (final phone in [false, true]) {
      test("rename, pin, archive, hide, read marks, delete and fork, in the "
          "${phone ? "phone's" : "daemon's"} shape", () async {
        gateway.rest['GET /api/sessions'] = (uri, _) => (
          200,
          {
            'sessions': uri.queryParameters['archived'] == 'only'
                ? [
                    {
                      'id': 'stored-6',
                      'title': 'Old regatta',
                      'archived': true,
                      'unread': false,
                    },
                  ]
                : [
                    for (final (id, title) in [
                      ('stored-1', 'Ferry times'),
                      ('stored-2', 'Tide tables'),
                      ('stored-3', 'Harbour notes'),
                      ('stored-4', 'Lighthouse hours'),
                    ])
                      {'id': id, 'title': title, 'unread': false},
                  ],
          },
        );
        gateway.rest['GET /api/sessions/stored-2/mutation-snapshot'] = (_, _) =>
            (200, {'exists': true, 'runtime_revision': 3});
        gateway.answers['session.branch'] = (_) => {
          'session_id': 'rt-stored-5',
          'stored_session_id': 'stored-5',
        };
        final (container, hermes) = await listedOnce(phone: phone);
        listFails();

        final renamed = await hermes.rename(
          const HermesRename(id: 'stored-1', title: 'Ferry timetable'),
        );
        expect(halves(renamed), [
          ['stored-1', 'stored-2', 'stored-3', 'stored-4'],
          ['stored-6'],
        ]);
        expect(renamed.sessions.first.title, 'Ferry timetable');

        final pinned = await hermes.update(
          const HermesSessionUpdate(id: 'stored-2', pinned: true),
        );
        expect(halves(pinned), [
          ['stored-2', 'stored-1', 'stored-3', 'stored-4'],
          ['stored-6'],
        ]);
        expect(pinned.sessions.first.pinned, isTrue);

        final marked = await hermes.update(
          const HermesSessionUpdate(id: 'stored-2', unread: true),
        );
        expect(patches('stored-2').last['unread'], isTrue);
        expect(marked.sessions.first.unread, isTrue);

        final archived = await hermes.update(
          const HermesSessionUpdate(id: 'stored-3', archived: true),
        );
        expect(halves(archived), [
          ['stored-2', 'stored-1', 'stored-4'],
          ['stored-3', 'stored-6'],
        ]);

        final hidden = await hermes.update(
          const HermesSessionUpdate(id: 'stored-4', hidden: true),
        );
        expect(halves(hidden), [
          ['stored-2', 'stored-1'],
          ['stored-3', 'stored-6'],
        ]);

        final deleted = await hermes.delete('stored-1');
        expect(halves(deleted), [
          ['stored-2'],
          ['stored-3', 'stored-6'],
        ]);
        expect(deleted.sessions.single.unread, isTrue);

        final forked = await hermes.fork('stored-2');
        expect(forked.id, 'stored-5');

        // Each change was asked once, and the list's own read still
        // says it failed.
        expect(
          gateway.restCalls.where(
            (call) => call.$1 == 'DELETE' && call.$2.path.endsWith('-1'),
          ),
          hasLength(1),
        );
        expect(
          gateway.calls.where((call) => call.$1 == 'session.title'),
          hasLength(1),
        );
        await expectLater(hermes.sessions(), throwsA(anything));
        if (phone) {
          expect(container.read(hermesSessionsProvider).hasError, isTrue);
        }
      });
    }

    test('Mark All as Read', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
        {'id': 'stored-2', 'title': 'Tide tables', 'unread': false},
      ]);
      gateway.rest['GET /api/sessions/stored-1/mutation-snapshot'] = (_, _) =>
          (200, {'exists': true, 'runtime_revision': 3});
      final (_, hermes) = await listedOnce(phone: false);
      // The read Mark All as Read starts from answers; the one after fails.
      var reads = 0;
      gateway.rest['GET /api/sessions'] = (uri, _) {
        if (uri.queryParameters['archived'] == 'only') {
          return (200, {'sessions': <Object?>[]});
        }
        return reads++ == 0
            ? (
                200,
                {
                  'sessions': [
                    {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
                    {'id': 'stored-2', 'title': 'Tide tables', 'unread': false},
                  ],
                },
              )
            : (503, {'detail': 'Gateway away'});
      };

      final marked = await hermes.markAllRead();

      expect(patches('stored-1').single['unread'], isFalse);
      expect(marked.notMarked, 0);
      expect(
        {for (final s in marked.sessions.sessions) s.id: s.unread},
        {'stored-1': false, 'stored-2': false},
      );
    });

    /// A session shown again is listed: one Hidden Chats had before the
    /// last list read comes after the rows read, as that read never placed
    /// it; one the last read listed keeps its place there.
    test('a session hidden before the last list read is listed once shown '
        'again', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
        {'id': 'stored-2', 'title': 'Tide tables'},
        {'id': 'stored-7', 'title': 'Buoy colours'},
      ]);
      final (_, hermes) = await listedOnce(phone: false);
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
        {'id': 'stored-2', 'title': 'Tide tables'},
      ]);
      await hermes.update(
        const HermesSessionUpdate(id: 'stored-7', hidden: true),
      );
      gateway.rest['GET /api/sessions/stored-7'] = (_, _) =>
          (200, {'id': 'stored-7', 'title': 'Buoy colours', 'hidden': true});
      expect(ids((await hermes.hidden()).sessions), ['stored-7']);
      listFails();

      final shown = await hermes.update(
        const HermesSessionUpdate(id: 'stored-7', hidden: false),
      );

      expect(halves(shown), [
        ['stored-1', 'stored-2', 'stored-7'],
        <String>[],
      ]);
    });

    test('a listed session hidden then shown again keeps its place', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
        {'id': 'stored-2', 'title': 'Tide tables'},
        {'id': 'stored-3', 'title': 'Harbour notes'},
      ]);
      final (_, hermes) = await listedOnce(phone: false);
      listFails();

      final hidden = await hermes.update(
        const HermesSessionUpdate(id: 'stored-2', hidden: true),
      );
      expect(halves(hidden), [
        ['stored-1', 'stored-3'],
        <String>[],
      ]);
      final shown = await hermes.update(
        const HermesSessionUpdate(id: 'stored-2', hidden: false),
      );

      expect(halves(shown), [
        ['stored-1', 'stored-2', 'stored-3'],
        <String>[],
      ]);
    });

    /// Ordering: a pin is out when a rename of the same session lands; the
    /// pin's answer keeps the new title.
    test('a pin that lands after a rename keeps the new title', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
      ]);
      final (_, hermes) = await listedOnce(phone: false);
      listFails();
      final hold = gateway.holds['PATCH /api/sessions/stored-1'] = (
        matches: (_) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      addTearDown(() {
        if (!hold.release.isCompleted) hold.release.complete();
      });

      final pinning = hermes.update(
        const HermesSessionUpdate(id: 'stored-1', pinned: true),
      );
      await hold.arrived.future;
      await hermes.rename(
        const HermesRename(id: 'stored-1', title: 'Ferry timetable'),
      );
      hold.release.complete();
      final pinned = await pinning;

      expect(pinned.sessions.single.title, 'Ferry timetable');
      expect(pinned.sessions.single.pinned, isTrue);
    });

    /// A list read held from before a change: it reads [rows] when
    /// released, and every other list read fails.
    ({Future<void> arrived, void Function() release}) heldListRead(
      List<Map<String, Object?>> rows,
    ) {
      var answering = false;
      gateway.rest['GET /api/sessions'] = (uri, _) {
        if (uri.queryParameters['archived'] == 'only') {
          return (200, {'sessions': <Object?>[]});
        }
        if (!answering) return (503, {'detail': 'Gateway away'});
        answering = false;
        return (200, {'sessions': rows});
      };
      final hold = gateway.holds['GET /api/sessions'] = (
        matches: (_) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      addTearDown(() {
        if (!hold.release.isCompleted) hold.release.complete();
      });
      return (
        arrived: hold.arrived.future,
        release: () {
          answering = true;
          hold.release.complete();
        },
      );
    }

    /// Ordering: Mark All as Read's list read is out when a rename lands.
    /// The older row it read never puts the old title back, in its own
    /// answer or in the lists a later change answers with.
    test('a list read begun before a rename keeps the new title', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
      ]);
      final (_, hermes) = await listedOnce(phone: false);
      final (:arrived, :release) = heldListRead([
        {'id': 'stored-1', 'title': 'Ferry times'},
      ]);
      final marking = hermes.markAllRead();
      await arrived;

      await hermes.rename(
        const HermesRename(id: 'stored-1', title: 'Ferry timetable'),
      );
      release();
      final marked = await marking;
      final pinned = await hermes.update(
        const HermesSessionUpdate(id: 'stored-1', pinned: true),
      );

      expect(marked.sessions.sessions.single.title, 'Ferry timetable');
      expect(pinned.sessions.single.title, 'Ferry timetable');
    });

    /// Ordering: a rename refused here (no title) while Mark All as Read's
    /// list read is out changed nothing, so the newer title that read
    /// brings from the gateway stands.
    test('a rename refused while a list read is out keeps nothing older than '
        'that read', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
      ]);
      final (_, hermes) = await listedOnce(phone: false);
      final (:arrived, :release) = heldListRead([
        {'id': 'stored-1', 'title': 'Ferry timetable'},
      ]);
      final marking = hermes.markAllRead();
      await arrived;

      await expectLater(
        hermes.rename(const HermesRename(id: 'stored-1', title: '  ')),
        throwsA(isA<RpcError>()),
      );
      release();
      final marked = await marking;

      expect(marked.sessions.sessions.single.title, 'Ferry timetable');
    });

    /// Ordering: Mark All as Read's list read is out when a hidden session
    /// is shown again. Its page, read while the session was hidden, does not
    /// drop it from the lists a later change answers with.
    test('a list read that began before a session was shown again keeps it '
        'listed', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
        {'id': 'stored-7', 'title': 'Buoy colours'},
      ]);
      final (_, hermes) = await listedOnce(phone: false);
      listFails();
      await hermes.update(
        const HermesSessionUpdate(id: 'stored-7', hidden: true),
      );
      final (:arrived, :release) = heldListRead([
        {'id': 'stored-1', 'title': 'Ferry times'},
      ]);
      final marking = hermes.markAllRead();
      await arrived;

      await hermes.update(
        const HermesSessionUpdate(id: 'stored-7', hidden: false),
      );
      release();
      await marking;
      final pinned = await hermes.update(
        const HermesSessionUpdate(id: 'stored-1', pinned: true),
      );

      expect(ids(pinned.sessions), ['stored-1', 'stored-7']);
    });

    /// Ordering: a list read has its conversations, read while a session
    /// was hidden (or while its hide was landing, the hide's own read still
    /// out), when the session is shown again and the show's own read lists
    /// it. The older read, answering last,
    /// still lists it in the gateway's order, newest first, and so do the
    /// lists a later change answers with when its read fails.
    for (final hideLanding in [false, true]) {
      test('a list read begun while a session was hidden'
          '${hideLanding ? ' (its hide still landing)' : ''} keeps it listed, '
          "in its place, once it is shown again and the show's own read is "
          'done', () async {
        const ferry = {
          'id': 'stored-1',
          'title': 'Ferry times',
          'last_active': 1796450000,
        };
        const buoy = {
          'id': 'stored-7',
          'title': 'Buoy colours',
          'last_active': 1796460000,
        };
        listing([buoy, ferry]);
        final (_, hermes) = await listedOnce(phone: false);
        var older = true;
        gateway.rest['GET /api/sessions'] = (uri, _) => (
          200,
          {
            'sessions': [
              if (uri.queryParameters['archived'] != 'only') ...[
                if (!older) buoy,
                ferry,
              ],
            ],
          },
        );

        /// [key]'s next request, held until released.
        ({
          bool Function(Object? body) matches,
          Completer<void> arrived,
          Completer<void> release,
        })
        held(String key) {
          final hold = gateway.holds[key] = (
            matches: (_) => true,
            arrived: Completer<void>(),
            release: Completer<void>(),
          );
          addTearDown(() {
            if (!hold.release.isCompleted) hold.release.complete();
          });
          return hold;
        }

        final hideHeld = hideLanding
            ? held('PATCH /api/sessions/stored-7')
            : null;
        final hiding = hermes.update(
          const HermesSessionUpdate(id: 'stored-7', hidden: true),
        );
        if (hideHeld == null) {
          await hiding;
        } else {
          await hideHeld.arrived.future;
        }
        final hold = held('GET /api/sessions?archived=only');
        final reading = hermes.sessions();
        await hold.arrived.future;
        // A hide still landing: once it lands, its own read asks the
        // archived page again for both reads, and that is out when the
        // session is shown again.
        final again = hideHeld == null
            ? null
            : held('GET /api/sessions?archived=only');
        hideHeld?.release.complete();
        await again?.arrived.future;
        older = false;

        final shown = await hermes.update(
          const HermesSessionUpdate(id: 'stored-7', hidden: false),
        );
        await hiding;
        hold.release.complete();
        again?.release.complete();
        final listed = await reading;
        listFails();
        final renamed = await hermes.rename(
          const HermesRename(id: 'stored-1', title: 'Ferry timetable'),
        );

        expect(ids(shown.sessions), ['stored-7', 'stored-1']);
        expect(ids(listed.sessions), ['stored-7', 'stored-1']);
        expect(ids(renamed.sessions), ['stored-7', 'stored-1']);
      });
    }

    /// Ordering: as above, but the show's own read fails, so the older read
    /// is the last to answer. The lists a later change falls back on keep
    /// the order it answered with, newest first.
    test('a session the last read to answer brought back keeps its place in '
        'the lists a later change falls back on', () async {
      const ferry = {
        'id': 'stored-1',
        'title': 'Ferry times',
        'last_active': 1796450000,
      };
      const buoy = {
        'id': 'stored-7',
        'title': 'Buoy colours',
        'last_active': 1796460000,
      };
      listing([buoy, ferry]);
      final (_, hermes) = await listedOnce(phone: false);
      listing([ferry]);
      await hermes.update(
        const HermesSessionUpdate(id: 'stored-7', hidden: true),
      );
      final hold = gateway.holds['GET /api/sessions?archived=only'] = (
        matches: (_) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      addTearDown(() {
        if (!hold.release.isCompleted) hold.release.complete();
      });
      final reading = hermes.sessions();
      await hold.arrived.future;
      listFails();

      await hermes.update(
        const HermesSessionUpdate(id: 'stored-7', hidden: false),
      );
      hold.release.complete();
      final listed = await reading;
      final renamed = await hermes.rename(
        const HermesRename(id: 'stored-1', title: 'Ferry timetable'),
      );

      expect(ids(listed.sessions), ['stored-7', 'stored-1']);
      expect(ids(renamed.sessions), ['stored-7', 'stored-1']);
    });

    /// Ordering: a pin is out when the same session is deleted. The pin's
    /// late answer, and the page read before the delete, never list the
    /// deleted session again.
    test('a change that answers after a delete of the same session does not '
        'put it back', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
        {'id': 'stored-2', 'title': 'Tide tables'},
      ]);
      final (_, hermes) = await listedOnce(phone: false);
      // A list read out from before the delete, which reads both sessions.
      final (:arrived, :release) = heldListRead([
        {'id': 'stored-1', 'title': 'Ferry times'},
        {'id': 'stored-2', 'title': 'Tide tables'},
      ]);
      final marking = hermes.markAllRead();
      await arrived;
      final hold = gateway.holds['PATCH /api/sessions/stored-1'] = (
        matches: (_) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      addTearDown(() {
        if (!hold.release.isCompleted) hold.release.complete();
      });
      final pinning = hermes.update(
        const HermesSessionUpdate(id: 'stored-1', pinned: true),
      );
      await hold.arrived.future;

      final deleted = await hermes.delete('stored-1');
      expect(ids(deleted.sessions), ['stored-2']);
      hold.release.complete();
      final pinned = await pinning;
      release();
      final marked = await marking;
      final after = await hermes.update(
        const HermesSessionUpdate(id: 'stored-2', pinned: true),
      );

      expect(ids(pinned.sessions), ['stored-2']);
      expect(ids(marked.sessions.sessions), ['stored-2']);
      expect(ids(after.sessions), ['stored-2']);
    });

    /// A change's own list read after it lands is newer than the change:
    /// what another client changed meanwhile (here, news that leaves the
    /// session unread) shows with the change.
    test("a change's own list read keeps what the gateway says of the "
        'session now', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
      ]);
      final (_, hermes) = await listedOnce(phone: false);
      listing([
        {
          'id': 'stored-1',
          'title': 'Ferry times',
          'unread': true,
          'pinned': true,
        },
      ]);

      final pinned = await hermes.update(
        const HermesSessionUpdate(id: 'stored-1', pinned: true),
      );

      expect(pinned.sessions.single.pinned, isTrue);
      expect(pinned.sessions.single.unread, isTrue);
    });

    /// Ordering: a list read reads the conversations, then the archived;
    /// an archive lands between the two, so both pages hold the session.
    /// It is listed once, archived. (An unarchive between them leaves it on
    /// neither page: the next test.)
    test(
      'a session archived between the two page reads is listed once',
      () async {
        var archivedOnServer = false;
        gateway.rest['GET /api/sessions'] = (uri, _) {
          final inArchived = uri.queryParameters['archived'] == 'only';
          return (
            200,
            {
              'sessions': [
                if (inArchived == archivedOnServer)
                  {
                    'id': 'stored-1',
                    'title': 'Ferry times',
                    'archived': archivedOnServer,
                  },
                if (!inArchived) {'id': 'stored-2', 'title': 'Tide tables'},
              ],
            },
          );
        };
        gateway.rest['PATCH /api/sessions/stored-1'] = (_, _) {
          archivedOnServer = true;
          return (200, <String, Object?>{});
        };
        final (_, hermes) = await listedOnce(phone: false);
        final hold = gateway.holds['GET /api/sessions?archived=only'] = (
          matches: (_) => true,
          arrived: Completer<void>(),
          release: Completer<void>(),
        );
        addTearDown(() {
          if (!hold.release.isCompleted) hold.release.complete();
        });
        final reading = hermes.sessions();
        await hold.arrived.future;

        final archived = await hermes.update(
          const HermesSessionUpdate(id: 'stored-1', archived: true),
        );
        hold.release.complete();
        final listed = await reading;

        expect(ids(archived.sessions), ['stored-2']);
        expect(ids(archived.archived), ['stored-1']);
        expect(ids(listed.sessions), ['stored-2']);
        expect(ids(listed.archived), ['stored-1']);
      },
    );

    /// Ordering: an unarchive lands between the two page reads, so neither
    /// holds the session: the conversations were read while it was still
    /// archived, the archived after it no longer was. It is listed, as the
    /// unarchive left it.
    test('a session unarchived between the two page reads is listed', () async {
      var archivedOnServer = true;
      gateway.rest['GET /api/sessions'] = (uri, _) {
        final inArchived = uri.queryParameters['archived'] == 'only';
        return (
          200,
          {
            'sessions': [
              if (inArchived == archivedOnServer)
                {
                  'id': 'stored-1',
                  'title': 'Ferry times',
                  'archived': archivedOnServer,
                },
              if (!inArchived) {'id': 'stored-2', 'title': 'Tide tables'},
            ],
          },
        );
      };
      gateway.rest['PATCH /api/sessions/stored-1'] = (_, _) {
        archivedOnServer = false;
        return (200, <String, Object?>{});
      };
      final (_, hermes) = await listedOnce(phone: false);
      final hold = gateway.holds['GET /api/sessions?archived=only'] = (
        matches: (_) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      addTearDown(() {
        if (!hold.release.isCompleted) hold.release.complete();
      });
      final reading = hermes.sessions();
      await hold.arrived.future;

      final unarchived = await hermes.update(
        const HermesSessionUpdate(id: 'stored-1', archived: false),
      );
      hold.release.complete();
      final listed = await reading;

      expect(ids(unarchived.sessions), ['stored-1', 'stored-2']);
      expect(ids(listed.sessions), unorderedEquals(['stored-1', 'stored-2']));
      expect(ids(listed.archived), isEmpty);
    });

    test('with no list read yet, there is no list to answer with: the '
        "read's failure stands", () async {
      listFails();
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [hermesApiServiceProvider.overrideWith((ref) => current)],
      );
      addTearDown(container.dispose);
      final hermes = HermesService(container, events: EventBus());
      addTearDown(hermes.dispose);

      await expectLater(
        hermes.rename(
          const HermesRename(id: 'stored-1', title: 'Ferry timetable'),
        ),
        throwsA(anything),
      );
      expect(
        gateway.calls.where((call) => call.$1 == 'session.title'),
        hasLength(1),
      );
    });

    test('a change the gateway refuses still fails', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
      ]);
      final (_, hermes) = await listedOnce(phone: false);
      gateway.rest['PATCH /api/sessions/stored-1'] = (_, _) =>
          (409, {'detail': 'revision_conflict'});
      gateway.rest['DELETE /api/sessions/stored-1'] = (_, _) =>
          (500, {'detail': 'storage away'});
      listFails();

      await expectLater(
        hermes.update(const HermesSessionUpdate(id: 'stored-1', pinned: true)),
        throwsA(isA<RpcError>()),
      );
      await expectLater(hermes.delete('stored-1'), throwsA(isA<RpcError>()));
    });
  });
}
