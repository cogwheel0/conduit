part of 'chat_providers.dart';

/// The open chat's watch on the server's tasks: when it asks for them, and
/// what it does once the task of the answer it follows is gone.
extension _ChatMessagesTaskMonitor on ChatMessagesNotifier {
  ActiveChatIds get _activeChats => _ref.read(activeChatIdsProvider.notifier);

  /// Whether [chatId]'s answer ended after the server was [asked] what runs, and before
  /// its words were listened to here, where nothing else says so. It is then over at
  /// once, and the chat is read for the rest of it.
  bool _endedUnheard(String chatId, int asked) {
    if (!_activeChats.endedSince(chatId, asked) || !_hasStreamingAssistant) {
      return false;
    }
    _cancelMessageStream();
    _messages = [
      ..._messages.sublist(0, _messages.length - 1),
      _messages.last.copyWith(isStreaming: false),
    ];
    _scheduleConversationRefreshFromServer(
      chatId,
      source: 'an end before it was followed',
    );
    return true;
  }

  void _ensureRemoteTaskMonitor() {
    if (!_hasOpenWebUiTaskRecoverableTail(
      _ref.read(activeConversationProvider),
    )) {
      _stopRemoteTaskMonitor();
      return;
    }
    final messageId = _messages.last.id;
    if (_remoteTaskMonitorMessageId == messageId) {
      _bindRemoteTaskMonitorWakeups();
      if (_taskStatusTimer == null &&
          !_taskStatusCheckInFlight &&
          _isAppForeground) {
        _scheduleRemoteTaskPoll(Duration.zero);
      }
      return;
    }
    if (_remoteTaskMonitorMessageId != null || _taskStatusTimer != null) {
      _stopRemoteTaskMonitor(retiringMessageId: _remoteTaskMonitorMessageId);
    }

    // Recover aggressively for the first few seconds, then move to a bounded
    // cadence. A one-shot timer allows errors and server-body lag to back off
    // without leaving a fixed one-second radio wake running indefinitely.
    _remoteTaskMonitorMessageId = messageId;
    _remoteTaskFastPollsRemaining =
        ChatMessagesNotifier._remoteTaskFastPollCount;
    _remoteTaskConsecutiveFailures = 0;
    _remoteTaskCompletionMisses = 0;
    _bindRemoteTaskMonitorWakeups();
    _scheduleRemoteTaskPoll(Duration.zero);
  }

  void _scheduleRemoteTaskPoll(Duration delay, {bool replace = false}) {
    if (_disposed || !_isAppForeground || _remoteTaskMonitorMessageId == null) {
      return;
    }
    if (!replace && (_taskStatusTimer?.isActive ?? false)) return;
    _taskStatusTimer?.cancel();
    _taskStatusTimer = Timer(delay, () {
      _taskStatusTimer = null;
      if (!_taskStatusCheckInFlight) {
        unawaited(_syncRemoteTaskStatus());
      }
    });
  }

  void _bindRemoteTaskMonitorWakeups() {
    final socket = _ref.read(socketServiceProvider);
    if (identical(socket, _remoteTaskWakeSocket) &&
        _remoteTaskReconnectSubscription != null) {
      return;
    }
    unawaited(_remoteTaskReconnectSubscription?.cancel());
    _remoteTaskReconnectSubscription = null;
    _remoteTaskWakeSocket = socket;
    if (socket == null) return;
    _remoteTaskReconnectSubscription = socket.onReconnect.listen((_) {
      _wakeRemoteTaskMonitor();
    });
  }

  void _wakeRemoteTaskMonitor() {
    if (_disposed ||
        !_isAppForeground ||
        _remoteTaskMonitorMessageId == null ||
        !_hasOpenWebUiTaskRecoverableTail(
          _ref.read(activeConversationProvider),
        )) {
      return;
    }
    _remoteTaskFastPollsRemaining = math.max(_remoteTaskFastPollsRemaining, 2);
    _remoteTaskConsecutiveFailures = 0;
    _scheduleRemoteTaskPoll(Duration.zero, replace: true);
  }

