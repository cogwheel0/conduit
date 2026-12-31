part of 'hermes_desktop_api_service.dart';

/// A session's fences on the canonical wire (a gateway's own Webapp
/// listener): the revision an edit must name, the execution generation of
/// its turn (what a stop, a steer or an answer must name), and this
/// socket's subscription to its events.
final class _HermesCanonicalSession {
  int? revision;
  int? generation;
  String? subscriptionId;
  int? subscriptionSocket;

  /// The gateway process that this session's numbers are of.
  String? epoch;

  /// An undo from here is on its way.
  bool undoing = false;

  /// One was told meanwhile: that one, or another client's.
  bool undone = false;
}

/// The most sessions whose fences are kept; the least recently used go.
const int _kMaxHermesCanonicalSessions = 256;

/// Steer refusals that say the text never reached the turn, so it is safe
/// to send as the next prompt instead.
const Set<String> _kHermesCanonicalUndeliveredSteer = {
  'execution_not_ready',
  'stale_generation',
  'unsupported_control',
};

/// Refusals of an edit that named fences Hermes has moved past. Nothing
/// changed, and the refusal names the current fences.
const Set<String> _kHermesCanonicalFenceRefusals = {
  'revision_conflict',
  'stale_generation',
};

/// `session.create`'s parameters on the canonical wire: only keys a session
/// authority takes, the options under their canonical names (`reasoning`,
/// `service_tier`), as a GUI session. [requestId] makes a retried create
/// answer with the session the first attempt made.
@visibleForTesting
Map<String, Object?> hermesCanonicalCreateParams({
  required String requestId,
  String? model,
  String? provider,
  String? reasoning,
  bool? fast,
  String? profile,
  bool hidden = false,
  String? title,
}) => {
  'request_id': requestId,
  'source': 'gui',
  'model': ?model,
  'provider': ?provider,
  'reasoning': ?reasoning,
  if (fast != null) 'service_tier': fast ? 'priority' : 'normal',
  'profile': ?profile,
  if (hidden) 'hidden': true,
  'title': ?title,
};

/// The session edit a typed slash command stands for on the canonical wire,
/// which runs `/model <name>`, `/branch [title]` and `/compress [focus]` as
/// edits rather than commands. Null for any other command, and for `/model`
/// with flags, which the gateway refuses by name.
@visibleForTesting
({String operation, Map<String, Object?> payload})?
hermesCanonicalSlashMutation(String command) {
  final words = command
      .trim()
      .replaceFirst(RegExp(r'^/+'), '')
      .split(RegExp(r'\s+'));
  final name = words.first;
  final argument = words.skip(1).join(' ').trim();
  switch (name) {
    case 'model':
      final parts = argument.split(' ');
      if (argument.isEmpty || argument.startsWith('-') || parts.length > 1) {
        return null;
      }
      return (operation: 'model', payload: {'model': argument});
    case 'branch':
      return (
        operation: 'branch',
        payload: {if (argument.isNotEmpty) 'title': argument},
      );
    case 'compress':
      return (
        operation: 'compress',
        payload: {if (argument.isNotEmpty) 'focus': argument},
      );
  }
  return null;
}

/// What a canonical slash edit's receipt says, shown as the command's
/// output.
@visibleForTesting
String hermesCanonicalMutationSummary(
  String operation,
  Map<String, dynamic> receipt,
) {
  String text(String key) => receipt[key]?.toString() ?? '';
  if (receipt['status'] == 'confirmation_required') {
    return text('confirm_message').isNotEmpty
        ? text('confirm_message')
        : '$operation: confirmation required';
  }
  switch (operation) {
    case 'model':
      if (text('note').isNotEmpty) return text('note');
      final provider = text('provider');
      return 'model: ${text('model')}${provider.isEmpty ? '' : ' ($provider)'}';
    case 'branch':
      return 'branch: ${text('branched_session_id')}';
    case 'compress':
      final lines = receipt['lines'];
      if (receipt['status'] == 'preview' && lines is List) {
        return lines.join('\n');
      }
      final target = text('target_session_id');
      return 'compress: ${target.isEmpty ? text('session_id') : target}';
  }
  return '$operation: ok';
}

