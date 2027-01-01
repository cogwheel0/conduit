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
      EventBus? events,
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
      final hermes = HermesService(container, events: events ?? EventBus());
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

        // Moved to the archive, it goes where its time puts it there; with
        // none (these rows carry none), last.
        final archived = await hermes.update(
          const HermesSessionUpdate(id: 'stored-3', archived: true),
        );
        expect(halves(archived), [
          ['stored-2', 'stored-1', 'stored-4'],
          ['stored-6', 'stored-3'],
        ]);

        final hidden = await hermes.update(
          const HermesSessionUpdate(id: 'stored-4', hidden: true),
        );
        expect(halves(hidden), [
          ['stored-2', 'stored-1'],
          ['stored-6', 'stored-3'],
        ]);

        final deleted = await hermes.delete('stored-1');
        expect(halves(deleted), [
          ['stored-2'],
          ['stored-6', 'stored-3'],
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

    test('while Hermes is asked, the windows read the last list with the '
        'change, and once it refuses, the list it has', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
        {'id': 'stored-2', 'title': 'Tide tables'},
      ]);
      final told = <Object?>[];
      final events = EventBus()
        ..attach('window', (envelope) => told.add(envelope.event));
      final (_, hermes) = await listedOnce(phone: false, events: events);
      gateway.rest['PATCH /api/sessions/stored-1'] = (_, _) =>
          (409, {'detail': 'synthetic refusal'});
      final hold = gateway.holds['PATCH /api/sessions/stored-1'] = (
        matches: (_) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      addTearDown(() {
        if (!hold.release.isCompleted) hold.release.complete();
      });
      told.clear();

      final archiving = expectLater(
        hermes.update(const HermesSessionUpdate(id: 'stored-1', archived: true)),
        throwsA(anything),
      );
      await hold.arrived.future;
      expect(told, contains(ConduitEvents.hermesChanged));
      int reads() => gateway.restCalls
          .where((call) => call.$1 == 'GET' && call.$2.path == '/api/sessions')
          .length;
      final before = reads();
      expect(halves(await hermes.sessions()), [
        ['stored-2'],
        ['stored-1'],
      ]);
      expect(reads(), before);

      told.clear();
      hold.release.complete();
      await archiving;
      await pumpEventQueue();
      expect(told, contains(ConduitEvents.hermesChanged));
      expect(halves(await hermes.sessions()), [
        ['stored-1', 'stored-2'],
        <String>[],
      ]);
      expect(reads(), greaterThan(before));
    });

    test('a mark of unread is in the windows\' list while Hermes is asked, and '
        'no longer once it refuses', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
      ]);
      final (_, hermes) = await listedOnce(phone: false);
      gateway.rest['PATCH /api/sessions/stored-1'] = (_, _) =>
          (409, {'detail': 'synthetic refusal'});
      final hold = gateway.holds['PATCH /api/sessions/stored-1'] = (
        matches: (_) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      addTearDown(() {
        if (!hold.release.isCompleted) hold.release.complete();
      });
      final marking = expectLater(
        hermes.update(const HermesSessionUpdate(id: 'stored-1', unread: true)),
        throwsA(anything),
      );
      await hold.arrived.future;
      expect((await hermes.sessions()).sessions.single.unread, isTrue);
      hold.release.complete();
      await marking;
      expect((await hermes.sessions()).sessions.single.unread, isFalse);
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

        // While Hermes is asked for the hide, no list is read: one begun
        // before that.
        final early = hideLanding
            ? held('GET /api/sessions?archived=only')
            : null;
        final earlyRead = early == null ? null : hermes.sessions();
        await early?.arrived.future;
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
        final hold = early ?? held('GET /api/sessions?archived=only');
        final reading = earlyRead ?? hermes.sessions();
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

    /// Ordering, as a table: a list read is out while chats are hidden,
    /// shown again or moved between the lists, and reads after it fail, so
    /// it is the last to answer. Its answer, and the lists each later change
    /// falls back on, hold every chat in its list as the gateway has it now,
    /// most recently active first.
    group('the last read to answer and the fallback after it', () {
      // Seconds; the chats shown again are `stored-7` (11:00) and
      // `stored-8` (11:30).
      const times = {
        'stored-1': 1796443200, // 09:00
        'stored-2': 1796446800, // 10:00
        'stored-7': 1796450400, // 11:00
        'stored-8': 1796452200, // 11:30
        'stored-3': 1796454000, // 12:00
        'stored-4': 1796457600, // 13:00
      };
      HermesSessionUpdate hide(String id) =>
          HermesSessionUpdate(id: id, hidden: true);
      HermesSessionUpdate show(String id) =>
          HermesSessionUpdate(id: id, hidden: false);
      HermesSessionUpdate move(String id, bool archived) =>
          HermesSessionUpdate(id: id, archived: archived);
      // Each: what is done before the read, while it is out, and after it
      // answers; [inArchive] starts the shown chats in the archive.
      final sequences =
          <
            (
              String,
              List<HermesSessionUpdate> Function(bool inArchive),
              List<HermesSessionUpdate> Function(bool inArchive),
              List<HermesSessionUpdate> Function(bool inArchive),
            )
          >[
            (
              'shown again',
              (_) => [hide('stored-7')],
              (_) => [show('stored-7')],
              (_) => [],
            ),
            (
              'shown again, then moved to the other list',
              (_) => [hide('stored-7')],
              (_) => [show('stored-7')],
              (inArchive) => [move('stored-7', !inArchive)],
            ),
            (
              'moved to the other list while hidden, then shown again',
              (_) => [hide('stored-7')],
              (inArchive) => [move('stored-7', !inArchive), show('stored-7')],
              (_) => [],
            ),
            (
              'two shown again, the newer first',
              (_) => [hide('stored-7'), hide('stored-8')],
              (_) => [show('stored-8'), show('stored-7')],
              (_) => [],
            ),
          ];
      for (final (name, before, during, after) in sequences) {
        for (final inArchive in [false, true]) {
          test('$name${inArchive ? ', from the archive' : ''}', () async {
            // The gateway's state: each chat's flags.
            final archived = {
              'stored-1': false,
              'stored-3': false,
              'stored-2': true,
              'stored-4': true,
              'stored-7': inArchive,
              'stored-8': inArchive,
            };
            final hidden = <String>{};
            var conversationsFail = false;
            Map<String, Object?> row(String id) => {
              'id': id,
              'title': 'Chat $id',
              'last_active': times[id],
              if (archived[id]!) 'archived': true,
            };
            gateway.rest['GET /api/sessions'] = (uri, _) {
              final inArchived = uri.queryParameters['archived'] == 'only';
              if (!inArchived && conversationsFail) {
                return (503, {'detail': 'Gateway away'});
              }
              final ids = [
                for (final id in times.keys)
                  if (archived[id] == inArchived && !hidden.contains(id)) id,
              ]..sort((a, b) => times[b]!.compareTo(times[a]!));
              return (
                200,
                {
                  'sessions': [for (final id in ids) row(id)],
                },
              );
            };
            for (final id in times.keys) {
              gateway.rest['PATCH /api/sessions/$id'] = (_, body) {
                final sent = body as Map;
                if (sent['hidden'] case final bool h) {
                  h ? hidden.add(id) : hidden.remove(id);
                }
                if (sent['archived'] case final bool a) archived[id] = a;
                return (200, <String, Object?>{});
              };
              gateway.rest['GET /api/sessions/$id'] = (_, _) =>
                  (200, {...row(id), if (hidden.contains(id)) 'hidden': true});
            }
            // Each list as the gateway has it now, newest first.
            List<List<String>> now() => [
              for (final inArchived in [false, true])
                [
                  for (final id in times.keys)
                    if (archived[id] == inArchived && !hidden.contains(id)) id,
                ]..sort((a, b) => times[b]!.compareTo(times[a]!)),
            ];
            List<List<String>> shown(HermesSessions answer) => [
              ids(answer.sessions).toList(),
              ids(answer.archived).toList(),
            ];

            final (_, hermes) = await listedOnce(phone: false);
            for (final change in before(inArchive)) {
              await hermes.update(change);
            }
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
            conversationsFail = true;
            // The first change's own read takes the held one along: it
            // answers with the lists as that change left them, and as the next
            // one asks for.
            List<List<String>>? read;
            for (final change in during(inArchive)) {
              final answer = await hermes.update(change);
              read = now();
              expect(shown(answer), now());
            }
            hold.release.complete();
            expect(shown(await reading), read, reason: 'the read');
            for (final change in after(inArchive)) {
              expect(shown(await hermes.update(change)), now());
            }
            final renamed = await hermes.rename(
              const HermesRename(id: 'stored-1', title: 'Chat renamed'),
            );
            expect(shown(renamed), now(), reason: 'the fallback');
          });
        }
      }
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
