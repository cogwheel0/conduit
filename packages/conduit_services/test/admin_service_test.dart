@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/admin/openwebui_admin_access.dart';
import 'package:conduit_core/admin/openwebui_admin_permissions.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show AuthFailureKind;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _account = 'account-avery';

const _server = ServerConfig(
  id: _account,
  name: 'Harbour',
  url: 'https://owui.example.test',
);

// Invented people, as Open WebUI 0.13.5 answers them (seconds).
Map<String, Object?> _person(String id, String name, String role) => {
  'id': id,
  'name': name,
  'email': '${name.toLowerCase().replaceAll(' ', '.')}@example.test',
  'role': role,
  'last_active_at': 1796452800,
  'created_at': 1796452700,
  'settings': {
    'ui': {'system': 'A synthetic system prompt'},
  },
  'oauth': {
    'oidc': {'sub': 'synthetic-subject-0002'},
  },
  'group_ids': <String>[],
};

/// `admin.*` over a real client and a fake Open WebUI: for which account it
/// is asked and answered, what is known after a change, and that nothing
/// about a person reaches a log or an error.
void main() {
  late _Owui owui;
  late ApiService api;
  late Object epoch;
  late User user;
  late ProviderContainer container;
  late AdminService admin;
  late _Records records;
  var groupsOffered = true;
  setUp(() async {
    groupsOffered = true;
    _Config.served = const BackendConfig(serverId: _account);
    records = _Records();
    DebugLogger.sink = records;
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    addTearDown(ConnectivityService.debugResetTrafficSignals);
    owui = _Owui();
    api = ApiService(serverConfig: _server, workerManager: WorkerManager());
    api.dio.httpClientAdapter = owui;
    api.updateAuthToken('session-token');
    epoch = Object();
    user = const User(
      id: 'u-avery',
      username: 'avery',
      email: 'avery@example.test',
      role: 'admin',
    );
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        openWebUiAccountAvailableProvider.overrideWith((ref) => true),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        currentUserProvider2.overrideWith((ref) => user),
        openWebUiAdminGroupsOfferedProvider.overrideWith(
          (ref) => groupsOffered,
        ),
        activeServerProvider.overrideWith((ref) async => _server),
        backendConfigProvider.overrideWith(_Config.new),
      ],
    );
    addTearDown(container.dispose);
    // Signed in: the account's server is known before any panel read.
    await container.read(activeServerProvider.future);
    admin = AdminService(container);
  });

  /// Another account signs in on this computer.
  void switchAccount() {
    epoch = Object();
    api.updateAuthToken('another-token');
    container.invalidate(openWebUiAuthSessionEpochProvider);
  }

  Future<void> expired(Future<Object?> call) => check(call).throws<RpcError>(
    (e) =>
        e.has((e) => e.code, 'code').equals(ConduitErrorCodes.sessionExpired),
  );

  test('a page is read for the account it names, with the shown fields only, '
      'its page and total from the answer', () async {
    owui.answer('GET', '/api/v1/users/', 200, {
      'users': [
        {
          ..._person('u-nell', 'Nell Brightwater', 'pending'),
          'group_ids': ['g-night'],
        },
      ],
      'total': 36,
    });
    final page = await admin.list(
      const AdminUserQuery(
        accountId: _account,
        query: 'nell',
        sort: AdminUserSort.name,
        page: 2,
      ),
    );
    check(page.failure).isNull();
    check(page.page).equals(2);
    check(page.total).equals(36);
    check(page.items.single).equals(
      const AdminUserRow(
        id: 'u-nell',
        name: 'Nell Brightwater',
        email: 'nell.brightwater@example.test',
        role: 'pending',
        lastActiveAt: 1796452800000,
        createdAt: 1796452700000,
        groupIds: ['g-night'],
      ),
    );
    check(owui.queries.single).deepEquals({
      'query': 'nell',
      'order_by': 'name',
      'direction': 'asc',
      'page': '2',
    });
  });

  test('a page past the end, after people were deleted elsewhere, answers '
      'the last page there is, or page 1 when nobody is left', () async {
    final wren = _person('u-wren', 'Wren Abernathy', 'user');
    Map<String, Object> empty(int total) => {
      'users': <Object>[],
      'total': total,
    };
    for (final (name, answers, asked, page, total, rows) in [
      // A stable last page.
      (
        'stable',
        {
          3: empty(31),
          2: {
            'users': [wren],
            'total': 31,
          },
        },
        3,
        2,
        31,
        1,
      ),
      // Everyone matching left before the first answer.
      ('nobody left', {3: empty(0)}, 3, 1, 0, 0),
      // The last ones left while the fallback was out.
      ('gone meanwhile', {3: empty(31), 2: empty(0)}, 3, 1, 0, 0),
      // A server whose total keeps moving: each retry asks a smaller page.
      (
        'moving total',
        {
          5: empty(61),
          3: empty(31),
          2: empty(31),
          1: {
            'users': [wren],
            'total': 1,
          },
        },
        5,
        1,
        1,
        1,
      ),
      // Nobody left by the fourth retry: page 1 all the same.
      (
        'gone by the last retry',
        {
          for (final p in [9, 8, 7, 6]) p: empty(300),
          5: empty(0),
        },
        9,
        1,
        0,
        0,
      ),
      // One that never settles: four retries, then its answer as it stands.
      (
        'never settles',
        {
          for (final p in [9, 8, 7, 6, 5]) p: empty(300),
        },
        9,
        5,
        300,
        0,
      ),
    ]) {
      owui._answers.clear();
      for (final MapEntry(:key, :value) in answers.entries) {
        owui.answerPage(key, 200, value);
      }
      final got = await admin.list(
        AdminUserQuery(accountId: _account, query: 'w', page: asked),
      );
      check(because: name, got.page).equals(page);
      check(because: name, got.total).equals(total);
      check(because: name, got.items).length.equals(rows);
    }
  });

  test('a call asked for another account is refused with nothing sent; an '
      'answer that comes back under another account is dropped', () async {
    for (final call in <Future<Object?> Function()>[
      () => admin.list(const AdminUserQuery(accountId: 'account-riley')),
      () => admin.get(
        const AdminUserRef(accountId: 'account-riley', userId: 'u-nell'),
      ),
      () => admin.setRole(
        const AdminRoleChange(
          accountId: 'account-riley',
          userId: 'u-nell',
          role: AdminRole.user,
        ),
      ),
      () => admin.update(
        const AdminUserEdit(
          accountId: 'account-riley',
          userId: 'u-nell',
          name: 'Nell',
        ),
      ),
      () => admin.setPassword(
        const AdminPasswordChange(
          accountId: 'account-riley',
          userId: 'u-nell',
          password: 'harbour-lantern-42',
        ),
      ),
      () => admin.revokeSessions(
        const AdminUserRef(accountId: 'account-riley', userId: 'u-nell'),
      ),
      () => admin.delete(
        const AdminUserRef(accountId: 'account-riley', userId: 'u-nell'),
      ),
      () => admin.add(
        const AdminUserNew(
          accountId: 'account-riley',
          name: 'Wren Abernathy',
          email: 'wren.abernathy@example.test',
          password: 'harbour-lantern-42',
          role: AdminRole.user,
        ),
      ),
    ]) {
      await expired(call());
    }
    check(owui.asked).isEmpty();

    final held = owui.hold('GET', '/api/v1/users/', 200, {
      'users': [_person('u-nell', 'Nell Brightwater', 'pending')],
      'total': 1,
    });
    final reading = admin.list(const AdminUserQuery(accountId: _account));
    await held.arrived;
    switchAccount();
    held.release();
    await expired(reading);
  });

  test('Approve made: the person is read again and shown as the server has '
      'them', () async {
    owui.answer('POST', '/api/v1/users/u-nell/update', 200, 'not json');
    owui.answer(
      'GET',
      '/api/v1/users/u-nell',
      200,
      _person('u-nell', 'Nell Brightwater', 'user')
        ..['groups'] = [
          {'id': 'g1', 'name': 'Harbour Crew'},
        ]
        ..['is_active'] = true,
    );
    final result = await admin.setRole(
      const AdminRoleChange(
        accountId: _account,
        userId: 'u-nell',
        role: AdminRole.user,
      ),
    );
    check(result.outcome).equals(AdminChangeOutcome.made);
    check(result.detail.user?.role).equals('user');
    check(result.detail.groups.single.name).equals('Harbour Crew');
    check(result.detail.isSelf).isFalse();
    // The account's own person is marked so: the panel offers no change of
    // their own role.
    owui.answer(
      'GET',
      '/api/v1/users/u-avery',
      200,
      _person('u-avery', 'Avery Tester', 'admin'),
    );
    final self = await admin.get(
      const AdminUserRef(accountId: _account, userId: 'u-avery'),
    );
    check(self.isSelf).isTrue();
    check(owui.bodies.single).equals('{"role":"user"}');
  });

  test('Approve on someone deleted meanwhile is refused, and the read back '
      'says they are gone', () async {
    owui.answer('POST', '/api/v1/users/u-gone/update', 400, {
      'detail': 'We could not find what you are looking for',
    });
    owui.answer('GET', '/api/v1/users/u-gone', 400, {'detail': 'x'});
    final result = await admin.setRole(
      const AdminRoleChange(
        accountId: _account,
        userId: 'u-gone',
        role: AdminRole.user,
      ),
    );
    check(result.outcome).equals(AdminChangeOutcome.refused);
    check(result.detail.failure).equals(AdminReadFailure.notFound);
  });

  test('Approve whose answer was cut is not known, asked once, and the '
      'person read back', () async {
    owui.lose('POST', '/api/v1/users/u-nell/update');
    owui.answer(
      'GET',
      '/api/v1/users/u-nell',
      200,
      _person('u-nell', 'Nell Brightwater', 'user'),
    );
    final result = await admin.setRole(
      const AdminRoleChange(
        accountId: _account,
        userId: 'u-nell',
        role: AdminRole.user,
      ),
    );
    check(result.outcome).equals(AdminChangeOutcome.unknown);
    check(result.detail.user?.role).equals('user');
    check(owui.asked.where((r) => r == 'POST /api/v1/users/u-nell/update'))
        .length
        .equals(1);
  });

  test('every change of a person: its outcome by the one rule, the reason '
      'of a refusal, and the person read again after it, asked once', () async {
    final changes =
        <(String, String, String, Future<AdminChangeResult> Function())>[
          (
            'role',
            'POST',
            '/api/v1/users/u-nell/update',
            () => admin.setRole(
              const AdminRoleChange(
                accountId: _account,
                userId: 'u-nell',
                role: AdminRole.admin,
              ),
            ),
          ),
          (
            'name',
            'POST',
            '/api/v1/users/u-nell/update',
            () => admin.update(
              const AdminUserEdit(
                accountId: _account,
                userId: 'u-nell',
                email: 'nell.b@example.test',
              ),
            ),
          ),
          (
            'password',
            'POST',
            '/api/v1/users/u-nell/update',
            () => admin.setPassword(
              const AdminPasswordChange(
                accountId: _account,
                userId: 'u-nell',
                password: 'harbour-lantern-42',
              ),
            ),
          ),
          (
            'sign out',
            'POST',
            '/api/v1/users/u-nell/sessions/revoke',
            () => admin.revokeSessions(
              const AdminUserRef(accountId: _account, userId: 'u-nell'),
            ),
          ),
          (
            'delete',
            'DELETE',
            '/api/v1/users/u-nell',
            () => admin.delete(
              const AdminUserRef(accountId: _account, userId: 'u-nell'),
            ),
          ),
        ];
    final nell = _person('u-nell', 'Nell Brightwater', 'user');
    for (final (name, method, path, change) in changes) {
      for (final (status, body, read, outcome, refusal, failure) in [
        (200, true as Object, 200, AdminChangeOutcome.made, null, null),
        // A made delete reads the person as gone.
        (
          200,
          true,
          400,
          AdminChangeOutcome.made,
          null,
          AdminReadFailure.notFound,
        ),
        (
          400,
          {'detail': 'Uh-oh! This email is already registered.'} as Object,
          200,
          AdminChangeOutcome.refused,
          AdminRefusal.emailTaken,
          null,
        ),
        (
          403,
          {'detail': 'The requested action has been restricted.'},
          200,
          AdminChangeOutcome.refused,
          AdminRefusal.prohibited,
          null,
        ),
        (502, {'detail': 'x'}, 200, AdminChangeOutcome.unknown, null, null),
      ]) {
        final label = '$name $status $read';
        owui.asked.clear();
        owui.answer(method, path, status, body);
        owui.answer(
          'GET',
          '/api/v1/users/u-nell',
          read,
          read == 200 ? nell : {'detail': 'x'},
        );
        final result = await change();
        check(because: label, result.outcome).equals(outcome);
        check(because: label, result.refusal).equals(refusal);
        check(because: label, result.detail.failure).equals(failure);
        check(
          because: label,
          owui.asked,
        ).deepEquals(['$method $path', 'GET /api/v1/users/u-nell']);
      }
    }
  });

  test('a blank password, or an email the server would not read as one, is '
      'refused with nothing sent; a password with spaces around it goes as '
      'given', () async {
    owui.answer(
      'GET',
      '/api/v1/users/u-nell',
      200,
      _person('u-nell', 'Nell Brightwater', 'user'),
    );
    for (final (name, change, refusal)
        in <(String, Future<Object> Function(), AdminRefusal)>[
          (
            'blank password',
            () => admin.setPassword(
              const AdminPasswordChange(
                accountId: _account,
                userId: 'u-nell',
                password: '  ',
              ),
            ),
            AdminRefusal.password,
          ),
          (
            'bad email',
            () => admin.update(
              const AdminUserEdit(
                accountId: _account,
                userId: 'u-nell',
                email: 'not-an-address',
              ),
            ),
            AdminRefusal.invalidEmail,
          ),
          (
            'add, bad email',
            () => admin.add(
              const AdminUserNew(
                accountId: _account,
                name: 'Wren Abernathy',
                email: 'not-an-address',
                password: 'harbour-lantern-42',
                role: AdminRole.user,
              ),
            ),
            AdminRefusal.invalidEmail,
          ),
          (
            'add, blank password',
            () => admin.add(
              const AdminUserNew(
                accountId: _account,
                name: 'Wren Abernathy',
                email: 'wren@example.test',
                password: '',
                role: AdminRole.user,
              ),
            ),
            AdminRefusal.password,
          ),
        ]) {
      owui.asked.clear();
      final result = await change();
      final (outcome, why) = switch (result) {
        AdminChangeResult r => (r.outcome, r.refusal),
        AdminAddResult r => (r.outcome, r.refusal),
        _ => throw StateError(name),
      };
      check(because: name, outcome).equals(AdminChangeOutcome.refused);
      check(because: name, why).equals(refusal);
      check(
        because: name,
        owui.asked.where((r) => !r.startsWith('GET')),
      ).isEmpty();
    }
    owui.answer('POST', '/api/v1/users/u-nell/update', 200, true);
    owui.bodies.clear();
    final made = await admin.setPassword(
      const AdminPasswordChange(
        accountId: _account,
        userId: 'u-nell',
        password: ' harbour lantern ',
      ),
    );
    check(made.outcome).equals(AdminChangeOutcome.made);
    check(owui.bodies.single).equals('{"password":" harbour lantern "}');
  });

  // An invented group stored with a permission key this app doesn't know.
  Map<String, Object?> group(
    String id, {
    int updatedAt = 100,
    Object share = 'members',
  }) => {
    'id': id,
    'name': 'Night Shift',
    'description': 'Overnight crew',
    'parent_group_id': 'g-harbour',
    'data': {
      'config': {
        'share': share,
        'default_models': ['model-lark'],
      },
      'badge': 'harbour',
    },
    'permissions': {
      'chat': {'temporary_enforced': true},
      'features': {'some_future_switch': true},
    },
    'member_count': 2,
    'updated_at': updatedAt,
  };

  test('a group edit reads the group first, sends only what changed with '
      'the name and description as just read, permissions only when a '
      'switch changed, and is refused with nothing sent if the group '
      'changed since', () async {
    owui.answer('GET', '/api/v1/groups/id/g-night', 200, group('g-night'));
    owui.answer('POST', '/api/v1/groups/id/g-night/update', 200, true);
    // The server's group after the write, as the result must show it.
    owui.answerAfter(
      'POST /api/v1/groups/id/g-night/update',
      'GET',
      '/api/v1/groups/id/g-night',
      200,
      group('g-night', share: false),
    );
    owui.bodies.clear();
    final made = await admin.updateGroup(
      const AdminGroupEdit(
        accountId: _account,
        groupId: 'g-night',
        seenUpdatedAt: 100,
        share: AdminGroupShare.noOne,
      ),
    );
    check(made.outcome).equals(AdminChangeOutcome.made);
    check(made.detail?.group?.share).equals(AdminGroupShare.noOne);
    final sent = jsonDecode(owui.bodies.single) as Map<String, Object?>;
    // The group's other data goes back as read (Open WebUI 0.11 writes the
    // column whole).
    check(sent).deepEquals({
      'name': 'Night Shift',
      'description': 'Overnight crew',
      'data': {
        'config': {'share': false, 'default_models': <String>['model-lark']},
        'badge': 'harbour',
      },
    });
    check(sent.containsKey('permissions')).isFalse();
    check(sent.containsKey('parent_group_id')).isFalse();
    // A switch changed: only it is written into the permissions as read; a
    // key this app doesn't know goes back as it was, and nothing is filled
    // in (a sparse group stays sparse).
    owui.answer('GET', '/api/v1/groups/id/g-night', 200, group('g-night'));
    owui.bodies.clear();
    await admin.updateGroup(
      const AdminGroupEdit(
        accountId: _account,
        groupId: 'g-night',
        seenUpdatedAt: 100,
        permissionChanges: [
          AdminPermissionChange(
            section: 'workspace',
            key: 'tools',
            value: true,
          ),
          AdminPermissionChange(
            section: 'chat',
            key: 'temporary_enforced',
            value: false,
          ),
        ],
      ),
    );
    final granted = jsonDecode(owui.bodies.single) as Map<String, Object?>;
    check(granted['permissions']).isA<Map<String, Object?>>().deepEquals({
      'chat': {'temporary_enforced': false},
      'features': {'some_future_switch': true},
      'workspace': {'tools': true},
    });
    check(granted['name']).equals('Night Shift');
    // Moved to the top level: the parent is sent, as null.
    owui.bodies.clear();
    await admin.updateGroup(
      const AdminGroupEdit(
        accountId: _account,
        groupId: 'g-night',
        seenUpdatedAt: 100,
        move: true,
      ),
    );
    final moved = jsonDecode(owui.bodies.single) as Map<String, Object?>;
    check(moved.containsKey('parent_group_id')).isTrue();
    check(moved['parent_group_id']).isNull();
    // Changed elsewhere since editing began: refused, nothing sent.
    owui.answer(
      'GET',
      '/api/v1/groups/id/g-night',
      200,
      group('g-night', updatedAt: 101),
    );
    owui.asked.clear();
    final stale = await admin.updateGroup(
      const AdminGroupEdit(
        accountId: _account,
        groupId: 'g-night',
        seenUpdatedAt: 100,
        name: 'Night Crew',
      ),
    );
    check(stale.outcome).equals(AdminChangeOutcome.refused);
    check(stale.refusal).equals(AdminRefusal.changedElsewhere);
    check(owui.asked.where((r) => r.startsWith('POST'))).isEmpty();
    // The group couldn't be read before saving: refused as nothing sent,
    // never as the server refusing it.
    owui.lose('GET', '/api/v1/groups/id/g-night');
    owui.asked.clear();
    final unread = await admin.updateGroup(
      const AdminGroupEdit(
        accountId: _account,
        groupId: 'g-night',
        seenUpdatedAt: 100,
        name: 'Night Crew',
      ),
    );
    check(unread.outcome).equals(AdminChangeOutcome.refused);
    check(unread.refusal).equals(AdminRefusal.notSent);
    check(unread.detail?.failure).equals(AdminReadFailure.unreachable);
    check(owui.asked.where((r) => r.startsWith('POST'))).isEmpty();
  });

  test('a group\'s permissions are read as the editor draws them: its own '
      'switches, what the defaults and its parents grant, at the updatedAt '
      'read; what it can reach is read from the same preview', () async {
    owui.answer('GET', '/api/v1/groups/id/g-night', 200, group('g-night'));
    owui.answer('GET', '/api/v1/groups/id/g-night/preview', 200, {
      'inherited_permissions': {
        'workspace': {'tools': true, 'models': false},
        'features': {'notes': true},
      },
      'models': {
        'items': [
          {'id': 'm-lantern', 'name': 'Lantern 8B'},
        ],
        'total': 5,
      },
      'tools': {'items': <Object?>[], 'total': 2},
    });
    const night = AdminGroupKey(accountId: _account, groupId: 'g-night');
    final access = await admin.groupAccess(night);
    check(access).equals(
      const AdminGroupAccess(
        accountId: _account,
        groupId: 'g-night',
        models: AdminAccessList(
          items: [AdminAccessItem(id: 'm-lantern', name: 'Lantern 8B')],
          total: 5,
        ),
        tools: AdminAccessList(total: 2),
      ),
    );
    owui.answer('GET', '/api/v1/users/default/permissions', 200, {
      'workspace': {'tools': false, 'models': false},
      'features': {'notes': true, 'api_keys': false},
    });
    final read = await admin.groupPermissions(
      const AdminGroupKey(accountId: _account, groupId: 'g-night'),
    );
    check(read.failure).isNull();
    check(read.updatedAt).equals(100);
    String row(AdminPermission p) =>
        '${p.section}.${p.key} own=${p.own} granted=${p.granted} '
        'sensitive=${p.sensitive}';
    check(read.entries.map(row).toList()).deepEquals([
      'workspace.tools own=null granted=true sensitive=true',
      'workspace.models own=null granted=false sensitive=false',
      'chat.temporary_enforced own=true granted=false sensitive=false',
      'features.notes own=null granted=true sensitive=false',
      'features.api_keys own=null granted=false sensitive=true',
      'features.some_future_switch own=true granted=false sensitive=false',
    ]);
    // The group gone, or a read failing, is said, never drawn as nothing.
    owui.answer('GET', '/api/v1/groups/id/g-night/preview', 404, {
      'detail': "We could not find what you're looking for :/",
    });
    final gone = await admin.groupPermissions(
      const AdminGroupKey(accountId: _account, groupId: 'g-night'),
    );
    check(gone.failure).equals(AdminReadFailure.notFound);
    check(gone.entries).isEmpty();
    check(
      (await admin.groupAccess(night)).failure,
    ).equals(AdminReadFailure.notFound);
    owui.lose('GET', '/api/v1/groups/id/g-night/preview');
    check(
      (await admin.groupAccess(night)).failure,
    ).equals(AdminReadFailure.unreachable);
    owui.lose('GET', '/api/v1/users/default/permissions');
    owui.answer('GET', '/api/v1/groups/id/g-night/preview', 200, {
      'inherited_permissions': <String, Object?>{},
    });
    final lost = await admin.groupPermissions(
      const AdminGroupKey(accountId: _account, groupId: 'g-night'),
    );
    check(lost.failure).equals(AdminReadFailure.unreachable);
    // A switch whose server feature is off isn't drawn, by the server's
    // `/api/config` as each read finds it: turned back on, the next read
    // shows it. The audio reads a full config refresh adds never answer
    // here, and the permissions don't wait for them.
    owui.answer('GET', '/api/v1/users/default/permissions', 200, {
      'features': {'notes': true, 'web_search': true},
    });
    owui.answer('GET', '/api/v1/groups/id/g-night/preview', 200, {
      'inherited_permissions': <String, Object?>{},
    });
    owui.hold('GET', '/api/v1/audio/config', 200, <String, Object?>{});
    owui.hold('GET', '/api/v1/audio/voices', 200, <String, Object?>{});
    Future<Iterable<String>> drawn() async => (await admin.groupPermissions(
      const AdminGroupKey(accountId: _account, groupId: 'g-night'),
    )).entries.map((e) => '${e.section}.${e.key}');
    Map<String, Object?> config({required bool webSearch}) => {
      'version': '0.13.5',
      'features': {'enable_web_search': webSearch},
    };
    // Before any `/api/config` read answers, the app's config decides.
    _Config.served = const BackendConfig(
      serverId: _account,
      enableWebSearch: false,
    );
    container.invalidate(backendConfigProvider);
    owui.lose('GET', '/api/config');
    check(await drawn()).not((it) => it.contains('features.web_search'));
    owui.answer('GET', '/api/config', 200, config(webSearch: false));
    check(await drawn()).not((it) => it.contains('features.web_search'));
    owui.answer('GET', '/api/config', 200, config(webSearch: true));
    check(await drawn()).contains('features.web_search');
    // Each flag the web hides a switch by, as the config reports it.
    owui.answer('GET', '/api/config', 200, {
      'version': '0.13.5',
      'features': {'enable_web_search': true, 'enable_notes': false},
    });
    check(await drawn()).not((it) => it.contains('features.notes'));
    owui.answer('GET', '/api/config', 200, config(webSearch: true));
    check(await drawn()).contains('features.notes');
    // `/api/config` not read again: the flags last read stand, not the
    // app's older config (which still says off).
    owui.lose('GET', '/api/config');
    check(await drawn()).contains('features.web_search');
    // The same account signed in again: its flags last read stand.
    switchAccount();
    check(await drawn()).contains('features.web_search');
    // Another account on the same server reads its own; back with a read
    // that fails, the first still has the flags last read for it, not the
    // app's config.
    final avery = api;
    void signInAs(ApiService next) {
      api = next;
      epoch = Object();
      container
        ..invalidate(apiServiceProvider)
        ..invalidate(openWebUiAuthSessionEpochProvider);
    }

    final blake = ApiService(
      serverConfig: const ServerConfig(
        id: 'account-blake',
        name: 'Harbour',
        url: 'https://owui.example.test',
      ),
      workerManager: WorkerManager(),
    );
    blake.dio.httpClientAdapter = owui;
    blake.updateAuthToken('blake-token');
    signInAs(blake);
    owui.answer('GET', '/api/config', 200, config(webSearch: false));
    check(
      (await admin.groupPermissions(
        const AdminGroupKey(accountId: 'account-blake', groupId: 'g-night'),
      )).entries.map((e) => '${e.section}.${e.key}'),
    ).not((it) => it.contains('features.web_search'));
    signInAs(avery);
    owui.lose('GET', '/api/config');
    check(await drawn()).contains('features.web_search');
    // A config read asked for one account that answers after another has
    // signed in and read its own leaves the newer account's flags alone.
    final slow = owui.hold('GET', '/api/config', 200, config(webSearch: true));
    final first = drawn().then<Object?>((_) => null, onError: (Object e) => e);
    await slow.arrived;
    switchAccount();
    owui.answer('GET', '/api/config', 200, config(webSearch: false));
    check(await drawn()).not((it) => it.contains('features.web_search'));
    slow.release();
    check(await first).isA<RpcError>();
    _Config.served = const BackendConfig(
      serverId: _account,
      enableWebSearch: true,
    );
    container.invalidate(backendConfigProvider);
    owui.lose('GET', '/api/config');
    check(await drawn()).not((it) => it.contains('features.web_search'));
  });

  test('the defaults are read with a version and the stock values; a save '
      'writes only the switches changed into the defaults read just before '
      'it and sends every section, and is refused with nothing sent if '
      'they changed since or could not be read', () async {
    Map<String, Object?> defaults({bool edit = true}) => {
      'workspace': {'tools': false},
      'sharing': {'public_models': false},
      'access_grants': {'allow_users': true},
      'chat': {'edit': edit, 'controls': true},
      'features': {'notes': true, 'web_search': true},
      'settings': {'interface': true},
    };
    const path = '/api/v1/users/default/permissions';
    owui.answer('GET', path, 200, defaults());
    owui.answer('GET', '$path/defaults', 200, defaults());
    owui.answer('GET', '/api/config', 200, {
      'version': '0.13.5',
      'features': {'enable_web_search': false},
    });
    const query = AdminDefaultPermissionsQuery(accountId: _account);
    final read = await admin.defaultPermissions(query);
    check(read.failure).isNull();
    check(read.version).equals(openWebUiPermissionsVersion(defaults()));
    check(read.entries.map((e) => '${e.section}.${e.key}=${e.own}')).deepEquals([
      'workspace.tools=false',
      'sharing.public_models=false',
      'access_grants.allow_users=true',
      'chat.edit=true',
      'chat.controls=true',
      'features.notes=true',
      'settings.interface=true',
    ]);
    check(read.entries.where((e) => e.granted)).isEmpty();
    check(
      read.stock.map((c) => '${c.section}.${c.key}=${c.value}'),
    ).not((it) => it.contains('features.web_search=true'));
    check(read.stock).length.equals(7);
    // The stock values not read: the defaults and their version still are,
    // with no stock (so no Reset). Not an admin any more: the whole read
    // says so.
    owui.answer('GET', '$path/defaults', 500, {'detail': 'busy'});
    final noStock = await admin.defaultPermissions(query);
    check(noStock.failure).isNull();
    check(noStock.version).equals(read.version);
    check(noStock.entries).length.equals(read.entries.length);
    check(noStock.stock).isEmpty();
    owui.answer('GET', '$path/defaults', 200, defaults());
    AdminDefaultPermissionsEdit edit(int seen) => AdminDefaultPermissionsEdit(
      accountId: _account,
      seenVersion: seen,
      permissionChanges: const [
        AdminPermissionChange(section: 'chat', key: 'edit', value: false),
      ],
    );
    // Made: every section sent, only chat.edit changed, then read back.
    owui.bodies.clear();
    owui.answer('POST', path, 200, defaults(edit: false));
    final made = await admin.saveDefaultPermissions(edit(read.version));
    check(made.outcome).equals(AdminChangeOutcome.made);
    check(owui.bodies).length.equals(1);
    check(jsonDecode(owui.bodies.single) as Map).deepEquals(
      defaults(edit: false),
    );
    check(made.read?.version).isNotNull();
    // Changed elsewhere since editing began: nothing sent.
    owui.answer('GET', path, 200, defaults(edit: false));
    owui.asked.clear();
    final stale = await admin.saveDefaultPermissions(edit(read.version));
    check(stale.outcome).equals(AdminChangeOutcome.refused);
    check(stale.refusal).equals(AdminRefusal.changedElsewhere);
    check(owui.asked).not((it) => it.contains('POST $path'));
    check(stale.read?.version).equals(
      openWebUiPermissionsVersion(defaults(edit: false)),
    );
    // Not read: nothing sent, and the answer says so.
    owui.lose('GET', path);
    owui.asked.clear();
    final unread = await admin.saveDefaultPermissions(edit(read.version));
    check(unread.refusal).equals(AdminRefusal.notSent);
    check(owui.asked).not((it) => it.contains('POST $path'));
    // The stock read learning the admin role is gone: the whole read says
    // so, not the defaults without stock.
    owui.answer('GET', path, 200, defaults());
    owui.answer('GET', '$path/defaults', 401, {'detail': 'not permitted'});
    owui.answer('GET', '/api/v1/auths/', 200, {'id': 'u-avery', 'role': 'user'});
    final demoted = await admin.defaultPermissions(query);
    check(demoted.failure).equals(AdminReadFailure.notAdmin);
    check(demoted.entries).isEmpty();
  });

  const settingsPath = '/api/v1/auths/admin/config';
  // The admin config as 0.13.5 answers it (`routers/auths.py`
  // `ADMIN_CONFIG_KEYS`), invented values.
  Map<String, Object?> adminConfig({
    bool signup = false,
    String role = 'pending',
    Object? email,
    String jwt = '4w',
  }) => {
    'ENABLE_MFA': true,
    'MFA_ALLOW_OAUTH_BYPASS': false,
    'MFA_ALLOW_TRUSTED_HEADER_BYPASS': false,
    'SHOW_ADMIN_DETAILS': false,
    'ADMIN_EMAIL': email,
    'WEBUI_URL': 'https://owui.example.test',
    'ENABLE_LOGIN_FORM': true,
    'ENABLE_SIGNUP': signup,
    'DEFAULT_USER_ROLE': role,
    'DEFAULT_GROUP_ID': '',
    'DEFAULT_INTERFACE_SETTINGS': {'theme': 'dark'},
    'I18N': <String, Object?>{},
    'JWT_EXPIRES_IN': jwt,
    'PENDING_USER_OVERLAY_TITLE': null,
    'PENDING_USER_OVERLAY_CONTENT': null,
  };
  void answerSettingsGroups() {
    owui.answer('GET', '/api/v1/groups/', 200, [
      group('g-night'),
      {...group('g-anchor'), 'name': 'anchor watch'},
    ]);
  }

  AdminSettingsEdit settingsEdit(Map<String, (Object, Object)> changes) =>
      AdminSettingsEdit(
        accountId: _account,
        changes: [
          for (final MapEntry(:key, value: (value, seen)) in changes.entries)
            AdminSettingChange(
              key: key,
              value: value is bool
                  ? AdminSettingValue(flag: value)
                  : AdminSettingValue(text: value as String),
              seen: seen is bool
                  ? AdminSettingValue(flag: seen)
                  : AdminSettingValue(text: seen as String),
            ),
        ],
      );
  List<String> postedSettings() => [
    for (final b in owui.bodies)
      if (b.contains('ENABLE_SIGNUP')) b,
  ];

  test('the settings are read as the page draws them, with the value that '
      'asks first and the groups by name; refused from a server older '
      'than 0.12, as groups are', () async {
    answerSettingsGroups();
    owui.answer(
      'GET',
      settingsPath,
      200,
      adminConfig(email: 'office@example.test'),
    );
    final read = await admin.settings(
      const AdminSettingsQuery(accountId: _account),
    );
    check(read.failure).isNull();
    check(read.settings.map((s) => s.key)).deepEquals([
      'ENABLE_SIGNUP',
      'DEFAULT_USER_ROLE',
      'DEFAULT_GROUP_ID',
      'PENDING_USER_OVERLAY_TITLE',
      'PENDING_USER_OVERLAY_CONTENT',
      'SHOW_ADMIN_DETAILS',
      'ADMIN_EMAIL',
      'WEBUI_URL',
    ]);
    check(read.settings.first).equals(
      const AdminSetting(
        key: 'ENABLE_SIGNUP',
        value: AdminSettingValue(flag: false),
        asksWhen: AdminSettingValue(flag: true),
      ),
    );
    check(read.settings[1].asksWhen)
        .equals(const AdminSettingValue(text: 'admin'));
    check(read.settings[3].value).equals(const AdminSettingValue(text: ''));
    check(read.groups.map((g) => g.name))
        .deepEquals(['anchor watch', 'Night Shift']);
    // Turning Channels or Encrypted Channels off asks first whatever the
    // other holds: the other can change elsewhere before Save.
    for (final (channels, encrypted) in [
      (true, true),
      (true, false),
      (false, true),
      (false, false),
    ]) {
      owui.answer('GET', settingsPath, 200, {
        ...adminConfig(),
        'ENABLE_CHANNELS': channels,
        'ENABLE_ENCRYPTED_CHANNELS': encrypted,
      });
      final read = await admin.settings(
        const AdminSettingsQuery(accountId: _account),
      );
      check(
        because: 'channels $channels, encrypted $encrypted',
        {
          for (final s in read.settings)
            if (s.key.contains('CHANNELS')) s.key: s.asksWhen,
        },
      ).deepEquals({
        'ENABLE_CHANNELS': const AdminSettingValue(flag: false),
        'ENABLE_ENCRYPTED_CHANNELS': const AdminSettingValue(flag: false),
      });
    }
    groupsOffered = false;
    container.invalidate(openWebUiAdminGroupsOfferedProvider);
    owui.asked.clear();
    await check(
      admin.settings(const AdminSettingsQuery(accountId: _account)),
    ).throws<RpcError>(
      (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported),
    );
    check(owui.asked).isEmpty();
  });

  test('a save carries every field of a read made just before it, as read, '
      'with only the changes, and never the two-step policy or the '
      'translations; the read after tells it was made; the log names the '
      'settings, never a value', () async {
    answerSettingsGroups();
    // Changed elsewhere since the page was read: the token lifetime, which
    // this save didn't touch. It goes back as the server now holds it.
    final fresh = adminConfig(jwt: '1d');
    owui.answer('GET', settingsPath, 200, fresh);
    owui.answer('POST', settingsPath, 200, {
      ...fresh,
      'sessions_revoked': false,
    });
    final after = adminConfig(
      signup: true,
      role: 'user',
      email: 'office@example.test',
      jwt: '1d',
    );
    owui.answerAfter('POST $settingsPath', 'GET', settingsPath, 200, after);
    owui.bodies.clear();
    final result = await admin.saveSettings(
      settingsEdit({
        'ENABLE_SIGNUP': (true, false),
        'DEFAULT_USER_ROLE': ('user', 'pending'),
        'ADMIN_EMAIL': ('office@example.test', ''),
      }),
    );
    check(result.outcome).equals(AdminSettingsOutcome.made);
    check(result.notStored).isEmpty();
    check(result.notKnown).isEmpty();
    final sent = jsonDecode(postedSettings().single) as Map<String, Object?>;
    check(sent).deepEquals({
      for (final MapEntry(:key, :value) in fresh.entries)
        if (!{
          'ENABLE_MFA',
          'MFA_ALLOW_OAUTH_BYPASS',
          'MFA_ALLOW_TRUSTED_HEADER_BYPASS',
          'I18N',
        }.contains(key))
          key: value,
      'ENABLE_SIGNUP': true,
      'DEFAULT_USER_ROLE': 'user',
      'ADMIN_EMAIL': 'office@example.test',
    });
    check(
      result.read?.settings.singleWhere((s) => s.key == 'ENABLE_SIGNUP').value,
    ).equals(const AdminSettingValue(flag: true));
    final logged = records.lines.join('\n');
    check(logged).contains('ADMIN_EMAIL');
    check(logged).not((it) => it.contains('office@example.test'));
  });

  test('a changed setting the server holds another value for refuses the '
      'save with nothing sent, naming it, with the settings as read', () async {
    answerSettingsGroups();
    owui.answer('GET', settingsPath, 200, adminConfig(signup: true));
    owui.asked.clear();
    final result = await admin.saveSettings(
      settingsEdit({
        'ENABLE_SIGNUP': (false, false),
        'DEFAULT_USER_ROLE': ('user', 'pending'),
      }),
    );
    check(result.outcome).equals(AdminSettingsOutcome.refused);
    check(result.refusal).equals(AdminRefusal.changedElsewhere);
    check(result.changedElsewhere).deepEquals(['ENABLE_SIGNUP']);
    check(owui.asked).not((it) => it.contains('POST $settingsPath'));
    check(result.read?.settings.first.value)
        .equals(const AdminSettingValue(flag: true));
  });

  test(
    'a value the server answered for but did not keep is not stored; '
    'one whose answer never came is made if the read after shows it, '
    'else not known; with no read after, every change is not known',
    () async {
      answerSettingsGroups();
      // The server skips a default role it doesn't take, answering 200.
      owui.answer('GET', settingsPath, 200, adminConfig());
      owui.answer('POST', settingsPath, 200, adminConfig());
      final skipped = await admin.saveSettings(
        settingsEdit({
          'DEFAULT_USER_ROLE': ('user', 'pending'),
          'SHOW_ADMIN_DETAILS': (true, false),
        }),
      );
      check(skipped.outcome).equals(AdminSettingsOutcome.notStored);
      check(skipped.notStored)
          .deepEquals(['DEFAULT_USER_ROLE', 'SHOW_ADMIN_DETAILS']);
      // Cut off, and the read after shows it: made.
      owui.lose('POST', settingsPath);
      owui.answerAfter(
        'GET $settingsPath',
        'GET',
        settingsPath,
        200,
        adminConfig(role: 'user'),
      );
      final landed = await admin.saveSettings(
        settingsEdit({'DEFAULT_USER_ROLE': ('user', 'pending')}),
      );
      check(landed.outcome).equals(AdminSettingsOutcome.made);
      // Cut off, and the read after doesn't show it: not known, never
      // refused.
      owui.answer('GET', settingsPath, 200, adminConfig());
      owui.lose('POST', settingsPath);
      final cut = await admin.saveSettings(
        settingsEdit({'DEFAULT_USER_ROLE': ('user', 'pending')}),
      );
      check(cut.outcome).equals(AdminSettingsOutcome.unknown);
      check(cut.notKnown).deepEquals(['DEFAULT_USER_ROLE']);
      check(cut.refusal).isNull();
      // Answered, but the read after fails: not known either.
      owui.answer('GET', settingsPath, 200, adminConfig());
      owui.answer('POST', settingsPath, 200, adminConfig(role: 'user'));
      owui.answerAfter('POST $settingsPath', 'GET', settingsPath, 500, {
        'detail': 'busy',
      });
      final unread = await admin.saveSettings(
        settingsEdit({'DEFAULT_USER_ROLE': ('user', 'pending')}),
      );
      check(unread.outcome).equals(AdminSettingsOutcome.unknown);
      check(unread.notKnown).deepEquals(['DEFAULT_USER_ROLE']);
      check(unread.read).isNull();
    },
  );

  test(
    'a groups read that fails never throws away a config that was read: '
    'the page and a made save carry the config, the groups said unread',
    () async {
      owui.answer('GET', '/api/v1/groups/', 500, {'detail': 'busy'});
      owui.answer('GET', settingsPath, 200, adminConfig());
      final read = await admin.settings(
        const AdminSettingsQuery(accountId: _account),
      );
      check(read.failure).isNull();
      check(
        read.settings.first.value,
      ).equals(const AdminSettingValue(flag: false));
      check(read.groups).isEmpty();
      check(read.groupsUnread).isTrue();
      // The write and the config read after it succeed; the groups read
      // after that fails: made, with the values the server now holds.
      owui.answer('POST', settingsPath, 200, adminConfig(signup: true));
      owui.answerAfter(
        'POST $settingsPath',
        'GET',
        settingsPath,
        200,
        adminConfig(signup: true),
      );
      final saved = await admin.saveSettings(
        settingsEdit({'ENABLE_SIGNUP': (true, false)}),
      );
      check(saved.outcome).equals(AdminSettingsOutcome.made);
      check(saved.read?.failure).isNull();
      check(
        saved.read?.settings.first.value,
      ).equals(const AdminSettingValue(flag: true));
      check(saved.read?.groupsUnread).equals(true);
      // The admin role gone under the groups read: the whole answer says so.
      owui.answer('GET', '/api/v1/groups/', 401, {'detail': 'not permitted'});
      owui.answer('GET', '/api/v1/auths/', 200, {
        'id': 'u-avery',
        'role': 'user',
      });
      final demoted = await admin.settings(
        const AdminSettingsQuery(accountId: _account),
      );
      check(demoted.failure).equals(AdminReadFailure.notAdmin);
      check(demoted.settings).isEmpty();
    },
  );

  test(
    'no groups request goes to a server that became known to be older than '
    '0.12 during the config read; a save made there stays made',
    () async {
      answerSettingsGroups();
      var held = owui.hold('GET', settingsPath, 200, adminConfig());
      final reading = admin.settings(
        const AdminSettingsQuery(accountId: _account),
      );
      await held.arrived;
      groupsOffered = false;
      container.invalidate(openWebUiAdminGroupsOfferedProvider);
      owui.asked.clear();
      held.release();
      final read = await reading;
      check(owui.asked).not((it) => it.contains('GET /api/v1/groups/'));
      check(read.groupsUnread).isTrue();
      check(read.settings).isNotEmpty();
      // A save: the version becomes known while the write is out; the
      // groups aren't asked after it, and the outcome stays made.
      groupsOffered = true;
      container.invalidate(openWebUiAdminGroupsOfferedProvider);
      owui.answer('GET', settingsPath, 200, adminConfig());
      held = owui.hold('POST', settingsPath, 200, adminConfig(signup: true));
      owui.answerAfter(
        'POST $settingsPath',
        'GET',
        settingsPath,
        200,
        adminConfig(signup: true),
      );
      final saving = admin.saveSettings(
        settingsEdit({'ENABLE_SIGNUP': (true, false)}),
      );
      await held.arrived;
      groupsOffered = false;
      container.invalidate(openWebUiAdminGroupsOfferedProvider);
      owui.asked.clear();
      held.release();
      final saved = await saving;
      check(saved.outcome).equals(AdminSettingsOutcome.made);
      check(owui.asked).not((it) => it.contains('GET /api/v1/groups/'));
      check(
        saved.read?.settings.first.value,
      ).equals(const AdminSettingValue(flag: true));
    },
  );

  test(
    'Check Again reads the config and answers by core\'s rule, setting by '
    'setting, writing nothing: an email stored trimmed is as sent, a title '
    'held without its outer spaces is not',
    () async {
      answerSettingsGroups();
      owui.answer('GET', settingsPath, 200, {
        ...adminConfig(email: 'office@example.test'),
        'PENDING_USER_OVERLAY_TITLE': 'Welcome',
      });
      owui.asked.clear();
      final checked = await admin.checkSettings(
        settingsEdit({
          'ADMIN_EMAIL': (' office@example.test ', ''),
          'PENDING_USER_OVERLAY_TITLE': (' Welcome ', ''),
        }),
      );
      check(checked.outcome).equals(AdminSettingsOutcome.notStored);
      check(checked.notStored).deepEquals(['PENDING_USER_OVERLAY_TITLE']);
      check(checked.read?.failure).isNull();
      check(owui.asked).not((it) => it.contains('POST $settingsPath'));
      // All as sent: made.
      final all = await admin.checkSettings(
        settingsEdit({'ADMIN_EMAIL': (' office@example.test ', '')}),
      );
      check(all.outcome).equals(AdminSettingsOutcome.made);
      // Not read: nothing is known.
      owui.answer('GET', settingsPath, 500, {'detail': 'busy'});
      final unread = await admin.checkSettings(
        settingsEdit({'ADMIN_EMAIL': (' office@example.test ', '')}),
      );
      check(unread.outcome).equals(AdminSettingsOutcome.refused);
      check(unread.refusal).equals(AdminRefusal.notSent);
    },
  );

  test('nothing is sent when the read before fails, when a value is not '
      'one the server takes, or when another account comes in during the '
      'read before', () async {
    answerSettingsGroups();
    owui.answer('GET', settingsPath, 500, {'detail': 'busy'});
    owui.asked.clear();
    final unread = await admin.saveSettings(
      settingsEdit({'ENABLE_SIGNUP': (true, false)}),
    );
    check(unread.refusal).equals(AdminRefusal.notSent);
    owui.answer('GET', settingsPath, 200, adminConfig());
    final bad = await admin.saveSettings(
      settingsEdit({'DEFAULT_USER_ROLE': ('owner', 'pending')}),
    );
    check(bad.refusal).equals(AdminRefusal.other);
    final email = await admin.saveSettings(
      settingsEdit({'ADMIN_EMAIL': ('harbour office', '')}),
    );
    check(email.refusal).equals(AdminRefusal.invalidEmail);
    final mfa = await admin.saveSettings(
      settingsEdit({'ENABLE_MFA': (false, true)}),
    );
    check(mfa.refusal).equals(AdminRefusal.other);
    check(owui.asked).not((it) => it.contains('POST $settingsPath'));
    final held = owui.hold('GET', settingsPath, 200, adminConfig());
    final saving = admin.saveSettings(
      settingsEdit({'ENABLE_SIGNUP': (true, false)}),
    );
    await held.arrived;
    switchAccount();
    held.release();
    await expired(saving);
    check(owui.asked).not((it) => it.contains('POST $settingsPath'));
  });

  test('a members page past the last, after members left, comes back as '
      'the last page there is', () async {
    const path = '/api/v1/groups/id/g-night/members';
    Map<String, Object?> members(int count) => {
      'items': [
        for (var i = 0; i < count; i++)
          {
            'id': 'u-$i',
            'name': 'Crew $i',
            'email': 'crew$i@example.test',
            'role': 'user',
            'membership_type': 'direct',
            'via_group_ids': <String>[],
          },
      ],
      'total': 30,
      'counts': {'direct': 30, 'inherited': 0},
    };
    owui.answerAt(path, 2, 200, members(0));
    owui.answerAt(path, 1, 200, members(30));
    final page = await admin.groupMembers(
      const AdminGroupMembersQuery(
        accountId: _account,
        groupId: 'g-night',
        page: 2,
      ),
    );
    check(page.page).equals(1);
    check(page.items).length.equals(30);
    // Nobody left at all: page 1, never an empty page 2.
    owui.answerAt(path, 2, 200, {
      'items': <Object>[],
      'total': 0,
      'counts': {'direct': 0, 'inherited': 0},
    });
    final none = await admin.groupMembers(
      const AdminGroupMembersQuery(
        accountId: _account,
        groupId: 'g-night',
        page: 2,
      ),
    );
    check(none.page).equals(1);
    check(none.total).equals(0);
  });

  test('a group call that waited behind another change, or on its own '
      'read, is refused with nothing more sent if the server became known '
      'to be older than 0.12 meanwhile', () async {
    owui.answer('GET', '/api/v1/groups/id/g-night', 200, group('g-night'));
    owui.answer('GET', '/api/v1/groups/id/g-night/export', 200, {
      'id': 'g-night',
      'user_ids': ['u-wren'],
    });
    final held = owui.hold(
      'POST',
      '/api/v1/groups/id/g-night/users/add',
      200,
      true,
    );
    final first = admin.addGroupMembers(
      const AdminGroupMemberChange(
        accountId: _account,
        groupId: 'g-night',
        userIds: ['u-wren'],
      ),
    );
    await held.arrived;
    // Each outcome is caught as it comes (an error before anyone listens
    // would be unhandled).
    Future<Object?> outcome(Future<Object?> call) =>
        call.then<Object?>((_) => null, onError: (Object e) => e);
    final second = outcome(
      admin.removeGroupMembers(
        const AdminGroupMemberChange(
          accountId: _account,
          groupId: 'g-night',
          userIds: ['u-wren'],
        ),
      ),
    );
    final read = outcome(
      admin.groupMembers(
        const AdminGroupMembersQuery(accountId: _account, groupId: 'g-night'),
      ),
    );
    // The server's version becomes known while they wait.
    groupsOffered = false;
    container.invalidate(openWebUiAdminGroupsOfferedProvider);
    held.release();
    await first;
    owui.asked.clear();
    for (final call in <Future<Object?>>[second, read]) {
      final error = await call;
      check(error).isA<RpcError>().has((e) => e.code, 'code').equals(
        ConduitErrorCodes.unsupported,
      );
    }
    check(owui.asked).isEmpty();
    // A permissions read learning it while its group read is out asks
    // nothing more.
    groupsOffered = true;
    container.invalidate(openWebUiAdminGroupsOfferedProvider);
    final groupRead = owui.hold(
      'GET',
      '/api/v1/groups/id/g-night',
      200,
      group('g-night'),
    );
    final permissions = outcome(
      admin.groupPermissions(
        const AdminGroupKey(accountId: _account, groupId: 'g-night'),
      ),
    );
    await groupRead.arrived;
    groupsOffered = false;
    container.invalidate(openWebUiAdminGroupsOfferedProvider);
    owui.asked.clear();
    groupRead.release();
    check(await permissions).isA<RpcError>().has((e) => e.code, 'code').equals(
      ConduitErrorCodes.unsupported,
    );
    check(owui.asked).isEmpty();
  });

  test('an admin demoted while an add is checked: the add stays made, and '
      'the demotion is learned and said', () async {
    owui.answer('POST', '/api/v1/groups/id/g-new/users/add', 200, true);
    owui.answer('GET', '/api/v1/groups/id/g-new', 200, group('g-new'));
    owui.answer('GET', '/api/v1/groups/id/g-new/export', 401, {
      'detail': 'not permitted',
    });
    owui.answer('GET', '/api/v1/auths/', 200, {'id': 'u-avery', 'role': 'user'});
    final added = await admin.addGroupMembers(
      const AdminGroupMemberChange(
        accountId: _account,
        groupId: 'g-new',
        userIds: ['u-wren'],
      ),
    );
    check(added.outcome).equals(AdminChangeOutcome.made);
    check(added.notAdmin).isTrue();
    check(container.read(openWebUiAdminPanelOfferedProvider)).isFalse();
  });

  test('on a server known to be older than 0.12 every group call is refused '
      'as unsupported with nothing sent; a non-admin is still told so', () async {
    groupsOffered = false;
    container.invalidate(openWebUiAdminGroupsOfferedProvider);
    owui.asked.clear();
    for (final call in <Future<Object?> Function()>[
      () => admin.listGroups(const AdminGroupListQuery(accountId: _account)),
      () => admin.groupPermissions(
        const AdminGroupKey(accountId: _account, groupId: 'g-night'),
      ),
      () => admin.groupAccess(
        const AdminGroupKey(accountId: _account, groupId: 'g-night'),
      ),
      () => admin.defaultPermissions(
        const AdminDefaultPermissionsQuery(accountId: _account),
      ),
      () => admin.saveDefaultPermissions(
        const AdminDefaultPermissionsEdit(accountId: _account, seenVersion: 1),
      ),
      () => admin.getGroup(
        const AdminGroupKey(accountId: _account, groupId: 'g-night'),
      ),
      () => admin.groupMembers(
        const AdminGroupMembersQuery(accountId: _account, groupId: 'g-night'),
      ),
      () => admin.createGroup(
        const AdminGroupNew(accountId: _account, name: 'Night Shift'),
      ),
      () => admin.updateGroup(
        const AdminGroupEdit(
          accountId: _account,
          groupId: 'g-night',
          seenUpdatedAt: 100,
          name: 'Night Crew',
        ),
      ),
      () => admin.deleteGroup(
        const AdminGroupKey(accountId: _account, groupId: 'g-night'),
      ),
      () => admin.addGroupMembers(
        const AdminGroupMemberChange(
          accountId: _account,
          groupId: 'g-night',
          userIds: ['u-wren'],
        ),
      ),
      () => admin.removeGroupMembers(
        const AdminGroupMemberChange(
          accountId: _account,
          groupId: 'g-night',
          userIds: ['u-wren'],
        ),
      ),
    ]) {
      await check(call()).throws<RpcError>(
        (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported),
      );
    }
    check(owui.asked).isEmpty();
    // Not an admin: told that, not that the server is too old.
    user = const User(
      id: 'u-avery',
      username: 'avery',
      email: 'avery@example.test',
      role: 'user',
    );
    container.invalidate(currentUserProvider2);
    final list = await admin.listGroups(
      const AdminGroupListQuery(accountId: _account),
    );
    check(list.failure).equals(AdminReadFailure.notAdmin);
  });

  test('a group made, deleted, and given members: each read back, and an '
      'add names the people the server dropped', () async {
    owui.answer('POST', '/api/v1/groups/create', 200, group('g-new'));
    owui.answer('GET', '/api/v1/groups/id/g-new', 200, group('g-new'));
    final created = await admin.createGroup(
      const AdminGroupNew(accountId: _account, name: 'Night Shift'),
    );
    check(created.outcome).equals(AdminChangeOutcome.made);
    check(created.groupId).equals('g-new');
    check(created.detail?.group?.id).equals('g-new');
    owui.answer('POST', '/api/v1/groups/id/g-new/users/add', 200, true);
    owui.answer('GET', '/api/v1/groups/id/g-new/export', 200, {
      'id': 'g-new',
      'user_ids': ['u-wren'],
    });
    final added = await admin.addGroupMembers(
      const AdminGroupMemberChange(
        accountId: _account,
        groupId: 'g-new',
        userIds: ['u-wren', 'u-nobody'],
      ),
    );
    check(added.outcome).equals(AdminChangeOutcome.made);
    check(added.droppedUserIds).deepEquals(['u-nobody']);
    check(added.membersUnchecked).isFalse();
    // Who is in couldn't be read after the add: made, and said unchecked
    // rather than all added.
    owui.lose('GET', '/api/v1/groups/id/g-new/export');
    final unread = await admin.addGroupMembers(
      const AdminGroupMemberChange(
        accountId: _account,
        groupId: 'g-new',
        userIds: ['u-wren', 'u-nobody'],
      ),
    );
    check(unread.outcome).equals(AdminChangeOutcome.made);
    check(unread.membersUnchecked).isTrue();
    check(unread.droppedUserIds).isEmpty();
    owui.answer('DELETE', '/api/v1/groups/id/g-new/delete', 200, true);
    owui.answer('GET', '/api/v1/groups/id/g-new', 404, {
      'detail': "We could not find what you're looking for :/",
    });
    final deleted = await admin.deleteGroup(
      const AdminGroupKey(accountId: _account, groupId: 'g-new'),
    );
    check(deleted.outcome).equals(AdminChangeOutcome.made);
    check(deleted.detail?.failure).equals(AdminReadFailure.notFound);
    // Another account's group changes are refused with nothing sent.
    owui.asked.clear();
    for (final call in <Future<Object?> Function()>[
      () => admin.listGroups(
        const AdminGroupListQuery(accountId: 'account-riley'),
      ),
      () => admin.createGroup(
        const AdminGroupNew(accountId: 'account-riley', name: 'x'),
      ),
      () => admin.updateGroup(
        const AdminGroupEdit(
          accountId: 'account-riley',
          groupId: 'g-new',
          seenUpdatedAt: 1,
        ),
      ),
      () => admin.deleteGroup(
        const AdminGroupKey(accountId: 'account-riley', groupId: 'g-new'),
      ),
      () => admin.addGroupMembers(
        const AdminGroupMemberChange(
          accountId: 'account-riley',
          groupId: 'g-new',
          userIds: ['u-wren'],
        ),
      ),
    ]) {
      await expired(call());
    }
    check(owui.asked).isEmpty();
  });

  test('a person is added once, one change at a time; only the new id comes '
      'back, and a refusal says why', () async {
    const person = AdminUserNew(
      accountId: _account,
      name: 'Wren Abernathy',
      email: 'wren.abernathy@example.test',
      password: 'harbour-lantern-42',
      role: AdminRole.user,
    );
    owui.answer('POST', '/api/v1/auths/add', 200, {
      'id': 'u-wren',
      'name': 'Wren Abernathy',
      'token': 'synthetic-session-token-0002',
    });
    final made = await admin.add(person);
    check(made.outcome).equals(AdminChangeOutcome.made);
    check(made.userId).equals('u-wren');
    check('${made.toJson()}').not((it) => it.contains('synthetic-session'));
    owui.answer('POST', '/api/v1/auths/add', 400, {
      'detail': 'The email format you entered is invalid.',
    });
    final refused = await admin.add(person);
    check(refused.outcome).equals(AdminChangeOutcome.refused);
    check(refused.refusal).equals(AdminRefusal.invalidEmail);
    owui.asked.clear();
    owui.lose('POST', '/api/v1/auths/add');
    check((await admin.add(person)).outcome).equals(AdminChangeOutcome.unknown);
    check(owui.asked).deepEquals(['POST /api/v1/auths/add']);
  });

  test('a read asked while a change is out waits for it, and sees what the '
      'change left', () async {
    final held = owui.hold('POST', '/api/v1/users/u-nell/update', 200, 'ok');
    final changing = admin.setRole(
      const AdminRoleChange(
        accountId: _account,
        userId: 'u-nell',
        role: AdminRole.user,
      ),
    );
    await held.arrived;
    // The server has the change; its answer is still on the way.
    owui.answer(
      'GET',
      '/api/v1/users/u-nell',
      200,
      _person('u-nell', 'Nell Brightwater', 'user'),
    );
    owui.answer('GET', '/api/v1/users/', 200, {
      'users': [_person('u-nell', 'Nell Brightwater', 'user')],
      'total': 1,
    });
    owui.asked.clear();
    final reading = admin.get(
      const AdminUserRef(accountId: _account, userId: 'u-nell'),
    );
    final listing = admin.list(const AdminUserQuery(accountId: _account));
    // Neither read leaves before the change is answered.
    await pumpEventQueue();
    check(owui.asked).isEmpty();
    held.release();
    final result = await changing;
    check(result.detail.user?.role).equals('user');
    check((await reading).user?.role).equals('user');
    check((await listing).items.single.role).equals('user');
  });

  test('a change refused for another account does not let the next change '
      'start before the one still out', () async {
    final held = owui.hold('POST', '/api/v1/users/u-a/update', 200, 'ok');
    owui.answer(
      'GET',
      '/api/v1/users/u-a',
      200,
      _person('u-a', 'Alder Rook', 'user'),
    );
    owui.answer('POST', '/api/v1/users/u-c/update', 200, 'ok');
    owui.answer(
      'GET',
      '/api/v1/users/u-c',
      200,
      _person('u-c', 'Cedar Lowe', 'user'),
    );
    AdminRoleChange role(String account, String user) =>
        AdminRoleChange(accountId: account, userId: user, role: AdminRole.user);
    final a = admin.setRole(role(_account, 'u-a'));
    await held.arrived;
    // Refused at once, with nothing sent.
    await expired(admin.setRole(role('account-riley', 'u-b')));
    final c = admin.setRole(role(_account, 'u-c'));
    await pumpEventQueue();
    check(owui.asked).not((it) => it.contains('POST /api/v1/users/u-c/update'));
    held.release();
    await a;
    await c;
    final posts = owui.asked.where((r) => r.startsWith('POST')).toList();
    check(posts).deepEquals([
      'POST /api/v1/users/u-a/update',
      'POST /api/v1/users/u-c/update',
    ]);
  });

  test('an admin demoted mid-session: told as not an admin once /auths/ says '
      'so, the panel withdrawn, and nothing more sent', () async {
    owui.answer('GET', '/api/v1/users/', 401, {'detail': 'not permitted'});
    owui.answer('GET', '/api/v1/auths/', 200, {
      'id': 'u-avery',
      'role': 'user',
    });
    check(container.read(openWebUiAdminPanelOfferedProvider)).isTrue();
    final page = await admin.list(const AdminUserQuery(accountId: _account));
    check(page.failure).equals(AdminReadFailure.notAdmin);
    check(container.read(openWebUiAdminPanelOfferedProvider)).isFalse();

    owui.asked.clear();
    final again = await admin.setRole(
      const AdminRoleChange(
        accountId: _account,
        userId: 'u-nell',
        role: AdminRole.user,
      ),
    );
    check(again.outcome).equals(AdminChangeOutcome.refused);
    check(again.notAdmin).isTrue();
    check(owui.asked).isEmpty();
  });

  test('a session ended under an admin call is the ordinary session path, '
      'not "not an admin"', () async {
    final ended = <AuthFailureKind>[];
    api.setAuthCallbacks(onAuthTokenInvalid: ended.add);
    owui.answer('GET', '/api/v1/users/', 401, {'detail': 'x'});
    owui.answer('GET', '/api/v1/auths/', 401, {'detail': 'Invalid token'});
    await expired(admin.list(const AdminUserQuery(accountId: _account)));
    // The app's own sign-in path was told, once.
    check(ended).deepEquals([AuthFailureKind.sessionRejected]);
  });

  test("a 401 that comes back after another account took charge ends "
      "nothing of the new account's", () async {
    final ended = <AuthFailureKind>[];
    api.setAuthCallbacks(onAuthTokenInvalid: ended.add);
    owui.answer('GET', '/api/v1/users/', 401, {'detail': 'x'});
    final held = owui.hold('GET', '/api/v1/auths/', 401, {
      'detail': 'Invalid token',
    });
    final listing = admin.list(const AdminUserQuery(accountId: _account));
    await held.arrived;
    switchAccount();
    held.release();
    await expired(listing);
    check(ended).isEmpty();
  });

  test('nothing about a person, a search or a server\'s words reaches a log, '
      'an error or a printed value', () async {
    owui.answer('GET', '/api/v1/users/', 200, {
      'users': [_person('u-nell', 'Nell Brightwater', 'pending')],
      'total': 1,
    });
    final page = await admin.list(
      const AdminUserQuery(
        accountId: _account,
        query: 'nell.brightwater@example.test',
      ),
    );
    owui.answer('POST', '/api/v1/users/u-nell/update', 500, {
      'detail': 'nell.brightwater@example.test',
    });
    owui.answer(
      'GET',
      '/api/v1/users/u-nell',
      200,
      _person('u-nell', 'Nell Brightwater', 'user'),
    );
    final result = await admin.setRole(
      const AdminRoleChange(
        accountId: _account,
        userId: 'u-nell',
        role: AdminRole.user,
      ),
    );
    // What the window was told, first.
    check(page.items.single.name).equals('Nell Brightwater');
    check(result.outcome).equals(AdminChangeOutcome.unknown);

    // A failure no rule names leaves as a fixed message.
    owui.answer('GET', '/api/v1/users/', 200, {
      'users': 'nell.brightwater@example.test',
      'total': 'not a number',
    });
    final odd = await admin.list(const AdminUserQuery(accountId: _account));
    check(odd.failure).equals(AdminReadFailure.unreachable);

    final printed = [
      ...records.lines,
      '$page',
      '${page.items}',
      '$result',
      '${result.detail}',
      '${const AdminUserQuery(accountId: _account, query: 'nell')}',
    ].join('\n');
    for (final private in [
      'example.test',
      'Nell',
      'Brightwater',
      'nell',
      'synthetic-subject-0002',
      'synthetic system prompt',
    ]) {
      check(because: private, printed).not((it) => it.contains(private));
    }
  });
}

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

