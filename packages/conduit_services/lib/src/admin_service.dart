import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:conduit_core/admin/openwebui_admin_access.dart';
import 'package:conduit_core/admin/openwebui_admin_groups.dart';
import 'package:conduit_core/admin/openwebui_admin_import.dart';
import 'package:conduit_core/admin/openwebui_admin_import_file.dart';
import 'package:conduit_core/admin/openwebui_admin_permissions.dart';
import 'package:conduit_core/admin/openwebui_admin_settings.dart';
import 'package:conduit_core/admin/openwebui_admin_users.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/tether/tether_offers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'settled.dart';

/// `admin.*`: the Admin Panel of the Open WebUI account in use, through
/// core's admin user calls.
///
/// Each call names its account. It is refused (`auth.sessionExpired`), with
/// nothing sent, unless that account is the one in use, and its answer is
/// dropped the same way if another account took over while it was out. No
/// list is kept here: every page is asked for and answered. Only the action
/// and its outcome are logged, never a person, a search or a server's text.
final class AdminService {
  AdminService(this._container) {
    // Another account, or this one signed in again: the held rows go.
    _container.listen<Object>(
      openWebUiAuthSessionEpochProvider,
      (_, _) => _dropHeld('session'),
    );
  }

  final ProviderContainer _container;

  /// The one import held, in memory only. Its life:
  ///
  /// | When | What is held after |
  /// |---|---|
  /// | a preview starts | nothing: the import before is ended |
  /// | the newest preview ends, its window still open, rows ready | the ready rows, each unsent, with their passwords |
  /// | an older preview ends, or one whose window has closed | nothing installed |
  /// | a row is sent | that row out, then its outcome; an end that can't be told leaves it not known |
  /// | a row is made or refused (sent, or checked) | that row's password dropped; its line, email and outcome kept |
  /// | a row is checked (unsent, not known or retry) | looked up: made, retry, or as it was when not read |
  /// | its window cancels it | nothing |
  /// | its window cancels with no import id (its preview call gave up) | nothing, and a preview it is reading installs nothing |
  /// | the account, server or session changes | nothing |
  /// | a send or a check finds the account no longer an admin | nothing |
  /// | a members send or check finds the group gone | nothing |
  /// | its window's RPC session closes | nothing |
  ///
  /// Only the window that read it may send, check or cancel its rows
  /// ([_heldFor]), and a row goes out only while it is still the one held.
  _HeldImport? _held;

  /// The newest preview, by its number and window: an older one, or one
  /// whose window closed while it read, installs nothing.
  var _previews = 0;
  String? _previewWindow;

  /// The hidden switches from the last `/api/config` read that answered,
  /// for each account and server address ([_hidden]): another account's
  /// read never replaces them, and they outlive a sign-in again.
  final _lastHidden = <(String, String), Set<(String, String)>>{};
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

  /// Every group on the server.
  Future<AdminGroupList> listGroups(AdminGroupListQuery q) => _guard(() async {
    final (session, api, snapshot) = _begin(q.accountId);
    _groupsHere();
    await _afterChanges(q.accountId, session, api, snapshot);
    _groupsHere();
    if (!_offered()) {
      return AdminGroupList(
        accountId: q.accountId,
        failure: AdminReadFailure.notAdmin,
      );
    }
    try {
      final groups = await api.getAdminGroups(authSnapshot: snapshot);
      _stillIn(q.accountId, session, api, snapshot);
      final unassignsTasks = await _unassignsTasks();
      // That wait is a second place another account can come in: none of
      // this account's groups is answered then, and the flag is not
      // another server's.
      _stillIn(q.accountId, session, api, snapshot);
      return AdminGroupList(
        accountId: q.accountId,
        groups: [for (final g in groups) _group(g)],
        unassignsTasks: unassignsTasks,
      );
    } on OpenWebUiAdminException catch (e) {
      _stillIn(q.accountId, session, api, snapshot);
      return AdminGroupList(
        accountId: q.accountId,
        failure: _readFailure(e, session),
      );
    }
  });

  /// Whether a group change unassigns tasks on this account's server, as
  /// a config read for it says. The config at hand answers when it knows;
  /// when it doesn't (none read yet, another server's, a version this app
  /// can't read), it is read again once and the answer waits for that one
  /// request, never for the provider's retries. A read that fails says
  /// nothing (false), and the groups are answered either way.
  Future<bool> _unassignsTasks() async {
    bool? known() =>
        _container.read(openWebUiGroupChangesUnassignTasksProvider);
    try {
      await readSettled(_container, backendConfigProvider.future);
    } on Object {
      // The read below decides.
    }
    if (known() == null) {
      try {
        await _container.read(backendConfigProvider.notifier).refresh();
      } on Object {
        // Not known: nothing is said.
      }
    }
    return known() ?? false;
  }

  /// One group.
  Future<AdminGroupDetail> getGroup(AdminGroupKey key) => _guard(() async {
    final (session, api, snapshot) = _begin(key.accountId);
    _groupsHere();
    await _afterChanges(key.accountId, session, api, snapshot);
    _groupsHere();
    if (!_offered()) {
      return AdminGroupDetail(
        accountId: key.accountId,
        groupId: key.groupId,
        failure: AdminReadFailure.notAdmin,
      );
    }
    return _readGroup(key.accountId, key.groupId, session, api, snapshot);
  });

  /// A group's permissions as the editor draws them: its own switches as
  /// stored, what its members get anyway (the server's preview of what it
  /// inherits, filled from the defaults read where the server doesn't fill
  /// it), and which switches ask first, at the `updatedAt` read.
  Future<AdminGroupPermissions> groupPermissions(AdminGroupKey key) =>
      _guard(() async {
        final (session, api, snapshot) = _begin(key.accountId);
        _groupsHere();
        await _afterChanges(key.accountId, session, api, snapshot);
        _groupsHere();
        AdminGroupPermissions failed(AdminReadFailure f) =>
            AdminGroupPermissions(
              accountId: key.accountId,
              groupId: key.groupId,
              failure: f,
            );
        if (!_offered()) return failed(AdminReadFailure.notAdmin);
        try {
          final group = await api.getAdminGroup(
            key.groupId,
            authSnapshot: snapshot,
          );
          _stillIn(key.accountId, session, api, snapshot);
          // The server's version may have become known while this waited.
          _groupsHere();
          final inherited = await api.getAdminGroupInheritedPermissions(
            key.groupId,
            authSnapshot: snapshot,
          );
          _stillIn(key.accountId, session, api, snapshot);
          _groupsHere();
          final defaults = await api.getDefaultPermissions(
            authSnapshot: snapshot,
          );
          _stillIn(key.accountId, session, api, snapshot);
          final hidden = await _hidden(key.accountId, api, snapshot, session);
          _stillIn(key.accountId, session, api, snapshot);
          return AdminGroupPermissions(
            accountId: key.accountId,
            groupId: key.groupId,
            updatedAt: group.updatedAt,
            entries: [
              for (final e in openWebUiPermissionEntries(
                own: group.permissions,
                inherited: inherited,
                defaults: defaults,
              ))
                if (!hidden.contains((e.section, e.key)))
                  AdminPermission(
                    section: e.section,
                    key: e.key,
                    own: e.own,
                    granted: e.granted,
                    sensitive: e.sensitive,
                  ),
            ],
          );
        } on OpenWebUiAdminException catch (e) {
          _stillIn(key.accountId, session, api, snapshot);
          return failed(_readFailure(e, session));
        }
      });

