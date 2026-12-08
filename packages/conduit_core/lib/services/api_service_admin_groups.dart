part of 'api_service.dart';

/// Open WebUI's admin group calls (`/api/v1/groups/`), for the admin panel.
///
/// Writes go through the user calls' change path: bound to the asking
/// account's credentials, their outcome by `openWebUiChangeOutcome`, never
/// retried, nothing about a group or a person logged. An update sends
/// `permissions` only when given (the whole object, merged by the caller
/// into the group as just read): the server keeps a field it isn't sent,
/// and replaces `permissions` whole when it is.
mixin _AdminGroupsApi on _ApiServiceBase, _AdminUsersApi {
  static const String _groups = '/api/v1/groups';

  /// Every group on the server (an admin sees them all).
  Future<List<OpenWebUiAdminGroup>> getAdminGroups({
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        '$_groups/',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      throw await _adminError('groups', e, authSnapshot, changes: false);
    }
    final body = response.data;
    if (body is! List) {
      throw _adminFailure('groups', OpenWebUiAdminFailure.unreachable, 200);
    }
    return List<OpenWebUiAdminGroup>.unmodifiable(
      body.map(OpenWebUiAdminGroup.fromServer).nonNulls,
    );
  }

  /// One group. The server answers an unknown id with 404.
  Future<OpenWebUiAdminGroup> getAdminGroup(
    String id, {
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        '$_groups/id/${Uri.encodeComponent(id)}',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 400 || status == 404) {
        throw _adminFailure('group', OpenWebUiAdminFailure.notFound, status);
      }
      throw await _adminError('group', e, authSnapshot, changes: false);
    }
    return OpenWebUiAdminGroup.fromServer(response.data) ??
        (throw _adminFailure('group', OpenWebUiAdminFailure.unreachable, 200));
  }

  /// The default permissions every user has, as stored and filled from
  /// the server's built-in set (its six sections).
  Future<Map<String, Object?>> getDefaultPermissions({
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        '/api/v1/users/default/permissions',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      throw await _adminError('permissions', e, authSnapshot, changes: false);
    }
    final body = response.data;
    if (body is! Map) {
      throw _adminFailure(
        'permissions',
        OpenWebUiAdminFailure.unreachable,
        200,
      );
    }
    return Map<String, Object?>.from(body);
  }

  /// The server's stock default permissions (Reset to Defaults), through
  /// the same six sections as [getDefaultPermissions].
  Future<Map<String, Object?>> getStockDefaultPermissions({
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        '/api/v1/users/default/permissions/defaults',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      throw await _adminError('permissions', e, authSnapshot, changes: false);
    }
    final body = response.data;
    if (body is! Map) {
      throw _adminFailure(
        'permissions',
        OpenWebUiAdminFailure.unreachable,
        200,
      );
    }
    return Map<String, Object?>.from(body);
  }

  /// Saves the default permissions. The server replaces the whole stored
  /// object with [permissions], refuses a body without all six sections,
  /// and drops keys its model doesn't have.
  Future<void> saveDefaultPermissions(
    Map<String, Object?> permissions, {
    required ApiAuthSnapshot authSnapshot,
  }) => _adminChange(
    'default-permissions',
    () => _dio.post(
      '/api/v1/users/default/permissions',
      data: permissions,
      options: _withAuthSnapshot(
        Options(responseType: ResponseType.bytes),
        authSnapshot,
      ),
    ),
    authSnapshot,
  );

  /// What a group's members get before the group's own permissions: the
  /// defaults and every ancestor's, as the server combines them (its
  /// preview's `inherited_permissions`; 0.13.4 on fill in its built-in set).
  Future<Map<String, Object?>> getAdminGroupInheritedPermissions(
    String id, {
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        '$_groups/id/${Uri.encodeComponent(id)}/preview',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 400 || status == 404) {
        throw _adminFailure(
          'inherited',
          OpenWebUiAdminFailure.notFound,
          status,
        );
      }
      throw await _adminError('inherited', e, authSnapshot, changes: false);
    }
    final body = response.data;
    final inherited = body is Map ? body['inherited_permissions'] : null;
    if (inherited is! Map) {
      throw _adminFailure('inherited', OpenWebUiAdminFailure.unreachable, 200);
    }
    return Map<String, Object?>.from(inherited);
  }

  /// What a group's members can reach (its preview's models, knowledge and
  /// tools). The server reads every model, knowledge base and tool to
  /// answer, so it is asked only when the Access tab is shown.
  Future<OpenWebUiAdminGroupAccess> getAdminGroupAccess(
    String id, {
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        '$_groups/id/${Uri.encodeComponent(id)}/preview',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 400 || status == 404) {
        throw _adminFailure('access', OpenWebUiAdminFailure.notFound, status);
      }
      throw await _adminError('access', e, authSnapshot, changes: false);
    }
    return OpenWebUiAdminGroupAccess.fromServer(_jsonInBytes(response.data)) ??
        (throw _adminFailure('access', OpenWebUiAdminFailure.unreachable, 200));
  }

  /// The server's feature flags as `/api/config` reports them now (its
  /// `features`), with nothing else that config read does; null when the
  /// answer isn't a config. Every config names the server's `version`; an
  /// error's body doesn't. A config without `features` has no flags.
  Future<Map<String, Object?>?> getServerFeatures({
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final response = await _dio.get(
      '/api/config',
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    final body = _jsonInBytes(response.data);
    if (body is! Map || body['version'] is! String) return null;
    final features = body['features'];
    return features is Map ? Map<String, Object?>.from(features) : const {};
  }

  /// The ids of a group's direct members (the server's export of it).
  Future<Set<String>> getAdminGroupMemberIds(
    String id, {
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        '$_groups/id/${Uri.encodeComponent(id)}/export',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 400 || status == 404) {
        throw _adminFailure(
          'group-ids',
          OpenWebUiAdminFailure.notFound,
          status,
        );
      }
      throw await _adminError('group-ids', e, authSnapshot, changes: false);
    }
    final body = response.data;
    final ids = body is Map ? body['user_ids'] : null;
    if (ids is! List) {
      throw _adminFailure('group-ids', OpenWebUiAdminFailure.unreachable, 200);
    }
    return Set<String>.unmodifiable(ids.whereType<String>());
  }

  /// One page of a group's members, 30 at a time, by name.
  Future<OpenWebUiAdminGroupMembersPage> getAdminGroupMembers(
    String id, {
    OpenWebUiGroupMembership membership = OpenWebUiGroupMembership.direct,
    String query = '',
    int page = 1,
    required ApiAuthSnapshot authSnapshot,
  }) async {
    final search = query.trim();
    final at = page < 1 ? 1 : page;
    final Response<dynamic> response;
    try {
      response = await _dio.get(
        '$_groups/id/${Uri.encodeComponent(id)}/members',
        queryParameters: <String, Object>{
          'membership': membership.wire,
          if (search.isNotEmpty) 'query': search,
          'page': at,
        },
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 404) {
        throw _adminFailure('members', OpenWebUiAdminFailure.notFound, status);
      }
      throw await _adminError('members', e, authSnapshot, changes: false);
    }
    final body = response.data;
    final items = body is Map ? body['items'] : null;
    final total = body is Map ? body['total'] : null;
    final counts = body is Map ? body['counts'] : null;
    if (items is! List || total is! int) {
      throw _adminFailure('members', OpenWebUiAdminFailure.unreachable, 200);
    }
    int count(String key) =>
        counts is Map && counts[key] is int ? counts[key] as int : 0;
    return OpenWebUiAdminGroupMembersPage(
      members: List<OpenWebUiAdminGroupMember>.unmodifiable(
        items.map(OpenWebUiAdminGroupMember.fromServer).nonNulls,
      ),
      total: total,
      page: at,
      direct: count('direct'),
      inherited: count('inherited'),
    );
  }

  /// Makes a group; its id, or null when the answer named none (made all
  /// the same). No permissions are sent: it uses the defaults.
  Future<String?> createAdminGroup({
    required String name,
    required String description,
    String? parentGroupId,
    required OpenWebUiGroupShare share,
    required ApiAuthSnapshot authSnapshot,
  }) async {
    Response<dynamic>? response;
    await _adminChange(
      'group-create',
      () async => response = await _dio.post(
        '$_groups/create',
        data: <String, Object?>{
          'name': name,
          'description': description,
          'parent_group_id': ?parentGroupId,
          'data': <String, Object>{
            'config': <String, Object>{'share': share.wire},
          },
        },
        options: _withAuthSnapshot(
          Options(responseType: ResponseType.bytes),
          authSnapshot,
        ),
      ),
      authSnapshot,
    );
    final body = _jsonInBytes(response?.data);
    final id = body is Map ? body['id'] : null;
    return id is String && id.isNotEmpty ? id : null;
  }

  /// Changes a group's name, description, parent, sharing or permissions.
  /// The server needs the name and description every time; the parent is
  /// sent only with [moveTo] (null: to the top level), the sharing only when
  /// given, inside the group's [data] as read. [permissions] is sent only
  /// when given, and the server replaces the stored object with it whole;
  /// without it the server keeps them as stored.
  Future<void> updateAdminGroup(
    String id, {
    required String name,
    required String description,
    bool move = false,
    String? moveTo,
    OpenWebUiGroupShare? share,
    Map<String, Object?> data = const <String, Object?>{},
    Map<String, Object?>? permissions,
    List<String>? defaultModels,
    required ApiAuthSnapshot authSnapshot,
  }) => _adminChange(
    'group-update',
    () => _dio.post(
      '$_groups/id/${Uri.encodeComponent(id)}/update',
      data: <String, Object?>{
        'name': name,
        'description': description,
        if (move) 'parent_group_id': moveTo,
        'permissions': ?permissions,
        if (share != null || defaultModels != null)
          'data': <String, Object?>{
            ...data,
            'config': <String, Object?>{
              if (data['config'] case final Map<Object?, Object?> config)
                for (final e in config.entries) '${e.key}': e.value,
              'share': ?share?.wire,
              'default_models': ?defaultModels,
            },
          },
      },
      options: _withAuthSnapshot(
        Options(responseType: ResponseType.bytes),
        authSnapshot,
      ),
    ),
    authSnapshot,
  );

  /// Deletes a group: its subgroups move up to its parent, its direct
  /// memberships and every access grant naming it are removed.
  Future<void> deleteAdminGroup(
    String id, {
    required ApiAuthSnapshot authSnapshot,
  }) => _adminChange(
    'group-delete',
    () => _dio.delete(
      '$_groups/id/${Uri.encodeComponent(id)}/delete',
      options: _withAuthSnapshot(
        Options(responseType: ResponseType.bytes),
        authSnapshot,
      ),
    ),
    authSnapshot,
  );

  /// Adds people to a group directly. The server drops ids it has no
  /// person for and answers made all the same.
  Future<void> addAdminGroupMembers(
    String id,
    List<String> userIds, {
    required ApiAuthSnapshot authSnapshot,
  }) => _groupMembers('add', id, userIds, authSnapshot);

  /// Removes direct members (ids that aren't are ignored by the server).
  Future<void> removeAdminGroupMembers(
    String id,
    List<String> userIds, {
    required ApiAuthSnapshot authSnapshot,
  }) => _groupMembers('remove', id, userIds, authSnapshot);

  Future<void> _groupMembers(
    String verb,
    String id,
    List<String> userIds,
    ApiAuthSnapshot authSnapshot,
  ) => _adminChange(
    'group-members-$verb',
    () => _dio.post(
      '$_groups/id/${Uri.encodeComponent(id)}/users/$verb',
      data: <String, Object>{'user_ids': userIds},
      options: _withAuthSnapshot(
        Options(responseType: ResponseType.bytes),
        authSnapshot,
      ),
    ),
    authSnapshot,
  );
}
