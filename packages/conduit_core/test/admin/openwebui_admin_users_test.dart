import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/admin/openwebui_admin_access.dart';
import 'package:conduit_core/admin/openwebui_admin_groups.dart';
import 'package:conduit_core/admin/openwebui_admin_users.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Open WebUI's admin user calls, answered with what a 0.13.5 server
/// answered (`test/fixtures/admin_users/`, invented people only).
void main() {
  test('only an admin is offered the panel; a role this app does not know '
      'is never one, and is never sent', () {
    check(openWebUiAdminPanelOffered(role: 'admin')).isTrue();
    for (final role in ['user', 'pending', 'superuser', 'Admin', '', null]) {
      check(because: '$role', openWebUiAdminPanelOffered(role: role)).isFalse();
    }
    check(OpenWebUiUserRole.parse('superuser')).isNull();
    check(OpenWebUiUserRole.parse('pending')).equals(OpenWebUiUserRole.pending);
  });

  test('groups are offered to an admin unless the server is known to be '
      'older than 0.12; a group change is said to unassign tasks only on a '
      'server known to be 0.14 or newer', () {
    // (admin, the active server, whose config, its version) → (offered,
    // unassigns tasks: null when not known)
    final rows = <(bool, String?, String?, String?, bool, bool?)>[
      (true, 's1', 's1', '0.12.0', true, false),
      (true, 's1', 's1', '0.13.5', true, false),
      (true, 's1', 's1', '0.14.0', true, true),
      (true, 's1', 's1', '0.14.1-dev', true, true),
      (true, 's1', 's1', '0.11.4', false, false),
      // Not read yet, or read for another server: not known to be older,
      // nor whether it unassigns.
      (true, 's1', null, null, true, null),
      (true, 's1', 's2', '0.14.0', true, null),
      (true, null, 's1', '0.14.0', true, null),
      // A version this app can't read: the same.
      (true, 's1', 's1', 'nightly', true, null),
      (false, 's1', 's1', '0.13.5', false, false),
    ];
    for (final (admin, active, configFor, version, offered, unassigns)
        in rows) {
      final because = '$admin $active $configFor $version';
      check(
        because: because,
        openWebUiAdminGroupsOffered(
          panel: admin,
          activeServerId: active,
          configServerId: configFor,
          version: version,
        ),
      ).equals(offered);
      check(
        because: because,
        openWebUiGroupChangesUnassignTasks(
          activeServerId: active,
          configServerId: configFor,
          version: version,
        ),
      ).equals(unassigns);
    }
  });

  test('a search without a column is sorted by name, as the server orders '
      'nothing then; without a search, oldest first; never the archived', () {
    Map<String, Object> q(String query, [OpenWebUiUserSort? sort, int p = 1]) =>
        openWebUiUserListQuery(
          query: query,
          sort: sort,
          descending: true,
          page: p,
        );
    check(q('  ju ')).deepEquals({
      'query': 'ju',
      'order_by': 'name',
      'direction': 'asc',
      'page': 1,
      'archived': false,
    });
    check(q('')).deepEquals({
      'order_by': 'created_at',
      'direction': 'asc',
      'page': 1,
      'archived': false,
    });
    check(q('ju', OpenWebUiUserSort.lastActive, 0)).deepEquals({
      'query': 'ju',
      'order_by': 'last_active_at',
      'direction': 'desc',
      'page': 1,
      'archived': false,
    });
    check(
      openWebUiUserListQuery(
        query: '',
        sort: null,
        descending: false,
        page: 1,
        archived: null,
      ),
    ).deepEquals({'order_by': 'created_at', 'direction': 'asc', 'page': 1});
    check(OpenWebUiAdminUserPage.lastPageFor(36)).equals(2);
    check(OpenWebUiAdminUserPage.lastPageFor(30)).equals(1);
    check(OpenWebUiAdminUserPage.lastPageFor(0)).equals(1);
  });

  group('over the server', () {
    late ApiService api;
    late _Server server;
    late _Records records;

    setUp(() {
      records = _Records();
      DebugLogger.sink = records;
      addTearDown(() => DebugLogger.sink = const NullLogSink());
      addTearDown(ConnectivityService.debugResetTrafficSignals);
      api = ApiService(
        serverConfig: const ServerConfig(
          id: 'demo',
          name: 'Demo',
          url: 'https://owui.example.test',
        ),
        workerManager: WorkerManager(),
      );
      server = _Server();
      api.dio.httpClientAdapter = server;
      api.updateAuthToken('session-token');
    });

    test('a page keeps only the shown fields of each person, and its total '
        'and page come from the answer', () async {
      server.answer('GET', '/api/v1/users/', 200, _fixture('users_page2'));
      final page = await api.getAdminUsers(
        sort: OpenWebUiUserSort.created,
        page: 2,
        authSnapshot: api.captureAuthSnapshot(),
      );
      check(server.queries.single).deepEquals({
        'order_by': 'created_at',
        'direction': 'asc',
        'page': '2',
        'archived': 'false',
      });
      check(page.total).equals(36);
      check(page.page).equals(2);
      check(page.lastPage).equals(2);
      check(page.users.map((u) => u.name))
          .deepEquals([for (var n = 15; n <= 20; n++) 'Tide Station $n']);
      final first = page.users.first;
      check(first.email).equals('tide.station15@example.test');
      check(first.role).equals('user');
      check(first.createdAt).equals(1796452827);
      // The person's settings, OAuth subject, birthday and bio are not
      // kept anywhere this app can reach, nor printed.
      final kept = '$page $first ${page.users}';
      for (final private in [
        'tide.station15',
        'Tide Station',
        'synthetic-subject-0001',
        'tide-gauge',
        '1990-04-01',
        'synthetic-dark',
      ]) {
        check(because: private, kept).not((it) => it.contains(private));
      }
    });

    test('a person is archived only when the server says when: never on a '
        'server before 0.14.1, which has no archiving', () async {
      // 0.13.5's answer carries no `archived_at`.
      server.answer('GET', '/api/v1/users/', 200, _fixture('users_page2'));
      final older = await api.getAdminUsers(
        authSnapshot: api.captureAuthSnapshot(),
      );
      check(older.users).isNotEmpty();
      check(older.users.where((u) => u.archived)).isEmpty();
      // 0.14.1 and later: a time when archived, null when not.
      Map<String, Object?> person(String id, Object? archivedAt) => {
        ...(_fixture('users_page2')['users'] as List).first as Map,
        'id': id,
        'archived_at': archivedAt,
      };
      server.answer('GET', '/api/v1/users/', 200, {
        'users': [person('u-a', 1796452900), person('u-b', null)],
        'total': 2,
      });
      final newer = await api.getAdminUsers(
        archived: null,
        authSnapshot: api.captureAuthSnapshot(),
      );
      check(newer.users.map((u) => (u.id, u.archived)))
          .deepEquals([('u-a', true), ('u-b', false)]);
    });

    test('a person is read with their groups; an id the server does not '
        'know (its 400) is not found', () async {
      server.answer('GET', '/api/v1/users/u1', 200, {
        ..._fixture('user_detail'),
        'groups': [
          {'id': 'g1', 'name': 'Harbour Crew'},
        ],
      });
      final detail = await api.getAdminUser(
        'u1',
        authSnapshot: api.captureAuthSnapshot(),
      );
      check(detail.user.name).equals('Juniper Vale');
      check(detail.groups).deepEquals([('g1', 'Harbour Crew')]);
      check(detail.isActive).isTrue();

      server.answer(
        'GET',
        '/api/v1/users/gone',
        400,
        _fixture('user_not_found'),
      );
      await check(
        api.getAdminUser('gone', authSnapshot: api.captureAuthSnapshot()),
      ).throws<OpenWebUiAdminException>(
        (e) => e
            .has((e) => e.failure, 'failure')
            .equals(OpenWebUiAdminFailure.notFound),
      );
    });

    test('a 401 on an admin call asks /api/v1/auths/ once before it is told: '
        'no longer an admin, the session ended, or no answer', () async {
      Future<OpenWebUiAdminException> listFails() async {
        try {
          await api.getAdminUsers(authSnapshot: api.captureAuthSnapshot());
        } on OpenWebUiAdminException catch (e) {
          return e;
        }
        throw StateError('the list was read');
      }

      server.answer('GET', '/api/v1/users/', 401, _fixture('not_admin'));
      server.answer(
        'GET',
        '/api/v1/auths/',
        200,
        _fixture('session_user_demoted'),
      );
      var e = await listFails();
      check(e.failure).equals(OpenWebUiAdminFailure.notAdmin);
      check(e.observedRole).equals('user');
      check(server.asked.where((r) => r == 'GET /api/v1/auths/')).length
          .equals(1);

      server.answer('GET', '/api/v1/auths/', 401, {'detail': 'Invalid token'});
      e = await listFails();
      check(e.failure).equals(OpenWebUiAdminFailure.sessionExpired);

      server.lose('GET', '/api/v1/auths/');
      e = await listFails();
      check(e.failure).equals(OpenWebUiAdminFailure.unreachable);

      // A change refused with 401 was not made, whatever /auths/ says.
      server.answer(
        'POST',
        '/api/v1/users/u1/update',
        401,
        _fixture('not_admin'),
      );
      await check(
        api.setAdminUserRole(
          'u1',
          OpenWebUiUserRole.user,
          authSnapshot: api.captureAuthSnapshot(),
        ),
      ).throws<OpenWebUiAdminException>(
        (e) => e
            .has((e) => e.failure, 'failure')
            .equals(OpenWebUiAdminFailure.refused),
      );
    });

    test(
      'each change sends only what it changes, is made whatever its answer '
      'body says, refused on a 4xx, not known otherwise, and asked once',
      () async {
        final snapshot = api.captureAuthSnapshot();
        for (final (name, method, path, body, call)
            in <(String, String, String, Object?, Future<void> Function())>[
              (
                'role',
                'POST',
                '/api/v1/users/u1/update',
                {'role': 'user'},
                () => api.setAdminUserRole(
                  'u1',
                  OpenWebUiUserRole.user,
                  authSnapshot: snapshot,
                ),
              ),
              (
                'name and email',
                'POST',
                '/api/v1/users/u1/update',
                {'name': 'Wren Abernathy', 'email': 'wren.a@example.test'},
                () => api.updateAdminUser(
                  'u1',
                  name: 'Wren Abernathy',
                  email: 'wren.a@example.test',
                  authSnapshot: snapshot,
                ),
              ),
              (
                'password',
                'POST',
                '/api/v1/users/u1/update',
                {'password': 'harbour-lantern-42'},
                () => api.updateAdminUser(
                  'u1',
                  password: 'harbour-lantern-42',
                  authSnapshot: snapshot,
                ),
              ),
              (
                'sign out everywhere',
                'POST',
                '/api/v1/users/u1/sessions/revoke',
                null,
                () => api.revokeAdminUserSessions('u1', authSnapshot: snapshot),
              ),
              (
                'delete',
                'DELETE',
                '/api/v1/users/u1',
                null,
                () => api.deleteAdminUser('u1', authSnapshot: snapshot),
              ),
            ]) {
          Future<OpenWebUiAdminFailure?> run() async {
            try {
              await call();
              return null;
            } on OpenWebUiAdminException catch (e) {
              return e.failure;
            }
          }

          server.bodies.clear();
          server.answer(method, path, 200, true);
          check(because: name, await run()).isNull();
          if (body != null) {
            check(
              because: name,
              server.bodies.single! as Map<String, Object>,
            ).deepEquals(body as Map<String, Object>);
          }
          server.answerRaw(method, path, 200, 'not json');
          check(because: name, await run()).isNull();
          server.answer(method, path, 403, _fixture('primary_admin_refused'));
          check(
            because: name,
            await run(),
          ).equals(OpenWebUiAdminFailure.refused);
          for (final status in [500, 502, 503, 504]) {
            server.answer(method, path, status, {'detail': 'x'});
            server.asked.clear();
            check(
              because: '$name $status',
              await run(),
            ).equals(OpenWebUiAdminFailure.outcomeUnknown);
            check(
              because: '$name $status asked once',
              server.asked,
            ).deepEquals(['$method $path']);
          }
          server.asked.clear();
          server.lose(method, path);
          check(
            because: name,
            await run(),
          ).equals(OpenWebUiAdminFailure.outcomeUnknown);
          check(because: name, server.asked).deepEquals(['$method $path']);
        }
      },
    );

    test('a refusal names its reason from the server\'s fixed words, never '
        'keeping them', () async {
      final snapshot = api.captureAuthSnapshot();
      for (final (status, fixture, password, refusal) in [
        (403, 'primary_admin_refused', false, OpenWebUiAdminRefusal.prohibited),
        (400, 'update_user_not_found', false, OpenWebUiAdminRefusal.notFound),
        (400, 'email_taken', false, OpenWebUiAdminRefusal.emailTaken),
        (400, 'bad_email', false, OpenWebUiAdminRefusal.invalidEmail),
        (400, 'password_too_long', true, OpenWebUiAdminRefusal.password),
        // An admin's own password rule: its words are the admin's hint.
        (400, 'set_role_made', true, OpenWebUiAdminRefusal.password),
        (400, 'set_role_made', false, OpenWebUiAdminRefusal.other),
      ]) {
        server.answer(
          'POST',
          '/api/v1/users/u1/update',
          status,
          _fixture(fixture),
        );
        try {
          await api.updateAdminUser(
            'u1',
            email: 'wren.a@example.test',
            password: password ? 'harbour-lantern-42' : null,
            authSnapshot: snapshot,
          );
          fail('$fixture: made');
        } on OpenWebUiAdminException catch (e) {
          check(
            because: fixture,
            e.failure,
          ).equals(OpenWebUiAdminFailure.refused);
          check(because: fixture, e.refusal).equals(refusal);
          // The server's own words go nowhere, whatever they say.
          final detail = _fixture(fixture)['detail'];
          if (detail is String) {
            check(because: fixture, '$e').not((it) => it.contains(detail));
          }
        }
      }
    });

    test(
      'an email is read as the server reads one on Add User, and a '
      'changed email it would refuse, or a blank password, is never sent',
      () async {
        for (final (email, valid) in [
          ('wren@example.test', true),
          ('Wren.A@Example.Test', true),
          ('wren@localhost', true),
          ('WREN@LOCALHOST', true),
          ('wren a@example.test', true),
          // The server matches from the start only.
          ('wren@example.test@more', true),
          ('not-an-email', false),
          ('wren@example', false),
          ('@example.test', false),
          ('wren@.test', false),
          ('', false),
        ]) {
          check(because: email, openWebUiEmailFormatValid(email)).equals(valid);
        }
        final snapshot = api.captureAuthSnapshot();
        for (final (name, call, refusal)
            in <(String, Future<Object?> Function(), OpenWebUiAdminRefusal)>[
              (
                'edit',
                () => api.updateAdminUser(
                  'u1',
                  email: 'not-an-email',
                  authSnapshot: snapshot,
                ),
                OpenWebUiAdminRefusal.invalidEmail,
              ),
              (
                'password',
                () => api.updateAdminUser(
                  'u1',
                  password: '   ',
                  authSnapshot: snapshot,
                ),
                OpenWebUiAdminRefusal.password,
              ),
              (
                'add email',
                () => api.addAdminUser(
                  name: 'Wren',
                  email: 'not-an-email',
                  password: 'harbour-lantern-42',
                  role: OpenWebUiUserRole.user,
                  authSnapshot: snapshot,
                ),
                OpenWebUiAdminRefusal.invalidEmail,
              ),
              (
                'add password',
                () => api.addAdminUser(
                  name: 'Wren',
                  email: 'wren@example.test',
                  password: '',
                  role: OpenWebUiUserRole.user,
                  authSnapshot: snapshot,
                ),
                OpenWebUiAdminRefusal.password,
              ),
            ]) {
          server.asked.clear();
          final refused = await call().then<OpenWebUiAdminException?>(
            (_) => null,
            onError: (Object e) => e as OpenWebUiAdminException,
          );
          check(because: name, refused?.refusal).equals(refusal);
          check(because: name, server.asked).isEmpty();
        }
      },
    );

    test('adding a person keeps only the new id: the session token the '
        'server answers with goes nowhere', () async {
      server.answer(
        'POST',
        '/api/v1/auths/add',
        200,
        _fixture('add_user_made'),
      );
      final id = await api.addAdminUser(
        name: 'Wren Abernathy',
        email: 'wren.abernathy@example.test',
        password: 'harbour-lantern-42',
        role: OpenWebUiUserRole.user,
        authSnapshot: api.captureAuthSnapshot(),
      );
      check(id).equals('u-new');
      check(server.bodies.single! as Map<String, Object>).deepEquals({
        'name': 'Wren Abernathy',
        'email': 'wren.abernathy@example.test',
        'password': 'harbour-lantern-42',
        'role': 'user',
      });
      // A 2xx whose body can't be read is made all the same, with no id.
      server.answerRaw('POST', '/api/v1/auths/add', 200, '{"id": "u-new"');
      check(
        await api.addAdminUser(
          name: 'Wren Abernathy',
          email: 'wren.abernathy@example.test',
          password: 'harbour-lantern-42',
          role: OpenWebUiUserRole.user,
          authSnapshot: api.captureAuthSnapshot(),
        ),
      ).isNull();
      server.answer('POST', '/api/v1/auths/add', 400, _fixture('email_taken'));
      final refused = await api
          .addAdminUser(
            name: 'Wren Abernathy',
            email: 'wren.abernathy@example.test',
            password: 'harbour-lantern-42',
            role: OpenWebUiUserRole.user,
            authSnapshot: api.captureAuthSnapshot(),
          )
          .then<OpenWebUiAdminException?>(
            (_) => null,
            onError: (Object e) => e as OpenWebUiAdminException,
          );
      check(refused?.refusal).equals(OpenWebUiAdminRefusal.emailTaken);
      final logged = records.lines.join('\n');
      for (final private in [
        'synthetic-session-token',
        'harbour-lantern',
        'example.test',
      ]) {
        check(because: private, logged).not((it) => it.contains(private));
      }
    });

    test(
      'groups are read with what the panel shows: custom permissions only '
      'when a switch is on, a share setting this app does not know left as '
      'unknown',
      () async {
        server.answer(
          'GET',
          '/api/v1/groups/',
          200,
          _groupFixture('groups_list'),
        );
        final groups = await api.getAdminGroups(
          authSnapshot: api.captureAuthSnapshot(),
        );
        check(groups.length).equals(4);
        check(groups.first.name).equals('Harbour Crew');
        check(groups.first.share).equals(OpenWebUiGroupShare.members);
        // A group with only switches off grants nothing of its own.
        check(
          groups.map((g) => g.customPermissions),
        ).deepEquals([true, true, true, false]);
        final child =
            Map<String, dynamic>.from(_groupFixture('group_child') as Map)
              ..['data'] = {
                'config': {
                  'share': 'friends-of-friends',
                  'default_models': [
                    'model-lark',
                    ' model-wren ',
                    7,
                    '',
                    '  ',
                    'model-lark',
                  ],
                },
              }
              ..['permissions'] = {
                'chat': {'edit': false},
                'features': {'web_search': false},
              };
        server.answer('GET', '/api/v1/groups/id/g-night', 200, child);
        final night = await api.getAdminGroup(
          'g-night',
          authSnapshot: api.captureAuthSnapshot(),
        );
        check(night.parentGroupId)
            .equals('00f21d88-c941-4376-ae8a-26eb4d43ea44');
        check(night.share).isNull();
        check(night.customPermissions).isFalse();
        check(night.memberCount).equals(1);
        // Default models: the ids the group stores, trimmed, each once in
        // its first place, anything else dropped (as the server takes them);
        // none when it stores none. Its data stays as read.
        check(night.defaultModels).deepEquals(['model-lark', 'model-wren']);
        check(groups.first.defaultModels).isEmpty();
        check(night.data).deepEquals({
          'config': {
            'share': 'friends-of-friends',
            'default_models': [
              'model-lark',
              ' model-wren ',
              7,
              '',
              '  ',
              'model-lark',
            ],
          },
        });
        server.answer('GET', '/api/v1/groups/id/gone', 404, {
          'detail': "We could not find what you're looking for :/",
        });
        final missing = await api
            .getAdminGroup('gone', authSnapshot: api.captureAuthSnapshot())
            .then<OpenWebUiAdminException?>(
              (_) => null,
              onError: (Object e) => e as OpenWebUiAdminException,
            );
        check(missing?.failure).equals(OpenWebUiAdminFailure.notFound);
      },
    );

    test(
      'a group edit sends the name and description, the parent only when '
      'moved, the sharing only when changed, and permissions only when given',
      () async {
        final snapshot = api.captureAuthSnapshot();
        const path = '/api/v1/groups/id/g1/update';
        for (final (label, call, body)
            in <(String, Future<void> Function(), Map<String, Object?>)>[
              (
                'rename',
                () => api.updateAdminGroup(
                  'g1',
                  name: 'Night Shift',
                  description: 'Overnight crew',
                  authSnapshot: snapshot,
                ),
                {'name': 'Night Shift', 'description': 'Overnight crew'},
              ),
              (
                'move under a parent',
                () => api.updateAdminGroup(
                  'g1',
                  name: 'Night Shift',
                  description: '',
                  move: true,
                  moveTo: 'g-parent',
                  authSnapshot: snapshot,
                ),
                {
                  'name': 'Night Shift',
                  'description': '',
                  'parent_group_id': 'g-parent',
                },
              ),
              (
                'move to the top',
                () => api.updateAdminGroup(
                  'g1',
                  name: 'Night Shift',
                  description: '',
                  move: true,
                  authSnapshot: snapshot,
                ),
                {
                  'name': 'Night Shift',
                  'description': '',
                  'parent_group_id': null,
                },
              ),
              (
                'sharing',
                () => api.updateAdminGroup(
                  'g1',
                  name: 'Night Shift',
                  description: '',
                  share: OpenWebUiGroupShare.noOne,
                  authSnapshot: snapshot,
                ),
                {
                  'name': 'Night Shift',
                  'description': '',
                  'data': {
                    'config': {'share': false},
                  },
                },
              ),
              (
                // The permissions merged in services, sent whole: the
                // route replaces the column.
                'permissions',
                () => api.updateAdminGroup(
                  'g1',
                  name: 'Night Shift',
                  description: '',
                  permissions: const {
                    'workspace': {'tools': true},
                    'features': {'some_future_switch': 'beta'},
                  },
                  authSnapshot: snapshot,
                ),
                {
                  'name': 'Night Shift',
                  'description': '',
                  'permissions': {
                    'workspace': {'tools': true},
                    'features': {'some_future_switch': 'beta'},
                  },
                },
              ),
              (
                // Open WebUI 0.11 writes `data` whole: what else the group
                // stores goes back as read, only the sharing changed.
                'sharing, keeping the rest of data',
                () => api.updateAdminGroup(
                  'g1',
                  name: 'Night Shift',
                  description: '',
                  share: OpenWebUiGroupShare.anyone,
                  data: const {
                    'config': {
                      'share': 'members',
                      'default_models': ['model-lark'],
                    },
                    'badge': 'harbour',
                  },
                  authSnapshot: snapshot,
                ),
                {
                  'name': 'Night Shift',
                  'description': '',
                  'data': {
                    'config': {
                      'share': true,
                      'default_models': ['model-lark'],
                    },
                    'badge': 'harbour',
                  },
                },
              ),
              (
                // The server merges `data.config` onto the stored one: the
                // rest of it goes back as read, the list replaced.
                'default models',
                () => api.updateAdminGroup(
                  'g1',
                  name: 'Night Shift',
                  description: '',
                  defaultModels: ['model-heron', 'model-lark'],
                  data: const {
                    'config': {
                      'share': 'members',
                      'default_models': ['model-lark'],
                    },
                  },
                  authSnapshot: snapshot,
                ),
                {
                  'name': 'Night Shift',
                  'description': '',
                  'data': {
                    'config': {
                      'share': 'members',
                      'default_models': ['model-heron', 'model-lark'],
                    },
                  },
                },
              ),
              (
                'default models cleared',
                () => api.updateAdminGroup(
                  'g1',
                  name: 'Night Shift',
                  description: '',
                  defaultModels: const [],
                  authSnapshot: snapshot,
                ),
                {
                  'name': 'Night Shift',
                  'description': '',
                  'data': {
                    'config': {'default_models': <String>[]},
                  },
                },
              ),
            ]) {
          server.bodies.clear();
          server.answer('POST', path, 200, _groupFixture('group_child'));
          await call();
          final sent = server.bodies.single! as Map<String, Object?>;
          check(because: label, sent).deepEquals(body);
          check(
            because: label,
            sent.containsKey('permissions'),
          ).equals(label == 'permissions');
        }
      },
    );

    test('a group\'s permissions are read as stored, the defaults and what '
        'it inherits as the server answers them; the defaults\' stock values '
        'are read and the defaults saved whole; what a group can reach and '
        'the server\'s features are read', () async {
      final snapshot = api.captureAuthSnapshot();
      Object a1c2(String name) => _groupFixture('a1c2/$name');
      server.answer(
        'GET',
        '/api/v1/groups/id/g-lamp',
        200,
        a1c2('group_sparse'),
      );
      final lamp = await api.getAdminGroup('g-lamp', authSnapshot: snapshot);
      check(lamp.permissions).deepEquals({
        'features': {'api_keys': true, 'some_future_switch': true},
        'chat': {'temporary_enforced': true},
      });
      server.answer(
        'GET',
        '/api/v1/users/default/permissions',
        200,
        a1c2('default_permissions'),
      );
      final defaults = await api.getDefaultPermissions(authSnapshot: snapshot);
      check(defaults.keys).deepEquals([
        'workspace',
        'sharing',
        'access_grants',
        'chat',
        'features',
        'settings',
      ]);
      server.answer(
        'GET',
        '/api/v1/groups/id/g-lamp/preview',
        200,
        a1c2('preview_child'),
      );
      final inherited = await api.getAdminGroupInheritedPermissions(
        'g-lamp',
        authSnapshot: snapshot,
      );
      check((inherited['workspace']! as Map)['tools']).equals(true);
      server.answer('GET', '/api/v1/groups/id/gone/preview', 404, {
        'detail': "We could not find what you're looking for :/",
      });
      final missing = await api
          .getAdminGroupInheritedPermissions('gone', authSnapshot: snapshot)
          .then<OpenWebUiAdminException?>(
            (_) => null,
            onError: (Object e) => e as OpenWebUiAdminException,
          );
      check(missing?.failure).equals(OpenWebUiAdminFailure.notFound);
      Object a1c3(String name) => _groupFixture('a1c3/$name');
      server.answer(
        'GET',
        '/api/v1/users/default/permissions/defaults',
        200,
        a1c3('default_permissions_stock'),
      );
      final stock = await api.getStockDefaultPermissions(
        authSnapshot: snapshot,
      );
      check(stock).deepEquals(a1c3('default_permissions_stock') as Map);
      // The body goes as given: the six sections, each whole.
      final body = Map<String, Object?>.from(
        a1c3('default_permissions_saved') as Map,
      );
      server.bodies.clear();
      server.answer(
        'POST',
        '/api/v1/users/default/permissions',
        200,
        a1c3('default_permissions_saved'),
      );
      await api.saveDefaultPermissions(body, authSnapshot: snapshot);
      check(server.bodies.single! as Map).deepEquals(body);
      // What a group can reach, from its preview (the recorded one has its
      // lists emptied: only the totals are left).
      server.answer(
        'GET',
        '/api/v1/groups/id/g-lamp/preview',
        200,
        a1c2('preview_child'),
      );
      final access = await api.getAdminGroupAccess(
        'g-lamp',
        authSnapshot: snapshot,
      );
      check(access.models.items).isEmpty();
      check(access.models.total).equals(
        ((a1c2('preview_child') as Map)['models'] as Map)['total'] as int,
      );
      server.answer('GET', '/api/v1/groups/id/gone/preview', 404, {
        'detail': "We could not find what you're looking for :/",
      });
      final noAccess = await api
          .getAdminGroupAccess('gone', authSnapshot: snapshot)
          .then<OpenWebUiAdminException?>(
            (_) => null,
            onError: (Object e) => e as OpenWebUiAdminException,
          );
      check(noAccess?.failure).equals(OpenWebUiAdminFailure.notFound);
      // The server's features, as `/api/config` reports them.
      server.answer('GET', '/api/config', 200, {
        'version': '0.13.5',
        'features': {'enable_notes': false, 'enable_tools': true},
      });
      check(
        await api.getServerFeatures(authSnapshot: snapshot),
      ).isNotNull().deepEquals({'enable_notes': false, 'enable_tools': true});
      // A config with no flags at all is still a config.
      server.answer('GET', '/api/config', 200, {'version': '0.13.5'});
      check(
        await api.getServerFeatures(authSnapshot: snapshot),
      ).isNotNull().isEmpty();
      // Anything else (an error's body, a list) is not one.
      server.answer('GET', '/api/config', 200, {'detail': 'sign in'});
      check(await api.getServerFeatures(authSnapshot: snapshot)).isNull();
      server.answer('GET', '/api/config', 200, ['sign in']);
      check(await api.getServerFeatures(authSnapshot: snapshot)).isNull();
    });

    test('creating, deleting and changing members: what each sends, and '
        'a group refusal named from the server\'s fixed words', () async {
      final snapshot = api.captureAuthSnapshot();
      server.answer('POST', '/api/v1/groups/create', 200, {
        ...(_groupFixture('group_child') as Map<String, dynamic>),
        'id': 'g-new',
      });
      final id = await api.createAdminGroup(
        name: 'Harbour Crew',
        description: '',
        share: OpenWebUiGroupShare.members,
        authSnapshot: snapshot,
      );
      check(id).equals('g-new');
      check(server.bodies.last! as Map<String, Object?>).deepEquals({
        'name': 'Harbour Crew',
        'description': '',
        'data': {
          'config': {'share': 'members'},
        },
      });
      server.answer('POST', '/api/v1/groups/id/g1/users/add', 200, {});
      await api.addAdminGroupMembers('g1', [
        'u-wren',
        'u-nell',
      ], authSnapshot: snapshot);
      check(server.bodies.last! as Map<String, Object?>).deepEquals({
        'user_ids': ['u-wren', 'u-nell'],
      });
      server.answer('POST', '/api/v1/groups/id/g1/users/remove', 200, {});
      await api.removeAdminGroupMembers('g1', [
        'u-wren',
      ], authSnapshot: snapshot);
      check(server.bodies.last! as Map<String, Object?>).deepEquals({
        'user_ids': ['u-wren'],
      });
      server.answer('DELETE', '/api/v1/groups/id/g1/delete', 200, true);
      await api.deleteAdminGroup('g1', authSnapshot: snapshot);
      for (final (fixture, refusal) in [
        ('update_cycle', OpenWebUiAdminRefusal.parentCycle),
        ('create_unknown_parent', OpenWebUiAdminRefusal.parentNotFound),
        ('delete_again', OpenWebUiAdminRefusal.notFound),
      ]) {
        final reply = _groupFixture(fixture) as Map<String, dynamic>;
        server.answer(
          'POST',
          '/api/v1/groups/id/g1/update',
          reply['status'] as int,
          reply['body'] as Object,
        );
        final refused = await api
            .updateAdminGroup(
              'g1',
              name: 'Night Shift',
              description: '',
              move: true,
              moveTo: 'g-child',
              authSnapshot: snapshot,
            )
            .then<OpenWebUiAdminException?>(
              (_) => null,
              onError: (Object e) => e as OpenWebUiAdminException,
            );
        check(because: fixture, refused?.refusal).equals(refusal);
      }
    });

    test('a group\'s members are read a page at a time, and its direct '
        'member ids from its export', () async {
      server.answer(
        'GET',
        '/api/v1/groups/id/g1/members',
        200,
        _groupFixture('members_effective'),
      );
      final page = await api.getAdminGroupMembers(
        'g1',
        membership: OpenWebUiGroupMembership.inherited,
        query: ' wren ',
        page: 2,
        authSnapshot: api.captureAuthSnapshot(),
      );
      check(
        server.queries.last,
      ).deepEquals({'membership': 'inherited', 'query': 'wren', 'page': '2'});
      check(page.members).isNotEmpty();
      check(page.members.first.direct).isTrue();
      check(page.page).equals(2);
      server.answer('GET', '/api/v1/groups/id/g1/export', 200, {
        'id': 'g1',
        'user_ids': ['u-wren', 'u-nell'],
      });
      check(
        await api.getAdminGroupMemberIds(
          'g1',
          authSnapshot: api.captureAuthSnapshot(),
        ),
      ).deepEquals({'u-wren', 'u-nell'});
    });

    test('nothing about a person reaches a log', () async {
      server.answer('GET', '/api/v1/users/', 200, _fixture('users_page2'));
      await api.getAdminUsers(
        query: 'tide.station15@example.test',
        authSnapshot: api.captureAuthSnapshot(),
      );
      server.answer('GET', '/api/v1/users/u1', 200, _fixture('user_detail'));
      await api.getAdminUser('u1', authSnapshot: api.captureAuthSnapshot());
      server.answer('POST', '/api/v1/users/u1/update', 500, {
        'detail': 'juniper.vale@example.test',
      });
      await check(
        api.setAdminUserRole(
          'u1',
          OpenWebUiUserRole.user,
          authSnapshot: api.captureAuthSnapshot(),
        ),
      ).throws<OpenWebUiAdminException>();
      check(records.lines).isNotEmpty();
      final logged = records.lines.join('\n');
      for (final private in [
        'example.test',
        'Juniper',
        'Tide Station',
        'synthetic-subject-0001',
      ]) {
        check(because: private, logged).not((it) => it.contains(private));
      }
    });
  });

  group('the panel is offered', () {
    late Object session;
    late User? user;
    late ProviderContainer container;

    setUp(() {
      session = Object();
      user = const User(
        id: 'u1',
        username: 'avery',
        email: 'avery@example.test',
        role: 'admin',
      );
      container = ProviderContainer(
        overrides: [
          openWebUiAccountAvailableProvider.overrideWith((ref) => true),
          openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
          currentUserProvider2.overrideWith((ref) => user),
        ],
      );
      addTearDown(container.dispose);
    });

    test('to an admin, until an admin call learns in this session that the '
        'role is gone; a new session asks its own user record', () {
      check(container.read(openWebUiAdminPanelOfferedProvider)).isTrue();
      container
          .read(openWebUiObservedRoleProvider.notifier)
          .observe(session, 'user');
      check(container.read(openWebUiAdminPanelOfferedProvider)).isFalse();

      // Signed in again (as an admin): what the last session learned is
      // not this one's.
      session = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      check(container.read(openWebUiAdminPanelOfferedProvider)).isTrue();
    });

    test('by the signed-in role: an admin only, never a role the app does '
        'not know', () {
      for (final (role, offered) in [
        ('admin', true),
        ('user', false),
        ('pending', false),
        ('superuser', false),
      ]) {
        user = User(
          id: 'u1',
          username: 'u1',
          email: 'u1@example.test',
          role: role,
        );
        container.invalidate(currentUserProvider2);
        check(
          because: role,
          container.read(openWebUiAdminPanelOfferedProvider),
        ).equals(offered);
      }
    });

    test('never without an Open WebUI account in charge', () {
      final none = ProviderContainer(
        overrides: [
          openWebUiAccountAvailableProvider.overrideWith((ref) => false),
          openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
          currentUserProvider2.overrideWith((ref) => user),
        ],
      );
      addTearDown(none.dispose);
      check(none.read(openWebUiAdminPanelOfferedProvider)).isFalse();
    });
  });
}