  /// The models, knowledge and tools a group's members can reach, as the
  /// server's preview of the group lists them (one request; the server reads
  /// each of the three whole).
  Future<AdminGroupAccess> groupAccess(AdminGroupKey key) => _guard(() async {
    final (session, api, snapshot) = _begin(key.accountId);
    _groupsHere();
    await _afterChanges(key.accountId, session, api, snapshot);
    _groupsHere();
    AdminGroupAccess failed(AdminReadFailure f) => AdminGroupAccess(
      accountId: key.accountId,
      groupId: key.groupId,
      failure: f,
    );
    if (!_offered()) return failed(AdminReadFailure.notAdmin);
    try {
      final access = await api.getAdminGroupAccess(
        key.groupId,
        authSnapshot: snapshot,
      );
      _stillIn(key.accountId, session, api, snapshot);
      AdminAccessList list(OpenWebUiAccessList l) => AdminAccessList(
        items: [
          for (final i in l.items) AdminAccessItem(id: i.id, name: i.name),
        ],
        total: l.total,
      );
      return AdminGroupAccess(
        accountId: key.accountId,
        groupId: key.groupId,
        models: list(access.models),
        knowledge: list(access.knowledge),
        tools: list(access.tools),
      );
    } on OpenWebUiAdminException catch (e) {
      _stillIn(key.accountId, session, api, snapshot);
      return failed(_readFailure(e, session));
    }
  });

  /// The default permissions every user starts from, as the editor draws
  /// them (each switch its stored value), at a version a save is checked
  /// against, with the server's stock values for Reset to Defaults.
  Future<AdminDefaultPermissions> defaultPermissions(
    AdminDefaultPermissionsQuery q,
  ) => _guard(() async {
    final (session, api, snapshot) = _begin(q.accountId);
    _groupsHere();
    await _afterChanges(q.accountId, session, api, snapshot);
    _groupsHere();
    if (!_offered()) {
      return AdminDefaultPermissions(
        accountId: q.accountId,
        failure: AdminReadFailure.notAdmin,
      );
    }
    return _readDefaults(q.accountId, session, api, snapshot);
  });

  Future<AdminDefaultPermissions> _readDefaults(
    String accountId,
    Object session,
    ApiService api,
    ApiAuthSnapshot snapshot,
  ) async {
    try {
      final read = await api.getDefaultPermissions(authSnapshot: snapshot);
      _stillIn(accountId, session, api, snapshot);
      _groupsHere();
      // The stock values only offer Reset: not read for a reason Try Again
      // may get past, the defaults are still drawn, without them.
      var stock = const <String, Object?>{};
      try {
        stock = await api.getStockDefaultPermissions(authSnapshot: snapshot);
      } on OpenWebUiAdminException catch (e) {
        if (e.failure
            case OpenWebUiAdminFailure.notAdmin ||
                OpenWebUiAdminFailure.sessionExpired) {
          rethrow;
        }
        _stillIn(accountId, session, api, snapshot);
        _learn(e, session);
      }
      _stillIn(accountId, session, api, snapshot);
      final hidden = await _hidden(accountId, api, snapshot, session);
      _stillIn(accountId, session, api, snapshot);
      bool shown(OpenWebUiPermissionEntry e) =>
          !hidden.contains((e.section, e.key));
      return AdminDefaultPermissions(
        accountId: accountId,
        version: openWebUiPermissionsVersion(read),
        entries: [
          for (final e in openWebUiDefaultPermissionEntries(read))
            if (shown(e))
              AdminPermission(
                section: e.section,
                key: e.key,
                own: e.own,
                sensitive: e.sensitive,
              ),
        ],
        stock: [
          for (final e in openWebUiDefaultPermissionEntries(stock))
            if (shown(e) && e.own != null)
              AdminPermissionChange(
                section: e.section,
                key: e.key,
                value: e.own!,
              ),
        ],
      );
    } on OpenWebUiAdminException catch (e) {
      _stillIn(accountId, session, api, snapshot);
      return AdminDefaultPermissions(
        accountId: accountId,
        failure: _readFailure(e, session),
      );
    }
  }

  /// The switches hidden with their server feature, by the features the
  /// server's `/api/config` reports now (one request; nothing is published,
  /// so the app's config is as it was). Not read, or not a config: the
  /// flags last read here for this account at this address stand; before
  /// any, the app's own config.
  Future<Set<(String, String)>> _hidden(
    String accountId,
    ApiService api,
    ApiAuthSnapshot snapshot,
    Object session,
  ) async {
    final key = (accountId, api.serverConfig.url);
    try {
      final features = await api.getServerFeatures(authSnapshot: snapshot);
      // An answer counts only for the account it was asked for: one that
      // comes back after another account took charge stores nothing.
      _stillIn(accountId, session, api, snapshot);
      if (features != null) {
        final hidden = openWebUiPermissionsHiddenByFeatures(features);
        _lastHidden[key] = hidden;
        return hidden;
      }
    } on RpcError {
      rethrow;
    } on Object {
      // The flags last read stand.
    }
    final last = _lastHidden[key];
    if (last != null) return last;
    try {
      await _container.read(backendConfigProvider.future);
    } on Object {
      // Nothing read: nothing is hidden.
    }
    return _container.read(openWebUiPermissionsHiddenProvider);
  }

  /// Saves the switches changed in the default permissions. The server
  /// keeps no version and replaces the whole object, so the defaults are
  /// read just before the write: refused with nothing sent if they no
  /// longer read as when editing began, otherwise the switches changed
  /// are written into that read and every section sent. Between that read
  /// and the write (one round trip) a change made elsewhere, to any
  /// switch, is put back. Read back after, refused too.
  Future<AdminDefaultPermissionsResult> saveDefaultPermissions(
    AdminDefaultPermissionsEdit e,
  ) {
    final (Object, ApiService, ApiAuthSnapshot) begun;
    try {
      begun = _begin(e.accountId);
      _groupsHere();
    } on RpcError catch (error) {
      return Future<AdminDefaultPermissionsResult>.error(error);
    }
    return _oneAtATime(
      () => _guard(() async {
        final (session, api, snapshot) = begun;
        _stillIn(e.accountId, session, api, snapshot);
        if (!_offered()) {
          return AdminDefaultPermissionsResult(
            accountId: e.accountId,
            outcome: AdminChangeOutcome.refused,
            notAdmin: true,
          );
        }
        _groupsHere();
        AdminChangeOutcome outcome;
        AdminRefusal? refusal;
        try {
          final Map<String, Object?> now;
          try {
            now = await api.getDefaultPermissions(authSnapshot: snapshot);
          } on OpenWebUiAdminException catch (error) {
            if (error.failure
                case OpenWebUiAdminFailure.notAdmin ||
                    OpenWebUiAdminFailure.sessionExpired) {
              rethrow;
            }
            throw const _NotSent();
          }
          _stillIn(e.accountId, session, api, snapshot);
          _groupsHere();
          if (openWebUiPermissionsVersion(now) != e.seenVersion) {
            throw const _ChangedElsewhere();
          }
          await api.saveDefaultPermissions(
            openWebUiDefaultPermissionsBody(now, {
              for (final c in e.permissionChanges) (c.section, c.key): c.value,
            }),
            authSnapshot: snapshot,
          );
          outcome = AdminChangeOutcome.made;
        } on _ChangedElsewhere {
          outcome = AdminChangeOutcome.refused;
          refusal = AdminRefusal.changedElsewhere;
        } on _NotSent {
          outcome = AdminChangeOutcome.refused;
          refusal = AdminRefusal.notSent;
        } on OpenWebUiAdminException catch (error) {
          _stillIn(e.accountId, session, api, snapshot);
          _learn(error, session);
          switch (error.failure) {
            case OpenWebUiAdminFailure.notAdmin:
              return AdminDefaultPermissionsResult(
                accountId: e.accountId,
                outcome: AdminChangeOutcome.refused,
                notAdmin: true,
              );
            case OpenWebUiAdminFailure.sessionExpired:
              throw _sessionExpired;
            case OpenWebUiAdminFailure.outcomeUnknown:
              outcome = AdminChangeOutcome.unknown;
            case _:
              outcome = AdminChangeOutcome.refused;
              refusal = _refusals[error.refusal ?? OpenWebUiAdminRefusal.other];
          }
        }
        _stillIn(e.accountId, session, api, snapshot);
        DebugLogger.info(
          'admin-default-permissions',
          scope: 'admin/groups',
          data: {'outcome': outcome.name},
        );
        return AdminDefaultPermissionsResult(
          accountId: e.accountId,
          outcome: outcome,
          refusal: refusal,
          read: await _readDefaults(e.accountId, session, api, snapshot),
        );
      }),
    );
  }