/// Holds an answer back, after the last wait and just before it is sent,
/// once [stillValid] says the chat or card it was given in has gone.
void _sendOnlyIf(bool Function()? stillValid) {
  if (stillValid?.call() == false) throw const HermesDecisionAnswerWithdrawn();
}

/// For an answer Hermes took after the chat that asked had changed.
extension HermesDesktopAnsweredDecisions on HermesDesktopApiService {
  /// Closes the question [requestId] in its turn, wherever its chat is
  /// shown, so it is not offered again on return. An MCP set-up follows
  /// Hermes's own connection updates.
  void settleAnsweredDecision({
    required String runtimeId,
    String? storedSessionId,
    required String requestId,
    required HermesDecisionKind kind,
  }) {
    if (kind == HermesDecisionKind.mcpSetup) return;
    _rpc.settleAnswered(
      requestId,
      kind == HermesDecisionKind.clarification ? 'clarify' : kind.name,
      _bindings[storedSessionId]?.runtimeId ?? runtimeId,
    );
  }
}

extension _HermesDesktopCanonical on HermesDesktopApiService {
  /// Whether this socket speaks the canonical wire.
  bool get _canonical => _rpc.sessionAuthority;

  /// Whether `session.create` takes `messages` here: a session authority
  /// refuses the field, and has no other call for it. Bounded, as a question
  /// to the user waits for it.
  Future<bool> _askTakesHistory() async {
    try {
      await _ensureConnected().timeout(const Duration(seconds: 5));
      return !_canonical;
    } catch (_) {
      return false;
    }
  }

  Future<List<Map<String, String>>> _sendableHistory(
    List<Map<String, String>> history,
  ) async {
    if (history.isEmpty) return history;
    await _ensureConnected();
    if (!_canonical) return history;
    throw StateError('This Hermes gateway takes no earlier messages.');
  }

  _HermesCanonicalSession _canonicalSession(String sessionId) {
    final session =
        _canonicalSessions.remove(sessionId) ?? _HermesCanonicalSession();
    if (_canonicalSessions.length >= _kMaxHermesCanonicalSessions) {
      _canonicalSessions.remove(_canonicalSessions.keys.first);
    }
    return _canonicalSessions[sessionId] = session;
  }

  /// Raises [sessionId]'s fences to [revision] and [generation]; they never
  /// move back, so a replayed event or an older receipt changes nothing.
  void _adoptCanonicalFences(
    String sessionId, {
    Object? revision,
    Object? generation,
  }) {
    if (revision is! int && generation is! int) return;
    final session = _canonicalSession(sessionId);
    if (revision is int && revision > (session.revision ?? -1)) {
      session.revision = revision;
    }
    if (generation is int && generation > (session.generation ?? -1)) {
      session.generation = generation;
    }
  }

  /// Adopts a `session.create` / `session.resume` snapshot: its fences, the
  /// socket's subscription, and the approvals and questions still open.
  void _adoptCanonicalSnapshot(
    String sessionId,
    Map<String, dynamic> snapshot, {
    int? settledSince,
  }) {
    _adoptCanonicalFences(
      sessionId,
      revision: snapshot['revision'],
      generation: snapshot['execution_generation'],
    );
    final subscription = validateHermesOpaqueIdentifier(
      snapshot['subscription_id'],
    );
    if (subscription != null) {
      _canonicalSession(sessionId)
        ..subscriptionId = subscription
        ..subscriptionSocket = _rpc.socketGeneration;
    }
    if (validateHermesOpaqueIdentifier(snapshot['replay_epoch']) case final epoch?) {
      _canonicalSession(sessionId).epoch = epoch;
    }
    _rpc.replayCanonicalPrompts(
      sessionId,
      snapshot['prompts'],
      settledSince: settledSince,
    );
  }