Object _groupFixture(String name) => jsonDecode(
  File('test/fixtures/admin_groups/$name.json').readAsStringSync(),
);

Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('test/fixtures/admin_users/$name.json').readAsStringSync())
        as Map<String, dynamic>;

final class _Records implements LogSink {
  final lines = <String>[];

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => lines.add('$level $scope $message $error $stackTrace');
}

final class _Raw {
  const _Raw(this.text);
  final String text;
}

/// Open WebUI's answers by method and path; a path set to [lose] fails as a
/// request whose answer never came back.
final class _Server implements HttpClientAdapter {
  final _answers = <String, (int, Object)>{};
  final _lost = <String>{};
  final asked = <String>[];
  final queries = <Map<String, String>>[];
  final bodies = <Object?>[];

  void answer(String method, String path, int status, Object body) {
    _lost.remove('$method $path');
    _answers['$method $path'] = (status, body);
  }

  void answerRaw(String method, String path, int status, String body) =>
      answer(method, path, status, _Raw(body));

  void lose(String method, String path) => _lost.add('$method $path');

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    final key = '${options.method} ${options.uri.path}';
    asked.add(key);
    if (options.uri.path == '/api/v1/users/' ||
        options.uri.path.endsWith('/members')) {
      queries.add(options.uri.queryParameters);
    }
    if (options.method == 'POST') bodies.add(options.data);
    if (_lost.contains(key)) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'connection closed before the answer',
      );
    }
    final (status, body) = _answers[key] ?? (404, {'detail': 'Not Found'});
    return ResponseBody.fromString(
      body is _Raw ? body.text : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
