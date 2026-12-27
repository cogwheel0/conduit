part of 'api_service.dart';

mixin _ChatsApi on _ApiServiceBase {
  // Parse OpenWebUI chat format to our Conversation format
  ///
  /// A caller that already authorized this read for one account passes the
  /// [authSnapshot] it captured, so a token change that lands before the
  /// request is sent cannot read another account's chat with the new bearer.
  Future<Conversation> getConversation(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    DebugLogger.log('fetch', scope: 'api/chat', data: {'id': id});
    final response = await _dio.get(
      '/api/v1/chats/$id',
      options: _withAuthSnapshot(
        _jsonInBytesOptions(),
        authSnapshot,
      ),
    );

    DebugLogger.log('fetch-ok', scope: 'api/chat');

    return _parseConversationPayload(
      response.data,
      debugLabel: 'parse_conversation_full',
    );
  }

  // Create new conversation using OpenWebUI API
  Future<Conversation> createConversation({
    required String title,
    required List<ChatMessage> messages,
    String? model,
    bool onDirectConnection = false,
    String? systemPrompt,
    String? folderId,
    Map<String, dynamic>? chatParams,
  }) async {
    _traceApi('Creating new conversation on OpenWebUI server');
    _traceApi('Title: $title, Messages: ${messages.length}');

    // Build messages with parent-child relationships
    final Map<String, dynamic> messagesMap = {};
    final List<Map<String, dynamic>> messagesArray = [];
    String? currentId;
    String? previousId;
    String? lastUserId;
    for (final msg in messages) {
      final messageId = msg.id;
      final sanitizedEmbeds = _sanitizeEmbedsForWebUI(msg.embeds);

      // Choose parent id (branch assistants from last user)
      final parentId = msg.role == 'assistant'
          ? (lastUserId ?? previousId)
          : previousId;

      // Build message for history.messages map
      messagesMap[messageId] = {
        'id': messageId,
        'parentId': parentId,
        'childrenIds': [],
        'role': msg.role,
        'content': msg.content,
        'timestamp': msg.timestamp.millisecondsSinceEpoch ~/ 1000,
        // Assistant message fields
        if (msg.role == 'assistant' && msg.model != null) 'model': msg.model,
        if (msg.role == 'assistant' && msg.model != null)
          'modelName': msg.model,
        if (msg.role == 'assistant') 'modelIdx': 0,
        if (assistantMessageResponseCompleted(msg)) 'done': true,
        // User message fields
        if (msg.role == 'user' && model != null) 'models': [model],
        if (msg.attachmentIds != null && msg.attachmentIds!.isNotEmpty)
          'attachment_ids': List<String>.from(msg.attachmentIds!),
        if (sanitizeFilesForWebUi(msg.files) != null)
          'files': sanitizeFilesForWebUi(msg.files),
        'embeds': ?sanitizedEmbeds,
        // Assistant message extended fields
        if (msg.statusHistory.isNotEmpty)
          'statusHistory': msg.statusHistory.map((s) => s.toJson()).toList(),
        if (msg.followUps.isNotEmpty)
          'followUps': List<String>.from(msg.followUps),
        if (msg.codeExecutions.isNotEmpty)
          'code_executions': convertCodeExecutionsToOpenWebUIFormat(
            msg.codeExecutions,
          ),
        if (msg.sources.isNotEmpty)
          'sources': convertSourcesToOpenWebUIFormat(msg.sources),
        if (msg.usage != null) 'usage': msg.usage,
        'contextSummary': ?msg.contextSummary,
        // Preserve error field for OpenWebUI compatibility
        if (msg.error != null) 'error': msg.error!.toJson(),
      };

      // Update parent's childrenIds if there's a previous message
      if (parentId != null && messagesMap.containsKey(parentId)) {
        (messagesMap[parentId]['childrenIds'] as List).add(messageId);
      }

      // Build message for messages array
      messagesArray.add({
        'id': messageId,
        'parentId': parentId,
        'childrenIds': [],
        'role': msg.role,
        'content': msg.content,
        'timestamp': msg.timestamp.millisecondsSinceEpoch ~/ 1000,
        // Assistant message fields
        if (msg.role == 'assistant' && msg.model != null) 'model': msg.model,
        if (msg.role == 'assistant' && msg.model != null)
          'modelName': msg.model,
        if (msg.role == 'assistant') 'modelIdx': 0,
        if (assistantMessageResponseCompleted(msg)) 'done': true,
        // User message fields
        if (msg.role == 'user' && model != null) 'models': [model],
        if (msg.attachmentIds != null && msg.attachmentIds!.isNotEmpty)
          'attachment_ids': List<String>.from(msg.attachmentIds!),
        if (sanitizeFilesForWebUi(msg.files) != null)
          'files': sanitizeFilesForWebUi(msg.files),
        'embeds': ?sanitizedEmbeds,
        // Assistant message extended fields
        if (msg.statusHistory.isNotEmpty)
          'statusHistory': msg.statusHistory.map((s) => s.toJson()).toList(),
        if (msg.followUps.isNotEmpty)
          'followUps': List<String>.from(msg.followUps),
        if (msg.codeExecutions.isNotEmpty)
          'code_executions': convertCodeExecutionsToOpenWebUIFormat(
            msg.codeExecutions,
          ),
        if (msg.sources.isNotEmpty)
          'sources': convertSourcesToOpenWebUIFormat(msg.sources),
        if (msg.usage != null) 'usage': msg.usage,
        'contextSummary': ?msg.contextSummary,
        // Preserve error field for OpenWebUI compatibility
        if (msg.error != null) 'error': msg.error!.toJson(),
      });

      previousId = messageId;
      currentId = messageId;
      if (msg.role == 'user') {
        lastUserId = messageId;
      }
    }

    // Create the chat data structure matching OpenWebUI format exactly
    final chatData = {
      'chat': {
        'id': '',
        'title': title,
        'models': model != null ? [model] : [],
        if (onDirectConnection && model != null)
          ...savedOnDirectConnection(model),
        if (systemPrompt != null && systemPrompt.trim().isNotEmpty)
          'system': systemPrompt,
        'params': chatParams ?? <String, dynamic>{},
        'history': {'messages': messagesMap, 'currentId': ?currentId},
        'messages': messagesArray,
        'tags': [],
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      },
      'folder_id': folderId,
    };

    _traceApi('Sending chat data with proper parent-child structure');
    _traceApi('Request data: $chatData');

    final session = captureAuthSnapshot();
    Future<Response<dynamic>> post([ApiAuthSnapshot? pinned]) => _dio.post(
      '/api/v1/chats/new',
      data: chatData,
      options: _withAuthSnapshot(
        _jsonInBytesOptions(),
        pinned,
      ),
    );
    Response<dynamic> response;
    try {
      response = await (folderId == null ? post() : sureOf404(post));
    } on DioException catch (e) {
      if (folderId == null ||
          e.response?.statusCode != 404 ||
          !isOpenWebUiError(e.response)) {
        rethrow;
      }
      // Sent again only as the session that asked: another account may
      // have taken this client over while the first create was out.
      if (!authSnapshotIsCurrent(session)) rethrow;
      // Open WebUI answers 404 for a folder it no longer has, and made
      // nothing: the chat is created outside any folder.
      chatData['folder_id'] = null;
      response = await post(session);
    }

    DebugLogger.log(
      'create-status',
      scope: 'api/conversation',
      data: {'code': response.statusCode},
    );
    DebugLogger.log('create-ok', scope: 'api/conversation');

    return _parseConversationPayload(
      response.data,
      debugLabel: 'parse_conversation_full',
    );
  }

  /// Deletes one message from the current server-side chat history. With
  /// [authSnapshot], every request it makes goes as that session or not at
  /// all.
  Future<void> deleteConversationMessage(
    String conversationId,
    String messageId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Deleting message $messageId from chat $conversationId');
    try {
      await _dio.delete(
        '/api/v1/chats/$conversationId/messages/$messageId',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
    } on DioException catch (error) {
      if (!_shouldFallbackToLegacyMessageDelete(error)) {
        rethrow;
      }
      DebugLogger.log(
        'delete-message-legacy-fallback',
        scope: 'api/conversation',
        data: {
          'chatId': conversationId,
          'messageId': messageId,
          'status': error.response?.statusCode,
        },
      );
      await _deleteConversationMessageByHistoryRewrite(
        conversationId,
        messageId,
        authSnapshot: authSnapshot,
      );
    }
  }

  /// Changes only the given keys of chat [id]: every supported server merges
  /// the chat's top-level keys, and leaves its date alone when no messages
  /// are sent. [models] is the chat's model list.
  Future<void> updateConversation(
    String id, {
    String? title,
    String? systemPrompt,
    List<String>? models,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    // OpenWebUI expects POST to /api/v1/chats/{id} with ChatForm { chat: {...} }
    final chatPayload = <String, dynamic>{
      'title': ?title,
      'system': ?systemPrompt,
      'models': ?models,
    };
    await _dio.post(
      '/api/v1/chats/$id',
      data: {'chat': chatPayload},
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
  }

  Future<void> deleteConversation(String id) async {
    // Deleting an already-absent chat is successful from the caller's point
    // of view. This also closes the race where another Open WebUI client
    // deletes the chat after it was rendered locally but before this request.
    await deleteChatRaw(id);
  }

  // Pin/Unpin conversation
  Future<void> pinConversation(String id, bool pinned) async {
    _traceApi('${pinned ? 'Pinning' : 'Unpinning'} conversation: $id');
    await _setConversationToggle(
      id: id,
      field: 'pinned',
      endpoint: '/api/v1/chats/$id/pin',
      desired: pinned,
    );
  }

  /// POST `/api/v1/chats/{id}/unread` (Open WebUI 0.11+) stores
  /// `last_read_at = 0`, which every client shows as unread until the chat is
  /// opened again.
  Future<void> markConversationUnread(String id) async {
    _traceApi('Marking conversation unread: $id');
    await _dio.post('/api/v1/chats/$id/unread');
  }

  /// POST `/api/v1/chats/read` (Open WebUI 0.11+): every chat of the user
  /// read.
  Future<void> markAllConversationsRead() async {
    _traceApi('Marking every conversation read');
    await _dio.post('/api/v1/chats/read');
  }

  // Archive/Unarchive conversation
  Future<void> archiveConversation(String id, bool archived) async {
    _traceApi('${archived ? 'Archiving' : 'Unarchiving'} conversation: $id');
    await _setConversationToggle(
      id: id,
      field: 'archived',
      endpoint: '/api/v1/chats/$id/archive',
      desired: archived,
    );
  }

  // Share conversation
  Future<String?> shareConversation(String id) async {
    _traceApi('Sharing conversation: $id');
    final response = await _dio.post('/api/v1/chats/$id/share');
    final data = _coerceJsonMap(response.data);
    if (data == null) {
      DebugLogger.error(
        'share-format',
        scope: 'api/conversation',
        data: {'type': response.data.runtimeType},
      );
      return null;
    }
    final shareId = data['share_id'];
    if (shareId == null || shareId is String) {
      return shareId;
    }
    DebugLogger.error(
      'share-id-format',
      scope: 'api/conversation',
      data: {'type': shareId.runtimeType},
    );
    return null;
  }

  Future<void> deleteSharedConversation(String id) async {
    _traceApi('Deleting shared conversation link: $id');
    await _dio.delete('/api/v1/chats/$id/share');
  }

  /// Compacts [id]'s current branch on the server: Open WebUI summarizes
  /// the messages before its last one with [model] (else the last answer's
  /// model) and stores the summary on that message. Throws the server's
  /// refusal (409 while an answer runs).
  ///
  /// The summary is the model's whole answer, which a slow model can take
  /// minutes to write: [wait] replaces the client's usual receive timeout.
  Future<OpenWebUiCompaction> compactConversation(
    String id, {
    String? model,
    Duration? wait,
  }) async {
    _traceApi('Compacting conversation: $id');
    final response = await _dio.post(
      '/api/v1/chats/$id/compact',
      data: <String, dynamic>{'model': ?model},
      options: Options(receiveTimeout: wait),
    );
    final data = response.data;
    final map = data is Map ? data : const <String, dynamic>{};
    final reason = map['reason'];
    return OpenWebUiCompaction(
      compacted: map['compacted'] == true,
      reason: reason is String ? reason : null,
    );
  }

  // Clone conversation
  Future<Conversation> cloneConversation(String id) async {
    _traceApi('Cloning conversation: $id');
    final response = await _dio.post(
      '/api/v1/chats/$id/clone',
      data: const <String, dynamic>{},
      options: _jsonInBytesOptions(),
    );
    return _parseConversationPayload(
      response.data,
      debugLabel: 'parse_conversation_full',
    );
  }

  Future<void> _setConversationToggle({
    required String id,
    required String field,
    required String endpoint,
    required bool desired,
  }) async {
    final current = await _fetchConversationBooleanField(id, field);
    if (current == desired) {
      return;
    }
    if (current == null) {
      throw StateError(
        'Cannot set $field for chat $id because the current state is unknown',
      );
    }

    final response = await _dio.post(endpoint);
    final data = _coerceResponseMap(response.data);
    final actual = data?[field] is bool
        ? data![field] as bool
        : await _fetchConversationBooleanField(id, field);
    if (actual == null) {
      throw StateError(
        'Cannot confirm $field for chat $id after toggling to $desired',
      );
    }
    if (actual != desired) {
      DebugLogger.warning(
        'toggle-mismatch',
        scope: 'api/conversation',
        data: {'id': id, 'field': field, 'desired': desired, 'actual': actual},
      );
      throw StateError(
        'Cannot confirm $field for chat $id after toggling to $desired '
        '(actual: $actual)',
      );
    }
  }

  Future<bool?> _fetchConversationBooleanField(String id, String field) async {
    try {
      if (field == 'pinned') {
        try {
          final pinnedResponse = await _dio.get('/api/v1/chats/$id/pinned');
          final pinned = pinnedResponse.data;
          if (pinned is bool) {
            return pinned;
          }
          if (pinned == null) {
            return false;
          }
        } on DioException catch (error) {
          // Refused for Tailscale, or the server away: no other endpoint would
          // go either.
          if (tailscaleRefusalIn(error) != null || gotNoAnswer(error)) rethrow;
          // Older servers may not expose the dedicated pinned-status endpoint;
          // fall through to the full chat payload below.
        }
      }
      final response = await _dio.get('/api/v1/chats/$id');
      final data = _coerceResponseMap(response.data);
      final value = data?[field];
      if (value == null && (data?.containsKey(field) ?? false)) {
        return false;
      }
      if (value is bool) {
        return value;
      }
      final wrappedChat = _coerceJsonMap(data?['chat']);
      final wrappedValue = wrappedChat?[field];
      if (wrappedValue == null && (wrappedChat?.containsKey(field) ?? false)) {
        return false;
      }
      return wrappedValue is bool ? wrappedValue : null;
    } catch (e, stackTrace) {
      // A refusal for Tailscale, or a server that is away, says why the toggle
      // can't happen; an unknown state would hide it (#1864).
      if (tailscaleRefusalIn(e) != null || gotNoAnswer(e)) rethrow;
      DebugLogger.error(
        'toggle-state-fetch-failed',
        scope: 'api/conversation',
        error: e,
        stackTrace: stackTrace,
        data: {'id': id, 'field': field},
      );
      return null;
    }
  }
}
