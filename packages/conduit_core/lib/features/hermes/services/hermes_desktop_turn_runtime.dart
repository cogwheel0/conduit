part of 'hermes_desktop_api_service.dart';

/// The longest spoken context Hermes keeps with a voice-live turn.
const int _kMaxHermesVoiceContext = 6000;

/// `prompt.submit`'s parameters for [text] in session [runtimeId]. A turn a
/// voice-live call handed over carries [voiceContext], the recent spoken
/// conversation, which only the model reads; the session stores `text`.
/// Context past the bound keeps its newest part.
///
/// [truncateBeforeRowId] cuts the transcript before that user row and
/// everything after it (an edit or a regenerate on the legacy wire). Hermes
/// drops history only for a submit that confirms it, a cut to an empty
/// transcript only with its own consent, and, from v0.23, a cut of more
/// than one turn only with [confirmDeepTruncate]; earlier versions refuse
/// that key.
@visibleForTesting
Map<String, Object?> hermesPromptSubmitParams({
  required String runtimeId,
  required String text,
  String? voiceContext,
  int? truncateBeforeRowId,
  bool confirmDeepTruncate = true,
}) => {
  'session_id': runtimeId,
  'text': text,
  if (voiceContext != null) ...{
    'surface': 'voice-live',
    'voice_context': voiceContext.length > _kMaxHermesVoiceContext
        ? voiceContext.substring(voiceContext.length - _kMaxHermesVoiceContext)
        : voiceContext,
  },
  if (truncateBeforeRowId != null) ...{
    'truncate_before_row_id': truncateBeforeRowId,
    'confirm_truncate': true,
    'confirm_empty_truncate': true,
    if (confirmDeepTruncate) 'confirm_deep_truncate': true,
  },
};

/// A turn whose admission a restart cut off (receipt `unknown`): Hermes does
/// not resume it.
const String _kHermesUnknownAdmissionMessage =
    'Hermes restarted while this message ran and does not know how far it '
    'got. Check the chat for its reply.';

/// Whether Hermes refused a submit only for `confirm_deep_truncate`, which
/// gateways before v0.23 do not know.
bool _hermesRefusedDeepTruncateConfirmation(Object error) =>
    error is HermesDesktopRpcException &&
    error.code == 4000 &&
    error.message.contains('confirm_deep_truncate');

