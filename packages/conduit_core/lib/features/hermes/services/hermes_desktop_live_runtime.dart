part of 'hermes_desktop_api_service.dart';

extension _HermesDesktopLiveRuntime on HermesDesktopApiService {
  Future<void> _ensureConnected() async {
    if (_closed) throw StateError('Hermes service is closed.');
    if (_rpc.isReady) return;
    return _connecting ??= _connect().whenComplete(() => _connecting = null);
  }

  /// Connects, waiting out a gateway that is starting or draining: its
  /// listener refuses everything until it is ready, so the attempt is
  /// repeated a few times before Conduit reports it.
  Future<void> _connect() async {
    _emitTurnState(HermesDesktopTurnState.reconnecting);
    for (var attempt = 0; ; attempt++) {
      try {
        return await _connectOnce();
      } catch (error) {
        if (_closed || !hermesDesktopGatewayNotReady(error)) rethrow;
        if (attempt >= gatewayStartRetryDelays.length) {
          throw const HermesDesktopGatewayStartingException();
        }
        DebugLogger.warning(
          'gateway-not-ready',
          scope: 'hermes/desktop/ws',
          data: {'attempt': attempt + 1},
        );
        await Future<void>.delayed(gatewayStartRetryDelays[attempt]);
        if (_closed) throw StateError('Hermes service is closed.');
      }
    }
  }

  Future<void> _connectOnce() async {
    final status = await statusProbe(refresh: true);
    if (_closed) throw StateError('Hermes service is closed.');
    final query = <String, String>{};
    if (status['auth_required'] == true) {
      final ticketData = await _requestJson('POST', '/api/auth/ws-ticket');
      if (_closed) throw StateError('Hermes service is closed.');
      final ticket = ticketData is Map
          ? ticketData['ticket']?.toString()
          : null;
      if (ticket == null || ticket.isEmpty) {
        throw StateError('Hermes did not issue a WebSocket ticket.');
      }
      query['ticket'] = ticket;
    } else {
      final token = config.desktopCredentials?.legacyToken;
      if (token == null || token.isEmpty) {
        throw StateError('Hermes requires a legacy session token.');
      }
      query['token'] = token;
    }
    final httpUri = _uri('/api/ws').replace(queryParameters: query);
    final wsUri = httpUri.replace(
      scheme: httpUri.scheme == 'https' ? 'wss' : 'ws',
    );
    await _rpc.connect(
      wsUri,
      headers: config.accessHeaders,
      httpClient: hermesTlsHttpClient(config),
    );
    if (_closed) {
      await _rpc.disconnect();
      return;
    }
    _queueDisconnects ??= _rpc.disconnects.listen(
      (_) => _forgetQueuesOnDisconnect(),
    );
    _announceQueuesOnConnect();
    _stateSubscription ??= _rpc.events.listen((event) {
      if (_rpc.sessionAuthority) _observeCanonicalEvent(event);
      _eventBuffer.add(event);
      // Buffered: no turn shows this session's events, so a restored chat
      // re-reads its cards once the saved decisions changed. Only a change
      // counts: reading the chat resumes it, which replays its open requests,
      // and a replay that changed nothing must not read it again.
      final sessionId = event.sessionId;
      final buffered = sessionId != null && _eventBuffer.hasPending(sessionId);
      void refreshRestoredCards(bool changed) {
        final storedId = _storedIdForRuntime(sessionId);
        if (changed && buffered && storedId != null) {
          _emitTranscriptChange(storedId);
        }
      }

      // Partial infos (a forwarded owner's relay, a service-tier change)
      // carry no `running` and say nothing about the turn.
      if (event.type == 'session.info' && event.payload['running'] is bool) {
        // Update BOTH keys. `session.create` can omit `running`, which parks
        // the stored id at unsupportedGateway; a runtime-only update never
        // clears that, so the second turn onward fails the safety gate with
        // "Hermes run failed." until a resume repairs the state.
        _applyAuthoritativeRunning(
          event.payload['running'],
          storedId: _storedIdForRuntime(event.sessionId),
          runtimeId: event.sessionId,
        );
      }
      if (event.type == 'approval.request' ||
          event.type == 'clarify.request' ||
          event.type == 'sudo.request' ||
          event.type == 'secret.request' ||
          event.type == 'mcp.setup.request') {
        _persistPendingQuietly(
          _persistPendingDecisionEvent(event).then(refreshRestoredCards),
        );
      }
      if (event.type == 'connection.update') {
        _administration.openApprovedConnectionLink(event.payload);
      }
      // The agent's task list: a full snapshot either way.
      if (event.type == 'todo.updated' ||
          (event.type == 'tool.complete' && event.payload['todos'] is List)) {
        _adoptTodoState(event.sessionId, event.payload);
      }
      if (event.type == 'session.info') {
        _adoptWorkingDirectory(event.sessionId, event.payload['cwd']);
        _adoptSessionTitle(event.sessionId, event.payload['title']);
        // A session authority sends its whole queue with every change.
        if (_rpc.sessionAuthority) {
          _adoptQueue(
            event.sessionId,
            event.payload['pending'],
            epoch: event.replayEpoch,
            sequence: event.seq,
          );
        }
      }
      // Auto-titling names the session by its stored key in the payload.
      if (event.type == 'session.title') {
        _adoptSessionTitle(
          event.payload['session_id']?.toString() ?? event.sessionId,
          event.payload['title'],
        );
      }
      _observeBackgroundWorkEvent(event);
      _observeSideTaskEvent(event);
      if (event.type == 'approval.responded' ||
          event.type == 'approval.expire' ||
          event.type == 'clarify.expire' ||
          event.type == 'sudo.expire' ||
          event.type == 'secret.expire' ||
          event.type == 'mcp.setup.expire') {
        _persistPendingQuietly(
          _resolvePendingDecisionEvent(event).then(refreshRestoredCards),
        );
      }
      // A reply no turn here shows (another client's) ends: the open chat
      // reads it again, however many of its events came before, or a chat
      // opened while it ran keeps showing it as running.
      if (buffered &&
          (event.type == 'message.complete' ||
              (event.type == 'session.info' &&
                  event.payload['running'] == false))) {
        final storedId = _storedIdForRuntime(event.sessionId);
        if (storedId != null) _emitTranscriptChange(storedId);
      }
    });
    _emitTurnState(HermesDesktopTurnState.idle);
    _relearnDesktopUploadContract();
  }

  /// Removes the saved decision [event] closes; resolves to whether one
  /// was saved.
  Future<bool> _resolvePendingDecisionEvent(HermesDesktopEvent event) async {
    final runtimeId = validateHermesOpaqueIdentifier(event.sessionId);
    final requestId = validateHermesOpaqueIdentifier(
      event.payload['request_id'] ?? event.payload['id'],
      sensitiveValues: config.sensitiveValues,
    );
    if (runtimeId == null || requestId == null) return false;
    // A resume saves what the buffer holds: a closed request leaves it too.
    _eventBuffer.dropRequest(runtimeId, requestId);
    return HermesPendingDecisionStore.resolve(
      origin: _origin,
      connectionId: config.connectionId,
      runtimeId: runtimeId,
      requestId: requestId,
    );
  }