  /// Removes the saved approvals and questions of [binding] that its
  /// snapshot's [prompts] no longer list: they were settled while no socket
  /// of this app was attached, across a restart too. A clarify form's card
  /// (an `srq-` server request) is listed elsewhere.
  ///
  /// [settledSince] is the settle mark taken before the snapshot was asked
  /// for (`canonicalSettleMark`): a prompt opened after it is not listed
  /// yet, and keeps its card.
  Future<void> _settleUnlistedCanonicalDecisions(
    HermesSessionBinding binding,
    Object? prompts, {
    Object? openRequests,
    int? settledSince,
  }) async {
    if (prompts is! List) return;
    // A server request's card (a clarify form's `srq-` one) is listed by
    // the snapshot's `open_requests`, when it names them.
    final openIds = openRequests is List
        ? {
            for (final request in openRequests.whereType<Map>().take(256))
              ?validateHermesOpaqueIdentifier(request['id']),
          }
        : null;
    // Every listed prompt, not only the ones a replay shows.
    final listed = {
      for (final prompt in prompts.whereType<Map>().take(256))
        ?validateHermesOpaqueIdentifier(prompt['prompt_id']),
    };
    final saved = await HermesPendingDecisionStore.forSession(
      origin: _origin,
      connectionId: config.connectionId,
      storedSessionId: binding.storedId,
    );
    for (final decision in saved) {
      final serverRequest = decision.requestId.startsWith(
        kHermesServerRequestIdPrefix,
      );
      final reconciled = serverRequest
          ? openIds != null
          : switch (decision.kind) {
              HermesPendingDesktopDecisionKind.approval ||
              HermesPendingDesktopDecisionKind.clarification => true,
              _ => false,
            };
      final stillListed = serverRequest
          ? openIds?.contains(decision.requestId) ?? true
          : listed.contains(decision.requestId);
      if (!reconciled ||
          stillListed ||
          (settledSince != null &&
              _rpc.canonicalOpenedSince(decision.requestId, settledSince))) {
        continue;
      }
      await HermesPendingDecisionStore.resolve(
        origin: _origin,
        connectionId: config.connectionId,
        runtimeId: decision.runtimeId,
        requestId: decision.requestId,
      );
    }
  }

  /// Tracks the fences events carry: every turn event names its execution
  /// generation, and `session.info` / `session.updated` the revision too.
  void _observeCanonicalEvent(HermesDesktopEvent event) {
    final sessionId = event.sessionId;
    if (sessionId == null || sessionId.isEmpty) return;
    final fences =
        event.type == 'session.info' || event.type == 'session.updated';
    final payload = event.payload;
    _adoptCanonicalFences(
      sessionId,
      revision: fences ? payload['revision'] : null,
      generation:
          event.executionGeneration ??
          (fences ? payload['execution_generation'] : null),
    );
    // An undo by another client: nothing here took its rows away.
    if (event.type == 'session.updated' && payload['rewound_count'] is int) {
      final session = _canonicalSessions[sessionId];
      if (session?.undoing ?? false) {
        session!.undone = true;
      } else if (_storedIdForRuntime(sessionId) case final storedId?) {
        refreshShortenedTranscript(storedId);
      }
    }
  }

  /// [binding]'s fences, read from a fresh snapshot when not known yet (a
  /// branch made by another call) or when [refresh] asks.
  Future<_HermesCanonicalSession> _canonicalFences(
    HermesSessionBinding binding, {
    bool refresh = false,
  }) async {
    var session = _canonicalSessions[binding.runtimeId];
    if (refresh || session?.revision == null || session?.generation == null) {
      await _resumeSnapshot(binding.storedId, refresh: true);
      session = _canonicalSessions[binding.runtimeId];
    }
    if (session == null ||
        session.revision == null ||
        session.generation == null) {
      throw StateError('Hermes did not report the state of this chat.');
    }
    return session;
  }

  /// Forgets the edits of [sessionId] whose answer was lost, but [keep].
  /// Only a session's very next edit may retry one: after any other edit or
  /// a prompt, repeating it is new work, and resending the kept request
  /// would only replay its old receipt.
  void _retireCanonicalMutations(String sessionId, {String? keep}) =>
      _canonicalMutations.removeWhere(
        (key, params) => key != keep && params['session_id'] == sessionId,
      );