extension _HermesDesktopTurnRuntime on HermesDesktopApiService {
  Future<HermesResponseStream> _runtimeStreamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async {
    final storedId =
        sessionId ??
        await createDesktopSession(options: options, cancelToken: cancelToken);
    var binding = await _resume(storedId);
    final freshSession = _freshSessionIds.contains(storedId);
    final sessionState =
        _sessionTurnStates[binding.storedId] ??
        _sessionTurnStates[binding.runtimeId];
    if (!freshSession &&
        (sessionState == null ||
            sessionState == HermesDesktopTurnState.unsupportedGateway)) {
      throw StateError(
        'This Hermes Desktop Gateway is too old for safe chat recovery. '
        'Upgrade Hermes and try again.',
      );
    }
    if (!_sessionProfiles.containsKey(binding.storedId)) {
      await _applySessionOptions(binding, options, cancelToken: cancelToken);
    }
    final attached = await _attachInput(binding.runtimeId, input);
    var text = attached.text;
    final stagedPaths = attached.paths;
    if (cancelToken?.isCancelled == true) {
      await _detachStaged(binding.runtimeId, stagedPaths);
      throw cancelToken!.cancelError!;
    }
    // A session authority admits a prompt once per submission id: a submit
    // sent again after a lost answer is the same prompt, not a second one.
    final canonical = _canonical;
    final submissionId = canonical ? const Uuid().v4() : null;
    // The admission Hermes gave the prompt (canonical wire): its own events
    // carry it, so another prompt's turn on the session is told apart.
    String? admissionId;
    final controller = StreamController<HermesRunEvent>();
    var terminal = false;
    final seenEventIds = <String>{};
    final seenEventOrder = Queue<String>();
    var activeRuntimeId = binding.runtimeId;
    var promptAcknowledged = false;
    HermesResponseStream response() => HermesResponseStream(
      events: controller.stream,
      sessionId: storedId,
      promptAccepted: () => promptAcknowledged,
    );
    // Set once the gateway shows this turn running. Until then an idle
    // `session.info` is left over from before the prompt (session setup, a
    // late MCP refresh) and must not end the turn before it starts.
    var turnStarted = false;
    // Set when Hermes admitted the prompt into the session owner's queue
    // instead of running it here: only the owner's message.start and
    // message.complete are relayed, so message.complete ends the turn.
    var forwarded = false;
    final segments = HermesDeltaSegments();
    var disconnectReconciliationRunning = false;
    // Gap replay. The gateway numbers each session's events (`seq`): on the
    // legacy wire within its process (`gateway.ready`'s `replay_epoch`), on
    // a session authority's within the event's own `replay_epoch`. A number
    // counts once the event is shown, not when it waits for the prompt's
    // acknowledgement, and only within its domain (the runtime session and
    // that epoch): a new domain starts afresh. A legacy socket that drops
    // mid-turn asks the new one for what came after [lastSeq] instead of
    // reading the whole history again, when the gateway is the same
    // process; a session authority reconciles through its admission.
    var replayEpoch = _replayEpochOf(_rpc.readyPayload);
    (String, String?)? seqDomain;
    int? lastSeq;
    final seenSeqs = <int>{};
    final seenSeqOrder = Queue<int>();
    // Whether [event] is shown for the first time in its domain; notes it.
    bool firstSeen(HermesDesktopEvent event) {
      final seq = event.seq;
      if (seq == null || event.sessionId != activeRuntimeId) return true;
      final domain = (activeRuntimeId, event.replayEpoch ?? replayEpoch);
      if (domain != seqDomain) {
        seqDomain = domain;
        seenSeqs.clear();
        seenSeqOrder.clear();
        lastSeq = null;
      }
      if (!seenSeqs.add(seq)) return false;
      seenSeqOrder.addLast(seq);
      if (seenSeqOrder.length > 4096) {
        seenSeqs.remove(seenSeqOrder.removeFirst());
      }
      if (lastSeq == null || seq > lastSeq!) lastSeq = seq;
      return true;
    }
    // Live events that come while the missed ones are being asked for: they
    // follow the replayed ones, never come before them.
    Queue<HermesDesktopEvent>? heldForReplay;
    // The held events passed their bound and the oldest were dropped.
    var heldOverflowed = false;
    // A socket drop left events this turn never got back (no replay, a
    // refused or truncated one, or a dropped held event): however the turn
    // ends, its transcript is read again. A later replay cannot clear it,
    // since live events moved [lastSeq] past the gap.
    var unrecoveredGap = false;
    // The socket dropped again while a reconciliation ran: another follows.
    var droppedAgain = false;
    final eventsBeforePromptAcknowledgement = Queue<HermesDesktopEvent>();
    late final StreamSubscription<HermesDesktopEvent> subscription;
    late final StreamSubscription<void> disconnectSubscription;

    bool hasAuthoritativeState() {
      final state =
          _sessionTurnStates[binding.storedId] ??
          _sessionTurnStates[binding.runtimeId];
      return state != null &&
          state != HermesDesktopTurnState.unsupportedGateway;
    }

    void finish({
      String? error,
      HermesErrorSurface? surface,
      bool authoritativeIdle = false,
    }) {
      if (terminal) return;
      terminal = true;
      _eventBuffer.deactivate(activeRuntimeId);
      if (unrecoveredGap) _emitTranscriptChange(storedId);
      if (authoritativeIdle && promptAcknowledged && hasAuthoritativeState()) {
        _applyAuthoritativeRunning(
          false,
          storedId: binding.storedId,
          runtimeId: binding.runtimeId,
        );
      }
      if (error != null) {
        controller.add(HermesRunError(error, surface: surface));
      }
      controller.add(const HermesRunDone());
      unawaited(subscription.cancel());
      unawaited(disconnectSubscription.cancel());
      unawaited(controller.close());
    }

    void handleEvent(HermesDesktopEvent event, {bool replayed = false}) {
      if (event.sessionId != null && event.sessionId != binding.runtimeId) {
        return;
      }
      final held = heldForReplay;
      if (held != null && !replayed) {
        held.addLast(event);
        if (held.length > 4096) {
          held.removeFirst();
          heldOverflowed = true;
        }
        return;
      }
      if (!promptAcknowledged) {
        eventsBeforePromptAcknowledgement.addLast(event);
        if (eventsBeforePromptAcknowledgement.length > 4096) {
          eventsBeforePromptAcknowledgement.removeFirst();
        }
        return;
      }
      if (!firstSeen(event)) return;
      // Another prompt's turn on this session (one queued ahead, another
      // device's): its reply is not this one, and it neither starts nor
      // ends this turn. Its approvals and questions still need an answer.
      final foreign =
          admissionId != null &&
          event.admissionId != null &&
          event.admissionId != admissionId;
      if (foreign &&
          !event.type.endsWith('.request') &&
          !event.type.endsWith('.expire')) {
        return;
      }
      final payload = event.payload;
      final eventId = _eventIdentity(event);
      if (eventId != null) {
        if (!seenEventIds.add(eventId)) return;
        seenEventOrder.addLast(eventId);
        if (seenEventOrder.length > 4096) {
          seenEventIds.remove(seenEventOrder.removeFirst());
        }
      }
      String value(String key) => payload[key]?.toString() ?? '';
      String firstValue(Iterable<String> keys) => keys
          .map(value)
          .firstWhere((candidate) => candidate.isNotEmpty, orElse: () => '');
      // Only the reply's own events show that the submitted turn is running.
      // A late tool, subagent or request event can belong to earlier work, and
      // must not let an idle session.info end this turn.
      if (event.type.startsWith('message.') ||
          (event.type == 'session.info' && payload['running'] == true)) {
        turnStarted = true;
      }
      if (event.type == 'message.delta') {
        final text = value('delta').isNotEmpty ? value('delta') : value('text');
        final fresh = segments.unseen(
          turnId: payload['turn_id'],
          segment: payload['segment'],
          offset: payload['offset'],
          text: text,
        );
        if (fresh == null) return;
        if (fresh.length != text.length) {
          controller.add(HermesTokenDelta(fresh));
          return;
        }
      }
      if (_projectHermesTurnEvent(
        event,
        add: controller.add,
        value: value,
        firstValue: firstValue,
      )) {
        return;
      }
      switch (event.type) {
        case 'message.complete':
          final content = value('content').isNotEmpty
              ? value('content')
              : value('text');
          if (payload['usage'] case final Map usage) {
            _rememberTurnUsage(binding.storedId, usage);
          }
          if (payload['persisted_turn'] case final Map receipt) {
            final rowId = receipt['user_row_id'];
            // A session authority names the submission whose turn this is.
            final owner = receipt['submission_id'];
            if (rowId is int &&
                rowId > 0 &&
                (!canonical || owner == null || owner == submissionId)) {
              controller.add(HermesPromptStored(rowId));
            }
          }
          final failed =
              value('status').toLowerCase() == 'error' ||
              value('error').isNotEmpty;
          final surface = failed
              ? HermesErrorSurface.fromCompletion(
                  payload,
                  sensitiveValues: config.sensitiveValues,
                )
              : null;
          // A classified failure's text is its error copy, not an answer,
          // unless Hermes marks it as the partial reply so far.
          final errorCopy = surface != null && !surface.partial;
          if (content.isNotEmpty && !errorCopy) {
            controller.add(HermesFinalOutput(content));
          }
          // A queued prompt Hermes settled before it ran (cancelled from
          // another app, or sent into the running turn as a steer) gets
          // only this completion: no idle follows while the turn ahead of
          // it runs, so it ends here, leaving the session as it is. A run
          // that was stopped part way reports `cancelled` too, with status
          // `interrupted`: it did run, and its idle settles the turn.
          final outcome = value('outcome').toLowerCase();
          final interrupted = value('status').toLowerCase() == 'interrupted';
          if (admissionId != null &&
              event.admissionId == admissionId &&
              ((outcome == 'cancelled' && !interrupted) ||
                  outcome == 'steered')) {
            finish(
              error: outcome == 'cancelled'
                  ? 'Hermes cancelled this message before running it.'
                  : null,
            );
          } else if (failed) {
            finish(
              error: value('error').isNotEmpty
                  ? value('error')
                  : errorCopy && content.isNotEmpty
                  ? content
                  : 'Hermes failed to complete the response.',
              surface: surface,
            );
          } else if (forwarded) {
            // The owner wrote the reply to the stored transcript; read it.
            finish(authoritativeIdle: true);
            _emitTranscriptChange(storedId);
          }
        case 'approval.request':
          final requestId = validateHermesOpaqueIdentifier(
            payload['request_id'] ?? payload['id'],
          );
          if (requestId != null) {
            final prompt = value('command').isNotEmpty
                ? value('command')
                : value('description');
            _persistPendingQuietly(
              _rememberPendingDecision(
                binding,
                requestId: requestId,
                kind: HermesPendingDesktopDecisionKind.approval,
                prompt: prompt,
                choices: _desktopDecisionChoices(payload['choices']),
              ),
            );
            controller.add(
              HermesApprovalRequested(
                approvalId: requestId,
                summary: prompt,
                choices: _desktopDecisionChoices(payload['choices']),
                raw: payload,
              ),
            );
          }
        case 'clarify.request':
        case 'sudo.request':
        case 'secret.request':
        case 'mcp.setup.request':
          final requestId = validateHermesOpaqueIdentifier(
            payload['request_id'] ?? payload['id'],
          );
          if (requestId != null) {
            final kind = switch (event.type) {
              'sudo.request' => HermesDecisionKind.sudo,
              'secret.request' => HermesDecisionKind.secret,
              'mcp.setup.request' => HermesDecisionKind.mcpSetup,
              _ => HermesDecisionKind.clarification,
            };
            final prompt = switch (event.type) {
              'clarify.request' => value('question'),
              'secret.request' =>
                value('prompt').isEmpty ? value('env_var') : value('prompt'),
              'mcp.setup.request' =>
                value('reason').isEmpty ? value('server') : value('reason'),
              _ => value('prompt'),
            };
            _persistPendingQuietly(
              _rememberPendingDecision(
                binding,
                requestId: requestId,
                kind: switch (kind) {
                  HermesDecisionKind.clarification =>
                    HermesPendingDesktopDecisionKind.clarification,
                  HermesDecisionKind.sudo =>
                    HermesPendingDesktopDecisionKind.sudo,
                  HermesDecisionKind.secret =>
                    HermesPendingDesktopDecisionKind.secret,
                  HermesDecisionKind.mcpSetup =>
                    HermesPendingDesktopDecisionKind.mcpSetup,
                },
                prompt: prompt,
                mcpServer: kind == HermesDecisionKind.mcpSetup
                    ? value('server')
                    : null,
                mcpAction: kind == HermesDecisionKind.mcpSetup
                    ? value('action')
                    : null,
                choices: kind == HermesDecisionKind.clarification
                    ? _desktopDecisionChoices(payload['choices'])
                    : const <String>[],
                multiSelect:
                    kind == HermesDecisionKind.clarification &&
                    payload['multi_select'] == true,
                questions: kind == HermesDecisionKind.clarification
                    ? hermesClarifyQuestionsFromPayload(
                        payload,
                        redact: _redactClarifyText,
                      )
                    : const [],
              ),
            );
            controller.add(
              HermesDecisionRequested(
                kind: kind,
                requestId: requestId,
                prompt: prompt,
                raw: payload,
              ),
            );
          }
        case 'approval.responded':
        case 'approval.expire':
        case 'clarify.expire':
        case 'sudo.expire':
        case 'secret.expire':
        case 'mcp.setup.expire':
          final requestId = validateHermesOpaqueIdentifier(
            payload['request_id'] ?? payload['id'],
          );
          if (requestId != null) {
            _persistPendingQuietly(
              HermesPendingDecisionStore.resolve(
                origin: _origin,
                connectionId: config.connectionId,
                runtimeId: binding.runtimeId,
                requestId: requestId,
              ),
            );
            // Answered on another surface, timed out or withdrawn: the
            // card closes now instead of on the next reload.
            if (event.type != 'approval.responded') {
              controller.add(
                HermesPromptSettled(
                  promptId: requestId,
                  kind: event.type.substring(0, event.type.indexOf('.')),
                ),
              );
            }
          }
        case 'session.info':
          // A partial info without `running` says nothing about the turn.
          if (payload['running'] == false &&
              promptAcknowledged &&
              turnStarted) {
            finish(authoritativeIdle: true);
          }
        case 'error':
          if (promptAcknowledged) {
            finish(
              error: value('message').isEmpty
                  ? 'Hermes failed.'
                  : value('message'),
              surface: HermesErrorSurface.fromCompletion(
                payload,
                sensitiveValues: config.sensitiveValues,
              ),
            );
          }
      }
    }

    _eventBuffer.activate(activeRuntimeId);
    subscription = _rpc.events.listen(handleEvent);
    void reconcileAfterDisconnect() {
      disconnectReconciliationRunning = true;
      final replayFrom = lastSeq;
      final epochBefore = replayEpoch;
      final replayable =
          !canonical &&
          replayFrom != null &&
          epochBefore != null &&
          seqDomain == (activeRuntimeId, epochBefore);
      // Open until what the socket missed comes back; a gap left by an
      // earlier drop stays open whatever this pass recovers.
      final gapBefore = unrecoveredGap;
      unrecoveredGap = true;
      heldOverflowed = false;
      if (replayable) heldForReplay = Queue<HermesDesktopEvent>();
      void releaseHeld() {
        final held = heldForReplay;
        heldForReplay = null;
        if (held == null) return;
        final ordered = held.toList()
          ..sort((a, b) => (a.seq ?? 0).compareTo(b.seq ?? 0));
        for (final event in ordered) {
          if (!terminal) handleEvent(event);
        }
      }

      unawaited(() async {
        try {
          final reconciled = await _resumeSnapshot(storedId, refresh: true);
          if (terminal) return;
          final epochNow = _replayEpochOf(_rpc.readyPayload);
          if (replayable &&
              epochNow == epochBefore &&
              reconciled.binding.runtimeId == activeRuntimeId) {
            final missed = await _replayMissedEvents(
              runtimeId: activeRuntimeId,
              storedId: reconciled.binding.storedId,
              after: replayFrom,
              epoch: epochBefore,
            );
            if (missed != null) {
              if (!heldOverflowed) unrecoveredGap = gapBefore;
              for (final event in missed) {
                if (terminal) break;
                handleEvent(event, replayed: true);
              }
            }
          }
          replayEpoch = epochNow;
          if (heldOverflowed) unrecoveredGap = true;
          releaseHeld();
          if (terminal) return;
          binding = reconciled.binding;
          if (reconciled.binding.runtimeId != activeRuntimeId) {
            _eventBuffer.deactivate(activeRuntimeId);
            activeRuntimeId = reconciled.binding.runtimeId;
            for (final event in _eventBuffer.activate(activeRuntimeId)) {
              if (!terminal) handleEvent(event);
            }
            _emitTranscriptChange(storedId);
          }
          final sessionRunning = reconciled.running == true;
          // The session's running flag may be another prompt's (one queued
          // behind this one, another device's), and an idle session may not
          // have started this one yet: a turn that knows its own admission
          // asks after it, and ends once that one is over.
          var ended = !sessionRunning;
          final own = admissionId;
          if (canonical && own != null) {
            // Asked again while Hermes cannot answer: a completion missed
            // while the socket was down would otherwise leave this turn
            // open, since an idle of the session ahead cannot end it.
            var status = await _canonicalAdmissionStatus(
              reconciled.binding,
              own,
            );
            for (final delay in receiptRetryDelays) {
              if (status != null || terminal) break;
              await Future<void>.delayed(delay);
              if (terminal) return;
              status = await _canonicalAdmissionStatus(
                reconciled.binding,
                own,
              );
            }
            if (terminal) return;
            // A drop while it was asked: the next pass asks again.
            if (status == null && droppedAgain) return;
            if (status == null) {
              finish(
                error:
                    'Hermes could not say whether this message ran. '
                    'Check the chat for its reply.',
              );
              if (!unrecoveredGap) _emitTranscriptChange(storedId);
              return;
            }
            // `unknown`: a restart cut the run off, and Hermes does not know
            // how far it got.
            if (status == 'unknown') {
              finish(error: _kHermesUnknownAdmissionMessage);
              if (!unrecoveredGap) _emitTranscriptChange(storedId);
              return;
            }
            ended = status == 'terminal';
          }
          if (!ended) return;
          finish(authoritativeIdle: !sessionRunning);
          if (!unrecoveredGap) _emitTranscriptChange(storedId);
        } catch (error) {
          releaseHeld();
          // The socket dropped under this pass (its resume or replay cut
          // off): another pass follows, as for a drop anywhere else in it.
          // Only a refusal or a gateway out of reach ends the turn.
          if (error is HermesDesktopRpcException && error.disconnected) {
            droppedAgain = true;
          } else if (!terminal) {
            finish(error: error.toString());
          }
        } finally {
          disconnectReconciliationRunning = false;
          // A drop while this pass ran (its replay or resume cut off): the
          // turn is reconciled again rather than left open.
          if (droppedAgain && !terminal) {
            droppedAgain = false;
            reconcileAfterDisconnect();
          }
        }
      }());
    }

    disconnectSubscription = _rpc.disconnects.listen((_) {
      if (terminal || !promptAcknowledged) return;
      if (disconnectReconciliationRunning) {
        droppedAgain = true;
        return;
      }
      reconcileAfterDisconnect();
    });
    Future<void> interruptTurn() async {
      try {
        if (canonical) {
          await _canonicalInterrupt(binding, admissionId: admissionId);
        } else {
          await _rpc.request<Object?>(
            'session.interrupt',
            params: {
              'session_id': binding.runtimeId,
              ..._sessionScope(binding.storedId),
            },
          );
        }
      } catch (_) {}
    }

    // A session authority cuts the transcript as an edit of its own, before
    // the prompt; the legacy wire cuts it with the submit.
    var confirmDeepTruncate = true;
    Future<Object?> sendPrompt() => _rpc.request<Object?>(
      'prompt.submit',
      params: {
        ...hermesPromptSubmitParams(
          runtimeId: binding.runtimeId,
          text: text,
          voiceContext: voiceContext,
          truncateBeforeRowId: canonical ? null : truncateBeforeRowId,
          confirmDeepTruncate: confirmDeepTruncate,
        ),
        'submission_id': ?submissionId,
        // Asks the turn's questions as one form (a session authority that
        // said it can); otherwise they come one card at a time.
        if (canonical && _rpc.canonicalClarifyBatch) 'clarify_batch': true,
        if (attached.attachments.isNotEmpty)
          'attachments': attached.attachments,
        ..._sessionScope(binding.storedId),
      },
    );
    Future<Object?> submitPrompt() async {
      try {
        return await sendPrompt();
      } catch (error) {
        if (canonical ||
            truncateBeforeRowId == null ||
            !confirmDeepTruncate ||
            !_hermesRefusedDeepTruncateConfirmation(error)) {
          rethrow;
        }
        // The refusal ran no handler: nothing was cut yet.
        confirmDeepTruncate = false;
        return sendPrompt();
      }
    }

    void adoptAdmission(Object? submitted) {
      if (!canonical || submitted is! Map) return;
      admissionId = validateHermesOpaqueIdentifier(submitted['admission_id']);
    }

    void replayEventsBeforeAcknowledgement() {
      for (final event in List<HermesDesktopEvent>.of(
        eventsBeforePromptAcknowledgement,
      )) {
        if (!terminal) handleEvent(event);
      }
      eventsBeforePromptAcknowledgement.clear();
    }

    cancelToken?.whenCancel.then((_) async {
      if (terminal) return;
      // On a session authority only this prompt's own admission is
      // cancelled. Until `prompt.submit` answers there is none: an interrupt
      // by generation would stop whichever turn runs (another device's),
      // and the code after the submit cancels by admission instead.
      if (!canonical || promptAcknowledged) await interruptTurn();
      if (!promptAcknowledged) {
        await _detachStaged(binding.runtimeId, stagedPaths);
      }
      finish();
    });

    controller.add(HermesResponseCreated(binding.runtimeId));
    if (truncateBeforeRowId != null) {
      // The transcript is about to get shorter, and its rows new ids: the
      // last one read must not stand in for it.
      _lastTranscripts
        ..remove(storedId)
        ..remove(binding.storedId);
    }
    // A slash command is resolved before a cut: one that submits nothing
    // (such as `/model`) must leave the history the edit would replace.
    var slashResolved = false;
    if (canonical &&
        truncateBeforeRowId != null &&
        text.trimLeft().startsWith('/')) {
      try {
        final slash = await _dispatchSlash(binding.runtimeId, text.trim());
        if (slash.display != null && slash.display!.isNotEmpty) {
          controller.add(HermesFinalOutput(slash.display!));
        }
        if (slash.prefill != null && slash.prefill!.isNotEmpty) {
          controller.add(HermesComposerPrefill(slash.prefill!));
        }
        if (slash.submit == null) {
          await _detachStaged(binding.runtimeId, stagedPaths);
          finish();
          return response();
        }
        text = slash.submit!;
        slashResolved = true;
      } catch (error) {
        DebugLogger.error(
          'slash-before-rewind-failed',
          scope: 'hermes/desktop/ws',
          data: {'errorType': error.runtimeType.toString()},
        );
        await _detachStaged(binding.runtimeId, stagedPaths);
        finish(error: error.toString());
        return response();
      }
    }
    if (canonical && truncateBeforeRowId != null) {
      // Stopped meanwhile (while a slash command resolved): the edit is
      // dropped, so the history it would replace stays whole.
      if (terminal || cancelToken?.isCancelled == true) {
        await _detachStaged(binding.runtimeId, stagedPaths);
        finish();
        return response();
      }
      // Cut first, apart from the submit's recovery below: a lost answer to
      // this edit must not be read as a lost prompt and sent again uncut.
      // Fenced at the session as it is now, and only if it still ends where
      // it did when the cut was chosen: a turn stored since then refuses the
      // cut rather than being cut too.
      try {
        final fences = await _canonicalFencesThrough(
          binding,
          lastRowId: truncateSeenThroughRowId,
        );
        // Stopped while the fences or the transcript were read: nothing is
        // cut yet, so the edit is dropped whole.
        if (terminal || cancelToken?.isCancelled == true) {
          await _detachStaged(binding.runtimeId, stagedPaths);
          finish();
          return response();
        }
        await _canonicalMutate(
          binding,
          'rewind',
          {'target_message_id': truncateBeforeRowId},
          pinned: fences,
        );
      } catch (error) {
        DebugLogger.error(
          'rewind-failed',
          scope: 'hermes/desktop/ws',
          data: {'errorType': error.runtimeType.toString()},
        );
        await _detachStaged(binding.runtimeId, stagedPaths);
        finish(error: error is StateError ? error.message : error.toString());
        return response();
      }
    }
    Set<String> promptBaseline = const {};
    // Set once `prompt.submit` is sent; before it, an error is the slash
    // command's.
    var submitting = false;
    try {
      if (!slashResolved && text.trimLeft().startsWith('/')) {
        final slash = await _dispatchSlash(binding.runtimeId, text.trim());
        if (slash.display != null && slash.display!.isNotEmpty) {
          controller.add(HermesFinalOutput(slash.display!));
        }
        if (slash.prefill != null && slash.prefill!.isNotEmpty) {
          controller.add(HermesComposerPrefill(slash.prefill!));
        }
        if (slash.submit == null) {
          await _detachStaged(binding.runtimeId, stagedPaths);
          finish();
          return response();
        }
        text = slash.submit!;
      }
      if (cancelToken?.isCancelled == true) {
        await _detachStaged(binding.runtimeId, stagedPaths);
        throw cancelToken!.cancelError!;
      }
      // A lost submit is recovered by its submission id on the canonical
      // wire; elsewhere by finding the prompt in the transcript.
      promptBaseline = freshSession || canonical
          ? const <String>{}
          : await _matchingPromptMarkers(storedId, text);
      if (cancelToken?.isCancelled == true) {
        await _detachStaged(binding.runtimeId, stagedPaths);
        throw cancelToken!.cancelError!;
      }
      eventsBeforePromptAcknowledgement.clear();
      if (freshSession) _freshSessionIds.remove(storedId);
      if (canonical) _retireCanonicalMutations(binding.runtimeId);
      submitting = true;
      final submitted = await submitPrompt();
      // A typed stop phrase ended the session's voice chat: nothing was
      // admitted, so no turn runs and none is waited for.
      if (submitted is Map && submitted['voice_stopped'] == true) {
        await _detachStaged(binding.runtimeId, stagedPaths);
        finish();
        return response();
      }
      forwarded = submitted is Map && submitted['forwarded'] == true;
      adoptAdmission(submitted);
      if (cancelToken?.isCancelled == true) {
        promptAcknowledged = true;
        await interruptTurn();
        finish();
        return response();
      }
      promptAcknowledged = true;
      if (hasAuthoritativeState()) {
        _applyAuthoritativeRunning(
          true,
          storedId: binding.storedId,
          runtimeId: binding.runtimeId,
        );
      }
      replayEventsBeforeAcknowledgement();
    } catch (error) {
      DebugLogger.error(
        'prompt-submit-failed',
        scope: 'hermes/desktop/ws',
        data: {'errorType': error.runtimeType.toString()},
      );
      // Only a lost `prompt.submit` is sent again: a slash edit that lost
      // its answer must not reach the agent as a prompt. Its kept request
      // makes repeating the command apply it once.
      if (canonical &&
          submitting &&
          error is HermesDesktopRpcException &&
          error.deliveryAmbiguous) {
        try {
          // Sent again under the same submission id, the prompt is admitted
          // once: Hermes answers with the admission the lost submit made.
          final reconciled = await _resumeSnapshot(storedId, refresh: true);
          binding = reconciled.binding;
          final submitted = await submitPrompt();
          // A typed stop phrase ended the voice chat: nothing was admitted.
          if (submitted is Map && submitted['voice_stopped'] == true) {
            await _detachStaged(binding.runtimeId, stagedPaths);
            finish();
            return response();
          }
          adoptAdmission(submitted);
          promptAcknowledged = true;
          if (cancelToken?.isCancelled == true) {
            await interruptTurn();
            finish();
          } else if (submitted is Map && submitted['status'] == 'terminal') {
            // It ran while the socket was down: its reply is stored. The
            // session may be running another prompt now.
            finish(authoritativeIdle: reconciled.running != true);
            _emitTranscriptChange(storedId);
          } else if (submitted is Map && submitted['status'] == 'unknown') {
            // A restart cut it off; Hermes will not resume it.
            finish(error: _kHermesUnknownAdmissionMessage);
            _emitTranscriptChange(storedId);
          } else {
            if (hasAuthoritativeState()) {
              _applyAuthoritativeRunning(
                true,
                storedId: binding.storedId,
                runtimeId: binding.runtimeId,
              );
            }
            replayEventsBeforeAcknowledgement();
          }
          return response();
        } catch (reconcileError) {
          DebugLogger.error(
            'prompt-submit-reconcile-failed',
            scope: 'hermes/desktop/ws',
            data: {'errorType': reconcileError.runtimeType.toString()},
          );
        }
      } else if (!canonical &&
          error is HermesDesktopRpcException &&
          error.deliveryAmbiguous) {
        try {
          final reconciled = await _resumeSnapshot(storedId, refresh: true);
          binding = reconciled.binding;
          if (reconciled.binding.runtimeId != activeRuntimeId) {
            _eventBuffer.deactivate(activeRuntimeId);
            activeRuntimeId = reconciled.binding.runtimeId;
            for (final event in _eventBuffer.activate(activeRuntimeId)) {
              if (!terminal) handleEvent(event);
            }
          }
          final accepted =
              reconciled.running == true ||
              await _transcriptContainsNewPrompt(
                storedId,
                text,
                promptBaseline,
              );
          if (accepted) {
            promptAcknowledged = true;
            replayEventsBeforeAcknowledgement();
            if (cancelToken?.isCancelled == true) {
              await interruptTurn();
              finish();
              return response();
            }
            if (reconciled.running != true) {
              finish(authoritativeIdle: true);
              _emitTranscriptChange(storedId);
            } else {
              _applyAuthoritativeRunning(
                true,
                storedId: binding.storedId,
                runtimeId: binding.runtimeId,
              );
            }
            return response();
          }
        } catch (reconcileError) {
          DebugLogger.error(
            'prompt-submit-reconcile-failed',
            scope: 'hermes/desktop/ws',
            data: {'errorType': reconcileError.runtimeType.toString()},
          );
        }
      }
      await _detachStaged(binding.runtimeId, stagedPaths);
      if (freshSession) _freshSessionIds.add(storedId);
      finish(error: error.toString());
    }
    return response();
  }

