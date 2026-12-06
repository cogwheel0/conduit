import 'dart:async';
import 'dart:math' as math;

import 'package:conduit_core/admin/openwebui_admin_access.dart';
import 'package:conduit_core/admin/openwebui_admin_users.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

/// `admin.*`: the Admin Panel of the Open WebUI account in use, through
/// core's admin user calls.
///
/// Each call names its account. It is refused (`auth.sessionExpired`), with
/// nothing sent, unless that account is the one in use, and its answer is
/// dropped the same way if another account took over while it was out. No
/// list is kept here: every page is asked for and answered. Only the action
/// and its outcome are logged, never a person, a search or a server's text.
final class AdminService {
  AdminService(this._container);

  final ProviderContainer _container;
  Future<void> _changes = Future<void>.value();

  /// Waits for a change still out, so a read asked meanwhile sees what it
  /// left (as `profile.variables` waits behind its update), then checks it
  /// is still the account the read was asked for.
  Future<void> _afterChanges(
    String accountId,
    Object session,
    ApiService api,
    ApiAuthSnapshot snapshot,
  ) async {
    await _changes;
    _stillIn(accountId, session, api, snapshot);
  }

  Future<AdminUserPage> list(AdminUserQuery q) => _guard(() async {
    final (session, api, snapshot) = _begin(q.accountId);
    await _afterChanges(q.accountId, session, api, snapshot);
    AdminUserPage failed(AdminReadFailure f) => AdminUserPage(
      accountId: q.accountId,
      query: q.query,
      sort: q.sort,
      descending: q.descending,
      page: q.page,
      failure: f,
    );
    if (!_offered()) return failed(AdminReadFailure.notAdmin);
    Future<OpenWebUiAdminUserPage> read(int page) => api.getAdminUsers(
      query: q.query,
      sort: _sorts[q.sort],
      descending: q.descending,
      page: page,
      authSnapshot: snapshot,
    );
    OpenWebUiAdminUserPage page;
    try {
      page = await read(q.page);
      _stillIn(q.accountId, session, api, snapshot);
      // People deleted elsewhere since the last page was read: the last
      // page there is now, never an empty table; with nobody left, page 1.
      // Each retry asks a smaller page, at most four of them, so a total
      // that keeps moving cannot keep this asking.
      for (
        var retries = 0;
        page.users.isEmpty && page.page > 1 && page.total > 0 && retries < 4;
        retries++
      ) {
        page = await read(math.min(page.lastPage, page.page - 1));
        _stillIn(q.accountId, session, api, snapshot);
      }
      if (page.users.isEmpty && page.total <= 0) {
        page = OpenWebUiAdminUserPage(
          users: const <OpenWebUiAdminUser>[],
          total: 0,
          page: 1,
        );
      }
    } on OpenWebUiAdminException catch (e) {
      _stillIn(q.accountId, session, api, snapshot);
      return failed(_readFailure(e, session));
    }
    return AdminUserPage(
      accountId: q.accountId,
      query: q.query,
      sort: q.sort,
      descending: q.descending,
      page: page.page,
      pageSize: openWebUiUserPageSize,
      total: page.total,
      items: [for (final u in page.users) _row(u)],
    );
  });

  Future<AdminUserDetail> get(AdminUserRef ref) => _guard(() async {
    final (session, api, snapshot) = _begin(ref.accountId);
    await _afterChanges(ref.accountId, session, api, snapshot);
    if (!_offered()) {
      return AdminUserDetail(
        accountId: ref.accountId,
        userId: ref.userId,
        failure: AdminReadFailure.notAdmin,
      );
    }
    return _read(ref.accountId, ref.userId, session, api, snapshot);
  });

  /// Sets a role, one change at a time, then reads the person back (after a
  /// refusal too, so one deleted meanwhile shows as gone). Never retried.
  Future<AdminChangeResult> setRole(AdminRoleChange change) => _change(
    change.accountId,
    change.userId,
    'admin-set-role',
    (api, snapshot) => api.setAdminUserRole(
      change.userId,
      _roles[change.role]!,
      authSnapshot: snapshot,
    ),
  );

  /// Changes only the name or email given.
  Future<AdminChangeResult> update(AdminUserEdit edit) => _change(
    edit.accountId,
    edit.userId,
    'admin-edit-user',
    (api, snapshot) => api.updateAdminUser(
      edit.userId,
      name: edit.name,
      email: edit.email,
      authSnapshot: snapshot,
    ),
  );

  /// Sets a password; the person is signed out everywhere.
  Future<AdminChangeResult> setPassword(AdminPasswordChange change) => _change(
    change.accountId,
    change.userId,
    'admin-set-password',
    (api, snapshot) => api.updateAdminUser(
      change.userId,
      password: change.password,
      authSnapshot: snapshot,
    ),
  );

  Future<AdminChangeResult> revokeSessions(AdminUserRef ref) => _change(
    ref.accountId,
    ref.userId,
    'admin-revoke-sessions',
    (api, snapshot) =>
        api.revokeAdminUserSessions(ref.userId, authSnapshot: snapshot),
  );

