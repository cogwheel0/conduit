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
    bool? archived = false,
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final params = openWebUiUserListQuery(
      query: query,
      sort: sort,
      descending: descending,
      page: page,
      archived: archived,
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

  /// The one person, archived or not, whose email is [email]
  /// (case-insensitive), or null when no page of the search holds one. The
  /// search also matches names and parts of emails, so it is followed up to
  /// [_emailLookupPages] pages; past that, whether the person is there is
  /// said as not read ([OpenWebUiAdminFailure.unreachable]), never as
  /// nobody.
  Future<OpenWebUiAdminUser?> getAdminUserByEmail(
    String email, {
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final wanted = email.toLowerCase();
    var seen = 0;
    for (var page = 1; page <= _emailLookupPages; page++) {
      final found = await getAdminUsers(
        query: email,
        page: page,
        archived: null,
        authSnapshot: authSnapshot,
      );
      for (final u in found.users) {
        if (u.email.toLowerCase() == wanted) return u;
      }
      seen += found.users.length;
      if (found.users.isEmpty || seen >= found.total) return null;
    }
    throw const OpenWebUiAdminException(OpenWebUiAdminFailure.unreachable);
  }

  /// Pages of a search [getAdminUserByEmail] follows (30 people each).
  static const _emailLookupPages = 10;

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
  }) => updateAdminUser(id, role: role, authSnapshot: authSnapshot);

  /// Changes only the fields given (the server leaves the others as they
  /// are). A password set here signs the person out everywhere. Made
  /// whatever the answer's body says; never retried.
  Future<void> updateAdminUser(
    String id, {
    OpenWebUiUserRole? role,
    String? name,
    String? email,
    String? password,
    required ApiAuthSnapshot authSnapshot,
  }) => _adminChange(
    password != null ? 'set-password' : (role != null ? 'set-role' : 'edit'),
    email: email,
    password: password,
    () async {
      final path = '$_base/${Uri.encodeComponent(id)}/update';
      if (password != null) await _refusePasswordBeforeHttps(this, path);
      return _dio.post(
        path,
        data: <String, Object>{
          'role': ?role?.name,
          'name': ?name,
          'email': ?email,
          'password': ?password,
        },
        options: _withAuthSnapshot(
          Options(responseType: ResponseType.bytes),
          authSnapshot,
        ),
      );
    },
    authSnapshot,
    sentPassword: password != null,
  );

  /// Signs the person out on every device (their API keys keep working).
  Future<void> revokeAdminUserSessions(
    String id, {
    required ApiAuthSnapshot authSnapshot,
  }) => _adminChange(
    'revoke-sessions',
    () => _dio.post(
      '$_base/${Uri.encodeComponent(id)}/sessions/revoke',
      options: _withAuthSnapshot(
        Options(responseType: ResponseType.bytes),
        authSnapshot,
      ),
    ),
    authSnapshot,
  );

  /// Deletes the person's account and their chats on the server. Open WebUI
  /// (0.13.4 and 0.13.5) also drops their group memberships, comments,
  /// notifications and access grants, and leaves their files, notes,
  /// memories and knowledge: no caller may say everything of theirs is gone.
  Future<void> deleteAdminUser(
    String id, {
    required ApiAuthSnapshot authSnapshot,
  }) => _adminChange(
    'delete',
    () => _dio.delete(
      '$_base/${Uri.encodeComponent(id)}',
      options: _withAuthSnapshot(
        Options(responseType: ResponseType.bytes),
        authSnapshot,
      ),
    ),
    authSnapshot,
  );

  /// Adds a person; the new person's id, or null when the answer named
  /// none (made all the same). The answer also carries a session token for
  /// the new person: only the id is read from it.
  Future<String?> addAdminUser({
    required String name,
    required String email,
    required String password,
    required OpenWebUiUserRole role,
    required ApiAuthSnapshot authSnapshot,
  }) async {
    Response<dynamic>? response;
    await _adminChange(
      'add',
      email: email,
      password: password,
      () async {
        const path = '/api/v1/auths/add';
        await _refusePasswordBeforeHttps(this, path);
        return response = await _dio.post(
          path,
          data: <String, Object>{
            'name': name,
            'email': email,
            'password': password,
            'role': role.name,
          },
          // Read by hand: a 2xx is made even when its body isn't JSON.
          options: _withAuthSnapshot(
            Options(responseType: ResponseType.bytes),
            authSnapshot,
          ),
        );
      },
      authSnapshot,
      sentPassword: true,
    );
    final body = _jsonInBytes(response?.data);
    final id = body is Map ? body['id'] : null;
    return id is String && id.isNotEmpty ? id : null;
  }

  Future<void> _adminChange(
    String action,
    Future<Object?> Function() send,
    ApiAuthSnapshot authSnapshot, {
    String? email,
    String? password,
    bool sentPassword = false,
  }) async {
    // Refused here, with nothing sent: the server would take an email it
    // can't sign in with (its update route checks none), and skips a blank
    // password while answering made.
    if (email != null && !openWebUiEmailFormatValid(email)) {
      throw _adminFailure(
        action,
        OpenWebUiAdminFailure.refused,
        null,
        refusal: OpenWebUiAdminRefusal.invalidEmail,
      );
    }
    if (password != null && password.trim().isEmpty) {
      throw _adminFailure(
        action,
        OpenWebUiAdminFailure.refused,
        null,
        refusal: OpenWebUiAdminRefusal.password,
      );
    }
    try {
      await send();
    } on DioException catch (e) {
      throw await _adminError(
        action,
        e,
        authSnapshot,
        changes: true,
        sentPassword: sentPassword,
      );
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
    bool sentPassword = false,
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
    if (e is PasswordNotSent) {
      return _adminFailure(action, OpenWebUiAdminFailure.notSent, status);
    }
    if (openWebUiChangeOutcome(status) != OpenWebUiChangeOutcome.refused) {
      return _adminFailure(
        action,
        OpenWebUiAdminFailure.outcomeUnknown,
        status,
      );
    }
    return _adminFailure(
      action,
      OpenWebUiAdminFailure.refused,
      status,
      refusal: openWebUiAdminRefusal(
        status,
        _jsonInBytes(e.response?.data),
        sentPassword: sentPassword,
      ),
    );
  }

  OpenWebUiAdminException _adminFailure(
    String action,
    OpenWebUiAdminFailure failure,
    int? status, {
    String? observedRole,
    OpenWebUiAdminRefusal? refusal,
  }) {
    DebugLogger.warning(
      'admin-users-failed',
      scope: 'api/admin',
      data: {
        'action': action,
        'status': status,
        'failure': failure.name,
        'refusal': ?refusal?.name,
      },
    );
    return OpenWebUiAdminException(
      failure,
      observedRole: observedRole,
      refusal: refusal,
    );
  }
}