  void _stopRemoteTaskMonitor({String? retiringMessageId}) {
    _taskStatusTimer?.cancel();
    _taskStatusTimer = null;
    unawaited(_remoteTaskReconnectSubscription?.cancel());
    _remoteTaskReconnectSubscription = null;
    _remoteTaskWakeSocket = null;
    _remoteTaskMonitorMessageId = null;
    _taskStatusCheckInFlight = false;
    _taskStatusGeneration++;
    _remoteTaskFastPollsRemaining = 0;
    _remoteTaskConsecutiveFailures = 0;
    _remoteTaskCompletionMisses = 0;
    _observedRemoteTask = false;
    _tasksDoneGracePolls = 0;
    _unobservedReopenedEmptyPolls = 0;
    _sameCopyReads = 0;
    _lastReadCopy = null;
    _reopenedStreamingMessageId = null;
    _reopenedSocketCatchUpPollsRemaining = 0;
    _awaitingFirstReopenedSocketActivity = false;
    _lastReopenedSnapshotAt = null;
    _clearBoundRemoteMessageId(ownedByMessageId: retiringMessageId);
  }

  void _stopNonTailToolTaskMonitor() {
    _nonTailToolTaskMonitors.clear();
  }

  bool _serverToolCallIsTerminal(
    Conversation conversation, {
    required String messageId,
    required String callId,
  }) {
    final message = conversation.messages
        .where((candidate) => candidate.id == messageId)
        .firstOrNull;
    final output = message?.output;
    if (output == null) return false;
    if (output.any(
      (item) =>
          item['type']?.toString() == 'function_call_output' &&
          item['call_id']?.toString().trim() == callId,
    )) {
      return true;
    }
    final call = output
        .where(
          (item) =>
              item['type']?.toString() == 'function_call' &&
              (item['call_id']?.toString().trim() ??
                      item['id']?.toString().trim()) ==
                  callId,
        )
        .firstOrNull;
    return const {
      'completed',
      'rejected',
      'failed',
      'cancelled',
      'canceled',
      'denied',
      'done',
    }.contains(call?['status']?.toString());
  }

  void _monitorNonTailToolTask({
    required ApiService api,
    required Conversation conversation,
    required String messageId,
    required String callId,
    required List<String> taskIds,
  }) {
    final monitor = Object();
    _nonTailToolTaskMonitors.add(monitor);
    final owner = captureOpenWebUiCompletionOwner(
      _ref,
      chatId: conversation.id,
      api: api,
    );
    final expectedTaskIds = taskIds.toSet();
    final activeChats = _ref.read(activeChatIdsProvider.notifier);
    activeChats.setActive(conversation.id);
    final activationToken = activeChats.activationToken(conversation.id);

    unawaited(() async {
      try {
        var fastPollsRemaining = ChatMessagesNotifier._remoteTaskFastPollCount;
        var consecutiveFailures = 0;
        var hasActiveTask = true;

        while (!_disposed && _nonTailToolTaskMonitors.contains(monitor)) {
          if (!_isAppForeground) {
            await Future<void>.delayed(const Duration(seconds: 3));
            continue;
          }

          try {
            final activeChatId = activeOpenWebUiChatIdForMutation(_ref, owner);
            if (activeChatId == null) return;
            final activeTaskIds = await api.getTaskIdsByChat(activeChatId);
            if (_disposed || !_nonTailToolTaskMonitors.contains(monitor)) {
              return;
            }
            if (activeOpenWebUiChatIdForMutation(_ref, owner) != activeChatId) {
              return;
            }
            hasActiveTask = activeTaskIds.any(expectedTaskIds.contains);

            final serverConversation = await api.getConversation(activeChatId);
            if (_disposed || !_nonTailToolTaskMonitors.contains(monitor)) {
              return;
            }
            if (activeOpenWebUiChatIdForMutation(_ref, owner) != activeChatId) {
              return;
            }
            // A returned task ID can remain absent from the registry for more
            // than one poll, and multiple returned tasks can register in
            // sequence. Only an authoritative terminal call result proves
            // that monitoring can stop while none of them is active.
            final awaitingTaskOrTerminal =
                !hasActiveTask &&
                !_serverToolCallIsTerminal(
                  serverConversation,
                  messageId: messageId,
                  callId: callId,
                );
            if (!awaitingTaskOrTerminal) {
              _adoptServerMessages(
                serverConversation.messages,
                source: 'non-tail tool task poll',
              );
            }
            if (hasActiveTask) {
              updateMessageById(messageId, (message) {
                return message.copyWith(
                  isStreaming: false,
                  metadata: <String, dynamic>{
                    ...?message.metadata,
                    'taskId': taskIds.first,
                    'taskConversationId': activeChatId,
                  },
                );
              });
            } else if (!awaitingTaskOrTerminal) {
              if (activeTaskIds.isEmpty) {
                activeChats.setInactiveIfUnchanged(
                  activeChatId,
                  activationToken,
                );
              }
              schedulePullChatNow(_ref, activeChatId);
              return;
            }

            consecutiveFailures = 0;
            if (fastPollsRemaining > 0) fastPollsRemaining--;
          } catch (error, stack) {
            consecutiveFailures++;
            DebugLogger.error(
              'non-tail-tool-task-poll-failed',
              scope: 'chat/resume',
              error: error,
              stackTrace: stack,
            );
          }

          await Future<void>.delayed(
            debugRemoteTaskPollDelayForTesting(
              fastPollsRemaining: fastPollsRemaining,
              consecutiveFailures: consecutiveFailures,
              consecutiveCompletionMisses: 0,
              hasActiveTask: hasActiveTask,
            ),
          );
        }
      } finally {
        _nonTailToolTaskMonitors.remove(monitor);
      }
    }());
  }