  void _runtimeDidChangeAppLifecycleState(AppLifecyclePhase state) {
    switch (state) {
      case AppLifecyclePhase.paused:
      case AppLifecyclePhase.hidden:
      case AppLifecyclePhase.detached:
        // The OS may keep the socket alive. Reconcile on return instead of
        // closing a valid transport merely because the app backgrounded.
        _reconciliationStale = true;
      case AppLifecyclePhase.resumed:
        resumeRenewal = _authRefreshOnResume();
        _foregroundReconciliation ??= _reconcileForeground().whenComplete(
          () => _foregroundReconciliation = null,
        );
      case AppLifecyclePhase.inactive:
        break;
    }
  }

  Future<void> _reconcileForeground() async {
    if (!_reconciliationStale || _closed) return;
    _emitTurnState(HermesDesktopTurnState.synchronizing);
    final storedIds = _bindings.keys.toList(growable: false);
    try {
      await statusProbe(refresh: true);
      if (_closed) return;
      if (_rpc.isReady) {
        if (storedIds.isEmpty) {
          await _rpc.request<Object?>(
            'model.options',
            timeout: const Duration(seconds: 10),
          );
        } else {
          for (final storedId in storedIds) {
            await _resume(storedId, refresh: true);
            _emitTranscriptChange(storedId);
          }
        }
      } else {
        _bindings.clear();
        _bindingSocketGenerations.clear();
        _freshSessionIds.clear();
        await _ensureConnected();
        for (final storedId in storedIds) {
          await _resume(storedId);
          _emitTranscriptChange(storedId);
        }
      }
      _reconciliationStale = false;
    } catch (_) {
      await _rpc.disconnect();
      _bindings.clear();
      _bindingSocketGenerations.clear();
      _freshSessionIds.clear();
      _emitTurnState(HermesDesktopTurnState.reconnecting);
    }
  }

  void _applyAuthoritativeRunning(
    Object? running, {
    String? storedId,
    String? runtimeId,
  }) {
    final state = running is! bool
        ? HermesDesktopTurnState.unsupportedGateway
        : running
        ? HermesDesktopTurnState.running
        : HermesDesktopTurnState.idle;
    if (running is! bool) {
      _authoritativeRunning = false;
    } else {
      _authoritativeRunning = true;
    }
    for (final id in <String?>{storedId, runtimeId}) {
      if (id == null || id.isEmpty) continue;
      _sessionTurnStates[id] = state;
      _emitSessionTurnState(id);
    }
    _emitTurnState(state);
  }

  Map<String, dynamic> _object(Object? value) =>
      value is Map ? Map<String, dynamic>.from(value) : <String, dynamic>{};