  /// One fenced session edit (`session.mutate`). A refusal for stale fences
  /// changed nothing and names the current ones, so it is sent once more
  /// at those. A request whose answer was lost is kept, so a retry of the
  /// same edit is the same request and Hermes applies it once.
  ///
  /// [pinned] fences an edit chosen from what the session held then (an
  /// undo's rewind): it is sent at those fences only, never moved on to
  /// newer ones, which could reach turns added since.
  Future<Map<String, dynamic>> _canonicalMutate(
    HermesSessionBinding binding,
    String operation,
    Map<String, Object?> payload, {
    bool fenceGeneration = true,
    bool retried = false,
    ({int revision, int generation})? pinned,
  }) async {
    final sessionId = binding.runtimeId;
    final key = jsonEncode([sessionId, operation, payload]);
    _retireCanonicalMutations(sessionId, keep: key);
    var params = _canonicalMutations.remove(key);
    if (params == null && pinned != null) {
      params = {
        'session_id': sessionId,
        'request_id': const Uuid().v4(),
        'expected_revision': pinned.revision,
        if (fenceGeneration) 'expected_generation': pinned.generation,
        'operation': operation,
        'payload': payload,
      };
    }
    if (params == null) {
      final fences = await _canonicalFences(binding);
      params = {
        'session_id': sessionId,
        'request_id': const Uuid().v4(),
        'expected_revision': fences.revision,
        if (fenceGeneration) 'expected_generation': fences.generation,
        'operation': operation,
        'payload': payload,
      };
    }
    final session = _canonicalSession(sessionId)
      ..undoing = operation == 'rewind'
      ..undone = false;
    try {
      final result = _object(
        await _rpc.request<Object?>(
          'session.mutate',
          params: {...params, ..._sessionScope(binding.storedId)},
        ).whenComplete(() => session.undoing = false),
      );
      _adoptCanonicalFences(
        sessionId,
        revision: result['revision'],
        generation: result['execution_generation'],
      );
      return result;
    } on HermesDesktopRpcException catch (error) {
      // Ours took nothing away, or may not have: the one told was another's.
      if (session.undone) refreshShortenedTranscript(binding.storedId);
      if (error.deliveryAmbiguous) {
        if (_canonicalMutations.length >= 32) {
          _canonicalMutations.remove(_canonicalMutations.keys.first);
        }
        _canonicalMutations[key] = params;
        rethrow;
      }
      final data = error.data;
      if (data is Map) {
        _adoptCanonicalFences(
          sessionId,
          revision: data['revision'],
          generation: data['execution_generation'],
        );
      }
      if (pinned != null &&
          _kHermesCanonicalFenceRefusals.contains(error.reason)) {
        throw HermesChatChanged();
      }
      if (retried || !_kHermesCanonicalFenceRefusals.contains(error.reason)) {
        rethrow;
      }
      if (data is! Map || data['revision'] is! int) {
        await _canonicalFences(binding, refresh: true);
      }
      return _canonicalMutate(
        binding,
        operation,
        payload,
        fenceGeneration: fenceGeneration,
        retried: true,
      );
    }
  }