  /// The process a gateway's event numbers belong to, from its
  /// `gateway.ready`; null on a gateway that keeps no replay.
  String? _replayEpochOf(Map<String, dynamic> ready) =>
      validateHermesOpaqueIdentifier(ready['replay_epoch']);

  /// The events of session [runtimeId] after number [after], as the gateway
  /// kept them (`session.events.since`), oldest first. Null when they cannot
  /// be trusted to be all of them: the gateway lost some (`truncated`),
  /// restarted since ([epoch] differs), or refused the request.
  Future<List<HermesDesktopEvent>?> _replayMissedEvents({
    required String runtimeId,
    required String storedId,
    required int after,
    required String epoch,
  }) async {
    final Map<String, dynamic> result;
    try {
      result = _object(
        await _rpc.request<Object?>(
          'session.events.since',
          params: {
            'session_id': runtimeId,
            'last_seen': after,
            ..._sessionScope(storedId),
          },
        ),
      );
    } catch (error) {
      DebugLogger.warning(
        'event-replay-refused',
        scope: 'hermes/desktop',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
    if (result['truncated'] != false ||
        validateHermesOpaqueIdentifier(result['epoch']) != epoch ||
        result['events'] is! List) {
      return null;
    }
    final events = <HermesDesktopEvent>[];
    for (final frame in (result['events'] as List).take(4096)) {
      if (frame is! Map) return null;
      final type = frame['type'];
      final seq = frame['seq'];
      if (type is! String || type.isEmpty || seq is! int) return null;
      final payload = frame['payload'];
      final generation = frame['execution_generation'];
      events.add(
        HermesDesktopEvent(
          type: type,
          payload: payload is Map
              ? Map<String, dynamic>.from(payload)
              : <String, dynamic>{},
          sessionId: frame['session_id']?.toString() ?? runtimeId,
          seq: seq,
          executionGeneration: generation is int ? generation : null,
          admissionId: validateHermesOpaqueIdentifier(frame['admission_id']),
        ),
      );
    }
    events.sort((a, b) => a.seq!.compareTo(b.seq!));
    return events;
  }

  String? _eventIdentity(HermesDesktopEvent event) {
    final payload = event.payload;
    final explicit =
        payload['event_id'] ?? payload['sequence_id'] ?? payload['sequence'];
    if (explicit != null) return '${event.type}:$explicit';
    // A decision is one card however often it is shown (live, then again
    // from a snapshot).
    if (event.type.endsWith('.request')) {
      final request = payload['request_id'] ?? payload['id'];
      // A connection card offered again is a new offer of the same card. A
      // form shown again with more answers locked elsewhere (a reconnect
      // replay) is news, so its locked questions are part of the identity.
      final offer = payload['offer'];
      if (request != null) {
        return '${event.type}:$request${offer is int ? '#$offer' : ''}'
            '${_lockedQuestionIds(payload)}';
      }
    }
    // A session authority numbers every event of a session's stream.
    if (event.seq != null && event.replayEpoch != null) {
      return 'seq:${event.replayEpoch}:${event.seq}';
    }
    if (event.type == 'message.complete') {
      final message = payload['message_id'] ?? payload['id'];
      if (message != null) return '${event.type}:$message';
    }
    return null;
  }

  /// The ids of a clarify form's locked questions, as `|q0,q2`; empty for
  /// any other request.
  static String _lockedQuestionIds(Map<String, dynamic> payload) {
    final questions = payload['questions'];
    if (questions is! List) return '';
    final locked = [
      for (final question in questions.whereType<Map>().take(16))
        if (question['locked'] == true) '${question['qid']}',
    ];
    return locked.isEmpty ? '' : '|${locked.join(',')}';
  }

  String? _storedIdForRuntime(String? runtimeId) {
    if (runtimeId == null) return null;
    for (final entry in _bindings.entries) {
      if (entry.value.runtimeId == runtimeId) return entry.value.storedId;
    }
    return null;
  }

  /// Saves the decision [event] asks for; resolves to whether that changed
  /// what is saved (a replay of one already saved changes nothing).
  Future<bool> _persistPendingDecisionEvent(HermesDesktopEvent event) async {
    final storedId = _storedIdForRuntime(event.sessionId);
    final runtimeId = validateHermesOpaqueIdentifier(event.sessionId);
    final requestId = validateHermesOpaqueIdentifier(
      event.payload['request_id'] ?? event.payload['id'],
      sensitiveValues: config.sensitiveValues,
    );
    if (storedId == null || runtimeId == null || requestId == null) return false;
    final kind = switch (event.type) {
      'approval.request' => HermesPendingDesktopDecisionKind.approval,
      'clarify.request' => HermesPendingDesktopDecisionKind.clarification,
      'sudo.request' => HermesPendingDesktopDecisionKind.sudo,
      'secret.request' => HermesPendingDesktopDecisionKind.secret,
      'mcp.setup.request' => HermesPendingDesktopDecisionKind.mcpSetup,
      _ => null,
    };
    if (kind == null) return false;
    final prompt = switch (event.type) {
      'approval.request' =>
        event.payload['command'] ?? event.payload['description'],
      'clarify.request' => event.payload['question'],
      'secret.request' => event.payload['prompt'] ?? event.payload['env_var'],
      'mcp.setup.request' => event.payload['reason'] ?? event.payload['server'],
      _ => event.payload['prompt'],
    };
    return HermesPendingDecisionStore.upsert(
      origin: _origin,
      connectionId: config.connectionId,
      storedSessionId: storedId,
      runtimeId: runtimeId,
      requestId: requestId,
      kind: kind,
      prompt: prompt?.toString(),
      mcpServer: event.payload['server']?.toString(),
      mcpAction: event.payload['action']?.toString(),
      choices: _desktopDecisionChoices(event.payload['choices']),
      multiSelect: event.payload['multi_select'] == true,
      questions: kind == HermesPendingDesktopDecisionKind.clarification
          ? hermesClarifyQuestionsFromPayload(
              event.payload,
              redact: _redactClarifyText,
            )
          : const [],
      sensitiveValues: config.sensitiveValues,
      profile: _sessionProfiles[storedId],
    );
  }

  /// A clarify question's text, or a locked answer, redacted whole before
  /// the form is parsed, which shortens it.
  String? _redactClarifyText(String text) =>
      hermesRedactPendingDecisionText(text, config.sensitiveValues);

  Future<void> _rememberPendingDecision(
    HermesSessionBinding binding, {
    required String requestId,
    required HermesPendingDesktopDecisionKind kind,
    String? prompt,
    String? mcpServer,
    String? mcpAction,
    Iterable<Object?> choices = const <Object?>[],
    bool multiSelect = false,
    Iterable<HermesClarifyQuestion> questions = const [],
  }) => HermesPendingDecisionStore.upsert(
    origin: _origin,
    connectionId: config.connectionId,
    storedSessionId: binding.storedId,
    runtimeId: binding.runtimeId,
    requestId: requestId,
    kind: kind,
    prompt: prompt,
    mcpServer: mcpServer,
    mcpAction: mcpAction,
    choices: choices,
    multiSelect: multiSelect,
    questions: questions,
    sensitiveValues: config.sensitiveValues,
    profile: _sessionProfiles[binding.storedId],
  );

  Future<void> _applySessionOptions(
    HermesSessionBinding binding,
    HermesDesktopSessionOptions options, {
    CancelToken? cancelToken,
  }) async {
    final selection = hermesDesktopSessionModelSelection(
      options.model,
      options.provider,
    );
    final reasoning = options.reasoningEffort?.trim();
    final fingerprint = options.fingerprint;
    if (_appliedSessionOptions[binding.storedId] == fingerprint) return;
    final modelSwitch = selection.model == null
        ? null
        : '${selection.model}${selection.provider == null ? '' : ' --provider ${selection.provider}'} --session';
    // Session options resolve and PERSIST profile config. A bot chat lives in
    // another profile, so these must never fall back to the connection's.
    final scope = _sessionScope(binding.storedId);
    if (reasoning?.isEmpty != false) {
      final global = await _reasoningEffortOf(scope);
      // Writing the default back makes the session follow it again (it
      // clears a level the session holds). Where the session already
      // reports the default, nothing is written: the write would race a
      // change made to the default meanwhile (Settings › Hermes Agent) and
      // could put the old one back.
      final held = await _reasoningEffortOf({
        ...scope,
        'session_id': binding.runtimeId,
      });
      if (held != global) {
        await _rpc.request<Object?>(
          'config.set',
          params: {
            'session_id': binding.runtimeId,
            'key': 'reasoning',
            'value': global,
            'scope': 'global',
            ...scope,
          },
        );
      }
    }
    if (_canonical && selection.model != null) {
      // A session authority switches a session's model as a fenced edit;
      // it refuses `config.set model`.
      final payload = <String, Object?>{
        'model': selection.model,
        'provider': ?selection.provider,
      };
      final result = await _canonicalMutate(binding, 'model', payload);
      if (await _confirmHeldModelSwitch(
        binding,
        result,
        selection,
        cancelToken: cancelToken,
      )) {
        // The owner wrote nothing: the same edit again, with its token.
        _refuseHeldModelSwitch(
          await _canonicalMutate(binding, 'model', {
            ...payload,
            'confirm': result['confirm'],
          }),
          selection.model!,
        );
      }
      _recordAppliedModel(binding.storedId, selection);
    }
    for (final option in <(String, Object?)>[
      if (!_canonical) ('model', modelSwitch),
      ('reasoning', reasoning?.isEmpty == true ? null : reasoning),
      (
        'fast',
        options.fast == null ? null : (options.fast! ? 'fast' : 'normal'),
      ),
    ]) {
      if (option.$2 == null) continue;
      final set = await _rpc.request<Object?>(
        'config.set',
        params: {
          'session_id': binding.runtimeId,
          'key': option.$1,
          'value': option.$2,
          ...scope,
        },
      );
      if (option.$1 != 'model') continue;
      if (await _confirmHeldModelSwitch(
        binding,
        _object(set),
        selection,
        cancelToken: cancelToken,
      )) {
        _refuseHeldModelSwitch(
          _object(
            await _rpc.request<Object?>(
              'config.set',
              params: {
                'session_id': binding.runtimeId,
                'key': option.$1,
                'value': option.$2,
                'confirm_expensive_model': true,
                ...scope,
              },
            ),
          ),
          selection.model ?? '',
        );
      }
      // Kept as soon as it applies: a later option that fails does not
      // leave the chat's record on the model before.
      _recordAppliedModel(binding.storedId, selection);
    }
    _appliedSessionOptions[binding.storedId] = fingerprint;
  }

  /// The reasoning effort Hermes reports for [params]: a session's own
  /// with its `session_id`, else the gateway's default.
  Future<String> _reasoningEffortOf(Map<String, Object?> params) async {
    final value = _object(
      await _rpc.request<Object?>(
        'config.get',
        params: {'key': 'reasoning', ...params},
      ),
    )['value']?.toString().trim();
    if (value == null || value.isEmpty) {
      throw const FormatException(
        'Hermes did not return its configured reasoning effort.',
      );
    }
    return value;
  }

  /// Notes [selection]'s model as the one session [storedId] is now on: as
  /// it is created with it, or switched to it.
  void _recordAppliedModel(
    String storedId,
    ({String? model, String? provider}) selection,
  ) {
    final model = selection.model;
    if (model == null) return;
    _appliedSessionModels[storedId] = (
      model: model,
      provider: selection.provider,
    );
  }

  /// Whether Hermes held the switch to [selection] that [result] answers,
  /// and the user, asked, confirmed it: the caller sends it again,
  /// confirmed. Not held, it resolves false. Kept, it throws
  /// [HermesModelSwitchDeclined]; with nobody to ask, the held switch is
  /// refused as before. A send stopped meanwhile switches nothing.
  Future<bool> _confirmHeldModelSwitch(
    HermesSessionBinding binding,
    Map<String, dynamic> result,
    ({String? model, String? provider}) selection, {
    CancelToken? cancelToken,
  }) async {
    if (!_isHeldModelSwitch(result)) return false;
    final model = selection.model ?? '';
    final prompt = _confirmModelSwitch;
    if (prompt == null) _refuseHeldModelSwitch(result, model);
    final reason = cleanHermesGatewayText(result['confirm_message']);
    // The model asked about is the one that is sent again: the chat's own
    // choice, not a name the gateway put in its answer.
    final held = HermesHeldModelSwitch(
      model: model,
      provider: selection.provider,
      reason: reason,
      sessionId: binding.storedId,
      stopped: cancelToken?.whenCancel.then<void>((_) {}),
    );
    final confirmed = await prompt!(held);
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    if (confirmed == null) _refuseHeldModelSwitch(result, model);
    if (confirmed!) return true;
    final previous = _appliedSessionModels[binding.storedId];
    throw HermesModelSwitchDeclined(
      model: model,
      previousModel: previous?.model,
      previousProvider: previous?.provider,
    );
  }

  static bool _isHeldModelSwitch(Map<String, dynamic> result) =>
      result['confirm_required'] == true ||
      result['status'] == 'confirmation_required';

  /// Throws when Hermes held the switch to [model] for the user's
  /// confirmation (`confirm_required`, or a session authority's
  /// `confirmation_required`): the chat is still on its old model, so the
  /// options stay unapplied and nothing is sent on the wrong model.
  void _refuseHeldModelSwitch(Map<String, dynamic> result, String model) {
    if (!_isHeldModelSwitch(result)) return;
    final reason = validateHermesBoundedString(
      result['confirm_message'],
      maxCharacters: 400,
    );
    throw HermesModelSwitchHeld(
      'Hermes asks for a confirmation before switching this chat to '
      '$model${reason == null || reason.isEmpty ? '.' : ': $reason'} '
      'Nothing was sent. Pick another model, or confirm the switch in '
      'Hermes.',
    );
  }

  /// Profile scope for a helper that only carries a runtime id. Resolves the
  /// stored id first so a bot chat never travels under the connection profile.
  Map<String, dynamic> _runtimeScope(String runtimeId) =>
      _sessionScope(_storedIdForRuntime(runtimeId) ?? runtimeId);

  Future<({String? submit, String? display, String? prefill})> _dispatchSlash(
    String runtimeId,
    String command, {
    int aliasDepth = 0,
  }) async {
    if (aliasDepth > 8) throw StateError('Hermes slash alias loop detected.');
    final edit = _canonical ? hermesCanonicalSlashMutation(command) : null;
    if (edit != null) {
      final storedId = _storedIdForRuntime(runtimeId) ?? runtimeId;
      final receipt = await _canonicalMutate(
        await _resume(storedId),
        edit.operation,
        edit.payload,
      );
      return (
        submit: null,
        display: hermesCanonicalMutationSummary(edit.operation, receipt),
        prefill: null,
      );
    }
    Object? raw;
    try {
      raw = await _rpc.request<Object?>(
        'slash.exec',
        params: {
          'session_id': runtimeId,
          'command': command.replaceFirst(RegExp(r'^/+'), ''),
          ..._runtimeScope(runtimeId),
        },
      );
    } on HermesDesktopRpcException catch (error) {
      if (!hermesSlashNeedsCommandDispatch(error)) rethrow;
      final parts = command.replaceFirst(RegExp(r'^/+'), '').split(' ');
      raw = await _rpc.request<Object?>(
        'command.dispatch',
        params: {
          'session_id': runtimeId,
          'name': parts.first,
          'arg': parts.skip(1).join(' '),
          ..._runtimeScope(runtimeId),
        },
      );
    }
    final result = _object(raw);
    final type = result['type']?.toString();
    final message = result['message']?.toString();
    switch (type) {
      case 'send':
      case 'skill':
        return (
          submit: message?.isNotEmpty == true ? message : command,
          display: result['display']?.toString(),
          prefill: null,
        );
      case 'alias':
        final target = result['target']?.toString();
        if (target == null || target.isEmpty) {
          return (submit: null, display: null, prefill: null);
        }
        return _dispatchSlash(
          runtimeId,
          hermesExpandedAliasCommand(target, command),
          aliasDepth: aliasDepth + 1,
        );
      case 'prefill':
        return (
          submit: null,
          display: result['notice']?.toString(),
          prefill: message ?? result['text']?.toString(),
        );
      default:
        return (
          submit: null,
          display:
              result['output']?.toString() ??
              result['display']?.toString() ??
              '/${command.replaceFirst(RegExp(r'^/+'), '')}: no output',
          prefill: null,
        );
    }
  }

  /// Stages [input]'s images and files for the next prompt. Returns its
  /// text, the staged image paths (released again if the prompt is not
  /// sent), and the images a session authority's `prompt.submit` must name:
  /// there, staging alone attaches nothing.
  Future<
    ({
      String text,
      List<String> paths,
      List<Map<String, String>> attachments,
    })
  >
  _attachInput(String runtimeId, HermesChatInput input) async {
    if (input is HermesTextChatInput) {
      return (
        text: input.text,
        paths: const <String>[],
        attachments: const <Map<String, String>>[],
      );
    }
    if (input is! HermesMultimodalChatInput) {
      return (
        text: input.toJson().toString(),
        paths: const <String>[],
        attachments: const <Map<String, String>>[],
      );
    }
    final text = StringBuffer();
    final paths = <String>[];
    final attachments = <Map<String, String>>[];
    await _learnDesktopUploadContract();
    try {
      for (final part in input.parts) {
        if (part is HermesInputTextPart) {
          if (text.isNotEmpty) text.writeln();
          text.write(part.text);
        } else if (part is HermesInputImagePart) {
          _requireDesktopUploadContract();
          final comma = part.imageUrl.indexOf(',');
          if (!part.imageUrl.startsWith('data:image/') || comma < 0) {
            throw const HermesChatInputException(
              'Desktop Gateway image uploads require local image data.',
            );
          }
          final result = _object(
            await _rpc.request<Object?>(
              'image.attach_bytes',
              params: {
                'session_id': runtimeId,
                'content_base64': part.imageUrl.substring(comma + 1),
                ..._runtimeScope(runtimeId),
              },
            ),
          );
          final path = result['path']?.toString();
          if (path?.isNotEmpty == true) paths.add(path!);
          final mime = result['mime']?.toString();
          if (_canonical) {
            // A session authority attaches only what `prompt.submit` lists:
            // an image staged without a path and type would go unsent.
            if (path == null ||
                path.isEmpty ||
                mime == null ||
                !mime.startsWith('image/')) {
              throw StateError('Hermes did not accept the image.');
            }
            attachments.add({'path': path, 'mime': mime});
          }
        } else if (part is HermesInputFilePart) {
          _requireDesktopUploadContract();
          // A session authority stages a PDF like any file, by reference;
          // `pdf.attach` only knows the dashboard's own sessions.
          final pageResult = part.isPdf && !_canonical
              ? await _attachPdfPages(runtimeId, part)
              : null;
          final pdfPages = pageResult != null;
          final result =
              pageResult ??
              _object(
                await _rpc.request<Object?>(
                  'file.attach',
                  params: {
                    'session_id': runtimeId,
                    'name': part.filename,
                    'data_url': part.dataUrl,
                    ..._runtimeScope(runtimeId),
                  },
                ),
              );
          if (result['attached'] != true) {
            throw StateError('Hermes did not accept ${part.filename}.');
          }
          if (pdfPages) {
            for (final page in _objects(result['pages'])) {
              final path = page['path']?.toString();
              if (path?.isNotEmpty == true) paths.add(path!);
            }
            final pdfText = result['text']?.toString();
            if (pdfText != null && pdfText.trim().isNotEmpty) {
              if (text.isNotEmpty) text.writeln();
              text.write(String.fromCharCodes(pdfText.runes.take(2048)));
            }
          }
          final refText = result['ref_text']?.toString();
          if (!pdfPages && refText != null && refText.isNotEmpty) {
            if (text.isNotEmpty) text.writeln();
            text.write(refText);
          }
        }
      }
    } catch (_) {
      await _detachStaged(runtimeId, paths);
      rethrow;
    }
    return (
      text: text.toString().trim().isEmpty
          ? kHermesFilesOnlyPrompt
          : text.toString(),
      paths: paths,
      attachments: attachments,
    );
  }

  /// Attaches [part] as page images (`pdf.attach`). Returns null when Hermes
  /// cannot render it, for example on a host without `pdftoppm`: the PDF is
  /// then sent as a file the agent reads with its own tools.
  Future<Map<String, dynamic>?> _attachPdfPages(
    String runtimeId,
    HermesInputFilePart part,
  ) async {
    try {
      return _object(
        await _rpc.request<Object?>(
          'pdf.attach',
          params: {
            'session_id': runtimeId,
            'content_base64': part.base64Data,
            'filename': part.filename,
            ..._runtimeScope(runtimeId),
          },
        ),
      );
    } on HermesDesktopRpcException catch (error) {
      // Only Hermes' render failure (5028: no `pdftoppm`, a timeout, no
      // pages). Any other refusal (a bad session, a busy owner, a PDF it
      // rejects) and a lost connection fail the turn as they are.
      if (error.code != 5028) rethrow;
      DebugLogger.warning(
        'pdf-pages-unavailable',
        scope: 'hermes/desktop',
        data: <String, Object?>{'code': error.code},
      );
      return null;
    }
  }

  Future<void> _detachStaged(String runtimeId, Iterable<String> paths) async {
    // A session authority attaches only what a submit names: an unsent
    // staged image is attached to nothing, and it has no `image.detach`.
    if (_canonical) return;
    for (final path in paths) {
      try {
        await _rpc.request<Object?>(
          'image.detach',
          params: {
            'session_id': runtimeId,
            'path': path,
            ..._runtimeScope(runtimeId),
          },
        );
      } catch (_) {}
    }
  }

  /// The contract of the gateway on the current socket. A reconnect may
  /// reach another gateway, so one learned on an earlier socket is not it.
  int get _currentDesktopContract =>
      _desktopContractSocket == _rpc.socketGeneration ? _desktopContract : 0;

  void _recordDesktopContract(Map<String, dynamic> info) {
    final raw = info['desktop_contract'];
    // A session authority names its protocol instead, and stages uploads
    // the way contract 2 did.
    final value = info['desktop_protocol'] == kHermesCanonicalGatewayProtocol
        ? 2
        : raw is num
        ? raw.toInt()
        : int.tryParse(raw?.toString() ?? '');
    if (value == null) return;
    final socket = _rpc.socketGeneration;
    if (_desktopContractSocket == socket && value <= _desktopContract) return;
    _desktopContractSocket = socket;
    _desktopContract = value;
    _publishDesktopContract();
  }

  /// Tells the contract's listeners, Photos among them, when the gateway on
  /// the current socket no longer has the contract they last heard.
  void _publishDesktopContract() {
    final contract = _currentDesktopContract;
    if (contract == _publishedDesktopContract) return;
    _publishedDesktopContract = contract;
    _emitDesktopContract(contract);
  }

  /// Asks a gateway a reconnect reached what the last one was asked about
  /// uploads: it may be older, or answer where the last could not. Its
  /// answer, or the lack of one, reaches the listeners, so Photos follow it
  /// with no chat open. A service that never asked waits until something
  /// does.
  void _relearnDesktopUploadContract() {
    if (!_uploadContractAsked && _desktopContractSocket == null) return;
    unawaited(
      _learnDesktopUploadContract().then((_) => _publishDesktopContract()),
    );
  }

  /// Learns whether this gateway takes uploads before any session is open:
  /// the contract comes only with a session, so a new chat after a launch
  /// would offer no Photos and refuse its files. `file.attach` came with
  /// contract 2; sent without a session, a gateway that has it answers
  /// "session not found" (4001), and an older one that the method is unknown
  /// (-32601). Any other outcome, such as a dropped socket or a gateway
  /// answering before it looks the method up, says neither, and it is asked
  /// again later. Asked once a socket, sessionless, so it changes nothing.
  Future<void> _learnDesktopUploadContract() async {
    if (_currentDesktopContract >= 2) return;
    if (_rpc.sessionAuthority) {
      _recordDesktopContract(const {
        'desktop_protocol': kHermesCanonicalGatewayProtocol,
      });
      return;
    }
    final socket = _rpc.socketGeneration;
    if (_uploadContractProbedSocket == socket) return;
    _uploadContractAsked = true;
    final asked = _uploadContractQuestion;
    if (asked != null && asked.socket == socket) return asked.answer;
    final answer = _askDesktopUploadContract(socket);
    _uploadContractQuestion = (socket: socket, answer: answer);
    try {
      await answer;
    } finally {
      if (identical(_uploadContractQuestion?.answer, answer)) {
        _uploadContractQuestion = null;
      }
    }
  }

  Future<void> _askDesktopUploadContract(int socket) async {
    var staged = true;
    try {
      await _rpc.request<Object?>(
        'file.attach',
        params: const {},
        includeDefaultParams: false,
      );
    } on HermesDesktopRpcException catch (error) {
      if (error.code == -32601) {
        staged = false;
      } else if (error.code != 4001) {
        return;
      }
    } catch (_) {
      return;
    }
    if (_rpc.socketGeneration != socket) return;
    _uploadContractProbedSocket = socket;
    _recordDesktopContract({'desktop_contract': staged ? 2 : 0});
  }

  void _requireDesktopUploadContract() {
    if (_currentDesktopContract < 2) {
      throw StateError(
        'Upgrade Hermes Desktop Gateway to use remote attachments.',
      );
    }
  }

  Future<void> _runtimeInterrupt(String storedId) async {
    final binding = await _resume(storedId);
    if (_canonical) return _canonicalInterrupt(binding);
    await _rpc.request<Object?>(
      'session.interrupt',
      params: {
        'session_id': binding.runtimeId,
        ..._sessionScope(binding.storedId),
      },
    );
  }

  Future<bool> _runtimeSteer(
    String storedId,
    String text, {
    bool redirect = false,
  }) async {
    final binding = await _resume(storedId);
    final canonical = _canonical;
    final baseline = await _matchingPromptMarkers(storedId, text);
    // Read before the steer goes out: a failure here sent nothing.
    final generation = canonical
        ? (await _canonicalFences(binding)).generation
        : null;
    late final Map<String, dynamic> result;
    try {
      result = _object(
        await _rpc.request<Object?>(
          redirect ? 'session.redirect' : 'session.steer',
          params: {
            'session_id': binding.runtimeId,
            'text': text,
            if (canonical) 'execution_generation': generation,
            ..._sessionScope(binding.storedId),
          },
        ),
      );
    } on HermesDesktopRpcException catch (error) {
      if (error.deliveryAmbiguous) {
        // Sent, with no answer back: the turn may have it, so it is not
        // sent again unless the transcript shows it never arrived.
        var accepted = false;
        try {
          accepted = await _ambiguousPromptWasAccepted(
            storedId,
            text,
            baseline,
          );
        } catch (_) {}
        if (accepted) return true;
        throw const HermesSteerUncertain();
      }
      // Refusals that say the steer never reached the turn (no turn ready
      // for it, a turn already over, an agent that cannot be steered).
      if (!error.deliveryAmbiguous &&
          (error.code == 4010 ||
              (canonical &&
                  _kHermesCanonicalUndeliveredSteer.contains(error.reason)))) {
        await queue(storedId, text);
        return false;
      }
      rethrow;
    }
    // A typed stop phrase ended the session's voice chat: done as asked.
    if (result['voice_stopped'] == true) return true;
    final status = result['status'];
    // A redirect in the turn's build window is queued as its next prompt.
    if (status == 'queued') return true;
    if (redirect && status == 'redirected') return true;
    if (canonical) {
      if (status == 'redirected') return true;
      // A plain rejection may follow delivery (an acknowledgement that
      // timed out), so only one Hermes says no agent saw is sent again.
      if (result['delivered'] != false) throw const HermesSteerUncertain();
    }
    await queue(storedId, text);
    return false;
  }

  Future<void> _runtimeQueue(String storedId, String text) async {
    final binding = await _resume(storedId);
    if (_canonical) {
      // Sent again under the same submission id after a lost answer, the
      // prompt is still queued once.
      final submissionId = const Uuid().v4();
      Future<void> submit(HermesSessionBinding binding) =>
          _rpc.request<Object?>(
            'prompt.submit',
            params: {
              'session_id': binding.runtimeId,
              'text': text,
              'queued': true,
              'submission_id': submissionId,
              ..._sessionScope(binding.storedId),
            },
          );
      try {
        await submit(binding);
      } on HermesDesktopRpcException catch (error) {
        if (!error.deliveryAmbiguous) rethrow;
        await submit((await _resumeSnapshot(storedId, refresh: true)).binding);
      }
      return;
    }
    final baseline = await _matchingPromptMarkers(storedId, text);
    try {
      await _rpc.request<Object?>(
        'prompt.submit',
        params: {
          'session_id': binding.runtimeId,
          'text': text,
          'queued': true,
          ..._sessionScope(binding.storedId),
        },
      );
    } on HermesDesktopRpcException catch (error) {
      if (!error.deliveryAmbiguous ||
          !await _ambiguousPromptWasAccepted(storedId, text, baseline)) {
        rethrow;
      }
    }
  }

  Future<bool> _ambiguousPromptWasAccepted(
    String storedId,
    String text,
    Set<String> baseline,
  ) async {
    await _resumeSnapshot(storedId, refresh: true);
    return _transcriptContainsNewPrompt(storedId, text, baseline);
  }

  Future<Set<String>> _matchingPromptMarkers(
    String storedId,
    String text,
  ) async {
    final rows = _sessionProfiles.containsKey(storedId)
        ? _objects(
            await _rpc.request<Object?>(
              'session.history',
              params: {
                'session_id': (await _resume(storedId)).runtimeId,
                ..._sessionScope(storedId),
              },
            ),
            'messages',
          )
        : _objects(
            await _requestJson(
              'GET',
              '/api/sessions/${Uri.encodeComponent(storedId)}/messages',
              query: {
                'limit': 20,
                'offset': 0,
                'order': 'latest',
                'include_compacted': true,
                ..._sessionScope(storedId),
              },
            ),
            'messages',
          );
    return {
      for (final row in rows)
        if (row['role'] == 'user' &&
            row['content']?.toString().trim() == text.trim())
          if (row['id'] != null || row['message_id'] != null)
            '${row['id'] ?? row['message_id']}'
          else
            jsonEncode(row),
    };
  }

  Future<bool> _transcriptContainsNewPrompt(
    String storedId,
    String text,
    Set<String> baseline,
  ) async => hermesTranscriptHasNewPrompt(
    baseline,
    await _matchingPromptMarkers(storedId, text),
  );

  Future<void> _runtimeResolveApproval(
    String runId, {
    required String approvalId,
    required bool approved,
  }) async {
    await _runtimeResolveApprovalChoice(
      runId,
      approvalId: approvalId,
      choice: approved ? 'once' : 'deny',
    );
  }

  Future<void> _runtimeResolveApprovalChoice(
    String runId, {
    required String approvalId,
    required String choice,
  }) async {
    if (!const {'once', 'session', 'always', 'deny'}.contains(choice)) {
      throw ArgumentError.value(choice, 'choice');
    }
    await _ensureConnected();
    if (_canonical) {
      // A session authority asks approvals as events, by prompt id. One it
      // no longer lists was settled elsewhere, which closes the card too.
      await _answerCanonicalPrompt(runId, approvalId, value: choice);
    } else {
      // [approvalId] is the server request's id; `expired` means another
      // surface or the deadline settled it first, which closes it too.
      await _answerServerRequest(runId, approvalId, {'choice': choice});
    }
    await HermesPendingDecisionStore.resolve(
      origin: _origin,
      connectionId: config.connectionId,
      runtimeId: runId,
      requestId: approvalId,
    );
  }

  Future<void> _runtimeResolveApprovalChoiceForSession(
    String storedSessionId, {
    required String approvalId,
    required String choice,
  }) async {
    final binding = await _resume(storedSessionId);
    await _runtimeResolveApprovalChoice(
      binding.runtimeId,
      approvalId: approvalId,
      choice: choice,
    );
  }

  Future<void> _runtimeRespondToDecision({
    required String runtimeId,
    String? storedSessionId,
    required String requestId,
    required HermesDecisionKind kind,
    required String value,
    String? mcpServer,
    String? mcpAction,
  }) async {
    if (storedSessionId != null) {
      runtimeId = (await _resume(storedSessionId)).runtimeId;
    }
    await _ensureConnected();
    if (kind == HermesDecisionKind.mcpSetup) {
      await _administration.respondToConnection(
        runtimeId: runtimeId,
        cardId: requestId,
        approved: value == 'approve',
      );
    } else if (kind == HermesDecisionKind.clarification) {
      await _answerClarify(
        runtimeId,
        requestId,
        answers: {kHermesSingleClarifyQuestionId: value},
      );
    } else if (_canonical) {
      // A session authority takes a sudo or secret answer only as the
      // request's response, from a socket attached to its session; one
      // whose request is gone settles nothing.
      await _resume(_storedIdForRuntime(runtimeId) ?? runtimeId);
      if (!_rpc.answerServerRequest(requestId, {'value': value})) {
        throw StateError('Hermes gateway disconnected.');
      }
    } else {
      await _answerServerRequest(runtimeId, requestId, {'value': value});
    }
    await HermesPendingDecisionStore.resolve(
      origin: _origin,
      connectionId: config.connectionId,
      runtimeId: runtimeId,
      requestId: requestId,
    );
  }

  /// Answers the open server request [requestId] by RPC. It works from any
  /// socket, including one opened after the request was sent.
  Future<void> _answerServerRequest(
    String runtimeId,
    String requestId,
    Map<String, Object?> result,
  ) => _rpc.request<Object?>(
    'request.answer',
    params: {'id': requestId, 'result': result, ..._runtimeScope(runtimeId)},
  );

  /// Answers a whole clarify form: the questions still open, by id (null
  /// skips one). Locked answers stand, as Hermes keeps them.
  Future<void> _runtimeRespondToClarifyForm({
    required String runtimeId,
    String? storedSessionId,
    required String requestId,
    required Map<String, String?> answers,
  }) async {
    if (storedSessionId != null) {
      runtimeId = (await _resume(storedSessionId)).runtimeId;
    }
    await _ensureConnected();
    // A form Hermes no longer lists throws HermesDecisionAlreadySettled; the
    // snapshot that found it gone has already dropped its saved card.
    await _answerClarify(runtimeId, requestId, answers: answers);
    await HermesPendingDecisionStore.resolve(
      origin: _origin,
      connectionId: config.connectionId,
      runtimeId: runtimeId,
      requestId: requestId,
    );
  }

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
  }) async {
    if (!_canonical) {
      await _answerServerRequest(
        runtimeId,
        requestId,
        hermesClarifySubmission(answers),
      );
      return;
    }
    if (_rpc.canonicalPrompt(requestId) != null ||
        !requestId.startsWith(kHermesServerRequestIdPrefix)) {
      final sent = await _answerCanonicalPrompt(
        runtimeId,
        requestId,
        value: answers.values.firstOrNull ?? '',
      );
      // Hermes lists it no more: answered elsewhere, or expired.
      if (!sent) throw const HermesDecisionAlreadySettled();
      return;
    }
    await _resume(_storedIdForRuntime(runtimeId) ?? runtimeId);
    // A socket lost since the resume sent nothing: the form stays open.
    if (!_rpc.answerServerRequest(
      requestId,
      hermesClarifySubmission(answers),
    )) {
      throw StateError('Hermes gateway disconnected.');
    }
  }
}
