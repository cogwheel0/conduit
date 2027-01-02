part of 'api_service.dart';

mixin _ChatCompletionsApi on _ApiServiceBase {
  // Keep the total fallback ceiling at 20 requests while reserving capacity
  // for archived chats instead of allowing the regular list to consume all of
  // it before the archived endpoint is attempted.
  static const int _activeChatsListFallbackPageBudgetPerEndpoint = 10;

  // Send chat completed notification
  // This persists usage data and other message metadata to the server
  /// Notify backend that chat streaming is complete.
  /// This triggers any configured filters/actions on the backend.
  /// Matches OpenWebUI's chatCompletedHandler in Chat.svelte.
  ///
  /// Returns the response body which may contain modified messages from
  /// outlet filters. The caller should merge these back into the local
  /// message state (OpenWebUI does this to apply filter-modified content).
  Future<Map<String, dynamic>?> sendChatCompleted({
    required String chatId,
    required String messageId,
    required List<Map<String, dynamic>> messages,
    required String model,
    Map<String, dynamic>? modelItem,
    String? sessionId,
    List<String>? filterIds,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    // Since 0.9 the server runs these filters before emitting chat:outlet.
    // The deprecated endpoint would run them a second time.
    if (_runsOutletFiltersInline) return null;
    // Format messages to match OpenWebUI expected structure exactly
    final formattedMessages = messages.map((msg) {
      final formatted = <String, dynamic>{
        'id': msg['id'],
        'role': msg['role'],
        'content': msg['content'],
        'timestamp':
            msg['timestamp'] ?? DateTime.now().millisecondsSinceEpoch ~/ 1000,
      };
      // Include info if present (OpenWebUI sends this)
      if (msg.containsKey('info') && msg['info'] != null) {
        formatted['info'] = msg['info'];
      }
      // Include usage if present (issue #274)
      if (msg.containsKey('usage') && msg['usage'] != null) {
        formatted['usage'] = msg['usage'];
      }
      // Include sources if present
      if (msg.containsKey('sources') && msg['sources'] != null) {
        formatted['sources'] = msg['sources'];
      }
      return formatted;
    }).toList();

    final requestData = <String, dynamic>{
      'model': model,
      'messages': formattedMessages,
      'chat_id': chatId,
      'id': messageId,
      'session_id': ?sessionId,
    };

    // Include filter_ids if provided (for outlet filters)
    if (filterIds != null && filterIds.isNotEmpty) {
      requestData['filter_ids'] = filterIds;
    }

    // Include model_item if available
    if (modelItem != null) {
      requestData['model_item'] = modelItem;
    }

    try {
      final resp = await _dio.post(
        '/api/chat/completed',
        data: requestData,
        options: _withAuthSnapshot(
          Options(
            sendTimeout: const Duration(seconds: 10),
            receiveTimeout: const Duration(seconds: 10),
          ),
          authSnapshot,
        ),
      );
      if (resp.data is Map<String, dynamic>) {
        return resp.data as Map<String, dynamic>;
      }
      return null;
    } catch (_) {
      // Non-critical - filters/actions may not be configured
      return null;
    }
  }
  // -----------------------------------------------------------------------
  // Transport-aware sendMessageSession
  // -----------------------------------------------------------------------

  /// Told which answers a completion request is for, right before each one
  /// goes out: again when it is made a second time.
  void Function(Iterable<String> answerIds)? onAnswersRequested;

  /// Told of a request the server answers only once the reply is written, when
  /// it has not refused it within [ApiService.heldRefusalWindow].
  void Function(Iterable<String> answerIds)? onAnswersHeld;

  /// Whether the request of answer [messageId] is out, and answered only once
  /// the reply is written. Nothing stops that reply: neither the end of the
  /// request nor a stop of the chat, which has no job to end.
  bool answerHeld(String messageId) => _heldAnswers.contains(messageId);
  final Set<String> _heldAnswers = {};

  /// Whether the server writes a saved chat's reply for a session no socket
  /// has. Not while its version is unknown.
  bool get _takesUnconnectedSessions =>
      ServerVersionCompat.knownAtLeast(
        _saidVersion,
        ServerVersionCompat.unconnectedSessionVersion,
      ) ==
      true;

  /// Posts a chat completion request and classifies the server's response
  /// into a typed [ChatCompletionSession].
  ///
  /// Inspects the actual HTTP response to determine the transport mode
  /// (httpStream, taskSocket, or jsonCompletion).
  Future<ChatCompletionSession> sendMessageSession({
    required List<Map<String, dynamic>> messages,
    required String model,
    String? conversationId,

    /// The folder a temporary chat was started in, whose system prompt and
    /// files its answers use. Open WebUI before 0.9 would pass the field on
    /// to the model's provider, which may refuse it, so a server whose version
    /// is older or not known is not told.
    String? folderId,
    String? terminalId,
    List<String>? toolIds,
    List<String>? filterIds,
    List<String>? skillIds,
    bool enableWebSearch = false,
    bool enableImageGeneration = false,
    bool enableCodeInterpreter = false,
    bool isVoiceMode = false,
    Map<String, dynamic>? modelItem,
    String? sessionIdOverride,
    List<Map<String, dynamic>>? toolServers,

    /// The tasks to ask for besides the answer. Asked where the request is
    /// built, after every wait of this send, so that settings read by then
    /// decide them.
    Map<String, dynamic> Function()? backgroundTasks,
    String? responseMessageId,
    Map<String, dynamic>? userSettings,
    Map<String, dynamic>? globalParams,
    Map<String, dynamic>? chatParams,
    String? reasoningEffort,
    String? parentId,
    Map<String, dynamic>? userMessage,
    Map<String, dynamic>? variables,
    List<Map<String, dynamic>>? files,

    /// Ask the server for several answers in this one request. The first entry
    /// is the primary answer ([responseMessageId] and [model]).
    List<ChatCompletionTarget>? messageIds,

    /// Whether [model] is one of the user's devices offers through Tether.
    /// A refusal is read with it ([ChatCompletionHttpException.relay]).
    bool viaTether = false,

    /// The new answer of a regeneration whose question has an answer already.
    /// Open WebUI 0.13.4 would hold it under a reply still running, as a new
    /// message, and answer the held copy under new ids, leaving that answer
    /// behind. Sent only to a server known to read it.
    String? regenerationMessageId,

    /// Asks the model to keep writing the answer [responseMessageId] already
    /// is (Open WebUI's Continue Response): the request names it as
    /// `assistant_message_id`, and the server appends to its stored output
    /// rather than starting a new answer. Only a saved chat on a server that
    /// stores its turns (0.9 and later) takes it, so it is never sent in the
    /// older request shape.
    bool continueAnswer = false,

    /// Asks the server to hold this new question, rather than answer it
    /// beside a reply still running in its chat (`queue`): Open WebUI 0.13.5
    /// holds one only when asked. Sent only to a server known to read it, and
    /// only in this send's first request. The server first moves the question
    /// to the newest message below [parentId], so the caller must know that
    /// no answer to it is stored there yet.
    bool queueIfRunning = false,

    /// The session every request of this send goes as, captured here when
    /// null. Once another session has replaced it, nothing more is sent and
    /// the send ends as a stopped one does ([ChatCompletionStopped]).
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final sender = authSnapshot ?? captureAuthSnapshot();
    // Settings that could not be read say nothing of the account's choice,
    // so the server's default counts only when they were read. A config
    // read under way is waited for before the continuation check, which it
    // can inform; the default itself is read where the request is built, so
    // one learned while the send waited is the one it follows.
    final followsServerMemory =
        userSettings != null && memorySettingIn(userSettings) == null;
    if (followsServerMemory) await _awaitBackendConfigReadIfUnknown();
    if (continueAnswer &&
        (responseMessageId == null ||
            responseMessageId.isEmpty ||
            _chatRequestMetadataFormat ==
                _ChatRequestMetadataFormat.legacyPreV09)) {
      throw const ContinueAnswerUnsupported();
    }
    // Generate unique IDs
    final messageId =
        (responseMessageId != null && responseMessageId.isNotEmpty)
        ? responseMessageId
        : const Uuid().v4();
    final savedChatId = conversationId?.trim() ?? '';
    if (savedChatId.isNotEmpty && (userMessage?['id'] ?? '') == '') {
      // The server answers such a request, but never shortens its chat.
      DebugLogger.warning('question-not-named', scope: 'api/chat');
    }
    // A Stop that reached this send while it was preparing ([beginSend]),
    // or that reaches it before its request goes out: the request is never
    // sent. A request for several answers ([messageIds]) is the send of each:
    // a Stop on any of them stops it.
    final answerIds = <String>{
      messageId,
      for (final target in messageIds ?? const <ChatCompletionTarget>[])
        target.messageId,
    };
    var stopped = false;
    for (final id in answerIds) {
      if (_sendsUnderWay.remove(id)?.stopped ?? false) stopped = true;
    }
    bool stoppedOrReplaced() => stopped || !authSnapshotIsCurrent(sender);
    if (stoppedOrReplaced()) {
      throw ChatCompletionStopped(
        RequestOptions(path: '/api/chat/completions'),
      );
    }
    CancelToken? activeCancelToken;
    Future<void> abort() async {
      stopped = true;
      final cancelToken = activeCancelToken;
      if (cancelToken != null && !cancelToken.isCancelled) {
        cancelToken.cancel('User cancelled');
      }
    }

    for (final id in answerIds) {
      _streamCancelActions[id] = abort;
    }
    var legacyPendingTurnPersisted = false;

    Future<void> ensureLegacyPendingTurnPersisted() async {
      if (legacyPendingTurnPersisted ||
          conversationId == null ||
          conversationId.isEmpty ||
          conversationId.startsWith('local:') ||
          userMessage == null ||
          userMessage.isEmpty) {
        return;
      }

      await _persistLegacyPendingTurn(
        conversationId: conversationId,
        assistantMessageId: messageId,
        model: model,
        userMessage: userMessage,
        modelItem: modelItem,
        authSnapshot: sender,
      );
      legacyPendingTurnPersisted = true;
    }

    // A legacy server's pending-turn save runs without the request's cancel
    // token: one that fails after a Stop is that Stop, not a retry.
    Future<void> ensureLegacyPendingTurnPersistedUnlessStopped() async {
      try {
        await ensureLegacyPendingTurnPersisted();
      } on Object {
        if (stoppedOrReplaced()) {
          throw ChatCompletionStopped(
            RequestOptions(path: '/api/chat/completions'),
          );
        }
        rethrow;
      }
    }

    // Whether the server reads [regenerationMessageId] or passes it on to
    // the provider is its version's to say. The version is the server's, the
    // same for every account, so the read is not bound to [sender].
    if (regenerationMessageId != null || queueIfRunning) {
      await _readServerVersionIfUnknown();
    }
    final connectedSessionId =
        (sessionIdOverride != null && sessionIdOverride.isNotEmpty)
        ? sessionIdOverride
        : null;
    // With no socket connected, a saved chat's request names a session of its
    // own, and the server runs the reply as a job: it answers at once, stores
    // the text as it is written, and can stop it. Named none, as its own web
    // client does then, it answers only once the reply is written, and nothing
    // stops that.
    //
    // Not where the server may ask this session back: nobody would answer.
    final unconnected =
        connectedSessionId == null &&
        _takesUnconnectedSessions &&
        savedChatId.isNotEmpty &&
        !savedChatId.startsWith('local:') &&
        !continueAnswer &&
        (messageIds?.length ?? 0) < 2 &&
        (toolIds?.isEmpty ?? true) &&
        (toolServers?.isEmpty ?? true) &&
        (terminalId?.isEmpty ?? true) &&
        !enableCodeInterpreter;
    final sessionId = unconnected ? const Uuid().v4() : connectedSessionId;
    // Open WebUI 0.9+ runs a saved chat's reply on the server even without a
    // session, and answers that request only once the reply has finished. The
    // wait for its headers is then the whole reply, so it gets the reply's
    // time rather than the client's 30 seconds.
    final heldUntilReplyEnds =
        sessionId == null &&
        savedChatId.isNotEmpty &&
        !savedChatId.startsWith('local:');
    var includeClientModelFields = _sendsClientModelFields ?? true;
    // Another send can learn the version while this one waits on its refusal.
    final versionUnknown = _sendsClientModelFields == null;
    // A request sent again follows a refusal of the first, which may have
    // stored the answer by then.
    var askToQueue = queueIfRunning && _queuesMessages == true;

    Timer? refusalWindow;
    Future<Response<ResponseBody>> postWithMetadataFormat(
      _ChatRequestMetadataFormat metadataFormat,
    ) async {
      for (
        var stopping = _chatStopsUnderWay[savedChatId];
        stopping != null;
        stopping = _chatStopsUnderWay[savedChatId]
      ) {
        await Future.wait(stopping.toList());
      }
      if (stoppedOrReplaced()) {
        throw ChatCompletionStopped(
          RequestOptions(path: '/api/chat/completions'),
        );
      }
      final data = _buildChatCompletionPayload(
        messages: messages,
        model: model,
        messageId: messageId,
        sessionId: sessionId,
        conversationId: conversationId,
        folderId: folderId,
        terminalId: terminalId,
        toolIds: toolIds,
        filterIds: filterIds,
        skillIds: skillIds,
        enableWebSearch: enableWebSearch,
        enableImageGeneration: enableImageGeneration,
        enableCodeInterpreter: enableCodeInterpreter,
        isVoiceMode: isVoiceMode,
        modelItem: modelItem,
        toolServers: toolServers,
        backgroundTasks: backgroundTasks?.call(),
        userSettings: userSettings,
        globalParams: globalParams,
        chatParams: chatParams,
        reasoningEffort: reasoningEffort,
        parentId: parentId,
        userMessage: userMessage,
        variables: variables,
        files: files,
        messageIds: messageIds,
        regenerationMessageId: _holdsMessages == true
            ? regenerationMessageId
            : null,
        continuedMessageId: continueAnswer ? messageId : null,
        queue: askToQueue,
        metadataFormat: metadataFormat,
        includeClientModelFields: includeClientModelFields,
        memoryDefault: followsServerMemory && _memoryDefault == true,
      );
      askToQueue = false;

      _traceApi(
        'sendMessageSession: posting to /api/chat/completions '
        '(model=$model, sessionId=$sessionId, '
        'metadataFormat=${metadataFormat.name})',
      );

      final cancelToken = CancelToken();
      activeCancelToken = cancelToken;

      onAnswersRequested?.call(answerIds);
      if (heldUntilReplyEnds) {
        _heldAnswers.addAll(answerIds);
        refusalWindow = Timer(
          ApiService.heldRefusalWindow,
          () {
            sendsAhead.answered(answerIds);
            onAnswersHeld?.call(answerIds);
          },
        );
      }
      return _dio.post<ResponseBody>(
        '/api/chat/completions',
        data: data,
        options: _withAuthSnapshot(
          Options(
            responseType: ResponseType.stream,
            // Accept all non-5xx so we can inspect error bodies ourselves.
            validateStatus: (status) => status != null && status < 600,
            receiveTimeout: heldUntilReplyEnds
                ? ApiService.heldCompletionReceiveTimeout
                : null,
          ),
          sender,
        ),
        cancelToken: cancelToken,
      );
    }

    // A held answer that outlives even that wait still belongs to a turn the
    // server took and may still be running: its saved reply is waited for,
    // and the turn is never sent again (a queued retry would POST it once
    // more).
    Future<Response<ResponseBody>?> post(
      _ChatRequestMetadataFormat metadataFormat,
    ) async {
      try {
        return await postWithMetadataFormat(metadataFormat);
      } on DioException catch (error) {
        // Cancelled by a Stop, or refused unsent once [sender] was replaced.
        if (error.type == DioExceptionType.cancel && stoppedOrReplaced()) {
          throw ChatCompletionStopped(
            error.requestOptions,
            held: _heldAnswers.containsAll(answerIds),
          );
        }
        if (!heldUntilReplyEnds ||
            error.type != DioExceptionType.receiveTimeout) {
          rethrow;
        }
        DebugLogger.warning(
          'held-completion-timeout',
          scope: 'api/chat',
          data: {'chatId': savedChatId, 'messageId': messageId},
        );
        return null;
      } finally {
        refusalWindow?.cancel();
        _heldAnswers.removeAll(answerIds);
        sendsAhead.answered(answerIds);
      }
    }

    ChatCompletionSession readSavedReply() => _awaitHeldReply(
      chatId: savedChatId,
      messageId: messageId,
      sessionId: sessionId,
      abort: abort,
      authSnapshot: sender,
    );

    // A Stop while a refusal was read: a temporary chat's message could go out
    // once more for it.
    void requireNotStoppedMeanwhile(Response<ResponseBody> refused) {
      if (stopped && savedChatId.startsWith('local:')) {
        throw ChatCompletionStopped(refused.requestOptions);
      }
    }

    var metadataFormat =
        _chatRequestMetadataFormat ?? _ChatRequestMetadataFormat.modernV09;
    if (metadataFormat == _ChatRequestMetadataFormat.legacyPreV09) {
      await ensureLegacyPendingTurnPersistedUnlessStopped();
    }
    final firstResponse = await post(metadataFormat);
    if (firstResponse == null) return readSavedReply();
    var resp = firstResponse;
    var status = resp.statusCode ?? 0;

    // Surface structured errors before transport binding.
    if (status < 200 || status >= 300) {
      final refusal = await _decodeChatCompletionError(resp);
      final error = refusal.detail;
      final shouldRetryWithLegacy =
          metadataFormat == _ChatRequestMetadataFormat.modernV09 &&
          _refusesRequestField(error, const ['user_message']);
      // An older server has nothing stored to append to: the answer it
      // would write in the older shape is a new one.
      if (shouldRetryWithLegacy && continueAnswer) {
        _chatRequestMetadataFormat = _ChatRequestMetadataFormat.legacyPreV09;
        throw const ContinueAnswerUnsupported();
      }
      // A server whose version is not known yet may be one that passes these
      // on to a provider that refuses them.
      final shouldRetryWithoutClientModelFields =
          !shouldRetryWithLegacy &&
          includeClientModelFields &&
          versionUnknown &&
          _refusesRequestField(error, const ['model_item', 'tool_servers']);

      // A continued answer's saved copy is the answer as it was before, and
      // finished: never a reply to recover. The refusal is the outcome.
      if (continueAnswer && !shouldRetryWithoutClientModelFields) {
        throw _refusedCompletion(status, refusal, viaTether: viaTether);
      }
      if (!shouldRetryWithLegacy && !shouldRetryWithoutClientModelFields) {
        requireNotStoppedMeanwhile(resp);
        return _recoverSavedReplyOrThrow(
          status: status,
          refusal: refusal,
          messageId: messageId,
          sessionId: sessionId,
          conversationId: conversationId,
          abort: abort,
          viaTether: viaTether,
          authSnapshot: sender,
        );
      }

      if (shouldRetryWithLegacy) {
        _traceApi(
          'sendMessageSession: retrying with legacy pre-v0.9 chat metadata '
          'after error: $error',
        );
        metadataFormat = _ChatRequestMetadataFormat.legacyPreV09;
        _chatRequestMetadataFormat = metadataFormat;
        await ensureLegacyPendingTurnPersistedUnlessStopped();
      } else {
        _traceApi(
          'sendMessageSession: retrying without model_item and tool_servers '
          'after error: $error',
        );
        includeClientModelFields = false;
        _sendsClientModelFields = false;
      }
      final retryResponse = await post(metadataFormat);
      if (retryResponse == null) return readSavedReply();
      resp = retryResponse;
      status = resp.statusCode ?? 0;

      if (status < 200 || status >= 300) {
        final retryError = await _decodeChatCompletionError(resp);
        if (continueAnswer) {
          throw _refusedCompletion(status, retryError, viaTether: viaTether);
        }
        requireNotStoppedMeanwhile(resp);
        return _recoverSavedReplyOrThrow(
          status: status,
          refusal: retryError,
          messageId: messageId,
          sessionId: sessionId,
          conversationId: conversationId,
          abort: abort,
          viaTether: viaTether,
          authSnapshot: sender,
        );
      }
    } else {
      _chatRequestMetadataFormat ??= metadataFormat;
    }

    final ChatCompletionSession session;
    try {
      session = await classifyChatCompletionResponse(
        resp,
        messageId: messageId,
        sessionId: sessionId,
        conversationId: conversationId,
        abort: abort,
        unconnected: unconnected,
      );
    } on ChatCompletionHeld {
      // Nothing streams, so no Stop is kept for its answers.
      for (final id in answerIds) {
        if (identical(_streamCancelActions[id], abort)) {
          _streamCancelActions.remove(id);
        }
      }
      rethrow;
    }
    _traceApi(
      'sendMessageSession: transport=${session.transport.name}, '
      'taskId=${session.taskId}, messageId=${session.messageId}',
    );
    return session;
  }
  // -----------------------------------------------------------------------
  // Response classification
  // -----------------------------------------------------------------------

  /// Inspects a streamed [Response] from `/api/chat/completions` and
  /// returns a typed [ChatCompletionSession].
  ///
  /// Classification precedence:
  /// 1. `application/json` content-type → buffer, parse, check `task_id`
  ///    (`null` becomes an empty stream for persisted-chat recovery)
  /// 2. Body sniffing (handles missing / misleading content-type):
  ///    - `data:` prefix → httpStream (with replay stream)
  ///    - Valid JSON → taskSocket or jsonCompletion depending on `task_id`
  /// 3. `text/event-stream` content-type → httpStream
  /// 4. Else → [StateError]
  @visibleForTesting
  Future<ChatCompletionSession> classifyChatCompletionResponse(
    Response<ResponseBody> resp, {
    required String messageId,
    String? sessionId,
    String? conversationId,
    required Future<void> Function() abort,
    bool unconnected = false,
  }) async {
    final ct = resp.headers.value('content-type') ?? '';
    final isJsonCt = ct.contains('application/json');
    final isEventStreamCt = ct.contains('text/event-stream');

    _traceApi(
      'classifyChatCompletionResponse: content-type=$ct, '
      'status=${resp.statusCode}',
    );

    final body = resp.data;
    if (body == null) {
      DebugLogger.error(
        'chat completion returned an empty body',
        scope: 'api/chat',
        data: {'status': resp.statusCode},
      );
      throw DioException(
        requestOptions: resp.requestOptions,
        response: resp,
        message: 'Empty chat completion response body',
      );
    }
    final bodyStream = body.stream;

    // ------------------------------------------------------------------
    // 1. Explicit application/json → buffer fully and classify
    // ------------------------------------------------------------------
    if (isJsonCt) {
      final json = await _requireJsonMapOrNull(bodyStream);
      if (json == null) {
        return _recoverJsonNullChatCompletion(
          messageId: messageId,
          sessionId: sessionId,
          conversationId: conversationId,
          abort: abort,
        );
      }
      return _classifyJsonBody(
        json,
        messageId: messageId,
        sessionId: sessionId,
        conversationId: conversationId,
        abort: abort,
        unconnected: unconnected,
      );
    }

    // ------------------------------------------------------------------
    // 2. Sniff the body (handles missing or misleading headers)
    // ------------------------------------------------------------------
    final sniffResult = await _sniffChatCompletionBody(bodyStream);

    switch (sniffResult) {
      case _SniffSse(:final buffered, :final rest):
        _traceApi('classifyChatCompletionResponse → httpStream (body sniff)');
        return ChatCompletionSession.httpStream(
          messageId: messageId,
          sessionId: sessionId,
          conversationId: conversationId,
          byteStream: _replayStream(buffered, rest),
          abort: abort,
        );

      case _SniffJson(:final json):
        if (json == null) {
          return _recoverJsonNullChatCompletion(
            messageId: messageId,
            sessionId: sessionId,
            conversationId: conversationId,
            abort: abort,
          );
        }
        return _classifyJsonBody(
          json,
          messageId: messageId,
          sessionId: sessionId,
          conversationId: conversationId,
          abort: abort,
          unconnected: unconnected,
        );
    }

    // ------------------------------------------------------------------
    // 3. Fall back to content-type header
    // ------------------------------------------------------------------
    // ignore: dead_code
    if (isEventStreamCt) {
      _traceApi('classifyChatCompletionResponse → httpStream (content-type)');
      return ChatCompletionSession.httpStream(
        messageId: messageId,
        sessionId: sessionId,
        conversationId: conversationId,
        byteStream: bodyStream,
        abort: abort,
      );
    }

    throw StateError(
      'Unable to classify chat completion response '
      '(content-type=$ct)',
    );
  }
  // -----------------------------------------------------------------------
  // @visibleForTesting helpers
  // -----------------------------------------------------------------------

  /// Exposes [_buildChatCompletionPayload] for unit tests.
  @visibleForTesting
  Map<String, dynamic> buildChatCompletionPayloadForTest({
    required List<Map<String, dynamic>> messages,
    required String model,
    required String messageId,
    required String sessionId,
    String? conversationId,
    String? folderId,
    String? terminalId,
    bool enableWebSearch = false,
    bool enableImageGeneration = false,
    bool enableCodeInterpreter = false,
    bool isVoiceMode = false,
    Map<String, dynamic>? modelItem,
    List<Map<String, dynamic>>? toolServers,
    Map<String, dynamic>? backgroundTasks,
    Map<String, dynamic>? userSettings,
    String? reasoningEffort,
    String? parentId,
    Map<String, dynamic>? userMessage,
    Map<String, dynamic>? variables,
    List<Map<String, dynamic>>? files,
    bool useLegacyChatMetadata = false,
  }) {
    return _buildChatCompletionPayload(
      messages: messages,
      model: model,
      messageId: messageId,
      sessionId: sessionId,
      conversationId: conversationId,
      folderId: folderId,
      terminalId: terminalId,
      enableWebSearch: enableWebSearch,
      enableImageGeneration: enableImageGeneration,
      enableCodeInterpreter: enableCodeInterpreter,
      isVoiceMode: isVoiceMode,
      modelItem: modelItem,
      toolServers: toolServers,
      backgroundTasks: backgroundTasks,
      userSettings: userSettings,
      reasoningEffort: reasoningEffort,
      parentId: parentId,
      userMessage: userMessage,
      variables: variables,
      files: files,
      metadataFormat: useLegacyChatMetadata
          ? _ChatRequestMetadataFormat.legacyPreV09
          : _ChatRequestMetadataFormat.modernV09,
    );
  }

  /// Registers a cancel action for testing the widened cancel map.
  @visibleForTesting
  void registerLegacyCancelActionForTest(
    String messageId,
    Future<void> Function() action,
  ) {
    _streamCancelActions[messageId] = action;
  }

  // -----------------------------------------------------------------------
  // Merged responses
  // -----------------------------------------------------------------------

  /// Merges several answers to one prompt into a single response.
  ///
  /// `POST /api/v1/tasks/moa/completions`
  /// (`/api/v1/system_model/moa/completions` from Open WebUI 0.14.0) with
  /// exactly `{model, prompt, responses, stream: true}`, as Open WebUI's own client
  /// sends it, answered as an SSE text stream that the chat parser reads. It is
  /// never a chat completion: a server without the endpoint says so with
  /// [MoaCompletionUnavailable] and nothing is generated in its place.
  Future<MoaCompletion> generateMoaCompletion({
    required String model,
    required String prompt,
    required List<String> responses,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final cancelToken = CancelToken();
    final resp = await _dio.post<ResponseBody>(
      await _systemModelPath('moa'),
      data: <String, dynamic>{
        'model': model,
        'prompt': prompt,
        'responses': responses,
        'stream': true,
      },
      options: _withAuthSnapshot(
        Options(
          responseType: ResponseType.stream,
          // Inspect error bodies ourselves.
          validateStatus: (status) => status != null && status < 600,
        ),
        authSnapshot,
      ),
      cancelToken: cancelToken,
    );
    final status = resp.statusCode ?? 0;
    if (status < 200 || status >= 300) {
      final detail = (await _decodeChatCompletionError(resp)).detail.trim();
      // FastAPI answers an unknown route with exactly "Not Found". A 404 that
      // names a model is the merge failing, not the endpoint being absent.
      final missingRoute =
          (status == 404 || status == 405 || status == 501) &&
          (detail.isEmpty || detail.toLowerCase().contains('not found') &&
              !detail.toLowerCase().contains('model'));
      if (missingRoute) throw MoaCompletionUnavailable(status);
      throw MoaCompletionFailed(status, detail);
    }
    final body = resp.data;
    if (body == null) {
      throw MoaCompletionFailed(status, 'Empty merge response body');
    }
    return MoaCompletion(
      // The parser decodes `Stream<List<int>>`; Dio's body is a `Stream<Uint8List>`
      // whose runtime type would not accept that decoder.
      updates: parseOpenWebUIStream(body.stream.cast<List<int>>()),
      cancel: () async {
        if (!cancelToken.isCancelled) cancelToken.cancel('User cancelled');
      },
    );
  }

  /// POST `/api/v1/tasks/title/completions`
  /// (`/api/v1/system_model/title/completions` from Open WebUI 0.14.0): a title for a chat that begins
  /// with [messages], or null when the server makes none, such as with title
  /// generation turned off. Read as Open WebUI's web client reads it.
  Future<String?> generateChatTitle({
    required String model,
    required List<Map<String, dynamic>> messages,
    String? chatId,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final title = (await _generateTaskJson(
      await _systemModelPath('title'),
      model: model,
      messages: messages,
      chatId: chatId,
      authSnapshot: authSnapshot,
    ))?['title'];
    return title is String && title.isNotEmpty ? title : null;
  }

  /// POST `/api/v1/tasks/tags/completions`: tags for a chat that begins with
  /// [messages], empty when the server makes none.
  Future<List<String>> generateChatTags({
    required String model,
    required List<Map<String, dynamic>> messages,
    String? chatId,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final tags = (await _generateTaskJson(
      await _systemModelPath('tags'),
      model: model,
      messages: messages,
      chatId: chatId,
      authSnapshot: authSnapshot,
    ))?['tags'];
    return tags is List ? [for (final tag in tags) ?_tagName(tag)] : const [];
  }

  static String? _tagName(Object? tag) =>
      tag is String && tag.trim().isNotEmpty ? tag.trim() : null;

  /// The JSON object a task model answered with, from its outermost braces.
  /// An answer that is not JSON as written is read again with its quotes
  /// made double, as the web client reads every answer; doing that first
  /// would break titles and tags that hold an apostrophe.
  Future<Map<String, dynamic>?> _generateTaskJson(
    String path, {
    required String model,
    required List<Map<String, dynamic>> messages,
    String? chatId,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final response = await _dio.post(
      path,
      data: <String, dynamic>{
        'model': model,
        'messages': messages,
        'chat_id': ?chatId,
      },
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    final data = response.data;
    final choices = data is Map ? data['choices'] : null;
    final first = choices is List && choices.isNotEmpty ? choices.first : null;
    final message = first is Map ? first['message'] : null;
    final content = message is Map ? message['content'] : null;
    if (content is! String) return null;
    final start = content.indexOf('{');
    final end = content.lastIndexOf('}');
    if (start == -1 || end < start) return null;
    final json = content.substring(start, end + 1);
    for (final candidate in [
      json,
      json.replaceAll(RegExp('[\'‘’`]'), '"'),
    ]) {
      try {
        final parsed = jsonDecode(candidate);
        return parsed is Map<String, dynamic> ? parsed : null;
      } on FormatException {
        continue;
      }
    }
    return null;
  }

  /// Whether the server marks an answer as it takes the request for it, with
  /// `done: false` (Open WebUI 0.9.0 and later). False while its version
  /// cannot be told.
  Future<bool> marksAnswersTaken() async {
    await _readServerVersionIfUnknown();
    return _chatRequestMetadataFormat == _ChatRequestMetadataFormat.modernV09;
  }

  // === Tasks control (parity with Web client) ===
  Future<void> stopTask(String taskId) => stopTaskRaw(taskId);

  /// POST `/api/tasks/stop/{id}` (`/api/v1/runs/{id}/cancel` from Open WebUI
  /// 0.14.0), which only an administrator may ask. Sent
  /// with [authSnapshot], it goes only while that session is the current
  /// one. Throws [TaskStopNotAcknowledged] when the server holds no such
  /// task, and the request's error when it refuses the stop.
  Future<void> stopTaskRaw(
    String taskId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final response = await _dio.post(
      _runCancelPath(taskId),
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    // A task the server does not hold is answered with HTTP 200 and
    // `status: false`: the route succeeded, the stop did not.
    final data = response.data;
    if (data is Map && data['status'] == false) {
      throw TaskStopNotAcknowledged(
        data['message']?.toString() ?? 'Task $taskId was not stopped.',
      );
    }
  }

  Future<void> stopTasksByChat(String chatId) async {
    try {
      await _dio.post(_chatRunsCancelPath(Uri.encodeComponent(chatId)));
    } catch (e) {
      rethrow;
    }
  }

  /// Moves a temporary chat to the socket session [sessionId] and reads what
  /// its running replies have written so far.
  ///
  /// Open WebUI 0.13 sends a temporary chat's events only to the socket
  /// session that owns it, so after a reconnect its replies arrive only once
  /// the new session takes it over. Null when the server has no such endpoint
  /// (before 0.13, where the events go to every session of the account).
  /// Throws [TemporaryChatUnavailable] when the server no longer holds the
  /// chat.
  Future<TemporaryChatResume?> resumeTemporaryChat(
    String chatId, {
    required String sessionId,
  }) async {
    final unsupportedAt = _temporaryChatResumeUnsupportedAt;
    if (unsupportedAt != null &&
        DateTime.now().difference(unsupportedAt) <
            _ApiServiceBase._temporaryChatResumeRecheck) {
      return null;
    }
    final path = await _chatRunsPath(Uri.encodeComponent(chatId), '/resume');
    final askedRuns = _servesRuns == true;
    final Response<dynamic> resp;
    try {
      resp = await _dio.post(
        path,
        data: <String, dynamic>{'session_id': sessionId},
      );
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      // Older servers match the path to the GET route that lists a chat's
      // tasks, and refuse the method.
      final data = e.response?.data;
      final detail = data is Map ? data['detail']?.toString().trim() : null;
      // Open WebUI 0.13's own answer for a chat it does not hold.
      if (status == 404 && detail == TemporaryChatUnavailable.serverDetail) {
        throw TemporaryChatUnavailable(detail!);
      }
      // Any other unknown route: a server, or a proxy before it, without
      // the endpoint (older servers match the GET route and answer 405).
      if (status == 404 || status == 405) {
        // Not when the server was found to have run routes while the older
        // one was out: the next resume asks those.
        if (askedRuns == (_servesRuns == true)) {
          _temporaryChatResumeUnsupportedAt = DateTime.now();
        }
        return null;
      }
      rethrow;
    }
    final data = resp.data;
    if (data is! Map) return null;
    final rawTaskIds = data['run_ids'] ?? data['task_ids'];
    final rawStreams = data['streams'];
    return TemporaryChatResume(
      taskIds: rawTaskIds is List
          ? [for (final id in rawTaskIds) id.toString()]
          : const <String>[],
      streams: rawStreams is List
          ? [
              for (final stream in rawStreams)
                if (stream is Map) Map<String, dynamic>.from(stream),
            ]
          : const <Map<String, dynamic>>[],
    );
  }

  Future<List<String>> getTaskIdsByChat(String chatId) async {
    final resp = await _dio.get(await _chatRunsPath(chatId));
    return _chatTaskIds(resp.data, chatId);
  }

  Future<List<String>> resolveChatMessageToolCall({
    required String chatId,
    required String messageId,
    required String callId,
    required OpenWebUiToolCallAction action,
    Map<String, dynamic>? answers,
  }) async {
    final response = await _dio.post(
      '/api/v1/chats/${Uri.encodeComponent(chatId)}/messages/'
      '${Uri.encodeComponent(messageId)}/resolve',
      data: <String, dynamic>{
        'call_id': callId,
        'action': action.name,
        if (action == OpenWebUiToolCallAction.answer) 'answers': answers,
      },
    );
    final data = response.data;
    if (data is! Map) return const <String>[];
    final rawTaskIds = data['run_ids'] ?? data['task_ids'];
    final rawTaskId = data['run_id'] ?? data['task_id'];
    final taskIds = rawTaskIds is List
        ? rawTaskIds
              .map((value) => value?.toString().trim() ?? '')
              .where((value) => value.isNotEmpty)
        : rawTaskId == null
        ? const Iterable<String>.empty()
        : <String>[rawTaskId.toString().trim()]
              .where((value) => value.isNotEmpty);
    return taskIds.toSet().toList(growable: false);
  }

  /// Which of [chatIds] currently have an active server task.
  Future<Set<String>> checkActiveChats(List<String> chatIds) async =>
      (await checkChatActivity(chatIds)).active;

  /// POST `/api/v1/tasks/active/chats` `{chat_ids: [...]}` → `{active_chat_ids: [...]}`.
  ///
  /// Bulk query for which of [chatIds] currently have an active server task,
  /// and which wait for the user to approve a tool call. Open WebUI through
  /// 0.10 provides the dedicated task endpoint, which knows no approvals; 0.11
  /// puts the task state on chat-list rows, and 0.13 the approval state too.
  /// A 404 or 405 permanently selects that list fallback for this API-service
  /// instance.
  ///
  /// [waiting] are chats known to wait, listed or not; each is told again,
  /// or left out of the answer once it no longer waits or is gone.
  Future<ChatActivity> checkChatActivity(
    List<String> chatIds, {
    Set<String> waiting = const {},
  }) async {
    if (chatIds.isEmpty && waiting.isEmpty) {
      return (active: <String>{}, pendingApproval: <String>{});
    }
    if (_activeChatsEndpointUnsupported) {
      return _checkActiveChatsFromLists(chatIds, waiting);
    }
    try {
      final resp = await _dio.post(
        '/api/v1/tasks/active/chats',
        data: {'chat_ids': chatIds},
      );
      final data = resp.data;
      if (data is Map && data['active_chat_ids'] is List) {
        return (
          active: (data['active_chat_ids'] as List)
              .map((e) => e.toString())
              .toSet(),
          pendingApproval: <String>{},
        );
      }
      return (active: <String>{}, pendingApproval: <String>{});
    } on DioException catch (e) {
      final statusCode = e.response?.statusCode;
      if (statusCode == 404 || statusCode == 405) {
        _activeChatsEndpointUnsupported = true;
        DebugLogger.log(
          'active-chats endpoint unsupported; using chat-list state',
          scope: 'api/tasks',
          data: {'status': statusCode},
        );
        return _checkActiveChatsFromLists(chatIds, waiting);
      }
      rethrow;
    }
  }

  /// Open WebUI 0.11 replacement for `/api/v1/tasks/active/chats`.
  ///
  /// The regular list includes pinned and folder chats when requested. If an
  /// id is not found there, also scan archived pages. Older servers omit the
  /// additive `active` field, which naturally degrades to an empty set.
  ///
  /// The lists leave out what lies past the page budget and the chats the
  /// server keeps for itself (a sub-agent's), so a chat of [waiting] they did
  /// not name is read by itself: missing there does not mean answered.
  Future<ChatActivity> _checkActiveChatsFromLists(
    List<String> chatIds,
    Set<String> waiting,
  ) async {
    final remaining = chatIds.where((id) => id.isNotEmpty).toSet();
    final active = <String>{};
    final pendingApproval = <String>{};
    final unnamed = {...waiting};
    if (remaining.isNotEmpty) {
      await _collectActiveChatsFromPagedList(
        endpoint: '/api/v1/chats/',
        remaining: remaining,
        unnamed: unnamed,
        active: active,
        pendingApproval: pendingApproval,
        queryParameters: const {'include_pinned': true, 'include_folders': true},
        pageBudget: _activeChatsListFallbackPageBudgetPerEndpoint,
      );
    }
    if (remaining.isNotEmpty) {
      await _collectActiveChatsFromPagedList(
        endpoint: '/api/v1/chats/archived',
        remaining: remaining,
        unnamed: unnamed,
        active: active,
        pendingApproval: pendingApproval,
        queryParameters: const {'order_by': 'updated_at', 'direction': 'desc'},
        pageBudget: _activeChatsListFallbackPageBudgetPerEndpoint,
      );
    }
    await Future.wait([
      for (final id in unnamed)
        _stillWaits(id).then((waits) {
          if (waits) pendingApproval.add(id);
        }),
    ]);
    return (active: active, pendingApproval: pendingApproval);
  }

  /// Whether chat [id], known to wait for the user, still does. A chat that is
  /// gone does not. A read that fails otherwise says nothing, one for want of
  /// a session among them, nor does an answer without the chat's messages.
  Future<bool> _stillWaits(String id) async {
    try {
      final chat = await getChatRaw(id);
      if (chat == null) return false;
      return switch (chat['chat']) {
        {'history': {'messages': Map _}} => openWebUiChatStopRejectsPrompt(chat),
        _ => true,
      };
    } catch (error) {
      return error is! DioException || !saysChatIsGone(error.response);
    }
  }

  /// The send of the answer [messageId] is under way: from now until its
  /// completion request is registered ([sendMessageSession]), a Stop
  /// ([cancelStreamingMessage]) stays with it, and the request is never
  /// sent. A send that starts afresh forgets an earlier Stop (a regenerate
  /// keeps its answer's id); one that goes on ([adopt]: the outbox driving a
  /// send admitted earlier) keeps it. What it returns is that send's own: a later
  /// one for the same answer doesn't take its Stop back.
  SendUnderWay beginSend(String messageId, {bool adopt = false}) {
    final under = adopt ? _sendsUnderWay[messageId] : null;
    return under ?? (_sendsUnderWay[messageId] = SendUnderWay());
  }

  /// Whether a Stop reached the send of [messageId] before its request.
  bool sendStopped(String messageId) =>
      _sendsUnderWay[messageId]?.stopped ?? false;

  /// Runs [stop], a stop of [chatId]'s tasks decided on a read of the tasks
  /// running there. Until it ends, a completion request for that chat
  /// ([sendMessageSession]) waits: the chat's stop ends every task the
  /// account runs in the chat, a task this request would start among them.
  Future<T> holdingChatCompletions<T>(
    String chatId,
    Future<T> Function() stop,
  ) {
    final ended = Completer<void>();
    final underWay = _chatStopsUnderWay.putIfAbsent(chatId, () => {})
      ..add(ended.future);
    return Future<T>.sync(stop).whenComplete(() {
      underWay.remove(ended.future);
      if (underWay.isEmpty && identical(_chatStopsUnderWay[chatId], underWay)) {
        _chatStopsUnderWay.remove(chatId);
      }
      ended.complete();
    });
  }

  /// The send of [messageId] ended before its request: its Stop goes too. With [only],
  /// where no later send for that answer has begun.
  void endSend(String messageId, {SendUnderWay? only}) {
    if (only == null || identical(_sendsUnderWay[messageId], only)) {
      _sendsUnderWay.remove(messageId);
    }
  }

  // Cancel an active streaming message by its messageId (client-side abort),
  // or the send of one still preparing ([beginSend]).
  void cancelStreamingMessage(String messageId) {
    try {
      _sendsUnderWay[messageId]?.stopped = true;
      final action = _streamCancelActions.remove(messageId);
      if (action != null) {
        action();
      }
    } catch (_) {}
  }

  /// Clears the cancel action for a message when streaming completes normally.
  /// Called by streaming_helper when finishStreaming is invoked.
  void clearStreamCancelToken(String messageId) {
    _streamCancelActions.remove(messageId);
  }
}

/// A send whose request hasn't gone out yet ([ApiService.beginSend]).
final class SendUnderWay {
  /// Whether a Stop has reached it.
  bool stopped = false;

  void requireNotStopped() {
    if (stopped) {
      throw ChatCompletionStopped(
        RequestOptions(path: '/api/chat/completions'),
      );
    }
  }
}

/// A completion request a Stop reached ([ApiService.cancelStreamingMessage]):
/// stopped before it was sent ([ApiService.beginSend]), or cancelled on its
/// way. A cancellation, as Dio reports one.
final class ChatCompletionStopped extends DioException {
  ChatCompletionStopped(RequestOptions requestOptions, {this.held = false})
    : super(
        requestOptions: requestOptions,
        type: DioExceptionType.cancel,
        error: 'Stopped',
      );

  /// The request had gone out, and the server writes the answer inside it
  /// ([ApiService.answerHeld]): it may go on without being heard.
  final bool held;
}

/// Open WebUI refused files for a knowledge base: too many in one upload,
/// more than the base may hold, one too large or one it could not process.
/// [reason] is for the log.
final class KnowledgeUploadRefused implements Exception {
  const KnowledgeUploadRefused(this.reason, {this.said});

  final String reason;

  /// What the server said, as it may be shown.
  final ServerSaid? said;

  @override
  String toString() => 'KnowledgeUploadRefused: $reason';
}

/// Which chats have a server task running, and which of them wait for the
/// user to approve a tool call (Open WebUI 0.13 and later).
typedef ChatActivity = ({Set<String> active, Set<String> pendingApproval});

/// What Open WebUI reports when a temporary chat moves to a new socket
/// session: the chat's running tasks, and a snapshot of each running reply
/// (`chat_id`, `message_id`, `output` and its text as `content`).
final class TemporaryChatResume {
  const TemporaryChatResume({required this.taskIds, required this.streams});

  /// The error a running reply shows when the chat resumes with no task left:
  /// the reply ended, or failed, while no session received it.
  static const String connectionLostMessage = kAnswerCutOffMessage;
  static final ChatMessageError connectionLost = ChatMessageError(
    content: connectionLostMessage,
    failure: AnswerFailure(AnswerErrorCode.cutOff),
  );

  final List<String> taskIds;
  final List<Map<String, dynamic>> streams;

  /// The snapshot of the reply [messageId], if it is still running.
  Map<String, dynamic>? streamFor(String messageId) {
    for (final stream in streams) {
      if (stream['message_id']?.toString() == messageId) return stream;
    }
    return null;
  }
}

/// A temporary chat on Open WebUI 0.13 or later was sent without a connected
/// socket, which such a server refuses.
final class TemporaryChatNeedsConnectionException implements Exception {
  const TemporaryChatNeedsConnectionException({this.httpsOnly = false});

  /// Whether it is the server's http address, which leads to https: live
  /// updates don't follow there, whatever the connection does.
  final bool httpsOnly;

  @override
  String toString() =>
      'TemporaryChatNeedsConnectionException: no socket session';
}

/// The server does not hold a temporary chat: it forgot it after a day or a
/// restart, another session started it, or the session asking for it is no
/// longer connected.
final class TemporaryChatUnavailable implements Exception {
  const TemporaryChatUnavailable(this.detail);

  /// Open WebUI's `detail` for a temporary chat it no longer holds, both on a
  /// resume and on a completion request.
  static const String serverDetail = 'Temporary chat expired or unavailable';

  /// What the user is told when the server no longer holds the chat.
  static const String userMessage =
      'The server no longer has this temporary chat. Start a new temporary '
      'chat to continue.';

  final String detail;

  @override
  String toString() => 'TemporaryChatUnavailable: $detail';
}

/// The server answered a task stop successfully but did not stop the task.
final class TaskStopNotAcknowledged implements Exception {
  const TaskStopNotAcknowledged(this.message);

  final String message;

  @override
  String toString() => 'TaskStopNotAcknowledged: $message';
}