/// An answer held until [release].
final class _Held {
  final _arrived = Completer<void>();
  final _gate = Completer<void>();

  Future<void> get arrived => _arrived.future;
  void release() => _gate.complete();
}

/// Open WebUI's answers by method and path (and, for the list, by page); a
/// path set to [lose] fails as a request whose answer never came back, and
/// one set to [hold] waits.
final class _Owui implements HttpClientAdapter {
  final _answers = <String, (int, Object)>{};
  final _lost = <String>{};
  final _held = <String, _Held>{};
  final _after = <String, (String, int, Object)>{};
  final asked = <String>[];
  final queries = <Map<String, String>>[];
  final bodies = <String>[];

  void answer(String method, String path, int status, Object body) {
    _lost.remove('$method $path');
    _answers['$method $path'] = (status, body);
  }

  void answerPage(int page, int status, Object body) =>
      _answers['GET /api/v1/users/ $page'] = (status, body);

  void lose(String method, String path) => _lost.add('$method $path');

  /// From the request [after] (method and path) on, [method] [path]
  /// answers this instead.
  void answerAfter(
    String after,
    String method,
    String path,
    int status,
    Object body,
  ) => _after[after] = ('$method $path', status, body);

  void answerAt(String path, int page, int status, Object body) =>
      _answers['GET $path $page'] = (status, body);