  /// Deletes the person; the read after a made delete finds them gone.
  Future<AdminChangeResult> delete(AdminUserRef ref) => _change(
    ref.accountId,
    ref.userId,
    'admin-delete-user',
    (api, snapshot) => api.deleteAdminUser(ref.userId, authSnapshot: snapshot),
  );

  /// Adds a person, one change at a time. Only the new id comes back.
  Future<AdminAddResult> add(AdminUserNew person) {
    final (Object, ApiService, ApiAuthSnapshot) begun;
    try {
      begun = _begin(person.accountId);
    } on RpcError catch (e) {
      return Future<AdminAddResult>.error(e);
    }
    return _oneAtATime(
      () => _guard(() async {
        final (session, api, snapshot) = begun;
        _stillIn(person.accountId, session, api, snapshot);
        AdminAddResult result(
          AdminChangeOutcome outcome, {
          String? userId,
          AdminRefusal? refusal,
          bool notAdmin = false,
        }) => AdminAddResult(
          accountId: person.accountId,
          outcome: outcome,
          userId: userId,
          refusal: refusal,
          notAdmin: notAdmin,
        );
        if (!_offered()) {
          return result(AdminChangeOutcome.refused, notAdmin: true);
        }
        final AdminAddResult answer;
        try {
          final id = await api.addAdminUser(
            name: person.name,
            email: person.email,
            password: person.password,
            role: _roles[person.role]!,
            authSnapshot: snapshot,
          );
          answer = result(AdminChangeOutcome.made, userId: id);
        } on OpenWebUiAdminException catch (e) {
          _stillIn(person.accountId, session, api, snapshot);
          _learn(e, session);
          return switch (e.failure) {
            OpenWebUiAdminFailure.notAdmin => result(
              AdminChangeOutcome.refused,
              notAdmin: true,
            ),
            OpenWebUiAdminFailure.sessionExpired => throw _sessionExpired,
            OpenWebUiAdminFailure.outcomeUnknown => result(
              AdminChangeOutcome.unknown,
            ),
            _ => result(
              AdminChangeOutcome.refused,
              refusal: _refusals[e.refusal ?? OpenWebUiAdminRefusal.other],
            ),
          };
        }
        _stillIn(person.accountId, session, api, snapshot);
        DebugLogger.info(
          'admin-add-user',
          scope: 'admin/users',
          data: {'outcome': answer.outcome.name},
        );
        return answer;
      }),
    );
  }

  /// One change for [userId]: run after the change before it, its outcome
  /// by the one rule, then the person read back (after a refusal too).
  Future<AdminChangeResult> _change(
    String accountId,
    String userId,
    String event,
    Future<void> Function(ApiService api, ApiAuthSnapshot snapshot) send,
  ) {
    // The account is checked when asked: a call refused here is answered at
    // once and never joins the chain, so it cannot let the next change
    // start before the one still out.
    final (Object, ApiService, ApiAuthSnapshot) begun;
    try {
      begun = _begin(accountId);
    } on RpcError catch (e) {
      return Future<AdminChangeResult>.error(e);
    }
    return _oneAtATime(
      () => _guard(() async {
        final (session, api, snapshot) = begun;
        _stillIn(accountId, session, api, snapshot);
        if (!_offered()) return _notAdmin(accountId, userId);
        AdminChangeOutcome outcome;
        AdminRefusal? refusal;
        try {
          await send(api, snapshot);
          outcome = AdminChangeOutcome.made;
        } on OpenWebUiAdminException catch (e) {
          _stillIn(accountId, session, api, snapshot);
          _learn(e, session);
          switch (e.failure) {
            case OpenWebUiAdminFailure.notAdmin:
              return _notAdmin(accountId, userId);
            case OpenWebUiAdminFailure.sessionExpired:
              throw _sessionExpired;
            case OpenWebUiAdminFailure.outcomeUnknown:
              outcome = AdminChangeOutcome.unknown;
            case _:
              outcome = AdminChangeOutcome.refused;
              refusal = _refusals[e.refusal ?? OpenWebUiAdminRefusal.other];
          }
        }
        _stillIn(accountId, session, api, snapshot);
        DebugLogger.info(
          event,
          scope: 'admin/users',
          data: {'outcome': outcome.name},
        );
        final detail = await _read(accountId, userId, session, api, snapshot);
        return AdminChangeResult(
          outcome: outcome,
          refusal: refusal,
          detail: detail,
        );
      }),
    );
  }

  /// One change at a time, as `ProfileService._oneAtATime` chains them: the
  /// next starts once the previous is over, whatever it ended in.
  Future<T> _oneAtATime<T>(Future<T> Function() change) {
    final done = Completer<void>();
    final previous = _changes;
    _changes = done.future;
    return previous.then((_) => change()).whenComplete(done.complete);
  }

  AdminChangeResult _notAdmin(String accountId, String userId) =>
      AdminChangeResult(
        outcome: AdminChangeOutcome.refused,
        notAdmin: true,
        detail: AdminUserDetail(
          accountId: accountId,
          userId: userId,
          failure: AdminReadFailure.notAdmin,
        ),
      );