  /// The admin settings Conduit edits, as the server's admin config holds
  /// them, with the groups a default group can be picked from. Offered
  /// from Open WebUI 0.12, as groups are.
  Future<AdminSettings> settings(AdminSettingsQuery q) => _guard(() async {
    final (session, api, snapshot) = _begin(q.accountId);
    _groupsHere();
    await _afterChanges(q.accountId, session, api, snapshot);
    _groupsHere();
    if (!_offered()) {
      return AdminSettings(
        accountId: q.accountId,
        object: q.object,
        failure: AdminReadFailure.notAdmin,
      );
    }
    try {
      final config = await _readObject(api, q.object, snapshot);
      _stillIn(q.accountId, session, api, snapshot);
      return await _settingsFrom(
        q.accountId,
        q.object,
        config,
        session,
        api,
        snapshot,
      );
    } on OpenWebUiAdminException catch (e) {
      _stillIn(q.accountId, session, api, snapshot);
      return AdminSettings(
        accountId: q.accountId,
        object: q.object,
        failure: _readFailure(e, session),
      );
    }
  });

  /// [object] as stored: the admin config, or the models config (never
  /// `/api/config`, whose default models are resolved for the reader).
  static Future<Map<String, Object?>> _readObject(
    ApiService api,
    AdminSettingsObject object,
    ApiAuthSnapshot snapshot,
  ) => switch (object) {
    AdminSettingsObject.config => api.getAdminConfig(authSnapshot: snapshot),
    AdminSettingsObject.models => api.getModelsConfig(authSnapshot: snapshot),
  };

  static Future<void> _writeObject(
    ApiService api,
    AdminSettingsObject object,
    Map<String, Object?> body,
    ApiAuthSnapshot snapshot,
  ) => switch (object) {
    AdminSettingsObject.config => api.saveAdminConfig(
      body,
      authSnapshot: snapshot,
    ),
    AdminSettingsObject.models => api.saveModelsConfig(
      body,
      authSnapshot: snapshot,
    ),
  };

  /// Whether [key] is a setting of [object].
  static bool _ofObject(String key, AdminSettingsObject object) =>
      openWebUiAdminSettingObject(key) ==
      switch (object) {
        AdminSettingsObject.config => OpenWebUiAdminSettingsObject.config,
        AdminSettingsObject.models => OpenWebUiAdminSettingsObject.models,
      };