  _Held hold(String method, String path, int status, Object body) {
    answer(method, path, status, body);
    return _held['$method $path'] = _Held();
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    final key = '${options.method} ${options.uri.path}';
    asked.add(key);
    if (options.uri.path == '/api/v1/users/') {
      queries.add(options.uri.queryParameters);
    }
    if (requestStream != null) {
      bodies.add(utf8.decode(await requestStream.expand((c) => c).toList()));
    }
    final held = _held.remove(key);
    if (held != null) {
      held._arrived.complete();
      await held._gate.future;
    }
    if (_lost.contains(key)) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'connection closed before the answer',
      );
    }
    final (status, body) =
        _answers['$key ${options.uri.queryParameters['page']}'] ??
        _answers[key] ??
        (404, {'detail': 'Not Found'});
    if (_after.remove(key) case (final next, final s, final b)) {
      _answers[next] = (s, b);
    }
    return ResponseBody.fromString(
      body is String ? body : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// The server's config as each read finds it: [served], swapped in by
/// [refresh] as a fresh `/api/config` read would.
final class _Config extends BackendConfigNotifier {
  static BackendConfig served = const BackendConfig(serverId: _account);

  @override
  Future<void> refresh() async => state = AsyncData(served);

  @override
  Future<BackendConfig?> build() async => served;
}