  /// A session edit over REST ([method] `DELETE` or `PATCH` with [body]).
  /// Hermes 0.22.3+ fences session edits: the edit must name the revision
  /// and generation its `mutation-snapshot` reports, under a request id a
  /// retry can repeat, or it is refused with 409 `client_upgrade_required`.
  /// An older dashboard has no snapshot route (404) and takes the plain
  /// edit. A session that no longer exists has nothing to edit.
  ///
  /// A chat made before the gateway kept sessions itself has no owner
  /// there, and a session authority lets only its owner's socket take it
  /// over: REST answers 403, and the same edit is sent as `session.mutate`.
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
    Future<void> send() => _requestJson(
      method,
      path,
      query: body == null ? {...scope, ...fences} : scope,
      body: body == null ? null : {...body, ...scope, ...fences},
      cancelToken: cancelToken,
    );
    try {
      await send();
    } catch (error) {
      if (snapshot == null || _hermesDesktopHttpStatus(error) != 403) rethrow;
      await _ensureConnected();
      if (!_canonical) rethrow;
      if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
      (Object, StackTrace)? answerLost;
      try {
        await _rpc.request<Object?>(
          'session.mutate',
          params: {
            'session_id': storedId,
            'operation': body == null ? 'delete' : 'sidebar',
            'payload': body ?? const <String, Object?>{},
            ...fences,
            ...scope,
          },
        );
      } on HermesDesktopRpcException catch (error, stackTrace) {
        if (body != null || !error.deliveryAmbiguous) rethrow;
        answerLost = (error, stackTrace);
      }
      if (body != null) return;
      // Hermes removes a deleted chat's files only when asked over REST. The
      // same request is answered from its receipt there and does that. It also
      // tells whether a delete whose answer was lost was done.
      try {
        await send();
      } catch (error) {
        DebugLogger.warning(
          'session-files-after-delete-failed',
          scope: 'hermes/desktop/sessions',
          data: {'errorType': error.runtimeType.toString()},
        );
        if (answerLost case (final lost, final stackTrace)) {
          Error.throwWithStackTrace(lost, stackTrace);
        }
      }
    }
  }

  /// Leaves [binding]'s event stream on this socket (`session.detach`).
  Future<void> _canonicalDetach(HermesSessionBinding binding) async {
    final session = _canonicalSessions[binding.runtimeId];
    final subscription = session?.subscriptionId;
    if (session == null ||
        subscription == null ||
        session.subscriptionSocket != _rpc.socketGeneration ||
        !_rpc.isReady) {
      return;
    }
    await _rpc.request<Object?>(
      'session.detach',
      params: {
        'session_id': binding.runtimeId,
        'subscription_id': subscription,
        ..._sessionScope(binding.storedId),
      },
    );
    session.subscriptionId = null;
  }

  /// Stops [binding]'s turn. The admission a prompt was given is retired
  /// whether it is still queued or already running; otherwise the turn is
  /// interrupted at its execution generation, read again once when Hermes
  /// says it moved on.
  Future<void> _canonicalInterrupt(
    HermesSessionBinding binding, {
    String? admissionId,
  }) async {
    final scope = _sessionScope(binding.storedId);
    if (admissionId != null) {
      await _rpc.request<Object?>(
        'prompt.cancel',
        params: {
          'session_id': binding.runtimeId,
          'admission_id': admissionId,
          ...scope,
        },
      );
      return;
    }
    for (var attempt = 0; ; attempt++) {
      final fences = await _canonicalFences(binding, refresh: attempt > 0);
      try {
        await _rpc.request<Object?>(
          'session.interrupt',
          params: {
            'session_id': binding.runtimeId,
            'execution_generation': fences.generation,
            ...scope,
          },
        );
        return;
      } on HermesDesktopRpcException catch (error) {
        if (attempt > 0 || error.reason != 'stale_generation') rethrow;
      }
    }
  }

  /// The status of this client's admission [admissionId] (`queued`,
  /// `started`, `unknown` or `terminal`), from `prompt.receipt`; null when
  /// Hermes could not say.
  Future<String?> _canonicalAdmissionStatus(
    HermesSessionBinding binding,
    String admissionId,
  ) async {
    try {
      final receipt = await _rpc.request<Object?>(
        'prompt.receipt',
        params: {
          'session_id': binding.runtimeId,
          'admission_id': admissionId,
          ..._sessionScope(binding.storedId),
        },
      );
      return receipt is Map ? receipt['status']?.toString() : null;
    } on HermesDesktopRpcException catch (error) {
      // It was not reached: the caller reconciles again, as for a drop
      // anywhere else, rather than read it as no answer.
      if (hermesOutOfReach(error)) rethrow;
      return null;
    }
  }

  /// Answers the canonical approval or question [promptId] (a `choice` for
  /// an approval, an `answer` for a question). False when Hermes no longer
  /// lists it, or says it was `already_resolved`: it was settled elsewhere
  /// or timed out, and its saved card goes then too. Not by the same answer from
  /// here, whose reply was lost ([_answerRequest]).
  Future<bool> _answerCanonicalPrompt(
    String runtimeId,
    String promptId, {
    required String value,
    bool Function()? stillValid,
  }) async {
    var prompt = _rpc.canonicalPrompt(promptId);
    if (prompt == null) {
      // After a restart or a new socket only a fresh snapshot lists it.
      await _resumeSnapshot(
        _storedIdForRuntime(runtimeId) ?? runtimeId,
        refresh: true,
      );
      prompt = _rpc.canonicalPrompt(promptId);
      if (prompt == null) return _wasAnswered(promptId, value);
    }
    _sendOnlyIf(stillValid);
    final reply = await _answerRequest(
      promptId,
      value,
      '${prompt.kind}.respond',
      params: {
        'session_id': prompt.sessionId,
        'execution_generation': prompt.generation,
        'prompt_id': promptId,
        prompt.kind == 'approval' ? 'choice' : 'answer': value,
        ..._runtimeScope(prompt.sessionId),
      },
    );
    if (reply is! Map || reply['status'] != 'already_resolved') return true;
    await HermesPendingDecisionStore.resolve(
      origin: _origin,
      connectionId: config.connectionId,
      runtimeId: runtimeId,
      requestId: promptId,
    );
    return _wasAnswered(promptId, value);
  }

  /// Sends [answer] to request [id] by [method], and notes it where nobody says what
  /// became of it.
  Future<Object?> _answerRequest(
    String id,
    String? answer,
    String method, {
    required Map<String, Object?> params,
  }) async {
    try {
      return await _rpc.request<Object?>(method, params: params);
    } on HermesDesktopRpcException catch (error) {
      if (error.deliveryAmbiguous && answer != null) {
        if (_unheardAnswers.length >= 32) {
          _unheardAnswers.remove(_unheardAnswers.keys.first);
        }
        _unheardAnswers[id] = answer;
      }
      rethrow;
    }
  }

  bool _wasAnswered(String id, String? answer) =>
      answer != null && _unheardAnswers.remove(id) == answer;

  /// A form (a `clarify` server request) is answered at once: by
  /// `request.answer` on the legacy wire, or by its response frame from a
  /// socket attached to the session on a session authority. A session
  /// authority's lone question (a `clarify.request` prompt) takes its one
  /// answer by `clarify.respond`; a skipped one is empty, as Hermes reads
  /// it.
  Future<void> _answerClarify(
    String runtimeId,
    String requestId, {
    required Map<String, String?> answers,
    bool Function()? stillValid,
  }) async {
    if (!_canonical) {
      final taken = await _answerServerRequest(
        runtimeId,
        requestId,
        hermesClarifySubmission(answers),
        stillValid: stillValid,
      );
      if (!taken) throw const HermesDecisionAlreadySettled();
      return;
    }
    if (_rpc.canonicalPrompt(requestId) != null ||
        !requestId.startsWith(kHermesServerRequestIdPrefix)) {
      final sent = await _answerCanonicalPrompt(
        runtimeId,
        requestId,
        value: answers.values.firstOrNull ?? '',
        stillValid: stillValid,
      );
      // Answered elsewhere, or expired.
      if (!sent) throw const HermesDecisionAlreadySettled();
      return;
    }
    await _resume(_storedIdForRuntime(runtimeId) ?? runtimeId);
    _sendOnlyIf(stillValid);
    // A socket lost since the resume sent nothing: the form stays open.
    if (!_rpc.answerServerRequest(
      requestId,
      hermesClarifySubmission(answers),
    )) {
      throw StateError('Hermes gateway disconnected.');
    }
  }

  /// Has the session of [binding] stream its thinking where the user's Hermes
  /// shows it (`display.show_reasoning`), by what this connection knows of that;
  /// until it does, as Hermes itself, which shows it. A session authority leaves
  /// it out for any client but its own apps until it is told to, for the session
  /// alone: nothing is written to the user's settings. Any other gateway goes by
  /// the setting itself, and there the same request would write it.
  ///
  /// The message goes out right behind it: Hermes takes the two in their order.
  void _tellThinkingSetting(HermesSessionBinding binding) {
    final bot = _sessionProfiles[binding.storedId];
    // It couldn't be read as the connection opened, or never was.
    if (!_thinking.asked.contains(bot ?? config.desktopProfile)) {
      unawaited(_readWhetherThinkingShows(bot));
    }
    if (!_canonical) return;
    final shown = showsThinkingIn(binding.storedId);
    // A gateway that started again knows nothing of it.
    final epoch = _canonicalSessions[binding.runtimeId]?.epoch;
    final key = '$epoch ${binding.runtimeId}';
    // Told once: what `/reasoning` says in the session later stays. That once is
    // due for "off", too: the gateway keeps for the session what this app told it
    // before it was last closed.
    if (_thinking.told[key] == shown) return;
    _thinking.told[key] = shown;
    unawaited(
      _rpc
          .request<Object?>(
            'config.set',
            params: {
              'key': 'show_reasoning',
              'value': shown ? 'on' : 'off',
              'session_id': binding.runtimeId,
              ..._sessionScope(binding.storedId),
            },
            timeout: const Duration(seconds: 5),
          )
          .then<void>(
            (_) {},
            onError: (Object error) {
              // Said again beside the next message.
              if (_thinking.told[key] == shown) _thinking.told.remove(key);
              DebugLogger.warning(
                'thinking-setting-failed',
                scope: 'hermes/desktop/ws',
                data: {'errorType': error.runtimeType.toString()},
              );
            },
          ),
    );
  }

  /// The connection is open: tells and reads what goes with each new one.
  void _connected() {
    _announceQueuesOnConnect();
    _readUnheardEnds();
    _thinking.asked.clear();
    for (final bot in {null, ..._sessionProfiles.values}) {
      unawaited(_readWhetherThinkingShows(bot));
    }
  }

  /// Reads the setting for what shows here ([_HermesThinkingRequests.shown]): as a
  /// connection opens, and once it was changed from here. For the connection's own
  /// profile, or for that of a [bot] as its chat opens. Hermes tells of no other
  /// change, and nothing waits for the answer. Where none came, it is asked again
  /// beside the next message.
  Future<void> _readWhetherThinkingShows([String? bot]) async {
    final profile = bot ?? config.desktopProfile;
    _thinking.asked.add(profile);
    try {
      final display = _object(
        await _rpc.request<Object?>(
          'config.get',
          params: {'key': 'reasoning', 'profile': ?bot},
          timeout: const Duration(seconds: 5),
        ),
      )['display'];
      if (display == 'show' || display == 'hide') {
        _thinking.learn(profile, shown: display == 'show');
      }
    } catch (_) {
      // What was known before counts on.
      _thinking.asked.remove(profile);
    }
  }
}

/// Whether the user's Hermes shows its thinking.
extension HermesThinkingShown on HermesDesktopApiService {
  /// In session [storedId], by the setting of the profile it belongs to: a Bot
  /// Mode chat has its bot's. Until Hermes told it, as Hermes itself, which shows it.
  bool showsThinkingIn(String storedId) =>
      _thinking.shown[_sessionProfiles[storedId] ?? config.desktopProfile] ??
      true;

  /// Each time that is another than before.
  Stream<void> get thinkingChanges => _thinking.changes.stream;
}

/// What this app asked of its sessions' thinking.
final class _HermesThinkingRequests {
  /// Whether each profile of the user's Hermes shows it, as it said last.
  final Map<String, bool> shown = {};

  /// The profiles whose setting this connection was asked for, and didn't fail to
  /// tell.
  final Set<String> asked = {};
  final changes = StreamController<void>.broadcast();

  void learn(String profile, {required bool shown}) {
    // Not known, it shows.
    final changed = (this.shown[profile] ?? true) != shown;
    this.shown[profile] = shown;
    if (changed && !changes.isClosed) changes.add(null);
  }

  /// Whether each session was told to stream it, by gateway process and runtime
  /// session.
  final Map<String, bool> told = {};
}
