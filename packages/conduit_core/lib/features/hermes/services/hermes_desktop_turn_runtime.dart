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
    HermesStartedTurn? follows,
  }) async {
    final storedId =
        sessionId ??
        await createDesktopSession(options: options, cancelToken: cancelToken);
    var binding = await _resume(storedId);
    final freshSession = _freshSessionIds.contains(storedId);
    // Not waited for: read too late, it only leaves the turn's end unsaid.
    final Future<int?> newestRow = freshSession
        ? Future.value(0)
        : follows != null
        ? Future.value(null)
        : _newestRowId(storedId, input.toJson());
    final sessionState =
        _sessionTurnStates[binding.storedId] ??
        _sessionTurnStates[binding.runtimeId];
    if (!freshSession &&
        (sessionState == null ||
            sessionState == HermesDesktopTurnState.unsupportedGateway)) {
      throw HermesGatewayTooOld();
    }
    if (follows == null) {
      if (!_sessionProfiles.containsKey(binding.storedId)) {
        await _applySessionOptions(binding, options, cancelToken: cancelToken);
      }
      _tellThinkingSetting(binding);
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
    final submissionId = follows != null
        ? follows.turn.submissionId
        : (canonical ? const Uuid().v4() : null);
    if (submissionId != null) _queues.own.add(submissionId);
    // The admission Hermes gave the prompt (canonical wire): its own events
    // carry it, so another prompt's turn on the session is told apart.
    var admissionId = follows?.turn.id;
    final controller = StreamController<HermesRunEvent>();
    var terminal = false;
    final seenEventIds = <String>{};
    final seenEventOrder = Queue<String>();
    var activeRuntimeId = binding.runtimeId;
    var promptAcknowledged = follows != null;
    var promptUnsure = false;
    var transcriptCut = false;
    final stop = _StopOfTurn(cancelToken);
    HermesResponseStream response() => HermesResponseStream(
      events: controller.stream,
      sessionId: storedId,
      promptAccepted: () => promptAcknowledged,
      promptUnsure: () => promptUnsure && !promptAcknowledged,
      transcriptCut: () => transcriptCut,
      newestRowBefore: newestRow,
    );
    // Set once the gateway shows this turn running. Until then an idle
    // `session.info` is left over from before the prompt (session setup, a
    // late MCP refresh) and must not end the turn before it starts.
    var turnStarted = follows != null;
    // Set when Hermes admitted the prompt into the session owner's queue
    // instead of running it here: only the owner's message.start and
    // message.complete are relayed, so message.complete ends the turn.
    var forwarded = false;
    final answer = _HermesTurnAnswer();
    var disconnectReconciliationRunning = false;
    // Gap replay. The gateway numbers each session's events (`seq`): on the
    // legacy wire within its process (`gateway.ready`'s `replay_epoch`), on
    // a session authority's within the event's own `replay_epoch`. A number
    // counts once the event is shown, not when it waits for the prompt's
    // acknowledgement, and only within its domain (the runtime session and
    // that epoch): a new domain starts afresh. A turn whose socket drops asks
    // the new one for what came after [lastSeq], when the epoch is the same;
    // on a session authority its admission says whether it is over.
    var replayEpoch = _replayEpochOf(_rpc.readyPayload);
    var (seqDomain, lastSeq) = _knownPlace(activeRuntimeId);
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
    // Nor are another device's files told here.
    var unrecoveredGap = follows != null && !follows.queuedHere;
    // From where words are missing, until they are back or given up. What came since is
    // held till then, over every try: told before, it would hide the hole.
    ({int? seq, String? epoch, bool hadGap})? missing;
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

    final reach = _reachWait((event) => terminal ? null : controller.add(event));
    void finish({HermesRunError? error, bool authoritativeIdle = false}) {
      if (terminal) return;
      terminal = true;
      reach.close();
      _ownTurnEnded(submissionId, error);
      _eventBuffer.deactivate(activeRuntimeId);
      if (unrecoveredGap) _emitTranscriptChange(storedId);
      // Over before it started: what Hermes said meanwhile counts.
      final idle = _runs.endsIdle(answer);
      if ((authoritativeIdle || idle) &&
          promptAcknowledged &&
          hasAuthoritativeState()) {
        _applyAuthoritativeRunning(
          _runs.hears(binding.runtimeId, false),
          storedId: binding.storedId,
          runtimeId: binding.runtimeId,
        );
      }
      if (error != null) controller.add(error);
      controller.add(const HermesRunDone());
      follows?.events.close();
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
        reach.heard();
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
      String value(String key) => _desktopEventText(payload[key]);
      String firstValue(Iterable<String> keys) => keys
          .map(value)
          .firstWhere((candidate) => candidate.isNotEmpty, orElse: () => '');
      // Only the reply's own events show that the submitted turn is running.
      // A late tool, subagent or request event can belong to earlier work, and
      // must not let an idle session.info end this turn.
      if (event.type.startsWith('message.') ||
          (event.type == 'session.info' && payload['running'] == true)) {
        turnStarted = true;
        // Its end alone tells of no start: another client can have cancelled it.
        if (event.type.startsWith('message.') &&
            event.type != 'message.complete') {
          _runs.began(answer);
        }
      }
      if (answer.take(event, value: value, add: controller.add)) return;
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
          _noteTurnUsage(binding.storedId, event, tell: controller.add);
          if (payload['persisted_turn'] case final Map receipt) {
            final rowId = receipt['user_row_id'];
            // A session authority names the submission whose turn this is.
            final owner = receipt['submission_id'];
            if (rowId is int &&
                rowId > 0 &&
                (!canonical || owner == null || owner == submissionId)) {
              controller.add(HermesPromptStored.of(rowId, receipt));
            }
          }
          final failed =
              value('status').toLowerCase() == 'error' ||
              value('error').isNotEmpty;
          final surface = failed
              ? HermesErrorSurface.fromCompletion(
                  payload,
                  sensitiveValues: hermesSentSecrets(this),
                )
              : null;
          // A classified failure's text is its error copy, not an answer,
          // unless Hermes marks it as the partial reply so far.
          final errorCopy = surface != null && !surface.partial;
          // Not sent while it was written, as where the user's Hermes shows none.
          // Then it isn't taken up at all: another server can store this answer.
          final thought = answer.unheardThought(payload['reasoning']);
          if (thought != null && showsThinkingIn(binding.storedId)) {
            controller.add(thought);
          }
          final whole = errorCopy ? null : answer.complete(content);
          if (whole != null) controller.add(HermesFinalOutput(whole));
          // A queued prompt Hermes settled before it ran (cancelled from
          // another app, or sent into the running turn as a steer) gets
          // only this completion: no idle follows while the turn ahead of
          // it runs, so it ends here, leaving the session as it is. A run
          // that was stopped part way reports `cancelled` too, with status
          // `interrupted`: it did run, and its idle settles the turn.
          final outcome = value('outcome').toLowerCase();
          final interrupted = value('status').toLowerCase() == 'interrupted';
          final cutShort = interrupted || failed || outcome == 'cancelled';
          cutShort ? stop.settled() : stop.unheard();
          if (admissionId != null &&
              event.admissionId == admissionId &&
              ((outcome == 'cancelled' && !interrupted) ||
                  outcome == 'steered')) {
            finish(
              error: outcome == 'cancelled'
                  ? const HermesRunError(
                      'Hermes cancelled this message before running it.',
                      code: AnswerErrorCode.cutOff,
                    )
                  : null,
            );
          } else if (failed) {
            finish(
              error: interrupted
                  ? HermesRunError.interrupted(
                      surface: surface,
                      before: answer.beforeError,
                    )
                  : HermesRunError.said(
                      value('error').isEmpty && errorCopy
                          ? content
                          : value('error'),
                      fallback: 'Hermes failed to complete the response.',
                      surface: surface,
                      before: answer.beforeError,
                    ),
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
            _persistPendingQuietly(
              _rememberPendingDecision(
                binding,
                requestId: requestId,
                kind: HermesPendingDesktopDecisionKind.approval,
                prompt: _approvalSummary(payload),
                choices: _desktopDecisionChoices(payload['choices']),
                approval: hermesApprovalTarget(payload),
              ),
            );
            controller.add(
              HermesApprovalRequested(
                approvalId: requestId,
                summary: _approvalSummary(payload),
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
              error: HermesRunError.said(
                value('message'),
                fallback: 'Hermes failed.',
                surface: HermesErrorSurface.fromCompletion(
                  payload,
                  sensitiveValues: hermesSentSecrets(this),
                ),
              ),
            );
          }
      }
    }

    final before = _eventBuffer.activate(activeRuntimeId);
    final hears = follows?.events.followedBy(handleEvent) ?? handleEvent;
    subscription = _rpc.events.listen(hears);
    void reconcileAfterDisconnect() {
      disconnectReconciliationRunning = true;
      droppedAgain = false;
      // A session authority numbers each session's events in an epoch of its own.
      // A gap left by an earlier drop stays open whatever this pass recovers.
      if (missing == null) controller.add(const HermesWordsMissed(missed: true));
      final (seq: replayFrom, epoch: epochBefore, hadGap: gapBefore) =
          missing ??= (
            seq: lastSeq,
            epoch: canonical ? seqDomain?.$2 : replayEpoch,
            hadGap: unrecoveredGap,
          );
      final replayable =
          replayFrom != null &&
          epochBefore != null &&
          seqDomain == (activeRuntimeId, epochBefore);
      // Open until what the socket missed comes back.
      unrecoveredGap = true;
      if (replayable && heldForReplay == null) {
        heldForReplay = Queue<HermesDesktopEvent>();
        heldOverflowed = false;
      }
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
        Object? unreached;
        try {
          final reconciled = await _resumeSnapshot(storedId, refresh: true);
          if (terminal) return;
          var isWhole = false;
          final epochNow = _replayEpochOf(_rpc.readyPayload);
          if (replayable &&
              (canonical || epochNow == epochBefore) &&
              reconciled.binding.runtimeId == activeRuntimeId) {
            final missed = await _replayMissedEvents(
              runtimeId: activeRuntimeId,
              storedId: reconciled.binding.storedId,
              after: replayFrom,
              epoch: epochBefore,
            );
            // Asked again on the next socket.
            if (missed == null && droppedAgain) return;
            if (missed != null) {
              // Nobody told of a turn that ran meanwhile, such as one that waited:
              // the chat is read again for it.
              final others = missed.any(
                (event) =>
                    event.type == 'message.start' &&
                    event.admissionId != null &&
                    event.admissionId != admissionId,
              );
              isWhole = !heldOverflowed && !others;
              if (isWhole) {
                unrecoveredGap = gapBefore;
                // Before what comes back: that can end the turn.
                controller.add(const HermesWordsMissed(missed: false));
              }
              for (final event in missed) {
                if (terminal) break;
                handleEvent(event, replayed: true);
              }
            }
          }
          replayEpoch = epochNow;
          if (heldOverflowed) unrecoveredGap = true;
          missing = null;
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
              final whole =
                  !sessionRunning &&
                  await _hasReplyTo(storedId, text, after: await newestRow);
              finish(error: whole ? null : kHermesAdmissionUnanswered);
              if (!unrecoveredGap) _emitTranscriptChange(storedId);
              return;
            }
            // `unknown`: a restart cut the run off, and Hermes does not know
            // how far it got.
            if (status == 'unknown') {
              finish(error: kHermesUnknownAdmission);
              if (!unrecoveredGap) _emitTranscriptChange(storedId);
              return;
            }
            ended = status == 'terminal';
          }
          reach.back();
          if (!ended) return;
          finish(authoritativeIdle: !sessionRunning);
          if (!unrecoveredGap) _emitTranscriptChange(storedId);
        } catch (error) {
          if (hermesOutOfReach(error)) {
            unreached = error;
            droppedAgain = true;
          } else if (!terminal) {
            // Refused: the turn goes on without us.
            finish(
              error: HermesRunError(
                error.toString(),
                code: AnswerErrorCode.hermesUnsure,
              ),
            );
          }
        } finally {
          // The gateway was not reached, or the socket dropped while this pass
          // ran (its replay or resume cut off): the turn is reconciled again
          // after a wait, rather than left open.
          final again = droppedAgain && !terminal;
          if (again && !await reach.again(until: cancelToken?.whenCancel)) {
            // Too long out of reach: the turn goes on without us. Its chat is
            // read again once Hermes is back, and shows no turn until then.
            _unheardEnds.add(storedId);
            if (hasAuthoritativeState()) {
              _applyAuthoritativeRunning(
                false,
                storedId: binding.storedId,
                runtimeId: binding.runtimeId,
              );
            }
            finish(
              error: HermesRunError(
                '${unreached ?? 'Hermes could not be reached.'}',
                code: AnswerErrorCode.hermesUnsure,
              ),
            );
          }
          disconnectReconciliationRunning = false;
          // A stop ends the turn itself.
          if (again && !terminal && cancelToken?.isCancelled != true) {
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
      // A followed one is ended by [HermesDesktopQueue.stopTurn] alone.
      if (follows != null || hermesTurnIsLeft(cancelToken)) return;
      // Sent before the prompt was answered, it can have come there first: then its
      // answer, whenever it comes, says nothing of the turn. The Stop that follows
      // the prompt does, or the time it has.
      final prompted = promptAcknowledged;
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
        if (prompted) stop.settled();
      } catch (_) {
        if (prompted) stop.unheard();
      }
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

    void accepted() {
      final runs = turnStateFor(storedId) == HermesDesktopTurnState.running;
      _runs.accepted(answer, activeRuntimeId, runs: runs);
      if (hasAuthoritativeState()) {
        _applyAuthoritativeRunning(
          true,
          storedId: binding.storedId,
          runtimeId: binding.runtimeId,
        );
      }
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
      if (!promptAcknowledged && !hermesTurnIsLeft(cancelToken)) {
        await _detachStaged(binding.runtimeId, stagedPaths);
      }
      finish();
    });

    controller.add(HermesResponseCreated(binding.runtimeId));
    if (follows != null) {
      for (final event in follows.events.take()) {
        if (!terminal) handleEvent(event);
      }
      // Other turns' of the session, which nobody shows yet.
      if (terminal) {
        before
            .where((event) => event.admissionId != admissionId)
            .forEach(_eventBuffer.add);
      }
      if (!terminal && follows.socket != _rpc.socketGeneration) {
        reconcileAfterDisconnect();
      }
      return response();
    }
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
        finish(error: HermesRunError(error.toString(), cause: error));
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
        transcriptCut = true;
        await _canonicalMutate(
          binding,
          'rewind',
          {'target_message_id': truncateBeforeRowId},
          pinned: fences,
        );
      } catch (error) {
        transcriptCut =
            transcriptCut &&
            error is HermesDesktopRpcException &&
            error.deliveryAmbiguous;
        DebugLogger.error(
          'rewind-failed',
          scope: 'hermes/desktop/ws',
          data: {'errorType': error.runtimeType.toString()},
        );
        await _detachStaged(binding.runtimeId, stagedPaths);
        finish(
          error: HermesRunError(
            error is StateError ? error.message : error.toString(),
            cause: error,
          ),
        );
        return response();
      }
    }
    Set<String> promptBaseline = const {};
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
      // Left in between, the session would have neither the old turn nor this one.
      bool isOver() =>
          cancelToken?.isCancelled == true &&
          !(transcriptCut && hermesTurnIsLeft(cancelToken));
      if (isOver()) {
        await _detachStaged(binding.runtimeId, stagedPaths);
        throw cancelToken!.cancelError!;
      }
      // A lost submit is recovered by its submission id on the canonical
      // wire; elsewhere by finding the prompt in the transcript.
      promptBaseline = freshSession || canonical
          ? const <String>{}
          : await _matchingPromptMarkers(storedId, text);
      if (isOver()) {
        await _detachStaged(binding.runtimeId, stagedPaths);
        throw cancelToken!.cancelError!;
      }
      eventsBeforePromptAcknowledgement.clear();
      if (freshSession) _freshSessionIds.remove(storedId);
      if (canonical) _retireCanonicalMutations(binding.runtimeId);
      stop.isSent = true;
      final submitted = await submitPrompt();
      // A typed stop phrase ended the session's voice chat: nothing was
      // admitted, so no turn runs and none is waited for.
      if (submitted is Map && submitted['voice_stopped'] == true) {
        stop.settled();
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
      accepted();
      replayEventsBeforeAcknowledgement();
    } catch (error) {
      DebugLogger.error(
        'prompt-submit-failed',
        scope: 'hermes/desktop/ws',
        data: {'errorType': error.runtimeType.toString()},
      );
      // Sent, with no answer that refuses it: whatever is found out below
      // without finding the prompt does not say that Hermes hasn't got it.
      final unsure =
          stop.isSent &&
          !(error is HermesDesktopRpcException && !error.deliveryAmbiguous);
      if (!unsure) stop.settled();
      // Only a lost `prompt.submit` is sent again: a slash edit that lost
      // its answer must not reach the agent as a prompt. Its kept request
      // makes repeating the command apply it once.
      if (canonical &&
          stop.isSent &&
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
            stop.settled();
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
            finish(error: kHermesUnknownAdmission);
            _emitTranscriptChange(storedId);
          } else {
            accepted();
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
      promptUnsure = unsure;
      finish(
        error: HermesRunError(
          error.toString(),
          cause: unsure ? null : error,
          code: unsure ? AnswerErrorCode.hermesUnsure : null,
        ),
      );
    }
    return response();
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
      sensitiveValues: hermesSentSecrets(this),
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
      'approval.request' => _approvalSummary(event.payload),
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
      sensitiveValues: hermesSentSecrets(this),
      profile: _sessionProfiles[storedId],
      approval: hermesApprovalTarget(event.payload),
    );
  }

  /// A clarify question's text, or a locked answer, redacted whole before
  /// the form is parsed, which shortens it.
  String? _redactClarifyText(String text) =>
      hermesRedactPendingDecisionText(text, hermesSentSecrets(this));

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
    ({String kind, String subject, String? access})? approval,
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
    sensitiveValues: hermesSentSecrets(this),
    profile: _sessionProfiles[binding.storedId],
    approval: approval,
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
      // A chat on Automatic follows the gateway's default: only a global
      // write clears a level its session holds (`_set_reasoning`), and the
      // session's own read can't tell a level it holds from the default it
      // inherited. So the default is written back, read just before. A
      // default changed elsewhere (Settings › Hermes Agent) between that
      // read and this write is put back to the one read.
      final global = _object(
        await _rpc.request<Object?>(
          'config.get',
          params: {'key': 'reasoning', ...scope},
        ),
      )['value']?.toString().trim();
      if (global == null || global.isEmpty) {
        throw const FormatException(
          'Hermes did not return its configured reasoning effort.',
        );
      }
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
              FileRefusal(FileRefusalReason.attachedElsewhere),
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
    String? storedSessionId,
    required String approvalId,
    required String choice,
    bool Function()? stillValid,
  }) async {
    if (!const {'once', 'session', 'always', 'deny'}.contains(choice)) {
      throw ArgumentError.value(choice, 'choice');
    }
    if (storedSessionId != null) {
      runId = (await _resume(storedSessionId)).runtimeId;
    }
    await _ensureConnected();
    // A session authority asks approvals as events, by prompt id; elsewhere
    // [approvalId] is the server request's id.
    final taken = _canonical
        ? await _answerCanonicalPrompt(
            runId,
            approvalId,
            value: choice,
            stillValid: stillValid,
          )
        : await _answerServerRequest(runId, approvalId, {
            'choice': choice,
          }, stillValid: stillValid);
    if (!taken) throw const HermesDecisionAlreadySettled();
    await HermesPendingDecisionStore.resolve(
      origin: _origin,
      connectionId: config.connectionId,
      runtimeId: runId,
      requestId: approvalId,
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
    bool Function()? stillValid,
  }) async {
    if (storedSessionId != null) {
      runtimeId = (await _resume(storedSessionId)).runtimeId;
    }
    await _ensureConnected();
    if (kind == HermesDecisionKind.mcpSetup) {
      _sendOnlyIf(stillValid);
      await _answerTaken(
        _administration.respondToConnection(
          runtimeId: runtimeId,
          cardId: requestId,
          approved: value == 'approve',
        ),
      );
    } else if (kind == HermesDecisionKind.clarification) {
      await _answerClarify(
        runtimeId,
        requestId,
        answers: {kHermesSingleClarifyQuestionId: value},
        stillValid: stillValid,
      );
    } else if (_canonical) {
      // A session authority takes a sudo or secret answer only as the
      // request's response, from a socket attached to its session; one
      // whose request is gone settles nothing.
      await _resume(_storedIdForRuntime(runtimeId) ?? runtimeId);
      _sendOnlyIf(stillValid);
      if (!_rpc.answerServerRequest(requestId, {'value': value})) {
        throw StateError('Hermes gateway disconnected.');
      }
    } else if (!await _answerServerRequest(runtimeId, requestId, {
      'value': value,
    }, stillValid: stillValid)) {
      throw const HermesDecisionAlreadySettled();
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
  /// False when Hermes says it had ended (`expired`: answered elsewhere, or
  /// timed out); its saved card goes then too.
  Future<bool> _answerServerRequest(
    String runtimeId,
    String requestId,
    Map<String, Object?> result, {
    bool Function()? stillValid,
  }) async {
    _sendOnlyIf(stillValid);
    final reply = await _answerTaken(_rpc.request<Object?>(
      'request.answer',
      params: {'id': requestId, 'result': result, ..._runtimeScope(runtimeId)},
    ));
    if (reply is! Map || reply['status'] != 'expired') return true;
    await HermesPendingDecisionStore.resolve(
      origin: _origin,
      connectionId: config.connectionId,
      runtimeId: runtimeId,
      requestId: requestId,
    );
    return false;
  }

  /// Answers a whole clarify form: the questions still open, by id (null
  /// skips one). Locked answers stand, as Hermes keeps them.
  Future<void> _runtimeRespondToClarifyForm({
    required String runtimeId,
    String? storedSessionId,
    required String requestId,
    required Map<String, String?> answers,
    bool Function()? stillValid,
  }) async {
    if (storedSessionId != null) {
      runtimeId = (await _resume(storedSessionId)).runtimeId;
    }
    await _ensureConnected();
    // A form Hermes had settled throws HermesDecisionAlreadySettled, its
    // saved card dropped where that was found.
    await _answerClarify(
      runtimeId,
      requestId,
      answers: answers,
      stillValid: stillValid,
    );
    await HermesPendingDecisionStore.resolve(
      origin: _origin,
      connectionId: config.connectionId,
      runtimeId: runtimeId,
      requestId: requestId,
    );
  }
}
