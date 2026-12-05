part of 'api_service.dart';

/// Open WebUI's admin user calls (`/api/v1/users/`), for the admin panel.
///
/// Every call is bound to the [ApiAuthSnapshot] of the account that asked,
/// so one asked under one account is never sent with the next one's
/// credentials. Nothing about a person is logged: only the action, the
/// status and the outcome.
///
/// The server answers a non-admin with 401, the status an ended session
/// gets too. A 401 here is therefore settled by asking `/api/v1/auths/` once
/// ([checkAdminAuthority]); only that endpoint's own 401 ends the session.
mixin _AdminUsersApi on _ApiServiceBase {
  static const String _base = '/api/v1/users';

  /// One page of the server's people.
  Future<OpenWebUiAdminUserPage> getAdminUsers({
    String query = '',
    OpenWebUiUserSort? sort,
    bool descending = false,
    int page = 1,
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final params = openWebUiUserListQuery(
      query: query,
      sort: sort,
      descending: descending,
      page: page,
    );
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        '$_base/',
        queryParameters: params,
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      throw await _adminError('list', e, authSnapshot, changes: false);
    }
    final body = response.data;
    final users = body is Map ? body['users'] : null;
    final total = body is Map ? body['total'] : null;
    if (users is! List || total is! int) {
      throw _adminFailure('list', OpenWebUiAdminFailure.unreachable, 200);
    }
    return OpenWebUiAdminUserPage(
      users: List<OpenWebUiAdminUser>.unmodifiable(
        users.map(OpenWebUiAdminUser.fromServer).nonNulls,
      ),
      total: total,
      page: params['page']! as int,
    );
  }

  /// One person, with their groups. The server answers an unknown id with
  /// 400 (not 404): both are [OpenWebUiAdminFailure.notFound].
  Future<OpenWebUiAdminUserDetail> getAdminUser(
    String id, {
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        '$_base/${Uri.encodeComponent(id)}',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 400 || status == 404) {
        throw _adminFailure('get', OpenWebUiAdminFailure.notFound, status);
      }
      throw await _adminError('get', e, authSnapshot, changes: false);
    }
    return OpenWebUiAdminUserDetail.fromServer(response.data) ??
        (throw _adminFailure('get', OpenWebUiAdminFailure.unreachable, 200));
  }

  /// Sets the person's role to one of the three this app knows. Made
  /// whatever the answer's body says (it is never decoded); the caller
  /// reads the person back. Never retried.
  Future<void> setAdminUserRole(
    String id,
    OpenWebUiUserRole role, {
    required ApiAuthSnapshot authSnapshot,
  }) async {
    try {
      await _dio.post(
        '$_base/${Uri.encodeComponent(id)}/update',
        data: <String, Object>{'role': role.name},
        options: _withAuthSnapshot(
          Options(responseType: ResponseType.bytes),
          authSnapshot,
        ),
      );
    } on DioException catch (e) {
      throw await _adminError('set-role', e, authSnapshot, changes: true);
    }
  }

  /// Asks `/api/v1/auths/` who the session is, after an admin call was
  /// refused with 401, and the role it said. A 401 there is the session
  /// ending, which the auth interceptor reports as for any request to it.
  Future<(OpenWebUiAdminAuthority, String?)> checkAdminAuthority(
    ApiAuthSnapshot authSnapshot,
  ) async {
    try {
      // The account's own credentials, but not the admin calls' silence: a
      // 401 here ends the session through the app's ordinary path. The
      // interceptor reports it only while this credential is still the one
      // in use, so a late 401 never ends another account's session.
      final response = await _dio.get(
        '/api/v1/auths/',
        options: Options(
          extra: <String, dynamic>{
            ApiAuthInterceptor.authSnapshotExtraKey: authSnapshot,
          },
        ),
      );
      final data = response.data;
      final role = data is Map ? data['role'] : null;
      if (role is! String) return (OpenWebUiAdminAuthority.noAnswer, null);
      return (
        openWebUiAdminPanelOffered(role: role)
            ? OpenWebUiAdminAuthority.stillAdmin
            : OpenWebUiAdminAuthority.notAdmin,
        role,
      );
    } on DioException catch (e) {
      return (
        e.response?.statusCode == 401
            ? OpenWebUiAdminAuthority.sessionEnded
            : OpenWebUiAdminAuthority.noAnswer,
        null,
      );
    }
  }

  Future<OpenWebUiAdminException> _adminError(
    String action,
    DioException e,
    ApiAuthSnapshot authSnapshot, {
    required bool changes,
  }) async {
    final status = e.response?.statusCode;
    if (status == 401) {
      final (authority, role) = await checkAdminAuthority(authSnapshot);
      return _adminFailure(
        action,
        switch (authority) {
          OpenWebUiAdminAuthority.notAdmin => OpenWebUiAdminFailure.notAdmin,
          OpenWebUiAdminAuthority.sessionEnded =>
            OpenWebUiAdminFailure.sessionExpired,
          // A 4xx all the same: nothing was changed.
          _ when changes => OpenWebUiAdminFailure.refused,
          _ => OpenWebUiAdminFailure.unreachable,
        },
        status,
        observedRole: role,
      );
    }
    if (!changes) {
      return _adminFailure(action, OpenWebUiAdminFailure.unreachable, status);
    }
    return _adminFailure(action, switch (openWebUiChangeOutcome(status)) {
      OpenWebUiChangeOutcome.refused => OpenWebUiAdminFailure.refused,
      _ => OpenWebUiAdminFailure.outcomeUnknown,
    }, status);
  }

  OpenWebUiAdminException _adminFailure(
    String action,
    OpenWebUiAdminFailure failure,
    int? status, {
    String? observedRole,
  }) {
    DebugLogger.warning(
      'admin-users-failed',
      scope: 'api/admin',
      data: {'action': action, 'status': status, 'failure': failure.name},
    );
    return OpenWebUiAdminException(failure, observedRole: observedRole);
  }
}