  Future<AdminUserDetail> _read(
    String accountId,
    String userId,
    Object session,
    ApiService api,
    ApiAuthSnapshot snapshot,
  ) async {
    try {
      final d = await api.getAdminUser(userId, authSnapshot: snapshot);
      _stillIn(accountId, session, api, snapshot);
      return AdminUserDetail(
        accountId: accountId,
        userId: userId,
        user: _row(d.user),
        groups: [
          for (final (id, name) in d.groups) AdminGroupRef(id: id, name: name),
        ],
        isActive: d.isActive,
        isSelf: d.user.id == _container.read(currentUserProvider2)?.id,
      );
    } on OpenWebUiAdminException catch (e) {
      _stillIn(accountId, session, api, snapshot);
      return AdminUserDetail(
        accountId: accountId,
        userId: userId,
        failure: _readFailure(e, session),
      );
    }
  }

  /// The account in use, its session and a credential snapshot for
  /// [accountId]; refused unless it is that account.
  (Object, ApiService, ApiAuthSnapshot) _begin(String accountId) {
    final api = _container.read(apiServiceProvider);
    if (api == null ||
        api.serverConfig.id != accountId ||
        !_container.read(openWebUiAccountAvailableProvider)) {
      throw _sessionExpired;
    }
    return (
      _container.read(openWebUiAuthSessionEpochProvider),
      api,
      api.captureAuthSnapshot(),
    );
  }

  /// Still the account, session and credential a call began with.
  void _stillIn(
    String accountId,
    Object session,
    ApiService api,
    ApiAuthSnapshot snapshot,
  ) {
    if (!identical(
          session,
          _container.read(openWebUiAuthSessionEpochProvider),
        ) ||
        !identical(api, _container.read(apiServiceProvider)) ||
        api.serverConfig.id != accountId ||
        !api.authSnapshotIsCurrent(snapshot)) {
      throw _sessionExpired;
    }
  }

  bool _offered() => _container.read(openWebUiAdminPanelOfferedProvider);

  AdminReadFailure _readFailure(OpenWebUiAdminException e, Object session) {
    _learn(e, session);
    return switch (e.failure) {
      OpenWebUiAdminFailure.notAdmin => AdminReadFailure.notAdmin,
      OpenWebUiAdminFailure.notFound => AdminReadFailure.notFound,
      OpenWebUiAdminFailure.sessionExpired => throw _sessionExpired,
      _ => AdminReadFailure.unreachable,
    };
  }

  /// A role `/api/v1/auths/` named after a 401: the panel follows it at once.
  void _learn(OpenWebUiAdminException e, Object session) {
    final role = e.observedRole;
    if (role == null) return;
    _container
        .read(openWebUiObservedRoleProvider.notifier)
        .observe(session, role);
  }

  /// Runs [call]; anything but an [RpcError] leaves as a fixed message, so
  /// no exception's text (a URL with a search in it, a server's words) is
  /// shown or logged.
  static Future<T> _guard<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on RpcError {
      rethrow;
    } catch (e) {
      DebugLogger.warning(
        'admin-call-failed',
        scope: 'admin/users',
        data: {'type': e.runtimeType.toString()},
      );
      throw const RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the admin call failed',
      );
    }
  }

  static AdminUserRow _row(OpenWebUiAdminUser u) => AdminUserRow(
    id: u.id,
    name: u.name,
    email: u.email,
    role: u.role,
    lastActiveAt: u.lastActiveAt * 1000,
    createdAt: u.createdAt * 1000,
  );

  static const _sessionExpired = RpcError(
    code: ConduitErrorCodes.sessionExpired,
    debugMessage: 'another account is in use',
  );

  static const _sorts = <AdminUserSort, OpenWebUiUserSort>{
    AdminUserSort.name: OpenWebUiUserSort.name,
    AdminUserSort.role: OpenWebUiUserSort.role,
    AdminUserSort.email: OpenWebUiUserSort.email,
    AdminUserSort.lastActive: OpenWebUiUserSort.lastActive,
    AdminUserSort.created: OpenWebUiUserSort.created,
  };

  static const _refusals = <OpenWebUiAdminRefusal, AdminRefusal>{
    OpenWebUiAdminRefusal.prohibited: AdminRefusal.prohibited,
    OpenWebUiAdminRefusal.notFound: AdminRefusal.notFound,
    OpenWebUiAdminRefusal.emailTaken: AdminRefusal.emailTaken,
    OpenWebUiAdminRefusal.invalidEmail: AdminRefusal.invalidEmail,
    OpenWebUiAdminRefusal.password: AdminRefusal.password,
    OpenWebUiAdminRefusal.other: AdminRefusal.other,
  };

  static const _roles = <AdminRole, OpenWebUiUserRole>{
    AdminRole.admin: OpenWebUiUserRole.admin,
    AdminRole.user: OpenWebUiUserRole.user,
    AdminRole.pending: OpenWebUiUserRole.pending,
  };
}
