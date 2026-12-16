@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_set_aside_session_store.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/fake_hermes_gateway.dart';

const _chat = 'local:hermes_stored-1';

/// A Desktop Gateway's sessions in the windows: search, read state,
/// export and checkpoints.
void main() {
  late FakeHermesGateway gateway;
  late ProviderContainer container;
  late HermesService hermes;
  late EventBus events;

  late HermesDesktopApiService current;

  /// A connection to the gateway with [token].
  HermesDesktopApiService connect(String token) {
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: gateway.baseUrl,
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.legacyToken,
        desktopCredentials: HermesDesktopCredentials(legacyToken: token),
      ),
    );
    addTearDown(service.close);
    return service;
  }

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    current = connect('token');
    container = ProviderContainer(
      overrides: [hermesApiServiceProvider.overrideWith((ref) => current)],
    );
    addTearDown(container.dispose);
    events = EventBus();
    hermes = HermesService(container, events: events);
    addTearDown(hermes.dispose);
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

  group('search', () {
    test('finds sessions in their messages, as chats to open', () async {
      gateway.rest['GET /api/sessions/search'] = (uri, _) => (
        200,
        {
          'results': [
            {
              'session_id': 'tip-2',
              'title': 'Ferry times',
              'snippet': 'the >>>ferry<<< leaves at nine',
              'last_active': 1764498000,
            },
          ],
        },
      );

      final found = await hermes.search(
        const HermesSessionSearch(query: 'ferry', limit: 5),
      );

      expect(found.offered, isTrue);
      expect(found.hits, const [
        HermesSessionSearchHitDto(
          sessionId: 'tip-2',
          chatId: 'local:hermes_tip-2',
          title: 'Ferry times',
          snippet: 'the \u2068ferry\u2069 leaves at nine',
          updatedAtMs: 1764498000000,
        ),
      ]);
      final (_, asked, _) = gateway.restCalls.single;
      expect(asked.queryParameters['q'], 'ferry');
      expect(asked.queryParameters['limit'], '5');
    });

    test('where the gateway cannot search it is not offered; asked as the '
        'phone does, the listed titles are matched and the answer says '
        'why', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
        {'id': 'stored-2', 'title': 'Tide tables'},
      ]);
      gateway.rest['GET /api/sessions/search'] = (_, _) =>
          (404, {'detail': 'Not Found'});

      final found = await hermes.search(
        const HermesSessionSearch(query: 'ferry'),
      );
      expect(found.offered, isFalse);
      expect(found.hits, isEmpty);

      final titles = await hermes.search(
        const HermesSessionSearch(query: 'FERRY', matchTitles: true),
      );
      expect(titles.offered, isFalse);
      expect(titles.titlesOnly, HermesSearchTitlesOnly.noServerSearch);
      expect(titles.hits, const [
        HermesSessionSearchHitDto(
          sessionId: 'stored-1',
          chatId: 'local:hermes_stored-1',
          title: 'Ferry times',
        ),
      ]);

      gateway.rest['GET /api/sessions/search'] = (_, _) =>
          (500, {'detail': 'Gateway trouble'});
      final unreachable = await hermes.search(
        const HermesSessionSearch(query: 'tide', matchTitles: true),
      );
      expect(unreachable.titlesOnly, HermesSearchTitlesOnly.unreachable);
      expect(unreachable.hits.map((hit) => hit.sessionId), ['stored-2']);
    });

    test('asked as the phone does, leaves out the sessions hidden here; '
        'asked as the Mac does, lists them', () async {
      gateway.rest['GET /api/sessions/search'] = (uri, _) => (
        200,
        {
          'results': [
            {'session_id': 'tip-2', 'title': 'Ferry times'},
            {'session_id': 'tip-3', 'title': 'Ferry fares'},
          ],
        },
      );
      await HermesSetAsideSessionStore.remember(
        HermesSetAsideSession(
          scope: hermesSetAsideScope(current.config),
          sessionId: 'tip-2',
          title: 'Ferry times',
          kind: HermesSetAsideKind.hidden,
        ),
      );

      final phone = await hermes.search(
        const HermesSessionSearch(query: 'ferry', matchTitles: true),
      );
      final mac = await hermes.search(const HermesSessionSearch(query: 'ferry'));

      expect(phone.hits.map((hit) => hit.sessionId), ['tip-3']);
      expect(mac.hits.map((hit) => hit.sessionId), ['tip-2', 'tip-3']);
    });

    test('a hit says whether its session is archived, found by its text '
        'or by its title', () async {
      gateway.rest['GET /api/sessions/search'] = (uri, _) => (
        200,
        {
          'results': [
            {'session_id': 'tip-4', 'title': 'Old ferry log', 'archived': true},
            {'session_id': 'tip-5', 'title': 'Ferry fares'},
          ],
        },
      );
      final found = await hermes.search(
        const HermesSessionSearch(query: 'ferry', matchTitles: true),
      );
      expect({for (final hit in found.hits) hit.sessionId: hit.archived}, {
        'tip-4': true,
        'tip-5': false,
      });

      gateway.rest['GET /api/sessions'] = (uri, _) => (
        200,
        {
          'sessions': uri.queryParameters['archived'] == 'only'
              ? [
                  {'id': 'stored-7', 'title': 'Ferry notes', 'archived': true},
                ]
              : <Object?>[],
        },
      );
      gateway.rest['GET /api/sessions/search'] = (_, _) =>
          (404, {'detail': 'Not Found'});
      await hermes.sessions();
      final titles = await hermes.search(
        const HermesSessionSearch(query: 'ferry', matchTitles: true),
      );
      expect(titles.hits.single.sessionId, 'stored-7');
      expect(titles.hits.single.archived, isTrue);
    });

    test('a title search after a refresh that failed still matches the '
        'sessions the list last held', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times'},
        {'id': 'stored-2', 'title': 'Tide tables'},
      ]);
      gateway.rest['GET /api/sessions/search'] = (_, _) =>
          (404, {'detail': 'Not Found'});
      // A failed read gives up at once here, not after Riverpod's retries.
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [hermesApiServiceProvider.overrideWith((ref) => current)],
      );
      addTearDown(container.dispose);
      final hermes = HermesService(container, events: EventBus());
      addTearDown(hermes.dispose);
      await hermes.sessions();
      gateway.rest['GET /api/sessions'] = (_, _) =>
          (503, {'detail': 'Gateway away'});
      await expectLater(hermes.sessions(), throwsA(anything));

      final found = await hermes.search(
        const HermesSessionSearch(query: 'ferry', matchTitles: true),
      );

      expect(found.titlesOnly, HermesSearchTitlesOnly.noServerSearch);
      expect(found.hits.map((hit) => hit.sessionId), ['stored-1']);
    });
  });

  test("names each session as the phone's list does", () async {
    listing([
      {'id': 'stored-1', 'title': 'Ferry times', 'preview': 'When is it?'},
      {
        'id': 'stored-2',
        'title': 'Untitled session',
        'preview': 'Plan the garden\nand the shed',
      },
      {'id': 'stored-3'},
    ]);

    final listed = await hermes.sessions();

    expect({for (final s in listed.sessions) s.id: s.listTitle}, {
      'stored-1': 'Ferry times',
      'stored-2': 'Plan the garden',
      'stored-3': null,
    });
  });

  group('read state', () {
    test('a session carries its dot where the gateway keeps read state, and '
        'Mark as Read is kept there', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
        {'id': 'stored-2', 'title': 'Tide tables'},
      ]);

      final listed = await hermes.sessions();
      expect(
        {for (final s in listed.sessions) s.id: s.unread},
        {'stored-1': true, 'stored-2': null},
      );

      gateway.rest['GET /api/sessions/stored-1/mutation-snapshot'] = (_, _) =>
          (200, {'exists': true, 'runtime_revision': 3});
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
      ]);
      final read = await hermes.update(
        const HermesSessionUpdate(id: 'stored-1', unread: false),
      );

      expect(patches('stored-1').single['unread'], isFalse);
      expect(read.sessions.single.unread, isFalse);
    });

    test(
      'Mark All as Read marks each session with news read on the '
      'gateway; one the gateway refuses keeps its mark and is counted',
      () async {
        final unread = {'stored-1': true, 'stored-2': false, 'stored-3': true};
        listing([
          for (final MapEntry(:key, :value) in unread.entries)
            {'id': key, 'title': 'Session $key', 'unread': value},
        ]);
        await hermes.sessions();
        for (final id in unread.keys) {
          gateway.rest['GET /api/sessions/$id/mutation-snapshot'] = (_, _) =>
              (200, {'exists': true, 'runtime_revision': 3});
          gateway.rest['PATCH /api/sessions/$id'] = (_, body) {
            if (id == 'stored-3') return (500, {'detail': 'no'});
            unread[id] = (body as Map)['unread'] as bool;
            listing([
              for (final MapEntry(:key, :value) in unread.entries)
                {'id': key, 'title': 'Session $key', 'unread': value},
            ]);
            return (200, {'ok': true});
          };
        }

        final done = await hermes.markAllRead();

        expect(patches('stored-1').single['unread'], isFalse);
        expect(patches('stored-2'), isEmpty);
        expect(done.notMarked, 1);
        expect(
          {for (final s in done.sessions.sessions) s.id: s.unread},
          {'stored-1': false, 'stored-2': false, 'stored-3': true},
        );
      },
    );

    test(
      'Mark All as Read begun under another connection asks nothing',
      () async {
        listing([
          {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
        ]);
        await hermes.sessions();
        gateway.restCalls.clear();

        await expectLater(
          hermes.markAllRead(began: 'another-connection'),
          throwsA(isA<RpcError>()),
        );
        expect(gateway.restCalls, isEmpty);
      },
    );

    test(
      'Mark All as Read whose last list read lands after another connection '
      'came into use is refused',
      () async {
        var reads = 0;
        gateway.rest['GET /api/sessions'] = (uri, _) {
          if (uri.queryParameters['archived'] != 'only' && ++reads == 3) {
            current = connect('another-token');
            container.invalidate(hermesApiServiceProvider);
          }
          return (
            200,
            {
              'sessions': uri.queryParameters['archived'] == 'only'
                  ? <Object?>[]
                  : [
                      {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
                    ],
            },
          );
        };
        gateway.rest['GET /api/sessions/stored-1/mutation-snapshot'] =
            (_, _) => (200, {'exists': true, 'runtime_revision': 3});
        await hermes.sessions();

        await expectLater(hermes.markAllRead(), throwsA(isA<RpcError>()));
      },
    );

    test(
      'Mark All as Read whose first list read meets another connection asks '
      'the new one nothing',
      () async {
        var reads = 0;
        gateway.rest['GET /api/sessions'] = (uri, _) {
          final archived = uri.queryParameters['archived'] == 'only';
          if (!archived && ++reads == 2) {
            current = connect('another-token');
            container.invalidate(hermesApiServiceProvider);
          }
          return (
            200,
            {
              'sessions': archived
                  ? <Object?>[]
                  : [
                      {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
                    ],
            },
          );
        };
        await hermes.sessions();

        await expectLater(hermes.markAllRead(), throwsA(isA<RpcError>()));
        expect(reads, 2, reason: 'the list read again, of the new connection');
        expect(patches('stored-1'), isEmpty);
      },
    );

    test(
      'Mark All as Read whose archived list cannot be read is refused, '
      'marking nothing',
      () async {
        gateway.rest['GET /api/sessions'] = (uri, _) =>
            uri.queryParameters['archived'] == 'only'
            ? (500, {'detail': 'busy'})
            : (
                200,
                {
                  'sessions': [
                    {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
                  ],
                },
              );
        gateway.rest['GET /api/sessions/stored-1/mutation-snapshot'] =
            (_, _) => (200, {'exists': true, 'runtime_revision': 3});
        await hermes.sessions();

        await expectLater(hermes.markAllRead(), throwsA(isA<RpcError>()));
        expect(patches('stored-1'), isEmpty);
      },
    );

    test(
      'Mark as Read is refused where the gateway keeps no read state',
      () async {
        listing([
          {'id': 'stored-2', 'title': 'Tide tables'},
        ]);
        await hermes.sessions();
        await expectLater(
          hermes.update(
            const HermesSessionUpdate(id: 'stored-2', unread: true),
          ),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.unsupported,
            ),
          ),
        );
        expect(patches('stored-2'), isEmpty);
      },
    );

    test('a session on screen is read, and stays read when news lands in '
        'it', () async {
      final patched = Completer<void>();
      gateway.rest['PATCH /api/sessions/stored-1'] = (_, _) {
        if (!patched.isCompleted) patched.complete();
        return (200, {'ok': true});
      };
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
      ]);
      await hermes.sessions();

      final told = Completer<void>();
      events.tap((event, _, _) {
        if (event == ConduitEvents.hermesChanged && !told.isCompleted) {
          told.complete();
        }
      });
      hermes.setShown('w1/main', _chat);
      await patched.future;
      // The windows hear of it: their lists still say unread.
      await told.future;

      expect(patches('stored-1').single['unread'], isFalse);
      // A turn lands while it is on screen: the gateway says unread, the
      // list does not.
      final listed = await hermes.sessions();
      expect(listed.sessions.single.unread, isFalse);
    });

    test('a Mark as Unread made while the automatic read is out is the '
        'last word', () async {
      // The gateway's read state, as each write lands.
      bool? stored;
      final readLanded = Completer<void>();
      gateway.rest['PATCH /api/sessions/stored-1'] = (_, body) {
        stored = (body as Map)['unread'] as bool;
        if (stored == false) readLanded.complete();
        return (200, {'ok': true});
      };
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
      ]);
      await hermes.sessions();
      final held = gateway.holds['PATCH /api/sessions/stored-1'] = (
        matches: (body) => body is Map && body['unread'] == false,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );

      hermes.setShown('w1/main', _chat);
      final marked = hermes.update(
        const HermesSessionUpdate(id: 'stored-1', unread: true),
      );
      // The automatic read reaches the gateway, and waits there.
      await held.arrived.future;
      held.release.complete();
      await marked;
      await readLanded.future;

      expect(stored, isTrue);
      expect(patches('stored-1').map((p) => p['unread']), [false, true]);
    });

    /// Ordering: an automatic read is out (held at the gateway); Mark as
    /// Unread waits for it; the connection in use changes meanwhile. The
    /// mark must not reach the gateway now in use under the old session's
    /// id.
    test('a mark waiting on an automatic read is dropped when the '
        'connection changes', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
      ]);
      await hermes.sessions();
      final held = gateway.holds['PATCH /api/sessions/stored-1'] = (
        matches: (body) => body is Map && body['unread'] == false,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      hermes.setShown('w1/main', _chat);
      final marked = hermes.update(
        const HermesSessionUpdate(id: 'stored-1', unread: true),
      );
      await held.arrived.future;

      current = connect('another-token');
      container.invalidate(hermesApiServiceProvider);
      held.release.complete();

      await expectLater(
        marked,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      expect(patches('stored-1').map((p) => p['unread']), [false]);
    });

    /// Ordering: the session is on screen and read; Mark as Unread is
    /// refused by the gateway; news lands. A refused mark must not keep the
    /// session out of the automatic read.
    test(
      'a refused Mark as Unread leaves the session read on screen',
      () async {
        listing([
          {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
        ]);
        await hermes.sessions();
        hermes.setShown('w1/main', _chat);
        final read = Completer<void>();
        gateway.rest['PATCH /api/sessions/stored-1'] = (_, body) {
          if ((body as Map)['unread'] == true) return (500, {'detail': 'no'});
          if (!read.isCompleted) read.complete();
          return (200, {'ok': true});
        };
        await expectLater(
          hermes.update(
            const HermesSessionUpdate(id: 'stored-1', unread: true),
          ),
          throwsA(isA<RpcError>()),
        );

        listing([
          {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
        ]);
        await hermes.sessions();
        await read.future;
      },
    );

    /// Ordering: a search hit past the list's page is opened. Its row is
    /// read from the gateway, it is read there (it is on screen), the
    /// windows are told, and from then on it is listed, so its menu and
    /// read state work as any listed session's.
    test('a session opened past the list is listed and read', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
      ]);
      await hermes.sessions();
      gateway.rest['GET /api/sessions/stored-9'] = (_, _) => (
        200,
        {'id': 'stored-9', 'title': 'Old harbour notes', 'unread': true},
      );
      final read = Completer<void>();
      gateway.rest['PATCH /api/sessions/stored-9'] = (_, body) {
        if ((body as Map)['unread'] == false && !read.isCompleted) {
          read.complete();
        }
        return (200, {'ok': true});
      };
      final told = Completer<void>();
      events.tap((event, _, _) {
        if (event == ConduitEvents.hermesChanged && !told.isCompleted) {
          told.complete();
        }
      });

      hermes.setShown('w1/main', 'local:hermes_stored-9');
      await read.future;
      await told.future;

      final listed = await hermes.sessions();
      final opened = listed.sessions.singleWhere((s) => s.id == 'stored-9');
      expect(opened.title, 'Old harbour notes');
      expect(opened.unread, isFalse);
    });

    test('a session marked unread on screen keeps its dot until it is '
        'shown again', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
      ]);
      await hermes.sessions();
      hermes.setShown('w1/main', _chat);

      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
      ]);
      final marked = await hermes.update(
        const HermesSessionUpdate(id: 'stored-1', unread: true),
      );
      expect(marked.sessions.single.unread, isTrue);
      expect(patches('stored-1').map((p) => p['unread']), [true]);

      final patched = Completer<void>();
      gateway.rest['PATCH /api/sessions/stored-1'] = (_, _) {
        patched.complete();
        return (200, {'ok': true});
      };
      hermes
        ..setShown('w1/main', null)
        ..setShown('w1/main', _chat);
      await patched.future;
      expect(patches('stored-1').map((p) => p['unread']), [true, false]);
    });
  });

  test('a session no list holds (a search hit past the page) is changed '
      'from its row on the gateway, without being opened first', () async {
    listing([
      {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
    ]);
    await hermes.sessions();
    gateway.rest['GET /api/sessions/stored-9'] = (_, _) =>
        (200, {'id': 'stored-9', 'title': 'Old harbour notes'});
    gateway.rest['PATCH /api/sessions/stored-9'] = (_, _) =>
        (200, {'ok': true});

    await hermes.update(const HermesSessionUpdate(id: 'stored-9', pinned: true));

    expect(patches('stored-9').map((p) => p['pinned']), [true]);
    // One the gateway does not have is still refused.
    await expectLater(
      hermes.update(const HermesSessionUpdate(id: 'stored-0', pinned: true)),
      throwsA(
        isA<RpcError>().having(
          (error) => error.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
  });

  group('a session opened past the list', () {
    /// Session stored-9, which the list's page does not hold, opened in a
    /// window: its row ([row]) read from the gateway and the windows told.
    Future<void> openPastTheList(Map<String, Object?> row) async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
      ]);
      await hermes.sessions();
      gateway.rest['GET /api/sessions/stored-9'] = (_, _) =>
          (200, {'id': 'stored-9', 'title': 'Old harbour notes', ...row});
      final told = Completer<void>();
      events.tap((event, _, _) {
        if (event == ConduitEvents.hermesChanged && !told.isCompleted) {
          told.complete();
        }
      });
      hermes.setShown('w1/main', 'local:hermes_stored-9');
      await told.future;
      final listed = await hermes.sessions();
      expect(listed.sessions.map((s) => s.id), contains('stored-9'));
    }

    Iterable<String> ids(HermesSessions listed) => [
      for (final session in [...listed.sessions, ...listed.archived])
        session.id,
    ];

    /// Opened again, a session kept past the list has its row read again:
    /// news since (marked unread elsewhere) is read on the gateway, and a
    /// session deleted elsewhere leaves the list.
    test('is read again each time it is opened', () async {
      await openPastTheList({'unread': false});
      final read = Completer<void>();
      gateway.rest['GET /api/sessions/stored-9'] = (_, _) => (
        200,
        {'id': 'stored-9', 'title': 'Old harbour notes', 'unread': true},
      );
      gateway.rest['PATCH /api/sessions/stored-9'] = (_, body) {
        if ((body as Map)['unread'] == false && !read.isCompleted) {
          read.complete();
        }
        return (200, {'ok': true});
      };
      hermes.setShown('w1/main', null);
      hermes.setShown('w1/main', 'local:hermes_stored-9');
      await read.future;

      final gone = Completer<void>();
      gateway.rest['GET /api/sessions/stored-9'] = (_, _) {
        if (!gone.isCompleted) gone.complete();
        return (404, {'detail': 'Not Found'});
      };
      hermes.setShown('w1/main', null);
      final told = Completer<void>();
      events.tap((event, _, _) {
        if (event == ConduitEvents.hermesChanged && !told.isCompleted) {
          told.complete();
        }
      });
      hermes.setShown('w1/main', 'local:hermes_stored-9');
      await gone.future;
      await told.future;
      expect(ids(await hermes.sessions()), isNot(contains('stored-9')));
    });

    /// A session listed once, then gone from the gateway's page (newer ones
    /// pushed it past), whose row is still known here: opened from search,
    /// it is listed again, as any session opened past the list.
    test('one that fell off the page is listed again when opened', () async {
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
        {'id': 'stored-9', 'title': 'Old harbour notes', 'unread': false},
      ]);
      await hermes.sessions();
      listing([
        {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
      ]);
      expect(ids(await hermes.sessions()), isNot(contains('stored-9')));
      gateway.rest['GET /api/sessions/stored-9'] = (_, _) => (
        200,
        {'id': 'stored-9', 'title': 'Old harbour notes', 'unread': false},
      );
      final told = Completer<void>();
      events.tap((event, _, _) {
        if (event == ConduitEvents.hermesChanged && !told.isCompleted) {
          told.complete();
        }
      });

      hermes.setShown('w1/main', 'local:hermes_stored-9');
      await told.future;

      expect(ids(await hermes.sessions()), contains('stored-9'));
    });

    /// Ordering: a kept session is renamed; while the rename is still out
    /// (its list read held), the session is opened again and its row read
    /// answers with the title from before. That row is not kept over the
    /// new title.
    test(
      'a row read while it is renamed is not kept over the new title',
      () async {
        await openPastTheList({'unread': false});
        gateway.answers['session.title'] = (_) => <String, Object?>{};
        final list = gateway.holds['GET /api/sessions'] = (
          matches: (_) => true,
          arrived: Completer<void>(),
          release: Completer<void>(),
        );
        addTearDown(() {
          gateway.holds.remove('GET /api/sessions');
          if (!list.release.isCompleted) list.release.complete();
        });
        final renamed = hermes.rename(
          const HermesRename(id: 'stored-9', title: 'Harbour notes'),
        );
        await list.arrived.future;

        hermes.setShown('w1/main', null);
        hermes.setShown('w1/main', 'local:hermes_stored-9');
        // Waits for that row read, then lists.
        await hermes.sessions();
        list.release.complete();
        await renamed;

        final listed = await hermes.sessions();
        expect(
          listed.sessions.singleWhere((s) => s.id == 'stored-9').title,
          'Harbour notes',
        );
      },
    );

    test('leaves the lists when hidden, and comes back when shown', () async {
      await openPastTheList({'unread': false});
      gateway.rest['PATCH /api/sessions/stored-9'] = (_, _) =>
          (200, {'ok': true});

      final hidden = await hermes.update(
        const HermesSessionUpdate(id: 'stored-9', hidden: true),
      );
      expect(ids(hidden), isNot(contains('stored-9')));
      expect(ids(await hermes.sessions()), isNot(contains('stored-9')));

      final shown = await hermes.update(
        const HermesSessionUpdate(id: 'stored-9', hidden: false),
      );
      expect(ids(shown), contains('stored-9'));
    });

    test(
      'a scheduled run follows Show Scheduled Runs, unless pinned',
      () async {
        final settings = CoreSettingsService(container);
        await settings.set(
          const AppSettingsPatch(hermesShowScheduledSessions: true),
        );
        await openPastTheList({'unread': false, 'source': 'cron'});

        await settings.set(
          const AppSettingsPatch(hermesShowScheduledSessions: false),
        );
        var listed = await hermes.sessions();
        expect(ids(listed), isNot(contains('stored-9')));
        expect(listed.hiddenScheduledRuns, 1);

        gateway.rest['PATCH /api/sessions/stored-9'] = (_, _) =>
            (200, {'ok': true});
        listed = await hermes.update(
          const HermesSessionUpdate(id: 'stored-9', pinned: true),
        );
        expect(ids(listed), contains('stored-9'));
      },
    );
  });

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

      final deleted = await hermes.delete('stored-1');
      expect(ids(deleted.sessions), ['stored-2']);
      hold.release.complete();
      final pinned = await pinning;
      final after = await hermes.update(
        const HermesSessionUpdate(id: 'stored-2', pinned: true),
      );

      expect(ids(pinned.sessions), ['stored-2']);
      expect(ids(after.sessions), ['stored-2']);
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

  /// Ordering: the active list is read from one connection; another comes
  /// into use while the archived list is out. The rows of the first are
  /// never shown or read on for the second, whose own list says read.
  test('a connection change during the archived read writes nothing to the '
      'new connection', () async {
    listing([
      {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
    ]);
    await hermes.sessions();
    hermes.setShown('w1/main', _chat);
    listing([
      {'id': 'stored-1', 'title': 'Ferry times', 'unread': true},
    ]);
    final archived = gateway.holds['GET /api/sessions?archived=only'] = (
      matches: (_) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );
    final reading = hermes.sessions();
    await archived.arrived.future;

    current = connect('another-token');
    container.invalidate(hermesApiServiceProvider);
    listing([
      {'id': 'stored-1', 'title': 'Ferry times', 'unread': false},
    ]);
    archived.release.complete();

    final listed = await reading;
    expect(listed.sessions.single.unread, isFalse);
    // Settled: any read the first connection's row started has been sent.
    await hermes.sessions();
    expect(patches('stored-1'), isEmpty);
  });

  group('a Hermes chat', () {
    test(
      'offers its export and its checkpoints on a Desktop Gateway',
      () async {
        final abilities = hermes.abilities('stored-1');
        expect(abilities.export, isTrue);
        expect(abilities.exportJsonOnly, isTrue);
        expect(abilities.rollback, isTrue);
      },
    );

    test('exports as Hermes Desktop does', () async {
      gateway.rest['GET /api/sessions/stored-1'] = (_, _) =>
          (200, {'id': 'stored-1', 'title': 'Ferry times'});
      gateway.rest['GET /api/sessions/stored-1/messages'] = (uri, _) => (
        200,
        {
          'messages': uri.queryParameters['offset'] == '0'
              ? [
                  {'id': 1, 'role': 'user', 'content': 'When is the ferry?'},
                ]
              : <Object?>[],
        },
      );

      final file = await hermes.export(
        'stored-1',
        now: DateTime(2026, 11, 30, 12),
      );

      expect(file.mimeType, 'application/json');
      expect(file.fileName, endsWith('.json'));
      final content = jsonDecode(file.content) as Map;
      expect(content['session_id'], 'stored-1');
      expect(content['message_count'], 1);
    });

    test('lists, compares and restores its checkpoints', () async {
      gateway.answers['rollback.list'] = (_) => {
        'enabled': true,
        'checkpoints': [
          {
            'hash': 'b2c3d4e5f6a7',
            'timestamp': '2026-11-30T10:20:00+00:00',
            'message': 'before patch notes.md',
          },
        ],
      };
      gateway.answers['rollback.diff'] = (_) => {
        'stat': ' notes.md | 2 +-\n 1 file changed',
        'diff': '--- a/notes.md',
      };
      gateway.answers['rollback.restore'] = (_) => {
        'success': true,
        'restored_files': ['notes.md'],
        'history_removed': 0,
      };

      final list = await hermes.checkpoints(
        HermesCheckpointsQuery(
          chatId: _chat,
          connection: hermes.connection.current,
        ),
      );
      expect(list.enabled, isTrue);
      expect(list.checkpoints.single.hash, 'b2c3d4e5f6a7');
      expect(
        list.checkpoints.single.takenAtMs,
        DateTime.utc(2026, 11, 30, 10, 20).millisecondsSinceEpoch,
      );

      final ref = HermesCheckpointRef(
        chatId: _chat,
        hash: 'b2c3d4e5f6a7',
        connection: hermes.connection.current,
      );
      final diff = await hermes.checkpointDiff(ref);
      expect(diff.files, ['notes.md']);

      final restored = await hermes.restoreCheckpoint(ref);
      expect(restored.success, isTrue);
      expect(restored.restoredFiles, ['notes.md']);
      expect(gateway.paramsOf('rollback.restore').single, {
        'session_id': 'rt-stored-1',
        'hash': 'b2c3d4e5f6a7',
        'profile': 'default',
      });
    });

    test('another chat is not a Hermes one to restore', () async {
      await expectLater(
        hermes.restoreCheckpoint(
          HermesCheckpointRef(
            chatId: 'chat-1',
            hash: 'b2c3d4e5',
            connection: hermes.connection.current,
          ),
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.invalidParams,
          ),
        ),
      );
    });
  });
}