  /// Follows another person's newer reply, still running, that the copy just
  /// taken ends on.
  void _followOthersNewerReply() {
    if (_tailIsAnotherPersons &&
        _remoteTaskMonitorMessageId != _messages.last.id) {
      _engageReopenedTailMonitor(_messages.last.id);
    }
  }

  /// Whether the followed answer has ended is read from the chat itself, as
  /// its task list keeps failing.
  Future<void> _endByServerCopyAlone(
    ApiService api,
    OpenWebUiCompletionOwner owner,
  ) async {
    final generation = _taskStatusGeneration;
    final read = await _refreshReopenedStreamFromServer(
      api: api,
      owner: owner,
      expectedLocalMessageId: _reopenedStreamingMessageId ?? _messages.last.id,
      streaming: null,
      source: 'poll without a task list',
      onlyOnceStill: true,
      persist: true,
    );
    if (!read ||
        _disposed ||
        generation != _taskStatusGeneration ||
        activeOpenWebUiChatIdForMutation(_ref, owner) == null) {
      return;
    }
    if (_hasStreamingAssistant) {
      _followOthersNewerReply();
      return;
    }
    _cancelMessageStream();
    _activeChats.answerEnded(owner.chatId);
    _recheckEarlierAnswers();
    unawaited(_takeStoredCopyThatGoesOn(owner));
  }

