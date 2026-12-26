@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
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
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:riverpod/riverpod.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';

part 'support/admin_service_fakes.dart';

const _account = 'account-avery';

/// The window (RPC session) an import is read in.
const _w1 = 'window-1';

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
    _Config.held = null;
    _Config.entered = null;
    _Config.refreshFails = false;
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
      'archived': 'false',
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

  test('a password held back for want of an answer is not sent', () async {
    api = ApiService(
      serverConfig: _server.copyWith(url: 'http://owui.example.test'),
      workerManager: WorkerManager(),
    );
    api.dio.httpClientAdapter = owui;
    api.updateAuthToken('session-token');
    container.invalidate(apiServiceProvider);
    owui.lose('GET', '/api/v1/auths/add');
    final added = await admin.add(
      const AdminUserNew(
        accountId: _account,
        name: 'Wren Abernathy',
        email: 'wren@example.test',
        password: 'harbour-lantern-42',
        role: AdminRole.user,
      ),
    );
    check(added.outcome).equals(AdminChangeOutcome.refused);
    check(added.refusal).equals(AdminRefusal.notSent);
    check(owui.asked.where((request) => request.startsWith('POST'))).isEmpty();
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
    check(made.detail?.group?.defaultModels).isNotNull().deepEquals([
      'model-lark',
    ]);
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
    // Default models changed: the list goes into the group's config as read
    // (the server merges it), nothing else of it changed, no permissions.
    owui.bodies.clear();
    await admin.updateGroup(
      const AdminGroupEdit(
        accountId: _account,
        groupId: 'g-night',
        seenUpdatedAt: 100,
        defaultModels: ['model-heron', 'model-lark'],
      ),
    );
    final models = jsonDecode(owui.bodies.single) as Map<String, Object?>;
    check(models).deepEquals({
      'name': 'Night Shift',
      'description': 'Overnight crew',
      'data': {
        'config': {
          'share': 'members',
          'default_models': ['model-heron', 'model-lark'],
        },
        'badge': 'harbour',
      },
    });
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

  test('the models config is read and saved on its own route, never '
      '/api/config: its two lists as ids, a save carrying the rest as read, '
      'changed elsewhere and Check Again told against it, and an edit '
      'that mixes in an admin config setting refused with nothing sent', () async {
    const modelsPath = '/api/v1/configs/models';
    Map<String, Object?> models({String defaults = 'model-lark,model-wren'}) =>
        {
          'DEFAULT_MODELS': defaults,
          'DEFAULT_PINNED_MODELS': null,
          'MODEL_ORDER_LIST': ['model-wren'],
          'DEFAULT_MODEL_METADATA': null,
          'DEFAULT_MODEL_PARAMS': {'temperature': 0.4},
        };
    AdminSettingsEdit edit(String key, List<String> value, List<String> seen) =>
        AdminSettingsEdit(
          accountId: _account,
          object: AdminSettingsObject.models,
          changes: [
            AdminSettingChange(
              key: key,
              value: AdminSettingValue(ids: value),
              seen: AdminSettingValue(ids: seen),
            ),
          ],
        );
    owui.answer('GET', modelsPath, 200, models());
    // The server's own models, a hidden one included; a model a device
    // offers through Tether is not the server's.
    owui.answer('GET', '/api/models', 200, {
      'data': [
        {'id': 'model-lark', 'name': 'Lark'},
        {
          'id': 'model-wren',
          'name': 'Wren',
          'info': {
            'meta': {'hidden': true},
          },
        },
        {
          'id': 'model-heron',
          'name': 'Heron',
          'base_url': 'tether://device-1',
        },
      ],
    });
    owui.asked.clear();
    final read = await admin.settings(
      const AdminSettingsQuery(
        accountId: _account,
        object: AdminSettingsObject.models,
      ),
    );
    check(read.object).equals(AdminSettingsObject.models);
    check(read.settings).deepEquals(const [
      AdminSetting(
        key: 'DEFAULT_MODELS',
        value: AdminSettingValue(ids: ['model-lark', 'model-wren']),
      ),
      AdminSetting(
        key: 'DEFAULT_PINNED_MODELS',
        value: AdminSettingValue(ids: []),
      ),
    ]);
    check(read.serverModels).deepEquals(const [
      AdminModelRef(id: 'model-lark', name: 'Lark'),
      AdminModelRef(id: 'model-wren', name: 'Wren'),
    ]);
    check(read.serverModelsUnread).isFalse();
    // Only the models config and the server's models are asked: no
    // groups, never /api/config.
    check(owui.asked).deepEquals(['GET $modelsPath', 'GET /api/models']);
    // The server's models unread: the config read stands, the models said
    // unread.
    owui.answer('GET', '/api/models', 500, {'detail': 'busy'});
    final unread = await admin.settings(
      const AdminSettingsQuery(
        accountId: _account,
        object: AdminSettingsObject.models,
      ),
    );
    check(unread.failure).isNull();
    check(unread.settings).length.equals(2);
    check(unread.serverModels).isEmpty();
    check(unread.serverModelsUnread).isTrue();
    // An answer that holds no model list is unread too, never a server
    // with no models.
    owui.answer('GET', '/api/models', 200, {'detail': 'busy'});
    final malformed = await admin.settings(
      const AdminSettingsQuery(
        accountId: _account,
        object: AdminSettingsObject.models,
      ),
    );
    check(malformed.settings).length.equals(2);
    check(malformed.serverModelsUnread).isTrue();
    // A save: every key of the read just before, the changed list joined.
    owui.answer('POST', modelsPath, 200, models(defaults: 'model-heron'));
    owui.answerAfter(
      'POST $modelsPath',
      'GET',
      modelsPath,
      200,
      models(defaults: 'model-heron'),
    );
    owui.bodies.clear();
    final made = await admin.saveSettings(
      edit('DEFAULT_MODELS', ['model-heron'], ['model-lark', 'model-wren']),
    );
    check(made.outcome).equals(AdminSettingsOutcome.made);
    check(made.read?.object).equals(AdminSettingsObject.models);
    check(jsonDecode(owui.bodies.single) as Map<String, Object?>).deepEquals({
      'DEFAULT_MODELS': 'model-heron',
      'DEFAULT_PINNED_MODELS': null,
      'MODEL_ORDER_LIST': ['model-wren'],
      'DEFAULT_MODEL_METADATA': null,
      'DEFAULT_MODEL_PARAMS': {'temperature': 0.4},
    });
    // Changed elsewhere since it was seen: refused, nothing sent.
    owui.answer('GET', modelsPath, 200, models(defaults: 'model-wren'));
    owui.asked.clear();
    final stale = await admin.saveSettings(
      edit('DEFAULT_MODELS', ['model-heron'], ['model-lark', 'model-wren']),
    );
    check(stale.refusal).equals(AdminRefusal.changedElsewhere);
    check(stale.changedElsewhere).deepEquals(['DEFAULT_MODELS']);
    check(owui.asked.where((r) => r.startsWith('POST'))).isEmpty();
    // Check Again reads the models config, writing nothing.
    owui.asked.clear();
    final checked = await admin.checkSettings(
      edit('DEFAULT_MODELS', ['model-wren'], ['model-lark']),
    );
    check(checked.outcome).equals(AdminSettingsOutcome.made);
    check(owui.asked).deepEquals(['GET $modelsPath', 'GET /api/models']);
    // An admin config setting in a models edit: refused, nothing read or
    // sent.
    owui.asked.clear();
    final mixed = await admin.saveSettings(
      AdminSettingsEdit(
        accountId: _account,
        object: AdminSettingsObject.models,
        changes: const [
          AdminSettingChange(
            key: 'ENABLE_SIGNUP',
            value: AdminSettingValue(flag: true),
            seen: AdminSettingValue(flag: false),
          ),
        ],
      ),
    );
    check(mixed.refusal).equals(AdminRefusal.other);
    check(owui.asked).isEmpty();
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
      // Now that it is known, a read of the models config is refused as
      // that object's: the window files an answer under the object it
      // names.
      final models = await admin.settings(
        const AdminSettingsQuery(
          accountId: _account,
          object: AdminSettingsObject.models,
        ),
      );
      check(models.failure).equals(AdminReadFailure.notAdmin);
      check(models.object).equals(AdminSettingsObject.models);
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

  /// An import file of invented people, in its own folder.
  String importFile(String text) {
    final dir = Directory.systemTemp.createTempSync('conduit-import-test-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/people.csv')..writeAsStringSync(text);
    return file.path;
  }

  /// No password of any import file here, on a ready row or a refused
  /// one: every one of them is `tide-lamp-` and four digits, and none may
  /// appear but in the body of its own add.
  void noPassword(String where, String text) {
    check(because: where, RegExp(r'tide-lamp-\d{4}').hasMatch(text)).isFalse();
  }

  test('an import is read by its path and its rows held for the session; '
      'the window gets each row without its password; rows go one at a '
      'time, made, refused or not known; a row not known is looked up before '
      'it is sent again; no password reaches a log, an answer or the window, '
      'and the rows go once every one is answered', () async {
    final path = importFile(
      'Name,Email,Password,Role\n'
      'Nell Brightwater,nell@example.test,tide-lamp-0101,user\n'
      'Quill Ashdown,quill@example.test,tide-lamp-0102,admin\n'
      'Wren Abernathy,wren@example.test,tide-lamp-0103,pending\n'
      'Odile Marsh,odile@example.test,tide-lamp-0104,owner\n'
      'Nell Again,NELL@example.test,tide-lamp-0105,user\n'
      // The email and password swapped: none of its columns reach the
      // window (core's table has every shift).
      'Pax Holloway,tide-lamp-0106,pax@example.test,user\n',
    );
    final preview = await admin.importPreview(
      window: _w1,
      AdminImportFile(accountId: _account, path: path),
    );
    check(preview.failure).isNull();
    check(preview.importId).isNotEmpty();
    check(
      preview.rows.map((r) => '${r.line} ${r.hasPassword} ${r.problem?.name}'),
    ).deepEquals([
      '2 true null',
      '3 true null',
      '4 true null',
      '5 true role',
      '6 true duplicateInFile',
      '7 true email',
    ]);
    final told = <String>[jsonEncode(preview.toJson())];
    AdminImportRowKey row(int line) => AdminImportRowKey(
      accountId: _account,
      importId: preview.importId,
      line: line,
    );
    Future<AdminImportRowResult> send(int line) async {
      final r = await admin.importRow(window: _w1, row(line));
      told.add(jsonEncode(r.toJson()));
      return r;
    }

    // Each final row's password goes at once: how many are left, as said.
    List<String> left() => [
      for (final l in records.lines)
        if (l.contains('admin-import-password-dropped'))
          RegExp(r'left=(\d+)').firstMatch(l)!.group(1)!,
    ];
    // Made: the password goes in the add's own body, nowhere else.
    owui.answer('POST', '/api/v1/auths/add', 200, {'id': 'u-nell'});
    check((await send(2)).outcome).equals(AdminChangeOutcome.made);
    check(owui.bodies.last).contains('tide-lamp-0101');
    check(left()).deepEquals(['2']);
    // Refused by the server, with its reason: not offered again.
    owui.answer('POST', '/api/v1/auths/add', 400, {
      'detail': 'Uh-oh! This email is already registered.',
    });
    final taken = await send(3);
    check(taken.outcome).equals(AdminChangeOutcome.refused);
    check(taken.refusal).equals(AdminRefusal.emailTaken);
    check(taken.retry).isFalse();
    check(left()).deepEquals(['2', '1']);
    // Cut off: not known, and not sent again until looked up.
    owui.lose('POST', '/api/v1/auths/add');
    check((await send(4)).outcome).equals(AdminChangeOutcome.unknown);
    final asked = owui.asked.length;
    check((await send(4)).outcome).equals(AdminChangeOutcome.unknown);
    check(owui.asked.length).equals(asked);
    // Looked up: nobody with that email, so it may be sent again...
    owui.answer('GET', '/api/v1/users/', 200, {
      'users': [_person('u-other', 'Wren Elsewhere', 'user')],
      'total': 1,
    });
    final checked = await admin.importCheck(window: _w1, row(4));
    told.add(jsonEncode(checked.toJson()));
    check(checked.outcome).equals(AdminChangeOutcome.refused);
    check(checked.retry).isTrue();
    // ...and sent again, made.
    owui.answer('POST', '/api/v1/auths/add', 200, {'id': 'u-wren'});
    check((await send(4)).outcome).equals(AdminChangeOutcome.made);
    // Every row answered: no password is left...
    check(left()).deepEquals(['2', '1', '0']);
    // ...but each line's outcome stays, so a last answer the window never
    // got can still be had by Check Again, with nothing sent.
    final adds = owui.asked.where((a) => a.startsWith('POST')).length;
    final again = await admin.importCheck(window: _w1, row(4));
    told.add(jsonEncode(again.toJson()));
    check(again.outcome).equals(AdminChangeOutcome.made);
    check((await send(3)).refusal).equals(AdminRefusal.emailTaken);
    check(owui.asked.where((a) => a.startsWith('POST'))).length.equals(adds);
    // Cancelled: nothing of it is held.
    await admin.importCancel(
      window: _w1,
      AdminImportKey(accountId: _account, importId: preview.importId),
    );
    await check(admin.importRow(window: _w1, row(2))).throws<RpcError>(
      (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
    );
    for (final text in told) {
      noPassword('what the window was told', text);
    }
    noPassword('the log', records.lines.join('\n'));
  });

  test('a row not known whose person is there is made when looked up; a '
      'file over a limit, or one not read, holds nothing, and ends the '
      'import before it', () async {
    String people(int n) =>
        'Name,Email,Password,Role\n${[for (var i = 0; i < n; i++) 'Person $i,person$i@example.test,tide-lamp-0101,user'].join('\n')}\n';
    Future<AdminImportPreview> preview(String text) => admin.importPreview(
      window: _w1,
      AdminImportFile(accountId: _account, path: importFile(text)),
    );
    AdminImportRowKey row(AdminImportPreview p, int line) =>
        AdminImportRowKey(accountId: _account, importId: p.importId, line: line);
    Future<void> gone(AdminImportPreview p) async {
      await check(admin.importRow(window: _w1, row(p, 2))).throws<RpcError>();
    }

    // Not known, then found: made, with nothing sent again.
    final first = await preview(people(2));
    owui.lose('POST', '/api/v1/auths/add');
    await admin.importRow(window: _w1, row(first, 2));
    owui.answer('GET', '/api/v1/users/', 200, {
      'users': [_person('u-p0', 'Person 0', 'user')..['email'] = 'PERSON0@example.test'],
      'total': 1,
    });
    final adds = owui.asked.where((a) => a.startsWith('POST')).length;
    check((await admin.importCheck(window: _w1, row(first, 2))).outcome)
        .equals(AdminChangeOutcome.made);
    check(owui.asked.where((a) => a.startsWith('POST'))).length.equals(adds);
    // Found though archived since: the person is there all the same.
    owui.lose('POST', '/api/v1/auths/add');
    await admin.importRow(window: _w1, row(first, 3));
    owui.answer('GET', '/api/v1/users/', 200, {
      'users': [
        _person('u-p1', 'Person 1', 'user')
          ..['email'] = 'person1@example.test'
          ..['archived_at'] = 1796452900,
      ],
      'total': 1,
    });
    check((await admin.importCheck(window: _w1, row(first, 3))).outcome)
        .equals(AdminChangeOutcome.made);
    // Over a limit, or not a file: refused, holding nothing, and what was
    // held before it is gone too. (Cancel, a new preview and another
    // account are rows of the lifetime table.)
    final big = await preview(people(1001));
    check(big.failure).equals(AdminImportFailure.tooManyRows);
    check(big.importId).isEmpty();
    await gone(first);
    final missing = await admin.importPreview(
      window: _w1,
      const AdminImportFile(
        accountId: _account,
        path: '/nonexistent/people.csv',
      ),
    );
    check(missing.failure).equals(AdminImportFailure.unreadable);
    noPassword('the log', records.lines.join('\n'));
  });

  test('a preview overtaken by a later one holds nothing: only the latest '
      'file\'s rows are held', () async {
    String file(String who) => importFile(
      'Name,Email,Password,Role\n$who,$who@example.test,tide-lamp-0101,user\n',
    );
    final first = admin.importPreview(
      window: _w1,
      AdminImportFile(accountId: _account, path: file('nell')),
    );
    final second = admin.importPreview(
      window: _w1,
      AdminImportFile(accountId: _account, path: file('quill')),
    );
    await check(first).throws<RpcError>(
      (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
    );
    final latest = await second;
    check(latest.importId).isNotEmpty();
    owui.answer('POST', '/api/v1/auths/add', 200, {'id': 'u-quill'});
    check(
      (await admin.importRow(
        window: _w1,
        AdminImportRowKey(
          accountId: _account,
          importId: latest.importId,
          line: 2,
        ),
      )).outcome,
    ).equals(AdminChangeOutcome.made);
  });

  test('a members import looks an email up across the search\'s pages; past '
      'the pages it follows it says it couldn\'t tell, never that nobody has '
      'it, and sends nothing', () async {
    final preview = await admin.importPreview(
      window: _w1,
      AdminImportFile(
        accountId: _account,
        path: importFile('Name,Email\nLinden Marsh,linden@example.test\n'),
        kind: AdminImportKind.members,
        groupId: 'g-night',
      ),
    );
    final row = AdminImportRowKey(
      accountId: _account,
      importId: preview.importId,
      line: 2,
    );
    Map<String, Object?> others(int page, int total) => {
      'users': [
        for (var i = 0; i < 30; i++)
          _person('u-$page-$i', 'Linden Other $i', 'user')
            ..['email'] = 'linden.$page.$i@example.test',
      ],
      'total': total,
    };
    // Found on the second page: added.
    owui.answerPage(1, 200, others(1, 31));
    owui.answerPage(2, 200, {
      'users': [
        _person('u-linden', 'Linden Marsh', 'user')
          ..['email'] = 'Linden@example.test',
      ],
      'total': 31,
    });
    owui.answer(
      'POST',
      '/api/v1/groups/id/g-night/users/add',
      200,
      group('g-night'),
    );
    owui.answer('GET', '/api/v1/groups/id/g-night/export', 200, {
      'id': 'g-night',
      'user_ids': ['u-linden'],
    });
    check((await admin.importRow(window: _w1, row)).outcome)
        .equals(AdminChangeOutcome.made);
    check(owui.bodies.last).contains('u-linden');
    // More matches than it follows: not told, nothing sent, sent again
    // later.
    final second = await admin.importPreview(
      window: _w1,
      AdminImportFile(
        accountId: _account,
        path: importFile('Name,Email\nLinden Marsh,linden@example.test\n'),
        kind: AdminImportKind.members,
        groupId: 'g-night',
      ),
    );
    for (var page = 1; page <= 11; page++) {
      owui.answerPage(page, 200, others(page, 1000));
    }
    final adds = owui.asked.where((a) => a.startsWith('POST')).length;
    final untold = await admin.importRow(
      window: _w1,
      AdminImportRowKey(
        accountId: _account,
        importId: second.importId,
        line: 2,
      ),
    );
    check(untold.outcome).equals(AdminChangeOutcome.refused);
    check(untold.refusal).equals(AdminRefusal.notSent);
    check(untold.retry).isTrue();
    check(owui.asked.where((a) => a.startsWith('POST'))).length.equals(adds);
    // Retry, and this time found and added: made, with no refusal left
    // from the try before.
    owui.answerPage(1, 200, {
      'users': [
        _person('u-linden', 'Linden Marsh', 'user')
          ..['email'] = 'linden@example.test',
      ],
      'total': 1,
    });
    final made = await admin.importRow(
      window: _w1,
      AdminImportRowKey(
        accountId: _account,
        importId: second.importId,
        line: 2,
      ),
    );
    check(made.outcome).equals(AdminChangeOutcome.made);
    check(made.refusal).isNull();
  });

  test('a members row whose email no one has is refused as not found, with '
      'nothing sent', () async {
    final preview = await admin.importPreview(
      window: _w1,
      AdminImportFile(
        accountId: _account,
        path: importFile('Name,Email\nNobody,nobody@example.test\n'),
        kind: AdminImportKind.members,
        groupId: 'g-night',
      ),
    );
    owui.answer('GET', '/api/v1/users/', 200, {
      'users': <Object>[],
      'total': 0,
    });
    final nobody = await admin.importRow(
      window: _w1,
      AdminImportRowKey(
        accountId: _account,
        importId: preview.importId,
        line: 2,
      ),
    );
    check(nobody.outcome).equals(AdminChangeOutcome.refused);
    check(nobody.refusal).equals(AdminRefusal.notFound);
    check(owui.asked.where((a) => a.startsWith('POST'))).isEmpty();
  });

  /// A one-person users file read in [window].
  Future<AdminImportPreview> onePerson({String window = _w1}) =>
      admin.importPreview(
        window: window,
        AdminImportFile(
          accountId: _account,
          path: importFile(
            'Name,Email,Password,Role\n'
            'Nell Brightwater,nell@example.test,tide-lamp-0301,user\n',
          ),
        ),
      );

  /// A one-member file for g-night, read in [_w1].
  Future<AdminImportPreview> oneMember() => admin.importPreview(
    window: _w1,
    AdminImportFile(
      accountId: _account,
      path: importFile('Name,Email\nLinden Marsh,linden@example.test\n'),
      kind: AdminImportKind.members,
      groupId: 'g-night',
    ),
  );

  AdminImportRowKey lineOf(AdminImportPreview p, [int line = 2]) =>
      AdminImportRowKey(accountId: _account, importId: p.importId, line: line);

  int posts() => owui.asked.where((a) => a.startsWith('POST')).length;

  final linden = {
    'users': [
      _person('u-linden', 'Linden Marsh', 'user')
        ..['email'] = 'linden@example.test',
    ],
    'total': 1,
  };

  test('the held import lives as its table says: its window\'s cancel, a new '
      'preview, another session or its window closing end it, and nothing '
      'another window does', () async {
    owui.answer('POST', '/api/v1/auths/add', 200, {'id': 'u-nell'});
    final cases = <(String, Future<void> Function(AdminImportPreview), bool)>[
      (
        'its window cancels it',
        (p) => admin.importCancel(
          window: _w1,
          AdminImportKey(accountId: _account, importId: p.importId),
        ),
        false,
      ),
      (
        'another window cancels it',
        (p) => admin.importCancel(
          window: 'window-2',
          AdminImportKey(accountId: _account, importId: p.importId),
        ),
        true,
      ),
      (
        'another window sends its row',
        (p) =>
            check(admin.importRow(window: 'window-2', lineOf(p)))
                .throws<RpcError>(),
        true,
      ),
      (
        'another window checks its row',
        (p) =>
            check(admin.importCheck(window: 'window-2', lineOf(p)))
                .throws<RpcError>(),
        true,
      ),
      (
        'a new preview, of a file with no rows',
        (p) => admin.importPreview(
          window: _w1,
          AdminImportFile(
            accountId: _account,
            path: importFile('Name,Email,Password,Role\n'),
          ),
        ),
        false,
      ),
      ('another account', (p) async => switchAccount(), false),
      (
        'its window cancels whatever it holds (no import id)',
        (p) => admin.importCancel(
          window: _w1,
          const AdminImportKey(accountId: _account, importId: ''),
        ),
        false,
      ),
      (
        'another window cancels whatever it holds',
        (p) => admin.importCancel(
          window: 'window-2',
          const AdminImportKey(accountId: _account, importId: ''),
        ),
        true,
      ),
      ('its window closes', (p) async => admin.forgetWindow(_w1), false),
      (
        'another window closes',
        (p) async => admin.forgetWindow('window-2'),
        true,
      ),
    ];
    for (final (event, happen, kept) in cases) {
      final p = await onePerson();
      final before = posts();
      await happen(p);
      check(because: '$event: nothing sent', posts()).equals(before);
      final sent = admin.importRow(window: _w1, lineOf(p));
      if (kept) {
        check(
          because: event,
          (await sent).outcome,
        ).equals(AdminChangeOutcome.made);
      } else {
        await check(because: event, sent).throws<RpcError>(
          (e) =>
              e.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
        );
      }
    }
  });

  test('a window\'s RPC session closing ends the import it read', () async {
    final pipe = StreamChannelController<String>(sync: true);
    final session = RpcSession(
      sessionId: 'window-9',
      channel: pipe.local,
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) => fail('nothing here stops the daemon'),
      ),
      events: EventBus(),
      services: () => CoreServices(admin: admin),
    );
    // The session ends as a closed window's does: its peer goes.
    final listening = session.listen();
    final client = json_rpc.Peer(pipe.foreign);
    unawaited(client.listen());
    await client.sendRequest(
      ConduitMethods.systemHandshake,
      HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0.0.0',
        windowKind: WindowKind.headless,
        locale: 'en',
      ).toJson(),
    );
    final p = AdminImportPreview.fromJson(
      (await client.sendRequest(
        ConduitMethods.adminImportPreview,
        AdminImportFile(
          accountId: _account,
          path: importFile(
            'Name,Email,Password,Role\n'
            'Nell Brightwater,nell@example.test,tide-lamp-0302,user\n',
          ),
        ).toJson(),
      ) as Map).cast<String, Object?>(),
    );
    check(p.importId).isNotEmpty();
    await client.close();
    await listening;
    await check(admin.importRow(window: 'window-9', lineOf(p)))
        .throws<RpcError>(
          (e) =>
              e.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
        );
    check(records.lines.join('\n')).contains('why=window');
  });

  test('a preview still queued when its window closes, or cancels whatever it '
      'holds (its preview call gave up), installs nothing', () async {
    final ends = <String, Future<void> Function()>{
      'the window closes': () async => admin.forgetWindow('window-2'),
      'the window cancels with no import id': () => admin.importCancel(
        window: 'window-2',
        const AdminImportKey(accountId: _account, importId: ''),
      ),
    };
    for (final MapEntry(key: how, value: end) in ends.entries) {
      final first = await onePerson();
      final add = owui.hold('POST', '/api/v1/auths/add', 200, {'id': 'u-nell'});
      final sending = admin.importRow(window: _w1, lineOf(first));
      await add.arrived;
      final reading = onePerson(window: 'window-2');
      await pumpEventQueue();
      await end();
      add.release();
      await sending;
      await check(because: how, reading).throws<RpcError>(
        (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
      );
    }
  });

  test('a preview whose file is being read when its window closes, or cancels '
      'whatever it holds, installs nothing', () async {
    final dir = await Directory.systemTemp.createTemp('conduit-import-pipe-');
    addTearDown(() => dir.delete(recursive: true));
    final ends = <String, Future<void> Function()>{
      'the window closes': () async => admin.forgetWindow('window-2'),
      'the window cancels with no import id': () => admin.importCancel(
        window: 'window-2',
        const AdminImportKey(accountId: _account, importId: ''),
      ),
    };
    var n = 0;
    for (final MapEntry(key: how, value: end) in ends.entries) {
      // A named pipe: the read really waits on it until the test writes.
      final path = '${dir.path}/people-${n++}.csv';
      check((await Process.run('mkfifo', [path])).exitCode).equals(0);
      final reading = admin.importPreview(
        window: 'window-2',
        AdminImportFile(accountId: _account, path: path),
      );
      final rejected = check(because: how, reading).throws<RpcError>(
        (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
      );
      final writer = await File(path).open(mode: FileMode.writeOnly);
      await end();
      await writer.writeString(
        'Name,Email,Password,Role\n'
        'Nell Brightwater,nell@example.test,tide-lamp-0303,user\n',
      );
      await writer.close();
      await rejected;
    }
  }, skip: Platform.isWindows ? 'no named pipes there' : false);

  test('a member write is not sent once its import was cancelled, or groups '
      'became unsupported, while its email was looked up', () async {
    owui.answer(
      'POST',
      '/api/v1/groups/id/g-night/users/add',
      200,
      group('g-night'),
    );
    final cancelled = await oneMember();
    var lookup = owui.hold('GET', '/api/v1/users/', 200, linden);
    var sending = admin.importRow(window: _w1, lineOf(cancelled));
    await lookup.arrived;
    await admin.importCancel(
      window: _w1,
      AdminImportKey(accountId: _account, importId: cancelled.importId),
    );
    lookup.release();
    await check(sending).throws<RpcError>(
      (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
    );
    check(posts()).equals(0);

    Future<void> groupsGo(_Held held) async {
      await held.arrived;
      groupsOffered = false;
      container.invalidate(openWebUiAdminGroupsOfferedProvider);
      held.release();
    }

    final unsupported = await oneMember();
    lookup = owui.hold('GET', '/api/v1/users/', 200, linden);
    sending = admin.importRow(window: _w1, lineOf(unsupported));
    await groupsGo(lookup);
    await check(sending).throws<RpcError>(
      (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported),
    );
    check(posts()).equals(0);
    // Check Again's membership read too.
    groupsOffered = true;
    container.invalidate(openWebUiAdminGroupsOfferedProvider);
    final checked = await oneMember();
    lookup = owui.hold('GET', '/api/v1/users/', 200, linden);
    final checking = admin.importCheck(window: _w1, lineOf(checked));
    await groupsGo(lookup);
    await check(checking).throws<RpcError>(
      (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported),
    );
    check(owui.asked)
        .not((it) => it.contains('GET /api/v1/groups/id/g-night/export'));
  });

  test('a row with no outcome in the daemon (its send never reached it) is '
      'looked up by Check Again like any other', () async {
    final p = await admin.importPreview(
      window: _w1,
      AdminImportFile(
        accountId: _account,
        path: importFile(
          'Name,Email,Password,Role\n'
          'Nell Brightwater,nell@example.test,tide-lamp-0303,user\n'
          'Quill Ashdown,quill@example.test,tide-lamp-0304,user\n'
          'Wren Abernathy,wren@example.test,tide-lamp-0305,user\n',
        ),
      ),
    );
    // There: made, by someone, with nothing sent.
    owui.answer('GET', '/api/v1/users/', 200, {
      'users': [
        _person('u-nell', 'Nell', 'user')..['email'] = 'nell@example.test',
      ],
      'total': 1,
    });
    check((await admin.importCheck(window: _w1, lineOf(p))).outcome)
        .equals(AdminChangeOutcome.made);
    // Nobody: Retry, then sent.
    owui.answer('GET', '/api/v1/users/', 200, {
      'users': <Object>[],
      'total': 0,
    });
    final nobody = await admin.importCheck(window: _w1, lineOf(p, 3));
    check(nobody.retry).isTrue();
    check(posts()).equals(0);
    owui.answer('POST', '/api/v1/auths/add', 200, {'id': 'u-quill'});
    check((await admin.importRow(window: _w1, lineOf(p, 3))).outcome)
        .equals(AdminChangeOutcome.made);
    // Not read: not known, and not sent until a lookup finds nobody.
    owui.answer('GET', '/api/v1/users/', 500, {'detail': 'x'});
    check((await admin.importCheck(window: _w1, lineOf(p, 4))).outcome)
        .equals(AdminChangeOutcome.unknown);
    final before = posts();
    check((await admin.importRow(window: _w1, lineOf(p, 4))).outcome)
        .equals(AdminChangeOutcome.unknown);
    check(posts()).equals(before);
  });

  test('losing the admin role while a member\'s email is looked up, for a '
      'send or a check, is learnt and ends the import as not an admin; a '
      'session ended there is the session path', () async {
    for (final checking in [false, true]) {
      final p = await oneMember();
      owui.answer('GET', '/api/v1/users/', 401, {'detail': 'x'});
      owui.answer('GET', '/api/v1/auths/', 200, {
        'id': 'u-avery',
        'role': 'user',
      });
      final r = checking
          ? await admin.importCheck(window: _w1, lineOf(p))
          : await admin.importRow(window: _w1, lineOf(p));
      check(because: 'check: $checking', r.notAdmin).isTrue();
      check(container.read(openWebUiAdminPanelOfferedProvider)).isFalse();
      check(posts()).equals(0);
      // The import ended there: nothing of it is held any more.
      await check(
        because: 'check: $checking',
        admin.importRow(window: _w1, lineOf(p)),
      ).throws<RpcError>(
        (e) => e.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
      );
      switchAccount();
    }
    for (final checking in [false, true]) {
      final p = await oneMember();
      owui.answer('GET', '/api/v1/users/', 401, {'detail': 'x'});
      owui.answer('GET', '/api/v1/auths/', 401, {'detail': 'Invalid token'});
      await expired(
        checking
            ? admin.importCheck(window: _w1, lineOf(p))
            : admin.importRow(window: _w1, lineOf(p)),
      );
      check(posts()).equals(0);
      switchAccount();
    }
  });

  test('a member is said added only when the group, read after the add, '
      'holds them; a group gone ends the import there', () async {
    Map<String, Object?> holding(List<String> ids) => {
      'id': 'g-night',
      'user_ids': ids,
    };
    // (what the add answers, what the read after it answers) → the row.
    final cases =
        <
          (String, (int, Object), (int, Object), AdminChangeOutcome, bool, bool)
        >[
          // (case, add, read, outcome, retry, group gone)
          (
            'the group holds them',
            (200, group('g-night')),
            (200, holding(['u-linden'])),
            AdminChangeOutcome.made,
            false,
            false,
          ),
          (
            'the server skipped them',
            (200, group('g-night')),
            (200, holding(['u-other'])),
            AdminChangeOutcome.refused,
            true,
            false,
          ),
          (
            'the read after can\'t be made',
            (200, group('g-night')),
            (500, {'detail': 'x'}),
            AdminChangeOutcome.unknown,
            false,
            false,
          ),
          (
            'the add finds no group',
            (404, {'detail': 'Group not found.'}),
            (200, holding([])),
            AdminChangeOutcome.refused,
            false,
            true,
          ),
          (
            'the read after finds no group',
            (200, group('g-night')),
            (404, {'detail': 'Not Found'}),
            AdminChangeOutcome.refused,
            false,
            true,
          ),
        ];
    for (final (label, add, read, outcome, retry, gone) in cases) {
      final p = await oneMember();
      owui.answer('GET', '/api/v1/users/', 200, linden);
      owui.answer(
        'POST',
        '/api/v1/groups/id/g-night/users/add',
        add.$1,
        add.$2,
      );
      owui.answer('GET', '/api/v1/groups/id/g-night/export', read.$1, read.$2);
      final r = await admin.importRow(window: _w1, lineOf(p));
      check(because: label, r.outcome).equals(outcome);
      check(because: label, r.retry).equals(retry);
      check(because: label, r.refusal).isNull();
      check(because: label, r.groupGone).equals(gone);
      if (gone) {
        // Nothing more of it can be sent: the import has ended.
        await check(
          because: label,
          admin.importRow(window: _w1, lineOf(p)),
        ).throws<RpcError>(
          (e) =>
              e.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
        );
      }
    }
    // Check Again reads the group too: one gone ends the import as well.
    final p = await oneMember();
    owui.lose('POST', '/api/v1/groups/id/g-night/users/add');
    owui.answer('GET', '/api/v1/users/', 200, linden);
    check((await admin.importRow(window: _w1, lineOf(p))).outcome)
        .equals(AdminChangeOutcome.unknown);
    owui.answer('GET', '/api/v1/groups/id/g-night/export', 404, {
      'detail': 'Not Found',
    });
    check((await admin.importCheck(window: _w1, lineOf(p))).groupGone).isTrue();
  });

  test('a members row whose person is archived is refused as archived, with '
      'no Retry, once the group read after the add lacks them; one already '
      'in the group is made, and a group gone still ends the import; Check '
      'Again says the same', () async {
    Map<String, Object> found({required bool archived}) => {
      'users': [
        _person('u-linden', 'Linden Marsh', 'user')
          ..['email'] = 'linden@example.test'
          ..['archived_at'] = archived ? 1796452900 : null,
      ],
      'total': 1,
    };
    Map<String, Object?> holding(List<String> ids) => {
      'id': 'g-night',
      'user_ids': ids,
    };
    // Open WebUI 0.14.1 and later skip an archived id in a group add and
    // answer made: the group read after it tells.
    for (final (label, add, members, outcome, refusal, gone) in [
      (
        'not in the group',
        (200, group('g-night')),
        <String>[],
        AdminChangeOutcome.refused,
        AdminRefusal.archived,
        false,
      ),
      (
        'already in the group',
        (200, group('g-night')),
        ['u-linden'],
        AdminChangeOutcome.made,
        null,
        false,
      ),
      (
        'the group gone',
        (404, {'detail': 'Group not found.'}),
        <String>[],
        AdminChangeOutcome.refused,
        null,
        true,
      ),
    ]) {
      final p = await oneMember();
      owui.answer('GET', '/api/v1/users/', 200, found(archived: true));
      owui.answer(
        'POST',
        '/api/v1/groups/id/g-night/users/add',
        add.$1,
        add.$2,
      );
      owui.answer(
        'GET',
        '/api/v1/groups/id/g-night/export',
        200,
        holding(members),
      );
      final row = await admin.importRow(window: _w1, lineOf(p));
      check(because: label, row.outcome).equals(outcome);
      check(because: label, row.refusal).equals(refusal);
      check(because: label, row.retry).isFalse();
      check(because: label, row.groupGone).equals(gone);
    }

    // An add that went out unanswered, its person archived since: Check
    // Again refuses it as archived instead of offering it again...
    for (final (label, members, outcome, refusal) in [
      (
        'not in the group',
        <String>[],
        AdminChangeOutcome.refused,
        AdminRefusal.archived,
      ),
      ('in the group', ['u-linden'], AdminChangeOutcome.made, null),
    ]) {
      final q = await oneMember();
      owui.answer('GET', '/api/v1/users/', 200, found(archived: false));
      owui.lose('POST', '/api/v1/groups/id/g-night/users/add');
      check((await admin.importRow(window: _w1, lineOf(q))).outcome)
          .equals(AdminChangeOutcome.unknown);
      owui.answer('GET', '/api/v1/users/', 200, found(archived: true));
      owui.answer(
        'GET',
        '/api/v1/groups/id/g-night/export',
        200,
        holding(members),
      );
      final checked = await admin.importCheck(window: _w1, lineOf(q));
      check(because: label, checked.outcome).equals(outcome);
      check(because: label, checked.refusal).equals(refusal);
      check(because: label, checked.retry).isFalse();
      // ...and a send after it sends nothing.
      final before = posts();
      await admin.importRow(window: _w1, lineOf(q));
      check(because: label, posts()).equals(before);
    }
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
      () => admin.importPreview(
        window: _w1,
        const AdminImportFile(
          accountId: _account,
          path: '/nonexistent/people.csv',
          kind: AdminImportKind.members,
          groupId: 'g-night',
        ),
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

  test('another account coming in while the groups list waits for the '
      "server's version gets none of this account's groups", () async {
    owui.answer('GET', '/api/v1/groups/', 200, [group('g-new')]);
    // The version isn't known, so the list waits for a config read.
    _Config.served = const BackendConfig(serverId: _account);
    container.invalidate(backendConfigProvider);
    await container.read(backendConfigProvider.future);
    final held = Completer<void>();
    final entered = Completer<void>();
    _Config.held = held;
    _Config.entered = entered;
    _Config.served = const BackendConfig(
      serverId: _account,
      version: '0.14.0',
    );
    final reading = admin.listGroups(
      const AdminGroupListQuery(accountId: _account),
    );
    // The groups were read and checked; the wait for the version is out.
    await entered.future;
    switchAccount();
    held.complete();
    await expired(reading);
  });

  test('a group made, deleted, and given members: each read back, and an '
      'add names the people the server dropped; the list says whether such '
      'changes unassign tasks', () async {
    // Only a server known to be 0.14.0 or newer unassigns tasks on a group
    // change. With the version not known yet, the config is read again and
    // the answer waits for that read: as it says, or, if it fails, nothing.
    // The list is answered either way.
    owui.answer('GET', '/api/v1/groups/', 200, [group('g-new')]);
    Future<AdminGroupList> listed() =>
        admin.listGroups(const AdminGroupListQuery(accountId: _account));
    for (final (version, fails, unassigns) in <(String?, bool, bool)>[
      ('0.14.0', false, true),
      ('0.13.5', false, false),
      ('0.14.0', true, false),
    ]) {
      final because = '$version${fails ? ', the read fails' : ''}';
      _Config.served = const BackendConfig(serverId: _account);
      container.invalidate(backendConfigProvider);
      await container.read(backendConfigProvider.future);
      final held = Completer<void>();
      final entered = Completer<void>();
      _Config.held = held;
      _Config.entered = entered;
      _Config.refreshFails = fails;
      _Config.served = BackendConfig(serverId: _account, version: version);
      var answered = false;
      final reading = listed().whenComplete(() => answered = true);
      // The groups are read and the config read is out: the answer waits.
      await entered.future;
      check(because: because, answered).isFalse();
      held.complete();
      final list = await reading;
      check(because: because, list.groups).length.equals(1);
      check(because: because, list.unassignsTasks).equals(unassigns);
    }
    // A version already known for this server: answered at once, no read.
    _Config.held = Completer<void>();
    _Config.refreshFails = false;
    _Config.served = const BackendConfig(
      serverId: _account,
      version: '0.14.0',
    );
    container.invalidate(backendConfigProvider);
    await container.read(backendConfigProvider.future);
    check((await listed()).unassignsTasks).isTrue();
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