  /// [config], an admin config just read, as the settings page draws it,
  /// with the server's groups read now. The two reads have their own
  /// fates: a groups read that fails leaves the config as read, with the
  /// groups said unread; only the admin role or the session being gone
  /// ends the whole answer.
  Future<AdminSettings> _settingsFrom(
    String accountId,
    AdminSettingsObject object,
    Map<String, Object?> config,
    Object session,
    ApiService api,
    ApiAuthSnapshot snapshot,
  ) async {
    final settings = [
      for (final MapEntry(:key, :value) in openWebUiAdminSettingsShown(
        config,
      ).entries)
        AdminSetting(
          key: key,
          value: _settingValue(value),
          asksWhen: switch (openWebUiAdminSettingAsksWhen[key]) {
            final asks? => _settingValue(asks),
            null => null,
          },
        ),
    ];
    // The models config names no group: no groups read. Its lists are
    // picked from the models the server lists itself, read now; a model a
    // device offers through Tether is that person's, not the server's.
    if (object == AdminSettingsObject.models) {
      try {
        final models = await api.getServerModels(authSnapshot: snapshot);
        _stillIn(accountId, session, api, snapshot);
        return AdminSettings(
          accountId: accountId,
          object: object,
          settings: settings,
          serverModels: [
            for (final m in models)
              if (!isTetherModel(m)) AdminModelRef(id: m.id, name: m.name),
          ],
        );
      } on Object catch (e) {
        if (e is! DioException && e is! FormatException) rethrow;
        _stillIn(accountId, session, api, snapshot);
        return AdminSettings(
          accountId: accountId,
          object: object,
          settings: settings,
          serverModelsUnread: true,
        );
      }
    }
    // No groups request to a server known to be older than 0.12, also when
    // that became known during the config read (an unknown version is
    // asked): the config read stands, the groups said unread.
    if (_offered() && !_container.read(openWebUiAdminGroupsOfferedProvider)) {
      return AdminSettings(
        accountId: accountId,
        settings: settings,
        groupsUnread: true,
      );
    }
    try {
      final groups = await api.getAdminGroups(authSnapshot: snapshot);
      _stillIn(accountId, session, api, snapshot);
      return AdminSettings(
        accountId: accountId,
        settings: settings,
        groups: [
          for (final g
              in groups.toList()..sort(
                (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
              ))
            AdminGroupRef(id: g.id, name: g.name),
        ],
      );
    } on OpenWebUiAdminException catch (e) {
      _stillIn(accountId, session, api, snapshot);
      final failure = _readFailure(e, session);
      if (failure == AdminReadFailure.notAdmin) {
        return AdminSettings(accountId: accountId, failure: failure);
      }
      return AdminSettings(
        accountId: accountId,
        settings: settings,
        groupsUnread: true,
      );
    }
  }

  /// Saves the admin settings changed. The server keeps no version and
  /// replaces every field of its admin config, so the config is read just
  /// before the write: refused with nothing sent if a changed setting no
  /// longer holds the value seen in that read, otherwise every field the
  /// admin did not change is sent back as that read holds it, the two-step
  /// policy left out (`openWebUiAdminConfigBody`). That check holds up to
  /// the read only: a change made elsewhere between the read and the write
  /// (one round trip), to any field, is overwritten, and a changed setting
  /// so overwritten reads back as made. The config is read again after,
  /// and each change is told from that read: stored as sent, not stored, or
  /// not known.
  Future<AdminSettingsResult> saveSettings(AdminSettingsEdit e) {
    final (Object, ApiService, ApiAuthSnapshot) begun;
    try {
      begun = _begin(e.accountId);
      _groupsHere();
    } on RpcError catch (error) {
      return Future<AdminSettingsResult>.error(error);
    }
    return _oneAtATime(
      () => _guard(() async {
        final (session, api, snapshot) = begun;
        final id = e.accountId;
        _stillIn(id, session, api, snapshot);
        AdminSettingsResult refused(
          AdminRefusal? refusal, {
          bool notAdmin = false,
          List<String> changedElsewhere = const <String>[],
          AdminSettings? read,
        }) => AdminSettingsResult(
          accountId: id,
          outcome: AdminSettingsOutcome.refused,
          refusal: refusal,
          notAdmin: notAdmin,
          changedElsewhere: changedElsewhere,
          read: read,
        );
        if (!_offered()) return refused(null, notAdmin: true);
        _groupsHere();
        final changes = <String, Object>{};
        final seen = <String, Object>{};
        for (final c in e.changes) {
          // One object a save: a setting of the other is refused, nothing
          // read or sent.
          if (!_ofObject(c.key, e.object)) return refused(AdminRefusal.other);
          final value = _settingObject(c.value);
          final was = _settingObject(c.seen);
          final problem = value == null
              ? OpenWebUiAdminSettingProblem.wrongKind
              : openWebUiAdminSettingProblem(c.key, value);
          if (problem == OpenWebUiAdminSettingProblem.email) {
            return refused(AdminRefusal.invalidEmail);
          }
          if (value == null ||
              was == null ||
              problem != null ||
              changes.containsKey(c.key) ||
              openWebUiAdminSettingProblem(c.key, was) ==
                  OpenWebUiAdminSettingProblem.wrongKind) {
            return refused(AdminRefusal.other);
          }
          changes[c.key] = value;
          seen[c.key] = was;
        }
        if (changes.isEmpty) return refused(AdminRefusal.other);
        Future<AdminSettings?> readNow() async {
          try {
            final config = await _readObject(api, e.object, snapshot);
            _stillIn(id, session, api, snapshot);
            return await _settingsFrom(
              id,
              e.object,
              config,
              session,
              api,
              snapshot,
            );
          } on OpenWebUiAdminException catch (error) {
            _stillIn(id, session, api, snapshot);
            if (error.failure == OpenWebUiAdminFailure.sessionExpired) {
              throw _sessionExpired;
            }
            _learn(error, session);
            return null;
          }
        }

        final Map<String, Object?> fresh;
        try {
          fresh = await _readObject(api, e.object, snapshot);
        } on OpenWebUiAdminException catch (error) {
          _stillIn(id, session, api, snapshot);
          _learn(error, session);
          return switch (error.failure) {
            OpenWebUiAdminFailure.notAdmin => refused(null, notAdmin: true),
            OpenWebUiAdminFailure.sessionExpired => throw _sessionExpired,
            _ => refused(AdminRefusal.notSent),
          };
        }
        _stillIn(id, session, api, snapshot);
        _groupsHere();
        final elsewhere = openWebUiAdminSettingsChangedElsewhere(seen, fresh);
        if (elsewhere.isNotEmpty) {
          _logSettings('changedElsewhere', changes.keys);
          return refused(
            AdminRefusal.changedElsewhere,
            changedElsewhere: [
              for (final key in openWebUiAdminSettingKinds.keys)
                if (elsewhere.contains(key)) key,
            ],
            read: await _settingsFrom(
              id,
              e.object,
              fresh,
              session,
              api,
              snapshot,
            ),
          );
        }
        bool answered;
        try {
          await _writeObject(
            api,
            e.object,
            openWebUiAdminConfigBody(fresh, changes),
            snapshot,
          );
          answered = true;
        } on OpenWebUiAdminException catch (error) {
          _stillIn(id, session, api, snapshot);
          _learn(error, session);
          switch (error.failure) {
            case OpenWebUiAdminFailure.notAdmin:
              return refused(null, notAdmin: true);
            case OpenWebUiAdminFailure.sessionExpired:
              throw _sessionExpired;
            case OpenWebUiAdminFailure.outcomeUnknown:
              answered = false;
            case _:
              _logSettings('refused', changes.keys);
              return refused(
                _refusals[error.refusal ?? OpenWebUiAdminRefusal.other],
                read: await readNow(),
              );
          }
        }
        _stillIn(id, session, api, snapshot);
        // Told from a read after the write, field by field.
        Map<String, Object?>? after;
        try {
          after = await _readObject(api, e.object, snapshot);
        } on OpenWebUiAdminException catch (error) {
          _stillIn(id, session, api, snapshot);
          if (error.failure == OpenWebUiAdminFailure.sessionExpired) {
            throw _sessionExpired;
          }
          _learn(error, session);
        }
        _stillIn(id, session, api, snapshot);
        final ordered = [
          for (final key in openWebUiAdminSettingKinds.keys)
            if (changes.containsKey(key)) key,
        ];
        if (after == null) {
          _logSettings('unknown', changes.keys);
          return AdminSettingsResult(
            accountId: id,
            outcome: AdminSettingsOutcome.unknown,
            notKnown: ordered,
          );
        }
        final notAsSent = openWebUiAdminSettingsNotAsSent(changes, after);
        final missing = [
          for (final key in ordered)
            if (notAsSent.contains(key)) key,
        ];
        final outcome = missing.isEmpty
            ? AdminSettingsOutcome.made
            : answered
            ? AdminSettingsOutcome.notStored
            : AdminSettingsOutcome.unknown;
        _logSettings(outcome.name, changes.keys);
        return AdminSettingsResult(
          accountId: id,
          outcome: outcome,
          notStored: answered ? missing : const <String>[],
          notKnown: answered ? const <String>[] : missing,
          read: await _settingsFrom(
            id,
            e.object,
            after,
            session,
            api,
            snapshot,
          ),
        );
      }),
    );
  }

  /// Check Again: reads the admin config and answers, setting by setting,
  /// whether it holds each change as a save sends it (core's
  /// `openWebUiAdminSettingsNotAsSent`): made when it holds them all, else
  /// not stored for the ones it doesn't. Writes nothing; a config that
  /// can't be read answers refused, not sent.
  Future<AdminSettingsResult> checkSettings(AdminSettingsEdit e) =>
      _guard(() async {
        final (session, api, snapshot) = _begin(e.accountId);
        _groupsHere();
        await _afterChanges(e.accountId, session, api, snapshot);
        _groupsHere();
        final id = e.accountId;
        AdminSettingsResult refused(
          AdminRefusal? refusal, {
          bool notAdmin = false,
        }) => AdminSettingsResult(
          accountId: id,
          outcome: AdminSettingsOutcome.refused,
          refusal: refusal,
          notAdmin: notAdmin,
        );
        if (!_offered()) return refused(null, notAdmin: true);
        final changes = <String, Object>{};
        for (final c in e.changes) {
          final value = _settingObject(c.value);
          if (value == null ||
              !_ofObject(c.key, e.object) ||
              changes.containsKey(c.key) ||
              openWebUiAdminSettingProblem(c.key, value) != null) {
            return refused(AdminRefusal.other);
          }
          changes[c.key] = value;
        }
        final Map<String, Object?> now;
        try {
          now = await _readObject(api, e.object, snapshot);
        } on OpenWebUiAdminException catch (error) {
          _stillIn(id, session, api, snapshot);
          _learn(error, session);
          return switch (error.failure) {
            OpenWebUiAdminFailure.notAdmin => refused(null, notAdmin: true),
            OpenWebUiAdminFailure.sessionExpired => throw _sessionExpired,
            _ => refused(AdminRefusal.notSent),
          };
        }
        _stillIn(id, session, api, snapshot);
        final notAsSent = openWebUiAdminSettingsNotAsSent(changes, now);
        final missing = [
          for (final key in openWebUiAdminSettingKinds.keys)
            if (notAsSent.contains(key)) key,
        ];
        return AdminSettingsResult(
          accountId: id,
          outcome: missing.isEmpty
              ? AdminSettingsOutcome.made
              : AdminSettingsOutcome.notStored,
          notStored: missing,
          read: await _settingsFrom(id, e.object, now, session, api, snapshot),
        );
      });

  /// Logs a settings save's outcome and the names of the settings it
  /// changed: never a value.
  static void _logSettings(String outcome, Iterable<String> keys) =>
      DebugLogger.info(
        'admin-settings-save',
        scope: 'admin/settings',
        data: {'outcome': outcome, 'keys': (keys.toList()..sort()).join(',')},
      );

  static AdminSettingValue _settingValue(Object value) => switch (value) {
    final bool flag => AdminSettingValue(flag: flag),
    final List<String> ids => AdminSettingValue(ids: ids),
    _ => AdminSettingValue(text: value as String),
  };

  /// A wire value as core takes it: exactly one of a switch, text or ids.
  static Object? _settingObject(AdminSettingValue v) => switch (v) {
    AdminSettingValue(flag: final flag?, text: null, ids: null) => flag,
    AdminSettingValue(flag: null, text: final text?, ids: null) => text,
    AdminSettingValue(flag: null, text: null, ids: final ids?) => ids,
    _ => null,
  };

  /// One page of a group's members.
  Future<AdminGroupMembersPage> groupMembers(AdminGroupMembersQuery q) =>
      _guard(() async {
        final (session, api, snapshot) = _begin(q.accountId);
        _groupsHere();
        await _afterChanges(q.accountId, session, api, snapshot);
        _groupsHere();
        AdminGroupMembersPage failed(AdminReadFailure f) =>
            AdminGroupMembersPage(
              accountId: q.accountId,
              groupId: q.groupId,
              membership: q.membership,
              query: q.query,
              page: q.page,
              failure: f,
            );
        if (!_offered()) return failed(AdminReadFailure.notAdmin);
        try {
          Future<OpenWebUiAdminGroupMembersPage> read(int page) =>
              api.getAdminGroupMembers(
                q.groupId,
                membership: q.membership == AdminGroupMembership.inherited
                    ? OpenWebUiGroupMembership.inherited
                    : OpenWebUiGroupMembership.direct,
                query: q.query,
                page: page,
                authSnapshot: snapshot,
              );
          var page = await read(q.page);
          _stillIn(q.accountId, session, api, snapshot);
          // Members gone since the page was asked for: the last page there
          // is now, as the people list does, at most four asks.
          for (
            var retries = 0;
            page.members.isEmpty &&
                page.page > 1 &&
                page.total > 0 &&
                retries < 4;
            retries++
          ) {
            final last =
                (page.total + openWebUiGroupMembersPageSize - 1) ~/
                openWebUiGroupMembersPageSize;
            page = await read(math.min(last, page.page - 1));
            _stillIn(q.accountId, session, api, snapshot);
          }
          // Nobody left at all: page 1, as the people list answers.
          if (page.members.isEmpty && page.total <= 0 && page.page > 1) {
            page = OpenWebUiAdminGroupMembersPage(
              members: const <OpenWebUiAdminGroupMember>[],
              total: 0,
              page: 1,
              direct: page.direct,
              inherited: page.inherited,
            );
          }
          return AdminGroupMembersPage(
            accountId: q.accountId,
            groupId: q.groupId,
            membership: q.membership,
            query: q.query,
            page: page.page,
            pageSize: openWebUiGroupMembersPageSize,
            total: page.total,
            direct: page.direct,
            inherited: page.inherited,
            items: [
              for (final m in page.members)
                AdminGroupMember(
                  id: m.id,
                  name: m.name,
                  email: m.email,
                  role: m.role,
                  direct: m.direct,
                  viaGroupIds: m.viaGroupIds,
                ),
            ],
          );
        } on OpenWebUiAdminException catch (e) {
          _stillIn(q.accountId, session, api, snapshot);
          return failed(_readFailure(e, session));
        }
      });

  /// Makes a group; it is read back by the id the answer named.
  Future<AdminGroupChangeResult> createGroup(AdminGroupNew g) => _groupChange(
    g.accountId,
    null,
    'admin-group-create',
    (api, snapshot) => api.createAdminGroup(
      name: g.name,
      description: g.groupDescription,
      parentGroupId: g.parentGroupId,
      share: _shares[g.share]!,
      authSnapshot: snapshot,
    ),
  );

  /// Changes a group: read first, and refused with nothing sent if it
  /// changed since editing began (its `updatedAt`; the server keeps no
  /// version). The server needs the name and description every time: those
  /// not edited are sent as just read. Permissions are sent only when
  /// switches changed: written into the group's permissions as that read
  /// found them, and the whole object sent, since the server replaces it.
  /// Between that read and the write (one round trip) a change made
  /// elsewhere, to any switch, is put back; before that read, it refuses.
  Future<AdminGroupChangeResult> updateGroup(AdminGroupEdit e) => _groupChange(
    e.accountId,
    e.groupId,
    'admin-group-update',
    (api, snapshot) async {
      final OpenWebUiAdminGroup now;
      try {
        now = await api.getAdminGroup(e.groupId, authSnapshot: snapshot);
      } on OpenWebUiAdminException catch (error) {
        // Not read for a reason other than these: nothing is sent, and the
        // answer says so rather than that the server refused it.
        if (error.failure
            case OpenWebUiAdminFailure.notFound ||
                OpenWebUiAdminFailure.notAdmin ||
                OpenWebUiAdminFailure.sessionExpired) {
          rethrow;
        }
        throw const _NotSent();
      }
      if (now.updatedAt != e.seenUpdatedAt) {
        throw const _ChangedElsewhere();
      }
      await api.updateAdminGroup(
        e.groupId,
        name: e.name ?? now.name,
        description: e.groupDescription ?? now.description,
        move: e.move,
        moveTo: e.parentGroupId,
        share: e.share == null ? null : _shares[e.share],
        defaultModels: e.defaultModels,
        data: now.data,
        // The server replaces the object: the rest (unknown keys too) goes
        // back as this read found it.
        permissions: e.permissionChanges.isEmpty
            ? null
            : mergeOpenWebUiPermissions(now.permissions, {
                for (final c in e.permissionChanges)
                  (c.section, c.key): c.value,
              }),
        authSnapshot: snapshot,
      );
      return e.groupId;
    },
  );

  Future<AdminGroupChangeResult> deleteGroup(AdminGroupKey key) => _groupChange(
    key.accountId,
    key.groupId,
    'admin-group-delete',
    (api, snapshot) async {
      await api.deleteAdminGroup(key.groupId, authSnapshot: snapshot);
      return key.groupId;
    },
  );

  /// Adds people directly; those the group still lacks after it (the
  /// server drops ids it has no person for) come back as dropped.
  Future<AdminGroupChangeResult> addGroupMembers(AdminGroupMemberChange c) =>
      _groupChange(c.accountId, c.groupId, 'admin-group-members-add', (
        api,
        snapshot,
      ) async {
        await api.addAdminGroupMembers(
          c.groupId,
          c.userIds,
          authSnapshot: snapshot,
        );
        return c.groupId;
      }, asked: c.userIds);

  Future<AdminGroupChangeResult> removeGroupMembers(AdminGroupMemberChange c) =>
      _groupChange(c.accountId, c.groupId, 'admin-group-members-remove', (
        api,
        snapshot,
      ) async {
        await api.removeAdminGroupMembers(
          c.groupId,
          c.userIds,
          authSnapshot: snapshot,
        );
        return c.groupId;
      });

  /// One group change, behind the change before it: its outcome by the one
  /// rule, then the group read back (after a refusal too). [send] answers
  /// the group's id (null when a create named none). With [asked], an add's
  /// people still missing after it are named.
  Future<AdminGroupChangeResult> _groupChange(
    String accountId,
    String? groupId,
    String event,
    Future<String?> Function(ApiService api, ApiAuthSnapshot snapshot) send, {
    List<String> asked = const <String>[],
  }) {
    final (Object, ApiService, ApiAuthSnapshot) begun;
    try {
      begun = _begin(accountId);
      _groupsHere();
    } on RpcError catch (e) {
      return Future<AdminGroupChangeResult>.error(e);
    }
    return _oneAtATime(
      () => _guard(() async {
        final (session, api, snapshot) = begun;
        _stillIn(accountId, session, api, snapshot);
        AdminGroupChangeResult result(
          AdminChangeOutcome outcome, {
          String? id,
          AdminRefusal? refusal,
          bool notAdmin = false,
          AdminGroupDetail? detail,
          List<String> dropped = const <String>[],
          bool unchecked = false,
        }) => AdminGroupChangeResult(
          accountId: accountId,
          outcome: outcome,
          groupId: id ?? groupId ?? '',
          refusal: refusal,
          notAdmin: notAdmin,
          detail: detail,
          droppedUserIds: dropped,
          membersUnchecked: unchecked,
        );
        if (!_offered()) {
          return result(AdminChangeOutcome.refused, notAdmin: true);
        }
        // The server's version may have become known while this waited.
        _groupsHere();
        AdminChangeOutcome outcome;
        AdminRefusal? refusal;
        String? id = groupId;
        try {
          id = await send(api, snapshot) ?? groupId;
          outcome = AdminChangeOutcome.made;
        } on _ChangedElsewhere {
          outcome = AdminChangeOutcome.refused;
          refusal = AdminRefusal.changedElsewhere;
        } on _NotSent {
          outcome = AdminChangeOutcome.refused;
          refusal = AdminRefusal.notSent;
        } on OpenWebUiAdminException catch (e) {
          _stillIn(accountId, session, api, snapshot);
          _learn(e, session);
          switch (e.failure) {
            case OpenWebUiAdminFailure.notAdmin:
              return result(AdminChangeOutcome.refused, notAdmin: true);
            case OpenWebUiAdminFailure.sessionExpired:
              throw _sessionExpired;
            case OpenWebUiAdminFailure.outcomeUnknown:
              outcome = AdminChangeOutcome.unknown;
            case OpenWebUiAdminFailure.notFound:
              outcome = AdminChangeOutcome.refused;
              refusal = AdminRefusal.notFound;
            case _:
              outcome = AdminChangeOutcome.refused;
              refusal = _refusals[e.refusal ?? OpenWebUiAdminRefusal.other];
          }
        }
        _stillIn(accountId, session, api, snapshot);
        DebugLogger.info(
          event,
          scope: 'admin/groups',
          data: {'outcome': outcome.name},
        );
        if (id == null || id.isEmpty) return result(outcome, refusal: refusal);
        final detail = await _readGroup(accountId, id, session, api, snapshot);
        var dropped = const <String>[];
        var unchecked = false;
        var notAdmin = false;
        if (asked.isNotEmpty && outcome == AdminChangeOutcome.made) {
          try {
            final present = await api.getAdminGroupMemberIds(
              id,
              authSnapshot: snapshot,
            );
            _stillIn(accountId, session, api, snapshot);
            dropped = [
              for (final u in asked)
                if (!present.contains(u)) u,
            ];
          } on OpenWebUiAdminException catch (e) {
            _stillIn(accountId, session, api, snapshot);
            _learn(e, session);
            if (e.failure == OpenWebUiAdminFailure.sessionExpired) {
              throw _sessionExpired;
            }
            // A demotion met here is said; the add stays made.
            if (e.failure == OpenWebUiAdminFailure.notAdmin) {
              notAdmin = true;
            } else {
              unchecked = true;
            }
          }
        }
        return result(
          outcome,
          id: id,
          refusal: refusal,
          detail: detail,
          dropped: dropped,
          unchecked: unchecked,
          notAdmin: notAdmin,
        );
      }),
    );
  }

  Future<AdminGroupDetail> _readGroup(
    String accountId,
    String groupId,
    Object session,
    ApiService api,
    ApiAuthSnapshot snapshot,
  ) async {
    try {
      final g = await api.getAdminGroup(groupId, authSnapshot: snapshot);
      _stillIn(accountId, session, api, snapshot);
      return AdminGroupDetail(
        accountId: accountId,
        groupId: groupId,
        group: _group(g),
      );
    } on OpenWebUiAdminException catch (e) {
      _stillIn(accountId, session, api, snapshot);
      return AdminGroupDetail(
        accountId: accountId,
        groupId: groupId,
        failure: _readFailure(e, session),
      );
    }
  }

  static AdminGroup _group(OpenWebUiAdminGroup g) => AdminGroup(
    id: g.id,
    name: g.name,
    groupDescription: g.description,
    parentGroupId: g.parentGroupId,
    share: g.share == null ? null : _sharesBack[g.share],
    memberCount: g.memberCount,
    updatedAt: g.updatedAt,
    customPermissions: g.customPermissions,
    defaultModels: g.defaultModels,
  );

  static const _shares = <AdminGroupShare, OpenWebUiGroupShare>{
    AdminGroupShare.noOne: OpenWebUiGroupShare.noOne,
    AdminGroupShare.members: OpenWebUiGroupShare.members,
    AdminGroupShare.anyone: OpenWebUiGroupShare.anyone,
  };

  static const _sharesBack = <OpenWebUiGroupShare, AdminGroupShare>{
    OpenWebUiGroupShare.noOne: AdminGroupShare.noOne,
    OpenWebUiGroupShare.members: AdminGroupShare.members,
    OpenWebUiGroupShare.anyone: AdminGroupShare.anyone,
  };

  /// One change at a time, as `ProfileService._oneAtATime` chains them: the
  /// next starts once the previous is over, whatever it ended in.
  /// Reads an import file by its path and holds its ready rows. The file's
  /// bytes live only in this call; what the window gets is each row without
  /// its password ([AdminImportRow.hasPassword]). A new preview drops the
  /// rows held before.
  Future<AdminImportPreview> importPreview(
    AdminImportFile f, {
    required String window,
  }) => _guard(() async {
    _dropHeld('preview');
    final asked = ++_previews;
    _previewWindow = window;
    final (session, api, snapshot) = _begin(f.accountId);
    if (f.kind == AdminImportKind.members) _groupsHere();
    await _afterChanges(f.accountId, session, api, snapshot);
    AdminImportPreview failed(AdminImportFailure failure) => AdminImportPreview(
      accountId: f.accountId,
      kind: f.kind,
      groupId: f.groupId,
      failure: failure,
    );
    if (!_offered()) return failed(AdminImportFailure.notAdmin);
    final group = f.groupId ?? '';
    if (f.kind == AdminImportKind.members && group.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a members import names its group',
      );
    }
    final OpenWebUiImportParse parsed;
    try {
      final file = File(f.path);
      if (await file.length() > openWebUiImportMaxBytes) {
        return failed(AdminImportFailure.tooLarge);
      }
      // The size above is only the quick refusal: the file may grow
      // before it is opened, so the read itself stops past the limit.
      final bytes = await readOpenWebUiImportFile(file);
      if (bytes == null) return failed(AdminImportFailure.tooLarge);
      parsed = parseOpenWebUiImport(
        bytes,
        f.kind == AdminImportKind.users
            ? OpenWebUiImportKind.users
            : OpenWebUiImportKind.members,
      );
    } on FileSystemException {
      return failed(AdminImportFailure.unreadable);
    }
    _stillIn(f.accountId, session, api, snapshot);
    if (parsed.failure case final failure?) {
      return failed(switch (failure) {
        OpenWebUiImportFailure.unreadable => AdminImportFailure.unreadable,
        OpenWebUiImportFailure.empty => AdminImportFailure.empty,
        OpenWebUiImportFailure.tooLarge => AdminImportFailure.tooLarge,
        OpenWebUiImportFailure.tooManyRows => AdminImportFailure.tooManyRows,
        OpenWebUiImportFailure.header => AdminImportFailure.header,
      });
    }
    final ready = {
      for (final row in parsed.rows)
        if (row.ready) row.line: row,
    };
    // A later preview asked meanwhile, or the window closed: this one
    // holds nothing, and nobody is left to show it.
    if (asked != _previews) {
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'a newer preview, or the window gone',
      );
    }
    final id = ready.isEmpty ? '' : _importId();
    if (ready.isNotEmpty) {
      _held = _HeldImport(
        id: id,
        window: window,
        accountId: f.accountId,
        session: session,
        server: api.serverConfig.id,
        kind: f.kind,
        groupId: group,
        rows: ready,
      );
    }
    DebugLogger.info(
      'admin-import-preview',
      scope: 'admin/import',
      data: {'rows': parsed.rows.length, 'ready': ready.length},
    );
    return AdminImportPreview(
      accountId: f.accountId,
      importId: id,
      kind: f.kind,
      groupId: f.groupId,
      rows: [
        for (final row in parsed.rows)
          AdminImportRow(
            line: row.line,
            name: row.name,
            email: row.email,
            role: switch (row.role) {
              OpenWebUiUserRole.admin => AdminRole.admin,
              OpenWebUiUserRole.user => AdminRole.user,
              OpenWebUiUserRole.pending => AdminRole.pending,
              null => null,
            },
            hasPassword: row.hasPassword,
            problem: switch (row.problem) {
              null => null,
              OpenWebUiImportProblem.format => AdminImportProblem.format,
              OpenWebUiImportProblem.role => AdminImportProblem.role,
              OpenWebUiImportProblem.email => AdminImportProblem.email,
              OpenWebUiImportProblem.noPassword =>
                AdminImportProblem.noPassword,
              OpenWebUiImportProblem.noName => AdminImportProblem.noName,
              OpenWebUiImportProblem.duplicateInFile =>
                AdminImportProblem.duplicateInFile,
            },
          ),
      ],
    );
  });

  /// Sends one held row, by its line: the person added (its password taken
  /// from what is held), or an existing person added to the group. One
  /// change at a time in the whole service. A row already answered is not
  /// sent again; one not known is sent again only after
  /// [importCheck] found nobody, so a retry never makes a second person.
  Future<AdminImportRowResult> importRow(
    AdminImportRowKey k, {
    required String window,
  }) {
    final (Object, ApiService, ApiAuthSnapshot) begun;
    try {
      begun = _begin(k.accountId);
    } on RpcError catch (e) {
      return Future<AdminImportRowResult>.error(e);
    }
    return _oneAtATime(
      () => _guard(() async {
        final (session, api, snapshot) = begun;
        _stillIn(k.accountId, session, api, snapshot);
        final held = _heldFor(k, window, session, api);
        final row = held.rows[k.line]!;
        final known = held.outcomes[k.line];
        if (known != null && known != _Outcome.retry) {
          return held.result(k.line);
        }
        if (!_offered()) return _importNotAdmin(held, k.line);
        if (held.kind == AdminImportKind.members) _groupsHere();
        try {
          if (held.kind == AdminImportKind.users) {
            _sendNow(held, k.line);
            await api.addAdminUser(
              name: row.name,
              email: row.email,
              password: row.password,
              role: row.role!,
              authSnapshot: snapshot,
            );
          } else {
            final String? id;
            try {
              id = await _personByEmail(api, row.email, snapshot);
            } on OpenWebUiAdminException catch (e) {
              _stillIn(k.accountId, session, api, snapshot);
              _learn(e, session);
              switch (e.failure) {
                case OpenWebUiAdminFailure.sessionExpired:
                  throw _sessionExpired;
                case OpenWebUiAdminFailure.notAdmin:
                  return _importNotAdmin(held, k.line);
                case _:
                  // Nothing sent: it may be sent again.
                  held.outcomes[k.line] = _Outcome.retry;
                  held.refusals[k.line] = AdminRefusal.notSent;
                  return held.result(k.line);
              }
            }
            _stillIn(k.accountId, session, api, snapshot);
            if (id == null) {
              held.outcomes[k.line] = _Outcome.refused;
              held.refusals[k.line] = AdminRefusal.notFound;
              return _settled(held, k.line);
            }
            _groupsHere();
            _sendNow(held, k.line);
            await api.addAdminGroupMembers(
              held.groupId,
              [id],
              authSnapshot: snapshot,
            );
            // The server skips an id it has no person for and answers made
            // all the same: made only when the group, read after, holds
            // them.
            _stillIn(k.accountId, session, api, snapshot);
            _groupsHere();
            final Set<String> members;
            try {
              members = await api.getAdminGroupMemberIds(
                held.groupId,
                authSnapshot: snapshot,
              );
            } on OpenWebUiAdminException catch (e) {
              _stillIn(k.accountId, session, api, snapshot);
              _learn(e, session);
              switch (e.failure) {
                case OpenWebUiAdminFailure.notFound:
                  held.outcomes.remove(k.line);
                  return _importGroupGone(held, k.line);
                case OpenWebUiAdminFailure.sessionExpired:
                  held.outcomes[k.line] = _Outcome.unknown;
                  throw _sessionExpired;
                case OpenWebUiAdminFailure.notAdmin:
                  held.outcomes[k.line] = _Outcome.unknown;
                  return _importNotAdmin(held, k.line);
                case _:
                  // Sent, and not read back: not known, never made.
                  held.outcomes[k.line] = _Outcome.unknown;
                  return _settled(held, k.line);
              }
            }
            _stillIn(k.accountId, session, api, snapshot);
            if (!members.contains(id)) {
              // Nothing of it was stored: as a check finding them not in
              // the group.
              held.outcomes[k.line] = _Outcome.retry;
              held.refusals.remove(k.line);
              return _settled(held, k.line);
            }
          }
          _stillIn(k.accountId, session, api, snapshot);
          held.outcomes[k.line] = _Outcome.made;
        } on OpenWebUiAdminException catch (e) {
          _stillIn(k.accountId, session, api, snapshot);
          _learn(e, session);
          switch (e.failure) {
            case OpenWebUiAdminFailure.sessionExpired:
              held.outcomes.remove(k.line);
              throw _sessionExpired;
            case OpenWebUiAdminFailure.notAdmin:
              held.outcomes.remove(k.line);
              return _importNotAdmin(held, k.line);
            case OpenWebUiAdminFailure.outcomeUnknown:
              held.outcomes[k.line] = _Outcome.unknown;
            // The people a members add names are found first, so its
            // not-found is the group's.
            case _
                when held.kind == AdminImportKind.members &&
                    e.refusal == OpenWebUiAdminRefusal.notFound:
              held.outcomes.remove(k.line);
              return _importGroupGone(held, k.line);
            case _:
              held.outcomes[k.line] = _Outcome.refused;
              held.refusals[k.line] =
                  _refusals[e.refusal ?? OpenWebUiAdminRefusal.other];
          }
        } finally {
          // Out, and ended some other way (another account took over as it
          // answered): it may have been made.
          if (held.outcomes[k.line] == _Outcome.out) {
            held.outcomes[k.line] = _Outcome.unknown;
          }
        }
        return _settled(held, k.line);
      }),
    );
  }

  /// Marks [line] out, right before its write and with no wait between:
  /// refused, with nothing sent, when its import is no longer the one held
  /// (cancelled, or another read, while the row was looked up).
  void _sendNow(_HeldImport held, int line) {
    if (!identical(_held, held)) {
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no such import',
      );
    }
    held.outcomes[line] = _Outcome.out;
  }

  /// Looks up whether a row the window doesn't know the end of was made: a
  /// person with its email (in the group, for a members import) is made, by
  /// this import or anyone; nobody means it may be sent again; no answer
  /// leaves it not known. A row with no outcome here (its send never
  /// reached the daemon) is looked up the same way.
  Future<AdminImportRowResult> importCheck(
    AdminImportRowKey k, {
    required String window,
  }) {
    final (Object, ApiService, ApiAuthSnapshot) begun;
    try {
      begun = _begin(k.accountId);
    } on RpcError catch (e) {
      return Future<AdminImportRowResult>.error(e);
    }
    return _oneAtATime(
      () => _guard(() async {
        final (session, api, snapshot) = begun;
        _stillIn(k.accountId, session, api, snapshot);
        final held = _heldFor(k, window, session, api);
        final known = held.outcomes[k.line];
        if (known == _Outcome.made || known == _Outcome.refused) {
          return held.result(k.line);
        }
        if (!_offered()) return _importNotAdmin(held, k.line);
        if (held.kind == AdminImportKind.members) _groupsHere();
        // The window holds it as not known: so does the daemon now, and it
        // isn't sent again until a lookup found nobody.
        if (known == null) held.outcomes[k.line] = _Outcome.unknown;
        try {
          final id = await _personByEmail(
            api,
            held.rows[k.line]!.email,
            snapshot,
          );
          final bool made;
          if (id == null) {
            made = false;
          } else if (held.kind == AdminImportKind.users) {
            made = true;
          } else {
            _stillIn(k.accountId, session, api, snapshot);
            _groupsHere();
            final Set<String> members;
            try {
              members = await api.getAdminGroupMemberIds(
                held.groupId,
                authSnapshot: snapshot,
              );
            } on OpenWebUiAdminException catch (e) {
              if (e.failure != OpenWebUiAdminFailure.notFound) rethrow;
              _stillIn(k.accountId, session, api, snapshot);
              return _importGroupGone(held, k.line);
            }
            made = members.contains(id);
          }
          _stillIn(k.accountId, session, api, snapshot);
          held.outcomes[k.line] = made ? _Outcome.made : _Outcome.retry;
          held.refusals.remove(k.line);
        } on OpenWebUiAdminException catch (e) {
          _stillIn(k.accountId, session, api, snapshot);
          _learn(e, session);
          switch (e.failure) {
            case OpenWebUiAdminFailure.sessionExpired:
              throw _sessionExpired;
            case OpenWebUiAdminFailure.notAdmin:
              return _importNotAdmin(held, k.line);
            case _:
            // Not read: as it was.
          }
        }
        return _settled(held, k.line);
      }),
    );
  }

  /// The account is no longer an admin: [line] isn't sent, nothing more
  /// is, and the import ends here, not when its window next cancels it.
  AdminImportRowResult _importNotAdmin(_HeldImport held, int line) {
    if (identical(_held, held)) _dropHeld('not admin');
    return held.notAdmin(line);
  }

  /// A members import's group is gone: nothing more of it can be sent, and
  /// the import ends here.
  AdminImportRowResult _importGroupGone(_HeldImport held, int line) {
    if (identical(_held, held)) _dropHeld('group gone');
    return held.groupGone(line);
  }

  /// Drops what is held of the import, saying why (never what).
  void _dropHeld(String why) {
    if (_held == null) return;
    _held = null;
    DebugLogger.info(
      'admin-import-dropped',
      scope: 'admin/import',
      data: {'why': why},
    );
  }

  /// Drops the held rows of [k]'s import, when [window] read it (another
  /// one's stay). With no import id, whatever [window] holds or is reading
  /// ends: a window whose preview call gave up never learns the id.
  Future<OkResult> importCancel(
    AdminImportKey k, {
    required String window,
  }) async {
    if (k.importId.isEmpty) {
      _endWindow(window, 'cancel');
    } else if (_held case final held?
        when held.id == k.importId && held.window == window) {
      _dropHeld('cancel');
    }
    return const OkResult(ok: true);
  }

  /// [window]'s RPC session closed: its import ends, and a preview it was
  /// reading installs nothing.
  void forgetWindow(String window) => _endWindow(window, 'window');

  void _endWindow(String window, String why) {
    if (_held?.window == window) _dropHeld(why);
    if (_previewWindow == window) {
      _previews++;
      _previewWindow = null;
    }
  }

  /// The import [k] names, for the window, account and session it was read
  /// in; held rows of another account or session are dropped, and the call
  /// refused.
  _HeldImport _heldFor(
    AdminImportRowKey k,
    String window,
    Object session,
    ApiService api,
  ) {
    final held = _held;
    if (held == null || held.id != k.importId || held.window != window) {
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no such import',
      );
    }
    if (!identical(held.session, session) ||
        held.accountId != k.accountId ||
        held.server != api.serverConfig.id) {
      _dropHeld('session');
      throw _sessionExpired;
    }
    if (!held.rows.containsKey(k.line)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'no such row',
      );
    }
    return held;
  }

  /// A row's outcome, said; a final one's password goes at once.
  AdminImportRowResult _settled(_HeldImport held, int line) {
    final result = held.result(line);
    DebugLogger.info(
      'admin-import-row',
      scope: 'admin/import',
      data: {
        'outcome': result.outcome.name,
        if (result.refusal case final refusal?) 'refusal': refusal.name,
      },
    );
    final outcome = held.outcomes[line];
    if ((outcome == _Outcome.made || outcome == _Outcome.refused) &&
        held.dropPassword(line)) {
      DebugLogger.info(
        'admin-import-password-dropped',
        scope: 'admin/import',
        data: {'left': held.rows.values.where((r) => r.hasPassword).length},
      );
    }
    return result;
  }

  /// The id of the one person whose email is [email] (case-insensitive),
  /// or null when the search's every page holds none. The server's search
  /// also matches names and parts of emails, so it is followed page by
  /// page, up to [_lookupPages]; past that, whether the person is there
  /// can't be told, and it is said as not read
  /// ([OpenWebUiAdminFailure.unreachable]), never as nobody.
  Future<String?> _personByEmail(
    ApiService api,
    String email,
    ApiAuthSnapshot snapshot,
  ) async {
    final wanted = email.toLowerCase();
    var seen = 0;
    for (var page = 1; page <= _lookupPages; page++) {
      final found = await api.getAdminUsers(
        query: email,
        page: page,
        authSnapshot: snapshot,
      );
      for (final u in found.users) {
        if (u.email.toLowerCase() == wanted) return u.id;
      }
      seen += found.users.length;
      if (found.users.isEmpty || seen >= found.total) return null;
    }
    throw const OpenWebUiAdminException(OpenWebUiAdminFailure.unreachable);
  }

  /// Pages of a search an import's lookup follows (30 people each).
  static const _lookupPages = 10;

  static String _importId() {
    final random = math.Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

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

  /// Groups on a server known to be older than 0.12 (no group hierarchy,
  /// no members route) are refused with nothing sent; a non-admin is told
  /// that first, by the call itself.
  void _groupsHere() {
    if (_offered() &&
        !_container.read(openWebUiAdminGroupsOfferedProvider)) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'groups need Open WebUI 0.12',
      );
    }
  }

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
    groupIds: u.groupIds,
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
    OpenWebUiAdminRefusal.parentNotFound: AdminRefusal.parentNotFound,
    OpenWebUiAdminRefusal.parentCycle: AdminRefusal.parentCycle,
    OpenWebUiAdminRefusal.other: AdminRefusal.other,
  };

  static const _roles = <AdminRole, OpenWebUiUserRole>{
    AdminRole.admin: OpenWebUiUserRole.admin,
    AdminRole.user: OpenWebUiUserRole.user,
    AdminRole.pending: OpenWebUiUserRole.pending,
  };
}