  List<Map<String, dynamic>> _objects(Object? value, [String? envelope]) {
    final source = envelope != null && value is Map ? value[envelope] : value;
    if (source is! List) return const [];
    return source
        .whereType<Map>()
        .take(10000)
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  Future<HermesSessionBinding> _resume(
    String storedId, {
    bool refresh = false,
  }) async => (await _resumeSnapshot(storedId, refresh: refresh)).binding;

  /// The profile that owns [storedId] — a Bot Mode chat's own profile, or the
  /// connection's configured one.
  ///
  /// Always explicit, never empty. The RPC transport injects the connection
  /// profile as a default, so omitting this does not mean "let the server
  /// decide": it means a request about a BOT session travels naming the
  /// CONNECTION's profile, and any handler that reads it resolves against the
  /// wrong profile's config and state.
  Map<String, dynamic> _sessionScope(String storedId) => {
    'profile': _sessionProfiles[storedId] ?? config.desktopProfile,
  };

  /// Attaches [storedId] on this socket and reads its state. With [byTitle]
  /// a session authority looks [storedId] up as a title (a bot's Bot Chat);
  /// earlier gateways resolve titles from `session_id` itself.
  Future<({HermesSessionBinding binding, bool? running})> _resumeSnapshot(
    String storedId, {
    bool refresh = false,
    bool byTitle = false,
  }) async {
    final existing = _bindings[storedId];
    if (!refresh &&
        existing != null &&
        _rpc.isReady &&
        _bindingSocketGenerations[storedId] == _rpc.socketGeneration) {
      return (binding: existing, running: null);
    }
    await _ensureConnected();
    _emitTurnState(HermesDesktopTurnState.synchronizing);
    // A prompt settled from here on is stale in the snapshot asked for now.
    final settleMark = _rpc.canonicalSettleMark;
    final socket = _rpc.socketGeneration;
    final result = _object(
      await _rpc.request<Object?>(
        'session.resume',
        params: {
          if (byTitle && _canonical)
            'title': storedId
          else
            'session_id': storedId,
          'omit_messages': true,
          ..._sessionScope(storedId),
        },
      ),
    );
    final runtime = validateHermesOpaqueIdentifier(result['session_id']);
    final stored = validateHermesOpaqueIdentifier(
      result['stored_session_id'] ?? result['session_key'] ?? storedId,
    );
    if (runtime == null || stored == null) {
      throw const FormatException('Hermes returned invalid session IDs.');
    }
    final info = _object(result['info']);
    // Taken as the socket that answered lists it, before any wait: a list
    // another socket answered is never stamped as the current one's.
    if (_canonical && socket == _rpc.socketGeneration) {
      final lastSequence = result['last_sequence'];
      _adoptQueue(
        runtime,
        result['pending'],
        storedId: stored,
        from: 'resume',
        epoch: result['replay_epoch']?.toString(),
        sequence: lastSequence is int ? lastSequence : null,
      );
    }
    final running = result['running'] ?? info['running'];
    _recordDesktopContract(info);
    final binding = HermesSessionBinding(storedId: stored, runtimeId: runtime);
    _adoptWorkingDirectory(stored, info['cwd']);
    _adoptSessionTitle(stored, info['title']);
    final profile = _sessionProfiles[storedId];
    if (profile != null) _sessionProfiles[stored] = profile;
    _bindings[storedId] = binding;
    _bindings[stored] = binding;
    _bindingSocketGenerations[storedId] = _rpc.socketGeneration;
    _bindingSocketGenerations[stored] = _rpc.socketGeneration;
    _applyAuthoritativeRunning(running, storedId: storedId, runtimeId: runtime);
    if (stored != storedId) {
      _sessionTurnStates[stored] = turnStateFor(storedId);
      _emitSessionTurnState(stored);
    }
    await HermesPendingDecisionStore.rebindSession(
      origin: _origin,
      connectionId: config.connectionId,
      fromStoredSessionId: storedId,
      toStoredSessionId: stored,
      runtimeId: runtime,
    );
    for (final event in _eventBuffer.pending(runtime)) {
      await _persistPendingDecisionEvent(event);
    }
    // Questions asked while no socket of ours was attached. Replayed as
    // events: the events listener persists them, and an open turn shows
    // them once it adopts this runtime id.
    if (_canonical) {
      _adoptCanonicalSnapshot(runtime, result, settledSince: settleMark);
      await _settleUnlistedCanonicalDecisions(
        binding,
        result['prompts'],
        openRequests: result['open_requests'],
        settledSince: settleMark,
      );
    }
    _adoptTodoState(stored, result['todo_state']);
    _rpc.replayOpenRequests(
      result['open_requests'],
      settledSince: settleMark,
    );
    _rpc.replayPendingConnection(result['pending_connection'], runtime);
    return (binding: binding, running: running is bool ? running : null);
  }

  Future<String> _runtimeCreateSession({
    String? title,
    CancelToken? cancelToken,
  }) => createDesktopSession(
    title: title,
    options: const HermesDesktopSessionOptions(),
    cancelToken: cancelToken,
  );

  Future<String> _runtimeCreateDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? profile,
    bool hidden = false,
  }) async {
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    final selection = hermesDesktopSessionModelSelection(
      options.model,
      options.provider,
    );
    final reasoning = options.reasoningEffort?.trim();
    final normalized = HermesDesktopSessionOptions(
      model: selection.model,
      provider: selection.provider,
      reasoningEffort: reasoning?.isEmpty == true ? null : reasoning,
      fast: options.fast,
    );
    await _ensureConnected();
    final trimmedTitle = title?.trim();
    final Map<String, Object?> params;
    String? createKey;
    if (_canonical) {
      // A session authority treats a titled create as "open the session
      // with this title, or make it": only a bot's Bot Chat wants that.
      // Other chats are titled by Hermes from their first prompt.
      final canonicalTitle = hidden && trimmedTitle?.isNotEmpty == true
          ? trimmedTitle
          : null;
      final identity = hermesCanonicalCreateParams(
        requestId: '',
        model: normalized.model,
        provider: normalized.provider,
        reasoning: normalized.reasoningEffort,
        fast: normalized.fast,
        profile: profile,
        hidden: hidden,
        title: canonicalTitle,
      );
      createKey = jsonEncode(identity);
      params = {
        ...identity,
        // Claimed by one create only: another chat's create with the same
        // options gets its own id, and so its own session.
        'request_id':
            _canonicalCreateIds.remove(createKey) ?? const Uuid().v4(),
      };
    } else {
      params = {
        'source': 'mobile',
        'close_on_disconnect': false,
        'model': ?normalized.model,
        'provider': ?normalized.provider,
        'reasoning_effort': ?normalized.reasoningEffort,
        'fast': ?normalized.fast,
        'profile': ?profile,
        if (hidden) 'hidden': true,
        if (trimmedTitle != null && trimmedTitle.isNotEmpty)
          'title': trimmedTitle,
      };
    }
    final Map<String, dynamic> result;
    try {
      result = _object(
        await _rpc.request<Object?>('session.create', params: params),
      );
    } on HermesDesktopRpcException catch (error) {
      // A create whose answer was lost may have made the session: the same
      // request id makes the next attempt answer with that session.
      if (createKey != null && error.deliveryAmbiguous) {
        if (_canonicalCreateIds.length >= 16) {
          _canonicalCreateIds.remove(_canonicalCreateIds.keys.first);
        }
        _canonicalCreateIds[createKey] = '${params['request_id']}';
      }
      rethrow;
    }
    if (createKey != null) _canonicalCreateIds.remove(createKey);
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    final runtime = validateHermesOpaqueIdentifier(result['session_id']);
    final stored = validateHermesOpaqueIdentifier(result['stored_session_id']);
    if (runtime == null || stored == null) {
      throw const FormatException('Hermes returned invalid session IDs.');
    }
    _bindings[stored] = HermesSessionBinding(
      storedId: stored,
      runtimeId: runtime,
    );
    _bindingSocketGenerations[stored] = _rpc.socketGeneration;
    _appliedSessionOptions[stored] = normalized.fingerprint;
    _recordAppliedModel(stored, selection);
    final info = _object(result['info']);
    _recordDesktopContract(info);
    _adoptWorkingDirectory(stored, info['cwd']);
    _adoptSessionTitle(stored, info['title']);
    if (_canonical) _adoptCanonicalSnapshot(runtime, result);
    final running = result['running'] ?? info['running'];
    if (running is bool) {
      _applyAuthoritativeRunning(running, storedId: stored, runtimeId: runtime);
    } else {
      _freshSessionIds.add(stored);
      _applyAuthoritativeRunning(null, storedId: stored, runtimeId: runtime);
    }
    return stored;
  }

  Future<List<Map<String, dynamic>>> _runtimeListSessions({
    bool excludeScheduledRuns = false,
  }) async {
    try {
      return _objects(
        await _requestJson(
          'GET',
          '/api/sessions',
          query: {
            'limit': 100,
            'offset': 0,
            'order': 'recent',
            // As Hermes Desktop lists recents: runs left out by the server,
            // so they cannot fill the page. Older dashboards ignore it.
            if (excludeScheduledRuns)
              'exclude_sources': kHermesScheduledSessionSource,
          },
          readErrorDetail: true,
        ),
        'sessions',
      );
    } on HermesDesktopHttpException catch (error) {
      // Hermes 0.22+ browses read-only: a profile whose gateway never ran
      // has no session store yet, which is an empty list, not a failure.
      if (_hermesSessionStoreNotInitialized(error)) return const [];
      rethrow;
    }
  }

  bool _hermesSessionStoreNotInitialized(HermesDesktopHttpException error) =>
      error.status == 503 &&
      (error.detail?.startsWith('Session store is not initialized') ?? false);

  /// [current] reads what Hermes stores now; otherwise a read shorter than
  /// the last one gives way to it (a read can miss rows a turn is still
  /// writing).
  Future<List<Map<String, dynamic>>> _runtimeGetSessionMessages(
    String id, {
    CancelToken? cancelToken,
    bool current = false,
  }) async {
    final mark = _lastTranscripts.markOf(id);
    // Hermes persists session.create lazily; resume fails until the first prompt.
    if (_freshSessionIds.contains(id) &&
        _bindings.containsKey(id) &&
        _rpc.isReady &&
        _bindingSocketGenerations[id] == _rpc.socketGeneration) {
      return const [];
    }
    // The REST transcript does not need a runtime binding, so a session that
    // the gateway refuses to resume (too large, wrong profile, transient
    // failure) can still be read. Hermes Desktop makes the same split: it
    // loads the transcript independently and treats resume as non-fatal for
    // display. Sending a prompt still resumes and surfaces that error itself.
    HermesSessionBinding? binding;
    try {
      binding = await _resume(id, refresh: true);
    } on HermesDesktopRpcException catch (error) {
      final isBotChat = _sessionProfiles.containsKey(id);
      // Timeouts and disconnects are transport failures, not gateway replies;
      // bot chats read history through the socket and need the runtime ID.
      if (error.deliveryAmbiguous || isBotChat) rethrow;
      DebugLogger.warning(
        'session-resume-failed-loading-rest',
        scope: 'hermes/desktop',
        data: {
          'code': error.code,
          'message': validateHermesBoundedString(
            error.message,
            maxCharacters: 200,
          ),
        },
      );
    }
    final runtimeId = binding?.runtimeId;
    final storedId = binding?.storedId ?? id;
    final hadBufferedEvent =
        runtimeId != null && _eventBuffer.take(runtimeId).isNotEmpty;
    final isBotChat = _sessionProfiles.containsKey(storedId);

    Future<List<Map<String, dynamic>>> load() async {
      if (isBotChat && runtimeId != null) {
        if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
        if (_canonical) {
          final paged = await _tryReadCanonicalBotChatFullTranscript(
            storedId,
            complete: current,
            cancelToken: cancelToken,
          );
          if (paged != null) return paged;
        }
        final history = await _awaitCancelable(
          _rpc.request<Object?>(
            'session.history',
            params: {'session_id': runtimeId, ..._sessionScope(storedId)},
          ),
          cancelToken,
        );
        final rows = history is Map ? history['messages'] : null;
        // A read for changing the history must hold every row, as the
        // paged read does.
        if (current && rows is List && rows.length > 10000) {
          throw StateError(
            'This Hermes chat is too long to change from here: it has more '
            'than 10000 messages.',
          );
        }
        final messages = _objects(history, 'messages');
        if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
        return messages;
      }
      return loadHermesDesktopTranscriptPages(
        (offset, limit) async => _objects(
          await _requestJson(
            'GET',
            '/api/sessions/${Uri.encodeComponent(storedId)}/messages',
            query: {
              'limit': limit,
              'offset': offset,
              'order': 'oldest',
              'include_compacted': true,
              ..._sessionScope(storedId),
            },
            cancelToken: cancelToken,
          ),
          'messages',
        ),
        complete: current,
      );
    }

    var forceReload = hadBufferedEvent;
    var messages = const <Map<String, dynamic>>[];
    for (var attempt = 0; attempt < 3; attempt++) {
      messages = await load();
      final arrivedDuringLoad =
          runtimeId != null && _eventBuffer.take(runtimeId).isNotEmpty;
      if (!forceReload && !arrivedDuringLoad) break;
      forceReload = false;
      if (attempt == 2) _emitTranscriptChange(id);
    }
    // A failed resume left the connection state at "synchronizing"; the
    // transcript is loaded, and no turn is known to be running.
    if (binding == null) _emitTurnState(HermesDesktopTurnState.idle);
    // Forgotten while this read was out (a restore or an undo took turns
    // off): returned to its caller, never kept for the next read.
    if (_lastTranscripts.markOf(id) != mark) return messages;
    final usable = current
        ? messages
        : preferLastUsableHermesTranscript(
            _lastTranscripts[id] ?? const [],
            messages,
          );
    _lastTranscripts[id] = usable;
    return usable;
  }

  Future<T> _awaitCancelable<T>(Future<T> future, CancelToken? cancelToken) {
    if (cancelToken == null) return future;
    if (cancelToken.isCancelled) {
      unawaited(future.then<void>((_) {}, onError: (_, _) {}));
      return Future<T>.error(cancelToken.cancelError!);
    }
    final completer = Completer<T>();
    future.then(
      (value) {
        if (!completer.isCompleted) completer.complete(value);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
    );
    unawaited(
      cancelToken.whenCancel.then((error) {
        if (!completer.isCompleted) completer.completeError(error);
      }),
    );
    return completer.future;
  }

  Future<HermesTranscriptPage?> _tryReadCanonicalBotChatTranscriptPage(
    String storedId, {
    String? cursor,
    required int limit,
    CancelToken? cancelToken,
  }) async {
    // A page of inline images can be refused for its size: the same page at
    // half the rows carries half of them.
    var pageLimit = limit;
    while (true) {
      try {
        return await _readCanonicalBotChatTranscriptPage(
          storedId,
          cursor: cursor,
          limit: pageLimit,
          cancelToken: cancelToken,
        );
      } on HermesResponseTooLargeException {
        if (pageLimit <= kHermesDesktopTranscriptMinimumPageSize) rethrow;
        pageLimit = max(
          kHermesDesktopTranscriptMinimumPageSize,
          pageLimit ~/ 2,
        );
        DebugLogger.warning(
          'canonical-transcript-page-too-large',
          scope: 'hermes/desktop',
          data: {'limit': limit, 'retryLimit': pageLimit},
        );
      }
    }
  }

  /// [page], a Bot Chat's page read by cursor, with the rows before it read
  /// back to a question when it holds none (one turn longer than a page): a
  /// reply shown without its question can be neither retried nor branched
  /// from. A cursor moves past whole reads, so each read back is kept whole,
  /// a slice first. One that answers as a reset leaves the page as read.
  Future<HermesTranscriptPage> _botChatPageFromQuestion(
    String storedId,
    HermesTranscriptPage page, {
    required bool open,
    CancelToken? cancelToken,
  }) async {
    bool holdsQuestion(List<Map<String, dynamic>> rows) =>
        rows.any((row) => hermesTranscriptUserContent(row) != null);
    var rows = page.messages;
    var cursor = page.nextCursor;
    var limit = kHermesDesktopTranscriptLookBackSlice;
    final seen = <String>{};
    // Empty pages with ever new cursors would be read without end: past a
    // few reads the page is shown as first read, its own cursor kept.
    var reads = 0;
    while (cursor != null &&
        rows.isNotEmpty &&
        !holdsQuestion(rows) &&
        seen.add(cursor)) {
      if (++reads > 20) return page;
      final HermesTranscriptPage? older;
      try {
        older = await _tryReadCanonicalBotChatTranscriptPage(
          storedId,
          cursor: cursor,
          limit: limit,
          cancelToken: cancelToken,
        );
      } on HermesResponseTooLargeException {
        // On an open, the page already read is shown as it is.
        if (!open) rethrow;
        return page;
      }
      if (older == null || older.reset) return page;
      rows = [...older.messages, ...rows];
      cursor = older.nextCursor;
      limit = kHermesDesktopTranscriptTailPageSize;
    }
    if (identical(rows, page.messages)) return page;
    return HermesTranscriptPage(
      messages: rows,
      hasOlder: cursor != null,
      nextCursor: cursor,
      honoredLatest: true,
      reset: page.reset,
      byCursor: true,
    );
  }

  Future<HermesTranscriptPage?> _readCanonicalBotChatTranscriptPage(
    String storedId, {
    String? cursor,
    required int limit,
    CancelToken? cancelToken,
  }) async {
    try {
      final rawResult = await _awaitCancelable(
        _rpc.request<Object?>(
          'session.transcript',
          params: {
            'session_id': storedId,
            'order': 'latest',
            'limit': limit,
            'inline_images': true,
            'cursor': ?cursor,
            ..._sessionScope(storedId),
          },
        ),
        cancelToken,
      );
      if (rawResult is! Map || rawResult['rows'] is! List) return null;
      final result = Map<String, dynamic>.from(rawResult);
      final rows = _objects(result, 'rows');
      final rawCursor = result['next_cursor'];
      final nextCursor = rawCursor is String && rawCursor.isNotEmpty
          ? rawCursor
          : null;
      return HermesTranscriptPage(
        messages: rows,
        hasOlder: nextCursor != null,
        nextCursor: nextCursor,
        honoredLatest: true,
        reset: result['reset'] == true,
        byCursor: true,
      );
    } on HermesDesktopRpcException catch (error) {
      if (hermesSlashNeedsCommandDispatch(error) ||
          error.reason == 'unsupported_method') {
        return null;
      }
      rethrow;
    }
  }

  Future<List<Map<String, dynamic>>?> _tryReadCanonicalBotChatFullTranscript(
    String storedId, {
    required bool complete,
    CancelToken? cancelToken,
  }) async {
    const pageLimit = kHermesDesktopTranscriptPageSize;
    const maximum = 10000;
    final messages = <Map<String, dynamic>>[];
    String? cursor;
    var resets = 0;
    // Cursors already read: pages that cycle back to one would never end.
    final seen = <String>{};
    // Every request counts, empty pages and those after a reset too: a
    // gateway that keeps handing out new cursors for empty pages would
    // otherwise be read without end.
    const maximumRequests = 1000;
    var requests = 0;
    var limit = pageLimit;
    try {
      while (true) {
        if (++requests > maximumRequests) {
          if (complete) {
            throw StateError(
              'This Hermes chat could not be read whole. Try again.',
            );
          }
          break;
        }
        // Long answers and tool results make a page too large for the
        // socket: the same cursor is read again with fewer rows.
        final Object? rawResult;
        try {
          rawResult = await _awaitCancelable(
            _rpc.request<Object?>(
              'session.transcript',
              params: {
                'session_id': storedId,
                'order': 'oldest',
                'limit': limit,
                'inline_images': false,
                'cursor': ?cursor,
                ..._sessionScope(storedId),
              },
            ),
            cancelToken,
          );
        } on HermesResponseTooLargeException {
          if (limit <= kHermesDesktopTranscriptMinimumPageSize) rethrow;
          limit = max(kHermesDesktopTranscriptMinimumPageSize, limit ~/ 2);
          continue;
        }
        if (rawResult is! Map || rawResult['rows'] is! List) {
          // A read for changing the history needs every row: the fallback
          // reads the whole session, while these pages stop where they stop.
          if (complete) return null;
          return messages.isEmpty ? null : messages;
        }
        final result = Map<String, dynamic>.from(rawResult);
        final rawRows = result['rows'];
        final rows = _objects(result, 'rows');
        // A row this build cannot read would leave the read short of the
        // transcript without saying so.
        if (rows.length != (rawRows as List).length) {
          if (complete) return null;
          return messages.isEmpty ? null : messages;
        }
        final rawCursor = result['next_cursor'];
        final nextCursor = rawCursor is String && rawCursor.isNotEmpty
            ? rawCursor
            : null;
        if (result['reset'] == true && cursor != null) {
          if (++resets > 2) return null;
          messages.clear();
          seen.clear();
        }
        // An empty page that hands back the cursor it was given is the end,
        // as a gateway that has nothing more answers.
        if (rows.isEmpty && nextCursor == cursor) break;
        // A cursor read again is a page cycle: empty pages that come back to
        // one would never end.
        if (nextCursor != null && !seen.add(nextCursor)) {
          if (complete) {
            throw StateError(
              'This Hermes chat could not be read whole. Try again.',
            );
          }
          break;
        }
        // An empty page ends the read unless it says there is more: then it
        // is gone on to, so a whole read is never a prefix.
        if (rows.isEmpty) {
          if (nextCursor == null) break;
          cursor = nextCursor;
          continue;
        }
        if (messages.length + rows.length > maximum) {
          if (complete) {
            throw StateError(
              'This Hermes chat is too long to change from here: it has '
              'more than $maximum messages.',
            );
          }
          messages.addAll(rows.take(maximum - messages.length));
          break;
        }
        messages.addAll(rows);
        if (nextCursor == null) break;
        cursor = nextCursor;
      }
      return messages;
    } on HermesDesktopRpcException catch (error) {
      if (hermesSlashNeedsCommandDispatch(error) ||
          error.reason == 'unsupported_method') {
        return null;
      }
      rethrow;
    }
  }

  Future<HermesTranscriptPage> _runtimeGetSessionMessagesPage(
    String id, {
    int offset = 0,
    String? cursor,
    int? before,
    int limit = kHermesDesktopTranscriptTailPageSize,
    CancelToken? cancelToken,
  }) async {
    final isInitialTail = offset == 0 && cursor == null;
    // Asked before the empty page below: a read that was given up is not a
    // chat with no messages.
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    if (isInitialTail &&
        _freshSessionIds.contains(id) &&
        _bindings.containsKey(id) &&
        _rpc.isReady &&
        _bindingSocketGenerations[id] == _rpc.socketGeneration) {
      return const HermesTranscriptPage(
        messages: [],
        hasOlder: false,
        honoredLatest: true,
      );
    }
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;

    HermesSessionBinding? binding = _bindings[id];
    if (isInitialTail) {
      try {
        binding = await _awaitCancelable(
          _resume(id, refresh: true),
          cancelToken,
        );
      } on HermesDesktopRpcException catch (error) {
        final isBotChat = _sessionProfiles.containsKey(id);
        if (error.deliveryAmbiguous || isBotChat) rethrow;
        DebugLogger.warning(
          'session-resume-failed-loading-rest',
          scope: 'hermes/desktop',
          data: {
            'code': error.code,
            'message': validateHermesBoundedString(
              error.message,
              maxCharacters: 200,
            ),
          },
        );
      }
    } else if (_sessionProfiles.containsKey(binding?.storedId ?? id) &&
        !_rpc.isReady) {
      await _awaitCancelable(_ensureConnected(), cancelToken);
    }
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;

    final runtimeId = binding?.runtimeId;
    final storedId = binding?.storedId ?? id;
    final hadBufferedEvent =
        isInitialTail &&
        runtimeId != null &&
        _eventBuffer.take(runtimeId).isNotEmpty;
    final isBotChat = _sessionProfiles.containsKey(storedId);

    Future<HermesTranscriptPage> load() async {
      if (isBotChat) {
        if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
        if (_canonical) {
          final canonicalPage = await _tryReadCanonicalBotChatTranscriptPage(
            storedId,
            cursor: cursor,
            limit: limit,
            cancelToken: cancelToken,
          );
          if (canonicalPage != null) {
            return _botChatPageFromQuestion(
              storedId,
              canonicalPage,
              open: isInitialTail,
              cancelToken: cancelToken,
            );
          }
        }
        // An older page the gateway would not read is no end of the
        // history: the chat keeps offering it, and says this read failed.
        if (!isInitialTail) {
          throw StateError(
            'Hermes did not read the earlier messages of this chat. Try '
            'again.',
          );
        }
        final targetRuntime =
            runtimeId ??
            (await _awaitCancelable(_resume(storedId), cancelToken)).runtimeId;
        final history = await _awaitCancelable(
          _rpc.request<Object?>(
            'session.history',
            params: {'session_id': targetRuntime, ..._sessionScope(storedId)},
          ),
          cancelToken,
        );
        final messages = _objects(history, 'messages');
        if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
        return HermesTranscriptPage(
          messages: messages,
          hasOlder: false,
          honoredLatest: false,
        );
      }

      Future<Map<String, dynamic>> readNewestFirst(
        int pageOffset,
        int pageLimit,
      ) async => _object(
        await _requestJson(
          'GET',
          '/api/sessions/${Uri.encodeComponent(storedId)}/messages',
          query: {
            'limit': pageLimit,
            'offset': pageOffset,
            'order': 'latest',
            'include_compacted': true,
            ..._sessionScope(storedId),
          },
          cancelToken: cancelToken,
        ),
      );
      int limitOf(({Map<String, dynamic> response, int usedLimit}) read) {
        final rawLimit = _object(read.response['pagination'])['limit'];
        return rawLimit is int && rawLimit > 0 ? rawLimit : read.usedLimit;
      }

      Future<({List<Map<String, dynamic>> rows, int limit})?> readRows(
        int at,
        int pageLimit,
      ) async {
        final read = await loadHermesDesktopSingleTranscriptPage(
          (asked) => readNewestFirst(at, asked),
          pageSize: pageLimit,
        );
        if (!hermesDesktopPageHonorsLatestOrder(read.response)) return null;
        return (
          rows: _objects(read.response, 'messages'),
          limit: limitOf(read),
        );
      }

      // [rows], newest first down to the row [nextOffset] counts to, as a
      // page that opens at a question: a reply shown without its question
      // can be neither retried nor branched from. Rows before the first
      // question end an earlier turn, and are left to the older page, which
      // then starts with them. Rows that hold no question (one turn longer
      // than a page) read back for one: a slice, then at most one page, each
      // read checked against the rows held ([readHermesRowsBefore]); null
      // when one cannot be. A question further back is left to Show earlier,
      // and the rows read so far are shown, so an open stays a few reads.
      Future<HermesTranscriptPage?> fromRows(
        List<Map<String, dynamic>> rows, {
        required int nextOffset,
        required bool hasOlder,
        required int pageLimit,
        bool lookBack = true,
      }) async {
        var pageRows = rows;
        var leading = const <Map<String, dynamic>>[];
        var olderRemain = hasOlder;
        var reachedTo = nextOffset;
        final firstQuestion = rows.indexWhere(
          (row) => hermesTranscriptUserContent(row) != null,
        );
        if (firstQuestion > 0) {
          leading = rows.sublist(0, firstQuestion);
          pageRows = rows.sublist(firstQuestion);
          reachedTo -= firstQuestion;
          olderRemain = true;
        }
        var readLimit = min(kHermesDesktopTranscriptLookBackSlice, pageLimit);
        var readsBack = 0;
        while (lookBack &&
            readsBack++ < 2 &&
            firstQuestion < 0 &&
            olderRemain &&
            pageRows.isNotEmpty &&
            hermesTranscriptUserContent(pageRows.first) == null) {
          final firstRow = hermesTranscriptRowId(pageRows.first);
          if (firstRow == null) break;
          final asked = readLimit;
          readLimit = pageLimit;
          final ({
            List<Map<String, dynamic>> older,
            int anchorIndex,
            bool more,
          })?
          found;
          try {
            found = await readHermesRowsBefore(
              anchor: firstRow,
              guess: reachedTo - 1,
              limit: asked,
              read: readRows,
            );
          } on HermesResponseTooLargeException {
            // On an open, the rows already read are shown as they are.
            if (!isInitialTail) rethrow;
            break;
          }
          if (found == null) return null;
          final before = found.older;
          final question = before.lastIndexWhere(
            (row) => hermesTranscriptUserContent(row) != null,
          );
          final taken = question < 0 ? before : before.sublist(question);
          if (question > 0) leading = before.sublist(0, question);
          pageRows = [...taken, ...pageRows];
          reachedTo = found.anchorIndex + 1 + taken.length;
          olderRemain = question > 0 || found.more;
          if (question >= 0) break;
        }
        return HermesTranscriptPage(
          messages: pageRows,
          hasOlder: olderRemain,
          nextOffset: olderRemain ? reachedTo : null,
          honoredLatest: true,
          leading: leading,
        );
      }

      // An older page joins the rows the caller holds only where it meets
      // them: read from [before]'s last known place, checked by row id, and
      // failed rather than joined when it cannot be found.
      if (before != null && !isInitialTail) {
        for (var attempt = 0; attempt < 3; attempt++) {
          final found = await readHermesRowsBefore(
            anchor: before,
            guess: offset - 1,
            limit: limit,
            read: readRows,
          );
          if (found == null) break;
          final page = await fromRows(
            found.older,
            nextOffset: found.anchorIndex + 1 + found.older.length,
            hasOlder: found.more,
            pageLimit: limit,
          );
          if (page != null) return page;
        }
        throw StateError(
          'This Hermes chat changed while its earlier messages were read. '
          'Try again.',
        );
      }

      final fetched = await loadHermesDesktopSingleTranscriptPage(
        (pageLimit) => readNewestFirst(offset, pageLimit),
        pageSize: limit,
      );
      final response = fetched.response;
      final rows = _objects(response, 'messages');
      if (hermesDesktopPageHonorsLatestOrder(response)) {
        // Reads behind the page that no longer meet it start again from a
        // fresh page, a few times; past that the page is shown as read.
        var shown = fetched;
        HermesTranscriptPage? asRead;
        for (var attempt = 0; attempt < 3; attempt++) {
          if (attempt > 0) {
            final again = await loadHermesDesktopSingleTranscriptPage(
              (pageLimit) => readNewestFirst(offset, pageLimit),
              pageSize: limit,
            );
            if (!hermesDesktopPageHonorsLatestOrder(again.response)) break;
            shown = again;
          }
          final shownRows = _objects(shown.response, 'messages');
          final shownLimit = limitOf(shown);
          final rawOffset = _object(shown.response['pagination'])['offset'];
          final from = rawOffset is int && rawOffset >= 0 ? rawOffset : offset;
          Future<HermesTranscriptPage?> pageOf({bool lookBack = true}) =>
              fromRows(
                shownRows,
                nextOffset: from + shownRows.length,
                hasOlder: shownRows.length >= shownLimit,
                pageLimit: shownLimit,
                lookBack: lookBack,
              );
          final page = await pageOf();
          if (page != null) return page;
          asRead = (await pageOf(lookBack: false))!;
        }
        return asRead!;
      }
      // Legacy gateway ignored `order=latest` and returned oldest-first rows.
      if (!isInitialTail) {
        return const HermesTranscriptPage(
          messages: [],
          hasOlder: false,
          honoredLatest: false,
        );
      }
      // A gateway that caps a page below what was asked says so in its own
      // `pagination.limit`: a page that is full at that cap is not the end.
      final pagination = response['pagination'];
      final rawLimit = pagination is Map ? pagination['limit'] : null;
      final effectiveLimit = rawLimit is int && rawLimit > 0
          ? rawLimit
          : fetched.usedLimit;
      if (rows.length < effectiveLimit) {
        return HermesTranscriptPage(
          messages: rows,
          hasOlder: false,
          honoredLatest: false,
        );
      }
      final all = await loadHermesDesktopTranscriptPages(
        (pageOffset, pageLimit) async => _objects(
          await _requestJson(
            'GET',
            '/api/sessions/${Uri.encodeComponent(storedId)}/messages',
            query: {
              'limit': pageLimit,
              'offset': pageOffset,
              'order': 'oldest',
              'include_compacted': true,
              ..._sessionScope(storedId),
            },
            cancelToken: cancelToken,
          ),
          'messages',
        ),
        pageSize: effectiveLimit,
        initialMessages: rows,
      );
      return HermesTranscriptPage(
        messages: all,
        hasOlder: false,
        honoredLatest: false,
      );
    }

    var forceReload = hadBufferedEvent;
    late HermesTranscriptPage page;
    final maxAttempts = isInitialTail ? 2 : 1;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      page = await load();
      final arrivedDuringLoad =
          isInitialTail &&
          runtimeId != null &&
          _eventBuffer.take(runtimeId).isNotEmpty;
      if (!forceReload && !arrivedDuringLoad) break;
      forceReload = false;
      if (attempt == maxAttempts - 1) _emitTranscriptChange(id);
    }
    if (isInitialTail && binding == null) {
      _emitTurnState(HermesDesktopTurnState.idle);
    }
    return page;
  }

  Future<List<HermesPendingDesktopDecision>> _runtimePendingDecisionsForSession(
    String storedId,
  ) async {
    // Restore the session's owning profile BEFORE resuming: after a restart
    // the in-memory map is empty, and an unrestored bot chat would resume and
    // answer under the connection profile.
    await _restorePersistedSessionProfile(storedId);
    final binding = await _resume(storedId);
    await _restorePersistedSessionProfile(binding.storedId);
    return HermesPendingDecisionStore.forSession(
      origin: _origin,
      connectionId: config.connectionId,
      storedSessionId: binding.storedId,
    );
  }

  /// Re-seeds `_sessionProfiles` from a durable pending decision, so a bot
  /// chat restored across a restart keeps its profile scope.
  Future<void> _restorePersistedSessionProfile(String storedId) async {
    if (_sessionProfiles.containsKey(storedId)) return;
    for (final decision in await HermesPendingDecisionStore.forSession(
      origin: _origin,
      connectionId: config.connectionId,
      storedSessionId: storedId,
    )) {
      final profile = decision.profile;
      if (profile != null) {
        _sessionProfiles[storedId] = profile;
        return;
      }
    }
  }

  Future<void> _runtimeRenameSession(String id, String title) async {
    final binding = await _resume(id);
    if (_canonical) {
      await _canonicalMutate(binding, 'rename', {
        'title': title,
      }, fenceGeneration: false);
    } else {
      await _rpc.request<Object?>(
        'session.title',
        params: {
          'session_id': binding.runtimeId,
          'title': title,
          ..._sessionScope(binding.storedId),
        },
      );
    }
    _adoptSessionTitle(binding.storedId, title);
  }

  Future<void> _runtimeDeleteSession(
    String id, {
    CancelToken? cancelToken,
  }) async {
    var binding = _bindings[id];
    if (binding != null) {
      try {
        binding = await _resume(id);
        if (_canonical) {
          // A session authority has no close: this socket leaves the
          // session's events, and the delete below ends it.
          await _canonicalDetach(binding);
        } else {
          await _rpc.request<Object?>(
            'session.close',
            params: {
              'session_id': binding.runtimeId,
              ..._sessionScope(binding.storedId),
            },
          );
        }
      } catch (error) {
        DebugLogger.warning(
          'session-close-before-delete-failed',
          scope: 'hermes/desktop/sessions',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
      // This socket left the session, or may have (a detach whose answer was
      // lost): should the delete below fail, the chat's next use resumes
      // (and attaches) it again.
      final closed = binding;
      _bindingSocketGenerations.removeWhere(
        (alias, _) => identical(_bindings[alias], closed),
      );
    }
    await _deleteStoredSession(
      binding?.storedId ?? id,
      cancelToken: cancelToken,
    );
    if (binding != null) {
      _bindings.removeWhere((_, candidate) => identical(candidate, binding));
      _freshSessionIds.remove(binding.storedId);
      _bindingSocketGenerations.removeWhere(
        (alias, _) => !_bindings.containsKey(alias),
      );
      _lastTranscripts.remove(binding.storedId);
      _sessionProfiles.remove(binding.storedId);
      _canonicalSessions.remove(binding.runtimeId);
    }
    _lastTranscripts.remove(id);
    _sessionProfiles.remove(id);
    _canonicalSessions.remove(id);
    _forgetWorkingDirectory([binding?.storedId, binding?.runtimeId, id]);
    await HermesPendingDecisionStore.clearSession(
      origin: _origin,
      connectionId: config.connectionId,
      storedSessionId: binding?.storedId ?? id,
    );
  }

  /// Deletes a stored session over REST, fenced (see [_fencedSessionWrite]).
  Future<void> _deleteStoredSession(
    String storedId, {
    CancelToken? cancelToken,
  }) => _fencedSessionWrite(storedId, 'DELETE', cancelToken: cancelToken);

  /// Sets a stored session's sidebar flags over REST, fenced like a delete.
  /// The dashboard reads a PATCH's fences and profile from its body.
  Future<void> _runtimeSetSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) async {
    final flags = <String, Object?>{
      'pinned': ?pinned,
      'archived': ?archived,
      'hidden': ?hidden,
      'unread': ?unread,
    };
    if (flags.isEmpty) return;
    await _fencedSessionWrite(
      _bindings[id]?.storedId ?? id,
      'PATCH',
      body: flags,
    );
  }

  /// Archived chats, newest first, page by page: archiving is how older
  /// chats are tidied away, so they can be many more than one page.
  Future<List<Map<String, dynamic>>> _runtimeListArchivedSessions() async {
    const pageSize = 100;
    // Paged until a short page: every archived chat can be reached. The
    // bound only stops a server that never ends a listing.
    const maxPages = 200;
    final sessions = <Map<String, dynamic>>[];
    for (var page = 0; page < maxPages; page++) {
      final List<Map<String, dynamic>> rows;
      try {
        rows = _objects(
          await _requestJson(
            'GET',
            '/api/sessions',
            query: {
              'limit': pageSize,
              'offset': page * pageSize,
              'order': 'recent',
              'archived': 'only',
            },
            readErrorDetail: true,
          ),
          'sessions',
        );
      } on HermesDesktopHttpException catch (error) {
        if (_hermesSessionStoreNotInitialized(error)) return sessions;
        rethrow;
      }
      sessions.addAll(rows.take(pageSize));
      if (rows.length < pageSize) break;
    }
    return sessions;
  }

  Future<Map<String, dynamic>?> _runtimeGetSession(String id) async {
    final storedId = _bindings[id]?.storedId ?? id;
    try {
      final data = await _requestJson(
        'GET',
        '/api/sessions/${Uri.encodeComponent(storedId)}',
        query: _sessionScope(storedId),
      );
      return data is Map ? Map<String, dynamic>.from(data) : null;
    } catch (error) {
      if (_hermesDesktopHttpStatus(error) == 404) return null;
      rethrow;
    }
  }

  /// A session edit over REST ([method] `DELETE` or `PATCH` with [body]).
  /// Hermes 0.22.3+ fences session edits: the edit must name the revision
  /// and generation its `mutation-snapshot` reports, under a request id a
  /// retry can repeat, or it is refused with 409 `client_upgrade_required`.
  /// An older dashboard has no snapshot route (404) and takes the plain
  /// edit. A session that no longer exists has nothing to edit.
  Future<void> _fencedSessionWrite(
    String storedId,
    String method, {
    Map<String, Object?>? body,
    CancelToken? cancelToken,
  }) async {
    final path = '/api/sessions/${Uri.encodeComponent(storedId)}';
    final scope = _sessionScope(storedId);
    Map<String, dynamic>? snapshot;
    try {
      snapshot = _object(
        await _requestJson(
          'GET',
          '$path/mutation-snapshot',
          query: scope,
          cancelToken: cancelToken,
        ),
      );
    } catch (error) {
      if (_hermesDesktopHttpStatus(error) != 404) rethrow;
    }
    if (snapshot != null && snapshot['exists'] == false) return;
    final revision = snapshot?['runtime_revision'];
    final generation = snapshot?['runtime_generation'];
    final fences = <String, Object?>{
      if (snapshot != null) ...{
        'request_id': const Uuid().v4(),
        if (revision is int) 'expected_revision': revision,
        if (generation is int) 'expected_generation': generation,
      },
    };
    if (body == null) {
      await _requestJson(
        method,
        path,
        query: {...scope, ...fences},
        cancelToken: cancelToken,
      );
      return;
    }
    await _requestJson(
      method,
      path,
      query: scope,
      body: {...body, ...scope, ...fences},
      cancelToken: cancelToken,
    );
  }

  bool _runtimeSessionIdsReferToSameBinding(String left, String right) =>
      left == right ||
      (_bindings[left] != null && identical(_bindings[left], _bindings[right]));

  /// Branches session [id]: all of it, or, from a message, the legacy
  /// wire's first [count] user and assistant rows with text, or a session
  /// authority's rows through [throughRowId].
  Future<String> _runtimeForkSession(
    String id, {
    int? count,
    int? throughRowId,
  }) async {
    final binding = await _resume(id);
    final Map<String, dynamic> result;
    if (_canonical) {
      // A session authority branches as an edit of the parent, and attaches
      // the branch to this socket; its id names it on both sides.
      final receipt = await _canonicalMutate(binding, 'branch', {
        'through_message_id': ?throughRowId,
      });
      final branch = receipt['branched_session_id'];
      result = {'session_id': branch, 'stored_session_id': branch};
    } else {
      result = _object(
        await _rpc.request<Object?>(
          'session.branch',
          params: {
            'session_id': binding.runtimeId,
            'count': ?count,
            ..._sessionScope(binding.storedId),
          },
        ),
      );
    }
    final runtime = validateHermesOpaqueIdentifier(result['session_id']);
    final stored = validateHermesOpaqueIdentifier(result['stored_session_id']);
    if (runtime == null || stored == null) {
      throw const FormatException('Hermes returned invalid branch IDs.');
    }
    _bindings[stored] = HermesSessionBinding(
      storedId: stored,
      runtimeId: runtime,
    );
    _bindingSocketGenerations[stored] = _rpc.socketGeneration;
    // A branch of a bot's chat lives in that bot's profile too; without this
    // every later call for the fork would target the configured profile.
    final profile = _sessionProfiles[binding.storedId];
    if (profile != null) _sessionProfiles[stored] = profile;
    // The branch's receipt names only its id: its state, fences and this
    // socket's subscription come from its own snapshot.
    if (_canonical) await _resumeSnapshot(stored, refresh: true);
    return stored;
  }

  /// Drops session [id]'s last user turn and everything after it. False
  /// when there was no turn to drop.
  /// [binding]'s fences as the session is now. With [lastRowId], the
  /// transcript is read after them and must still end at that row: a turn
  /// stored since then throws, and one stored after the read moves the
  /// fences, which refuses an edit sent at them.
  Future<({int revision, int generation})> _canonicalFencesThrough(
    HermesSessionBinding binding, {
    int? lastRowId,
  }) async {
    final fences = await _canonicalFences(binding, refresh: true);
    final revision = fences.revision;
    final generation = fences.generation;
    if (revision == null || generation == null) {
      throw StateError('Hermes did not report the chat\'s state.');
    }
    if (lastRowId != null) {
      final transcript = await _runtimeGetSessionMessages(
        binding.storedId,
        current: true,
      );
      _lastTranscripts.remove(binding.storedId);
      int? last;
      for (final row in transcript.reversed) {
        last = hermesTranscriptRowId(row);
        if (last != null) break;
      }
      if (last != lastRowId) {
        throw StateError('The Hermes chat changed. Try again.');
      }
    }
    return (revision: revision, generation: generation);
  }

  /// The row id of the last turn a user started in session [storedId], as
  /// the session stores it now.
  Future<int?> _lastUserRowId(String storedId) async {
    final transcript = await _runtimeGetSessionMessages(
      storedId,
      current: true,
    );
    _lastTranscripts.remove(storedId);
    for (final row in transcript.reversed) {
      if (hermesTranscriptUserContent(row) != null) {
        return hermesTranscriptRowId(row);
      }
    }
    return null;
  }

  Future<bool> _runtimeUndoLastTurn(String id, {int? rowId}) async {
    final binding = await _resume(id);
    try {
      return await _undoLastTurnOf(binding, id, rowId: rowId);
    } on HermesDesktopRpcException catch (error) {
      // Sent, with no answer back: it may have taken the turn off. A read
      // of the session out meanwhile is not kept.
      if (error.deliveryAmbiguous) {
        _lastTranscripts
          ..remove(id)
          ..remove(binding.storedId);
      }
      rethrow;
    }
  }

  Future<bool> _undoLastTurnOf(
    HermesSessionBinding binding,
    String id, {
    int? rowId,
  }) async {
    _lastTranscripts
      ..remove(id)
      ..remove(binding.storedId);
    if (!_canonical) {
      // The legacy undo names no turn: it drops whichever user turn is last
      // when it runs, in a session every client attached to it shares.
      // [rowId] must still be that turn just before the undo is sent, and
      // gone after it: a turn stored in between was dropped instead.
      if (rowId != null && await _lastUserRowId(binding.storedId) != rowId) {
        throw StateError('The Hermes chat changed. Try again.');
      }
      final result = _object(
        await _rpc.request<Object?>(
          'session.undo',
          params: {
            'session_id': binding.runtimeId,
            ..._sessionScope(binding.storedId),
          },
        ),
      );
      final removed = result['removed'];
      if (removed is! int || removed <= 0) return false;
      if (rowId == null) return true;
      final List<Map<String, dynamic>> after;
      try {
        after = await _runtimeGetSessionMessages(
          binding.storedId,
          current: true,
        );
      } catch (_) {
        // Most likely the checked turn went. Reported as not undone, it
        // would be undone again, and the turn before it dropped too.
        return true;
      } finally {
        _lastTranscripts.remove(binding.storedId);
      }
      if (after.any((row) => hermesTranscriptRowId(row) == rowId)) {
        throw StateError('Hermes undid a turn sent after the checked one.');
      }
      return true;
    }
    // A session authority has no undo: it rewinds to [rowId], else to the
    // last turn a user started, a row of their own (not a marker Hermes
    // added). The rewind is fenced at the session as it is now, and the
    // transcript is read after the fences: a turn added since refuses it
    // rather than being rewound too.
    final fences = await _canonicalFences(binding, refresh: true);
    final revision = fences.revision;
    final generation = fences.generation;
    if (revision == null || generation == null) {
      throw StateError('Hermes did not report the chat\'s state.');
    }
    final transcript = await _runtimeGetSessionMessages(
      binding.storedId,
      current: true,
    );
    _lastTranscripts.remove(binding.storedId);
    int? target = rowId;
    if (target != null) {
      // [rowId] was chosen from an earlier read: gone since, or followed by
      // a user turn stored since, it is no longer the turn to undo.
      final index = transcript.indexWhere(
        (row) => hermesTranscriptRowId(row) == target,
      );
      if (index < 0 ||
          transcript
              .skip(index + 1)
              .any((row) => hermesTranscriptUserContent(row) != null)) {
        throw StateError('The Hermes chat changed. Try again.');
      }
    } else {
      for (final row in transcript.reversed) {
        final kind = row['display_kind'];
        if ((kind == null || kind == '' || kind == 'steer') &&
            hermesTranscriptUserContent(row) != null) {
          target = hermesTranscriptRowId(row);
          if (target != null) break;
        }
      }
    }
    if (target == null) return false;
    final receipt = await _canonicalMutate(
      binding,
      'rewind',
      {'target_message_id': target},
      pinned: (revision: revision, generation: generation),
    );
    final rewound = receipt['rewound_count'];
    return rewound is! int || rewound > 0;
  }
}
