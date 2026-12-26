part of 'api_service.dart';

mixin _FoldersTagsApi on _ApiServiceBase {
  // Folders
  /// Returns a record with (folders data, feature enabled flag).
  /// When the folders feature is disabled server-side (403), returns ([], false).
  Future<(List<Map<String, dynamic>>, bool)> getFolders({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    try {
      final response = await _dio.get(
        '/api/v1/folders/',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
      DebugLogger.log(
        'fetch-status',
        scope: 'api/folders',
        data: {'code': response.statusCode},
      );
      DebugLogger.log('fetch-ok', scope: 'api/folders');

      final data = response.data;
      if (data is List) {
        _traceApi('Found ${data.length} folders');
        return (data.cast<Map<String, dynamic>>(), true);
      } else {
        DebugLogger.warning(
          'unexpected-type',
          scope: 'api/folders',
          data: {'type': data.runtimeType},
        );
        return (const <Map<String, dynamic>>[], true);
      }
    } on DioException catch (e) {
      // 403 indicates folders feature is disabled server-side
      if (e.response?.statusCode == 403) {
        DebugLogger.log(
          'feature-disabled',
          scope: 'api/folders',
          data: {'status': 403},
        );
        return (const <Map<String, dynamic>>[], false);
      }
      DebugLogger.error('fetch-failed', scope: 'api/folders', error: e);
      rethrow;
    } catch (e) {
      DebugLogger.error('fetch-failed', scope: 'api/folders', error: e);
      rethrow;
    }
  }

  /// GET `/api/v1/folders/{id}/automations`, `/users` or `/tags`: what Open
  /// WebUI 0.13's folder page lists. Null when the server does not offer it
  /// (an older server answers 404 or 405), so the caller can leave it out.
  Future<List<Object?>?> _folderOverviewList(
    String folderId,
    String part,
  ) async {
    try {
      final response = await _dio.get(
        '/api/v1/folders/${Uri.encodeComponent(folderId)}/$part',
      );
      final data = response.data;
      return data is List ? data : const <Object?>[];
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 404 || status == 405) return null;
      rethrow;
    }
  }

  Future<List<FolderAutomationEntry>?> getFolderAutomations(
    String folderId,
  ) async => (await _folderOverviewList(folderId, 'automations'))
      ?.whereType<Map>()
      .map((e) => FolderAutomationEntry.fromJson(e.cast<String, dynamic>()))
      .toList(growable: false);

  Future<List<FolderParticipant>?> getFolderParticipants(
    String folderId,
  ) async => (await _folderOverviewList(
    folderId,
    'users',
  ))?.map(folderParticipantFromJson).nonNulls.toList(growable: false);

  Future<List<FolderTagCount>?> getFolderTagCounts(String folderId) async =>
      (await _folderOverviewList(
        folderId,
        'tags',
      ))?.map(folderTagCountFromJson).nonNulls.toList(growable: false);

  /// GET `/api/v1/folders/shared` — folders another user granted to this
  /// account (`routers/folders.py:get_shared_folders`), each carrying
  /// `owner_name` and `permission` (`read`|`write`). Children of a shared
  /// folder are included by the server. Returns `[]` on 403 (feature off) and
  /// 404 (server predates the route).
  Future<List<Map<String, dynamic>>> getSharedFolders({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    try {
      final response = await sureOf404(
        () => _dio.get(
          '/api/v1/folders/shared',
          options: _withAuthSnapshot(Options(), authSnapshot),
        ),
      );
      return _coerceRawMapList(response.data);
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 403 || (code == 404 && isOpenWebUiError(e.response))) {
        DebugLogger.log(
          'shared-unavailable',
          scope: 'api/folders',
          data: {'status': code},
        );
        return const <Map<String, dynamic>>[];
      }
      rethrow;
    }
  }

  /// GET `/api/v1/folders/{id}/shared/chats?page=N` — one page (10) of chat
  /// list entries inside a folder, for the owner and for anyone it is shared
  /// with (`routers/folders.py:get_shared_folder_chats`). Each item is a
  /// list-shaped chat map plus `user_id`, `owner_name` and `readonly`. Returns
  /// the page and the server's `has_more` flag.
  Future<(List<Map<String, dynamic>>, bool)> getSharedFolderChatsPage(
    String folderId, {
    required int page,
  }) async {
    final response = await _dio.get(
      '/api/v1/folders/${Uri.encodeComponent(folderId)}/shared/chats',
      queryParameters: {'page': page},
    );
    final data = response.data;
    final chats = data is Map ? data['chats'] : null;
    return (
      chats is List ? _coerceRawMapList(chats) : const <Map<String, dynamic>>[],
      data is Map && data['has_more'] == true,
    );
  }

  /// Every chat in a folder via [getSharedFolderChatsPage], newest first.
  /// Bounded so a runaway `has_more` can never loop forever.
  // ponytail: 50 pages = 500 chats; switch to a "show more" row if a folder
  // ever grows past that.
  Future<List<Map<String, dynamic>>> getSharedFolderChats(
    String folderId, {
    int maxPages = 50,
  }) async {
    final all = <Map<String, dynamic>>[];
    for (var page = 1; page <= maxPages; page++) {
      final (chats, hasMore) = await getSharedFolderChatsPage(
        folderId,
        page: page,
      );
      all.addAll(chats);
      if (!hasMore || chats.isEmpty) break;
    }
    return all;
  }

  Future<Map<String, dynamic>> createFolder({
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Creating folder: $name');
    final response = await _dio.post(
      '/api/v1/folders/',
      data: {
        'name': name,
        'parent_id': ?parentId,
        'data': ?data,
        'meta': ?meta,
      },
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    return response.data as Map<String, dynamic>;
  }

  /// GET `/api/v1/folders/{id}`. An editor that outlives a sign-in passes the
  /// [authSnapshot] it captured when it opened, so the read goes out as that
  /// account even if another one is signed in by the time it is sent.
  Future<Map<String, dynamic>?> getFolderById(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Fetching folder: $id');
    final response = await _dio.get(
      '/api/v1/folders/$id',
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    final data = response.data;
    return data is Map<String, dynamic> ? data : null;
  }

  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) => updateFolderForSession(id, name: name, data: data, meta: meta);

  Future<Map<String, dynamic>?> updateFolderForSession(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Updating folder: $id');
    final payload = <String, dynamic>{
      'name': ?name,
      'data': ?data,
      'meta': ?meta,
    };
    if (payload.isEmpty) {
      return null;
    }
    final response = await _dio.post(
      '/api/v1/folders/$id/update',
      data: payload,
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    final responseData = response.data;
    return responseData is Map<String, dynamic> ? responseData : null;
  }

  Future<void> updateFolderParent(
    String id,
    String? parentId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Updating folder parent: $id -> $parentId');
    await _dio.post(
      '/api/v1/folders/$id/update/parent',
      data: {'parent_id': parentId},
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
  }

  /// Whether the folder shows its contents in the sidebar, which the server
  /// keeps for the folder's owner.
  Future<void> updateFolderExpanded(
    String id,
    bool isExpanded, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Updating folder expanded: $id -> $isExpanded');
    await _dio.post(
      '/api/v1/folders/$id/update/expanded',
      data: {'is_expanded': isExpanded},
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
  }

  Future<void> moveConversationToFolder(
    String conversationId,
    String? folderId,
  ) async {
    _traceApi('Moving conversation $conversationId to folder $folderId');
    await _dio.post(
      '/api/v1/chats/$conversationId/folder',
      data: {'folder_id': folderId},
    );
  }

  // ---- Chat tags ----------------------------------------------
  // Open WebUI keeps a chat's tags as ids in `meta.tags` -- the name
  // lower-cased with spaces as underscores -- and the names in a per-user
  // tag table. Every call below answers with `{id, name}` records.

  /// GET `/api/v1/chats/all/tags`: every tag this user has.
  Future<List<Map<String, dynamic>>> getAllChatTags() async {
    final response = await _dio.get('/api/v1/chats/all/tags');
    return _coerceRawMapList(response.data);
  }

  /// GET `/api/v1/chats/{id}/tags`: the chat's tags, with their names.
  Future<List<Map<String, dynamic>>> getChatTags(String chatId) async {
    final response = await _dio.get('/api/v1/chats/$chatId/tags');
    return _coerceRawMapList(response.data);
  }

  /// POST `/api/v1/chats/{id}/tags`: tags a chat. Answers with the chat's
  /// tags afterwards.
  Future<List<Map<String, dynamic>>> addChatTag(
    String chatId,
    String name, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final response = await _dio.post(
      '/api/v1/chats/$chatId/tags',
      data: {'name': name},
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    return _coerceRawMapList(response.data);
  }

  /// DELETE `/api/v1/chats/{id}/tags`: untags a chat. The server drops the
  /// tag altogether once no chat has it.
  Future<List<Map<String, dynamic>>> removeChatTag(
    String chatId,
    String name,
  ) async {
    final response = await _dio.delete(
      '/api/v1/chats/$chatId/tags',
      data: {'name': name},
    );
    return _coerceRawMapList(response.data);
  }

  /// GET `/api/v1/chats/shared`: one page ([page] from 1) of the chats this
  /// user has made a link for, newest first, as `{id, chat_id, title,
  /// share_id, updated_at, created_at}`. Open WebUI answers 60 to a page.
  Future<List<Map<String, dynamic>>> getSharedChats({int page = 1}) async {
    final response = await _dio.get(
      '/api/v1/chats/shared',
      queryParameters: {'page': page},
    );
    return _coerceRawMapList(response.data);
  }

  /// POST `/api/v1/chats/tags`: the chats carrying tag [name], newest first,
  /// as `{id, title, updated_at, created_at}`.
  Future<List<Map<String, dynamic>>> getChatsByTag(
    String name, {
    int limit = 50,
  }) async {
    final response = await _dio.post(
      '/api/v1/chats/tags',
      data: {'name': name, 'skip': 0, 'limit': limit},
    );
    return _coerceRawMapList(response.data);
  }
}