/// A group update found the group changed since editing began.
final class _ChangedElsewhere implements Exception {
  const _ChangedElsewhere();
}

/// An edit's group couldn't be read before it: nothing was sent.
final class _NotSent implements Exception {
  const _NotSent();
}

/// A held row's state; none while it is unsent.
enum _Outcome { out, made, refused, unknown, retry }

/// An import's ready rows (passwords included) and each one's outcome.
final class _HeldImport {
  _HeldImport({
    required this.id,
    required this.window,
    required this.accountId,
    required this.session,
    required this.server,
    required this.kind,
    required this.groupId,
    required this.rows,
  });

  final String id;
  final String window;
  final String accountId;
  final Object session;
  final String server;
  final AdminImportKind kind;
  final String groupId;
  final Map<int, OpenWebUiImportRow> rows;
  final outcomes = <int, _Outcome>{};

  /// [line] kept by its line, name, email and role only; whether it held
  /// a password until now.
  bool dropPassword(int line) {
    final r = rows[line]!;
    if (!r.hasPassword) return false;
    rows[line] = OpenWebUiImportRow(
      line: r.line,
      name: r.name,
      email: r.email,
      role: r.role,
    );
    return true;
  }
  final refusals = <int, AdminRefusal?>{};

  AdminImportRowResult result(int line) => AdminImportRowResult(
    accountId: accountId,
    importId: id,
    line: line,
    outcome: switch (outcomes[line]) {
      _Outcome.made => AdminChangeOutcome.made,
      _Outcome.unknown || _Outcome.out => AdminChangeOutcome.unknown,
      _ => AdminChangeOutcome.refused,
    },
    refusal: switch (outcomes[line]) {
      _Outcome.refused || _Outcome.retry => refusals[line],
      _ => null,
    },
    retry: outcomes[line] == _Outcome.retry,
  );

  /// The account is no longer an admin: [line] isn't sent, and nothing
  /// more is.
  AdminImportRowResult notAdmin(int line) => AdminImportRowResult(
    accountId: accountId,
    importId: id,
    line: line,
    outcome: AdminChangeOutcome.refused,
    notAdmin: true,
  );

  /// The group is no longer on the server: [line] stored nothing, and
  /// nothing more is sent.
  AdminImportRowResult groupGone(int line) => AdminImportRowResult(
    accountId: accountId,
    importId: id,
    line: line,
    outcome: AdminChangeOutcome.refused,
    groupGone: true,
  );

  @override
  String toString() => '_HeldImport(<redacted>)';
}