  Future<void> _syncRemoteTaskStatus({bool scheduleNext = true}) async {
    if (_taskStatusCheckInFlight) {
      return;
    }
    final activeConversation = _ref.read(activeConversationProvider);
    if (!_hasOpenWebUiTaskRecoverableTail(activeConversation)) {
      _stopRemoteTaskMonitor();
      return;
    }

    final api = _ref.read(apiServiceProvider);
    if (api == null || activeConversation == null) {
      _stopRemoteTaskMonitor();
      return;
    }
    final owner = captureOpenWebUiCompletionOwner(
      _ref,
      chatId: activeConversation.id,
      api: api,
    );
    final generation = _taskStatusGeneration;
    if (activeOpenWebUiChatIdForMutation(_ref, owner) == null) return;

    _taskStatusCheckInFlight = true;
    var hasActiveTasks = false;
    var taskLookupSucceeded = false;
    var completionNeedsRetry = false;
    var completionGraceActive = false;
    try {
      // The answers this lookup is for, before it is answered.
      final answersBeforeLookup = _answersThisAccountRuns();
      final activation = _activeChats.activationToken(activeConversation.id);
      // Check both task status and server message state
      final taskIds = await api.getTaskIdsByChat(activeConversation.id);
      taskLookupSucceeded = true;
      if (generation != _taskStatusGeneration ||
          activeOpenWebUiChatIdForMutation(_ref, owner) == null) {
        return;
      }
      hasActiveTasks = taskIds.isNotEmpty;
      final reopenedTail = _isReopenedStreamingTail;
      // Another person's reply is not finished by this account's list being
      // empty: the server's copy of it decides, below.
      final othersReply = _tailIsAnotherPersons;

      if (hasActiveTasks) {
        _observedRemoteTask = true;
        _unobservedReopenedEmptyPolls = 0;
      } else if (reopenedTail && !_observedRemoteTask) {
        _unobservedReopenedEmptyPolls++;
      } else {
        _unobservedReopenedEmptyPolls = 0;
      }

      // A reopened checkpoint may have completed before this process observed
      // any task. If the initial task lookup failed, require two consecutive
      // empty registry observations before treating that checkpoint as done.
      // This retains eventual settlement without racing task registration.
      final tasksDone =
          !othersReply &&
          !hasActiveTasks &&
          (_observedRemoteTask ||
              (reopenedTail &&
                  _unobservedReopenedEmptyPolls >
                      ChatMessagesNotifier._unobservedReopenedEmptyPollGrace));
      DebugLogger.log(
        'Remote task recovery status',
        scope: 'chat/resume',
        data: {
          'chatId': activeConversation.id,
          'messageId': _messages.last.id,
          'active': hasActiveTasks,
          'reopened': reopenedTail,
          'protected': this._shouldProtectLocalStreamingState,
        },
      );

      // Feature C race guard: when a socket resume stream still owns this chat
      // (protection holds), let its own `done` finalize win. Defer the poll's
      // force-adoption for a short grace window so we never double-finalize the
      // same message. The window starts the first poll that sees `tasksDone`
      // while protected; once it elapses (or protection drops) the poll resumes
      // as the authoritative recovery finalizer below.
      if (tasksDone && this._shouldProtectLocalStreamingState) {
        _tasksDoneGracePolls++;
      } else {
        _tasksDoneGracePolls = 0;
      }
      final socketResumeGraceActive =
          this._shouldProtectLocalStreamingState &&
          _tasksDoneGracePolls > 0 &&
          _tasksDoneGracePolls <=
              ChatMessagesNotifier._tasksDoneSocketGracePolls;
      completionGraceActive = socketResumeGraceActive;
      final now = clock.now();
      final protectedResumeNeedsSnapshot =
          reopenedTail &&
          this._shouldProtectLocalStreamingState &&
          (_reopenedSocketCatchUpPollsRemaining > 0 ||
              ((_lastStreamingActivity == null ||
                      now.difference(_lastStreamingActivity!) >=
                          ChatMessagesNotifier._reopenedSocketStallThreshold) &&
                  (_lastReopenedSnapshotAt == null ||
                      now.difference(_lastReopenedSnapshotAt!) >=
                          ChatMessagesNotifier._reopenedSocketStallThreshold)));
      final unprotectedResumeNeedsSnapshot =
          reopenedTail &&
          !this._shouldProtectLocalStreamingState &&
          (_lastReopenedSnapshotAt == null ||
              now.difference(_lastReopenedSnapshotAt!) >=
                  ChatMessagesNotifier._reopenedSocketStallThreshold);

      // Resume case: reconcile the complete authoritative branch while the
      // server task runs. A reattached socket only sees future events, so its
      // transport protection must not suppress snapshots that fill the gap
      // accumulated while another chat (or no app process) owned the screen.
      // Another person's reply is left to the branch below: a task of this
      // account's in the chat says nothing of whether theirs runs.
      if (_hasStreamingAssistant &&
          hasActiveTasks &&
          !othersReply &&
          (unprotectedResumeNeedsSnapshot || protectedResumeNeedsSnapshot)) {
        final expectedMessageId =
            _reopenedStreamingMessageId ?? _messages.last.id;
        if (this._shouldProtectLocalStreamingState &&
            _reopenedSocketCatchUpPollsRemaining > 0) {
          // Consume the finite catch-up budget on attempt, even when the
          // fetched snapshot cannot bind to the local assistant branch.
          _reopenedSocketCatchUpPollsRemaining--;
        }
        await _refreshReopenedStreamFromServer(
          api: api,
          owner: owner,
          expectedLocalMessageId: expectedMessageId,
          streaming: true,
          source: 'active task poll',
        );
        if (_disposed ||
            generation != _taskStatusGeneration ||
            activeOpenWebUiChatIdForMutation(_ref, owner) == null) {
          return;
        }
      }

      // Another person's reply, whatever tasks this account runs in the chat:
      // it runs on, or is done, as the server's copy of it says, as Open
      // WebUI's web client takes it. Asked no more often than a stalled
      // resume is.
      if (_hasStreamingAssistant &&
          othersReply &&
          (_lastReopenedSnapshotAt == null ||
              now.difference(_lastReopenedSnapshotAt!) >=
                  ChatMessagesNotifier._reopenedSocketStallThreshold)) {
        final expectedMessageId =
            _reopenedStreamingMessageId ?? _messages.last.id;
        final followed = await _refreshReopenedStreamFromServer(
          api: api,
          owner: owner,
          expectedLocalMessageId: expectedMessageId,
          streaming: null,
          source: 'another person\'s reply poll',
        );
        if (_disposed ||
            generation != _taskStatusGeneration ||
            activeOpenWebUiChatIdForMutation(_ref, owner) == null) {
          return;
        }
        if (followed && !_hasStreamingAssistant) {
          _cancelMessageStream();
          _activeChats.answerEnded(owner.chatId);
          schedulePullChatNow(_ref, owner.chatId);
          _recheckEarlierAnswers();
          unawaited(_takeStoredCopyThatGoesOn(owner));
        } else if (followed) {
          _followOthersNewerReply();
        }
      }

      // Secondary check: fetch conversation from server and compare message state.
      // This catches cases where the done signal was missed AND syncs any missed
      // content. Only runs when tasks have genuinely completed (were observed and
      // are now gone). We intentionally avoid any timed fallback checks here
      // because they conflict with legitimate slow task registration scenarios
      // like web search, which can take a long time to start on the server.
      // Note: If a socket connection silently fails before tasks complete, the
      // user can cancel via the stop button or navigate away to recover.
      //
      // Feature C: while the socket resume grace window is active, skip the
      // force-adoption so the socket's own `done` finalize wins (avoids a
      // double-finalize / content flicker race). After the window elapses (or
      // if the socket silently died and dropped protection) the poll resumes as
      // the authoritative recovery finalizer.
      if (_hasStreamingAssistant && tasksDone && !socketResumeGraceActive) {
        final expectedMessageId =
            _reopenedStreamingMessageId ?? _messages.last.id;
        final reconciled = await _refreshReopenedStreamFromServer(
          api: api,
          owner: owner,
          expectedLocalMessageId: expectedMessageId,
          streaming: false,
          source: 'completed task poll',
          persist: true,
        );
        if (generation != _taskStatusGeneration ||
            activeOpenWebUiChatIdForMutation(_ref, owner) == null) {
          return;
        }
        if (reconciled) {
          // The polled answer may carry the server's id by now, which the
          // stream's binding holds until it is cancelled.
          final polledRemoteId = _boundRemoteMessageId;
          _cancelMessageStream();
          _activeChats.setInactiveIfUnchanged(owner.chatId, activation);
          // The account runs no task in the chat any more: answers a server
          // restart cut off are finished, as on open. Only those the lookup
          // was made for and the polled answer itself; the rest of the final
          // copy, which may first show the answer's comparison unfinished or
          // one another session started since, is checked by a fresh lookup.
          _finishAnswersWithoutTask(<String>{
            ...answersBeforeLookup,
            expectedMessageId,
            ?polledRemoteId,
          });
          _recheckEarlierAnswers();
          unawaited(_takeStoredCopyThatGoesOn(owner));
        } else {
          completionNeedsRetry = true;
        }
      }
    } catch (err, stack) {
      final lookupFailed = !taskLookupSucceeded;
      // Any failure in the iteration, including authoritative transcript
      // reconciliation after a successful task lookup, should cool the monitor
      // down rather than re-entering the steady cadence.
      taskLookupSucceeded = false;
      DebugLogger.error(
        'remote-task-poll-failed',
        scope: 'chat/resume',
        error: err,
        stackTrace: stack,
      );
      if (lookupFailed &&
          _remoteTaskConsecutiveFailures >= 2 &&
          _isReopenedStreamingTail &&
          generation == _taskStatusGeneration &&
          activeOpenWebUiChatIdForMutation(_ref, owner) != null) {
        await _endByServerCopyAlone(api, owner);
      }
    } finally {
      if (generation == _taskStatusGeneration) {
        _taskStatusCheckInFlight = false;
        if (taskLookupSucceeded) {
          _remoteTaskConsecutiveFailures = 0;
          _remoteTaskCompletionMisses = completionNeedsRetry
              ? _remoteTaskCompletionMisses + 1
              : 0;
        } else {
          _remoteTaskConsecutiveFailures++;
        }
        if (scheduleNext &&
            _remoteTaskMonitorMessageId != null &&
            _hasOpenWebUiTaskRecoverableTail(
              _ref.read(activeConversationProvider),
            )) {
          final delay = completionGraceActive
              ? const Duration(seconds: 1)
              : debugRemoteTaskPollDelayForTesting(
                  fastPollsRemaining: _remoteTaskFastPollsRemaining,
                  consecutiveFailures: _remoteTaskConsecutiveFailures,
                  consecutiveCompletionMisses: _remoteTaskCompletionMisses,
                  hasActiveTask: hasActiveTasks,
                );
          if (_remoteTaskConsecutiveFailures == 0 &&
              _remoteTaskCompletionMisses == 0 &&
              _remoteTaskFastPollsRemaining > 0) {
            _remoteTaskFastPollsRemaining--;
          }
          _scheduleRemoteTaskPoll(delay, replace: true);
        }
      }
    }
  }
}
