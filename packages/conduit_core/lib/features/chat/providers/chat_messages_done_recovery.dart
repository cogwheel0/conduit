part of 'chat_providers.dart';

/// Whether an answer of [userId]'s that the server's copy [chat] ends with, one
/// of its comparison's included, is not done.
bool answersUnfinished(Conversation chat, String? userId) {
  final tail = chat.messages.lastOrNull;
  if (tail == null || tail.role != 'assistant') return false;
  final others = tail.metadata?[kMessageUnfinishedAnswersMetadataKey];
  return {
    if (_ChatMessagesDoneRecovery._serverReportsRunning(tail)) tail.id,
    if (others is List) ...others.whereType<String>(),
  }.any(
    (id) => _ChatMessagesDoneRecovery._isThisAccounts(
      _ChatMessagesDoneRecovery._answerAuthor(tail, id, chat.userId),
      userId,
    ),
  );
}

/// A page's look for an answer that runs in the chat it opened, while it is out.
final _answerLooks = Expando<Future<void>>();

/// Has [page] show [copy], the server's with an answer that is not done, and
/// follow that answer as opening the chat on it does, unless it does already.
Future<void> followAnswerIn(
  ChatMessagesNotifier page,
  Conversation copy,
) async {
  await _answerLooks[page];
  if (page._disposed ||
      page._shouldProtectLocalStreamingState ||
      page._isResumeStreamingActive) {
    return;
  }
  page._ref.read(activeConversationProvider.notifier).set(copy);
  await page._detectActiveOnOpen(copy);
}

/// A server's copy of a followed answer that was read this often in a row as it is,
/// beside the same text here, is not being written any more.
const _stillCopyReads = 3;

/// How the open chat finishes an answer whose end it did not see: one the
/// server stopped in the middle of, or one still running when the chat was
/// opened again.
extension _ChatMessagesDoneRecovery on ChatMessagesNotifier {
  /// Checks again whether an earlier turn's answers a restart cut off can be
  /// finished, for each new copy of the open chat: a check this visit made
  /// may have failed, or found a task that has since ended, such as the
  /// reply to a later prompt, which the copy now holds. A reply of this
  /// account's still streaming at the end is the task monitor's to follow.
  /// Another person's runs under a task this account's list never shows, so
  /// it does not hold the check up.
  void _recheckEarlierAnswers() {
    final active = _ref.read(activeConversationProvider);
    if (active == null) return;
    final tail = _messages.lastOrNull;
    final userId = _ref.read(currentUserProvider2)?.id;
    if (tail != null && tail.isStreaming && tail.isWrittenBy(userId)) return;
    unawaited(_finishEarlierAnswersWithoutTask(active));
  }

  /// Whether the visible tail can be recovered through OpenWebUI's task API.
  ///
  /// Storage and transport are independent: a Hermes/direct turn may live in
  /// an OpenWebUI-backed chat, but its lifecycle remains owned by that provider
  /// and must never start an OpenWebUI task poll. A null transport marker is a
  /// normal OpenWebUI preseed/resume shape and therefore remains eligible.
  /// Finishes the answers of this account that the server still reports as
  /// not done while it runs no task of the account's for the chat.
  ///
  /// Open WebUI 0.12.5 marks a reply `done: false` itself when it starts and
  /// done when it ends, so a reply cut off by a server restart is never done.
  /// Its web client takes such replies as finished once no task runs, and so
  /// does this: a multi-model answer would otherwise show as still being
  /// written for good. Another person's reply in a shared chat may be running
  /// under their task, which this account's task list does not show.
  ///
  /// [ids] are the answers the task lookup was made for; an answer that shows
  /// up while it is answered may run under a task that started since, and
  /// waits for the next check.
  ///
  /// While a regeneration prepares, which gives up on a page that changes
  /// under it, they are only noted: [whileRegenerationPrepares] shows them.
  void _finishAnswersWithoutTask([Iterable<String>? ids]) {
    // Still this account's now: a copy that came in meanwhile may name
    // another owner for an answer that named no author.
    final current = _answersThisAccountRuns();
    _answersFinishedWithoutTask.addAll(
      ids == null ? current : ids.where(current.toSet().contains),
    );
    if (!_regenerationPreparesHere) _showAnswersFinishedHere();
  }

  /// Once a regeneration has prepared. A look at the chat's tasks that ends
  /// while its answer starts finishes nothing, and one that gave up brings no
  /// stored copy to look again.
  void _lookAgainAtEarlierAnswers() {
    _showAnswersFinishedHere();
    _recheckEarlierAnswers();
  }

  void _showAnswersFinishedHere() {
    final next = _withoutAnswersFinishedHere(_messages);
    if (!identical(next, _messages)) _messages = next;
  }

  /// The answers the server reports as not done that ran under this
  /// account's tasks, so that none running means they are finished. In a
  /// shared chat another person's answer may run under their task, which
  /// this account's list omits: each answer goes by its own author.
  ///
  /// With [inMessage], only that message's comparison. With
  /// [beforeLastTurn], only the turns before the answers that end the list.
  List<String> _answersThisAccountRuns({
    String? inMessage,
    bool beforeLastTurn = false,
  }) {
    final userId = _ref.read(currentUserProvider2)?.id;
    // A message that names no author is the chat owner's, as the web client
    // takes it.
    final owner = _ref.read(activeConversationProvider)?.userId;
    final outbox = _outboxAnswers(_ref);
    var end = _messages.length;
    if (beforeLastTurn) {
      while (end > 0 && _messages[end - 1].role == 'assistant') {
        end -= 1;
      }
    }
    return <String>[
      for (final message in _messages.take(end))
        if (inMessage == null || message.id == inMessage)
          if (message.metadata?[kMessageUnfinishedAnswersMetadataKey]
              case final List<Object?> unfinished)
            for (final id in unfinished.whereType<String>())
              if (_isThisAccounts(_answerAuthor(message, id, owner), userId) &&
                  // Its request in the outbox says when it ends, or Hermes.
                  (inMessage != null || !outbox.containsKey(id)) &&
                  !_ref.read(_hermesKeptAnswersProvider).keeps(id))
                id,
    ];
  }

  /// Who wrote answer [id] of [message]'s comparison: the list names only
  /// the authors the server gave, and another answer that names none is the
  /// owner's, whoever wrote the one shown.
  static String? _answerAuthor(ChatMessage message, String id, String? owner) {
    final authors =
        message.metadata?[kMessageUnfinishedAnswerAuthorsMetadataKey];
    final named = authors is Map ? authors[id] : null;
    if (named is String) return named;
    return id == message.id ? message.authorUserId ?? owner : owner;
  }

  static bool _isThisAccounts(String? author, String? userId) =>
      author == null || userId == null || author == userId;

  /// Whether [answer] is this account's, an answer that names no author
  /// being the chat owner's, as in [_answersThisAccountRuns]: only then does
  /// no task of this account's mean the server stopped in the middle of it.
  bool _isThisAccountsAnswer(ChatMessage answer) => _isThisAccounts(
    _answerAuthor(
      answer,
      answer.id,
      _ref.read(activeConversationProvider)?.userId,
    ),
    _ref.read(currentUserProvider2)?.id,
  );

  /// Finishes answers of an earlier turn that the server still reports as
  /// not done once the chat runs no task of this account's: a chat whose
  /// last message is not an answer, say a prompt sent after a comparison a
  /// server restart cut off, has nothing for [_detectActiveOnOpen] to resume.
  /// The chat's tasks are asked for only when such answers show.
  Future<void> _finishEarlierAnswersWithoutTask(
    Conversation conversation,
  ) async {
    // A copy of the chat that arrives while its tasks are asked for is
    // checked once that ask is done, whatever it finds.
    if (_earlierAnswersCheckFor == conversation.id) {
      _earlierAnswersRecheckQueued = true;
      return;
    }
    // Asked only for answers this account's tasks ran: another person's in a
    // shared chat stays as the server has it whatever this account runs.
    // While a reply streams at the end, its turn is the task monitor's: an
    // answer of this account's in it may have started on another client and
    // be stored before its task is listed. Only earlier turns are asked about.
    final eligible = _answersThisAccountRuns(
      beforeLastTurn: _messages.lastOrNull?.isStreaming ?? false,
    );
    if (!_conversationUsesOpenWebUiContext(conversation) ||
        this._shouldProtectLocalStreamingState ||
        eligible.isEmpty) {
      return;
    }
    final chatId = conversation.id;
    // The chat's listing as active is not asked: it may be another person's
    // task in a shared chat, or one a missed event left behind, and the
    // server's list of this account's own tasks is what decides for its own
    // answers.
    final api = _readApiServiceOrNull(_ref);
    if (api is! ApiService) return;
    final owner = captureOpenWebUiCompletionOwner(
      _ref,
      chatId: chatId,
      api: api,
    );
    if (activeOpenWebUiChatIdForMutation(_ref, owner) == null) return;
    _earlierAnswersCheckFor = chatId;
    _earlierAnswersRecheckQueued = false;
    final kept = _ref.read(_hermesKeptAnswersProvider);
    try {
      final List<String> taskIds;
      try {
        taskIds = await api.getTaskIdsByChat(chatId);
      } catch (_) {
        // Unknown: the answers stay as the server has them until the chat's
        // next copy checks again.
        return;
      }
      await kept.whenRead();
      if (taskIds.isNotEmpty ||
          _disposed ||
          activeOpenWebUiChatIdForMutation(_ref, owner) == null ||
          this._shouldProtectLocalStreamingState) {
        return;
      }
      _finishAnswersWithoutTask(eligible);
    } finally {
      if (_earlierAnswersCheckFor == chatId) {
        _earlierAnswersCheckFor = null;
        if (_earlierAnswersRecheckQueued && !_disposed) {
          _earlierAnswersRecheckQueued = false;
          _recheckEarlierAnswers();
        }
      }
    }
  }

  /// Stores the answers [ids], just stopped here, finished and as they are
  /// shown. A comparison's are stored with their turn.
  ///
  /// The server saves a stopped answer itself, and a pull brings that. Until
  /// one does, the stored row still has the answer running, without the text
  /// that streamed, and the screen would take that with any write to the chat:
  /// a call's voice writes to it right after it stopped a request.
  ///
  /// It is no edit, so the pull replaces it. It is marked as stopped here, the
  /// server not having taken the Stop yet: if it becomes one, as what the voice
  /// said is added, its push leaves the server's copy as it is until then.
  /// A write that failed stays owed ([settlePendingStoppedAnswers]).
  Future<bool> _storeStoppedEnds(Iterable<String> ids) async {
    if (ids.isEmpty) return true;
    // On screen at once: its request can still go out before the stop reaches
    // it, and would show the answer running again.
    _messages = [
      for (final message in _messages)
        if (ids.contains(message.id) &&
            message.metadata?[kMessageModelIdxMetadataKey] is! int)
          message.copyWith(
            metadata: {...?message.metadata, kSettledHereMetadataKey: true},
          )
        else
          message,
    ];
    final target = _endedAnswersTarget([
      for (final message in _messages)
        if (ids.contains(message.id) &&
            !message.isStreaming &&
            message.metadata?[kMessageModelIdxMetadataKey] is! int)
          message,
    ]);
    if (target == null) return true;
    final _OwedStoppedAnswers(:db, :answers) = target;
    try {
      await _withChatNow(db, target.locks, target.chatId, (chatId) async {
        for (final answer in answers) {
          final stored = await db.messagesDao.getMessage(chatId, answer.id);
          if (stored == null) continue;
          final current = _payloadOf(stored);
          if (current['done'] == true) continue;
          await db.messagesDao.upsertLocalEcho(
            _endedAnswerRow(
              stored,
              current,
              _neverCutShort(answer, stored, current),
              stoppedHere: true,
            ),
            keepDirty: true,
          );
        }
      });
      return true;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'stopped-end-not-stored',
        scope: 'chat/providers',
        error: error,
        stackTrace: stackTrace,
        data: {'chatId': target.chatId},
      );
      _owedStoppedAnswers.add(target..stopAccepted = false);
      return false;
    }
  }

  /// Stores [ended], answers that may still be written, as they are shown: on
  /// this device alone, with nothing queued for the server.
  Future<void> _storeUnknownEnd(_OwedStoppedAnswers ended) async {
    try {
      await _withChatNow(ended.db, ended.locks, ended.chatId, (chatId) async {
        for (final answer in ended.answers) {
          final stored = await ended.db.messagesDao.getMessage(
            chatId,
            answer.id,
          );
          if (stored == null) continue;
          final current = _payloadOf(stored);
          // Finished by now, unless that too is only this device's word.
          final metadata = current['metadata'];
          final doubted =
              metadata is Map && metadata[kEndUnknownMetadataKey] == true;
          if (current['done'] == true && !doubted) continue;
          await ended.db.messagesDao.upsertLocalEcho(
            _endedAnswerRow(
              stored,
              current,
              _neverCutShort(answer, stored, current),
              stoppedHere: false,
            ),
            keepDirty: true,
          );
        }
      });
    } catch (error, stackTrace) {
      DebugLogger.error(
        'unknown-end-not-stored',
        scope: 'chat/providers',
        error: error,
        stackTrace: stackTrace,
        data: {'chatId': ended.chatId},
      );
    }
  }

  /// [messages] with the answers finished here no longer listed as
  /// unfinished; [messages] itself when none was.
  List<ChatMessage> _withoutAnswersFinishedHere(List<ChatMessage> messages) {
    if (_answersFinishedWithoutTask.isEmpty) return messages;
    var changed = false;
    final next = <ChatMessage>[
      for (final message in messages)
        switch (message.metadata?[kMessageUnfinishedAnswersMetadataKey]) {
          final List<Object?> unfinished
              when unfinished.any(_answersFinishedWithoutTask.contains) =>
            () {
              changed = true;
              final left = [
                for (final id in unfinished)
                  if (!_answersFinishedWithoutTask.contains(id)) id,
              ];
              return message.copyWith(
                // The answer shown is finished too when it is one of these;
                // another person's live answer runs on.
                isStreaming:
                    !_answersFinishedWithoutTask.contains(message.id) &&
                    message.isStreaming,
                metadata: <String, dynamic>{...message.metadata!}
                  ..remove(kMessageUnfinishedAnswersMetadataKey)
                  ..addAll({
                    if (left.isNotEmpty)
                      kMessageUnfinishedAnswersMetadataKey: left,
                  }),
              );
            }(),
          _ => message,
        },
    ];
    return changed ? next : messages;
  }

  bool _hasOpenWebUiTaskRecoverableTail(
    Conversation? conversation, {
    bool requireStreaming = true,
  }) {
    if (_messages.isEmpty ||
        _messages.last.role != 'assistant' ||
        (requireStreaming && !_messages.last.isStreaming) ||
        // It waits to be sent: a task the chat runs is an earlier answer's.
        _outboxAnswers(_ref)[_messages.last.id] == AnswerState.waiting ||
        !_conversationUsesOpenWebUiContext(conversation)) {
      return false;
    }
    final transport = _messages.last.metadata?['transport'];
    return transport != kDirectTransport && transport != kHermesTransport;
  }

  bool get _isReopenedStreamingTail =>
      _reopenedStreamingMessageId != null &&
      _messages.isNotEmpty &&
      _messages.last.role == 'assistant' &&
      _messages.last.isStreaming &&
      (_messages.last.id == _reopenedStreamingMessageId ||
          _messages.last.id == _boundRemoteMessageId);

  /// When a chat is opened that is still generating on the server, mark its
  /// last assistant message as streaming so the typing indicator + remote-task
  /// monitor engage. The server never sends `isStreaming`, so a reopened
  /// in-flight chat would otherwise render as an empty/partial response.
  Future<void> _detectActiveOnOpen(Conversation conversation) {
    final look = _lookForActiveOnOpen(conversation);
    _answerLooks[this] = look;
    return look;
  }

  Future<void> _lookForActiveOnOpen(Conversation conversation) async {
    final chatId = conversation.id;
    if (_disposed || isTemporaryChat(chatId)) return;
    if (!_hasOpenWebUiTaskRecoverableTail(
      conversation,
      requireStreaming: false,
    )) {
      await _finishEarlierAnswersWithoutTask(conversation);
      return;
    }
    // A genuine local stream owns this chat. A restored `isStreaming` value,
    // however, is only a crash/switch checkpoint and must be verified.
    if (this._shouldProtectLocalStreamingState || _messages.isEmpty) {
      return;
    }
    final openedTail = _messages.last;
    if (openedTail.role != 'assistant') return;
    final openedMessageId = openedTail.id;
    final openedAsStreaming = openedTail.isStreaming;
    final openedUnfinished = _serverReportsRunning(openedTail);

    // Fast path: the active-chats set (populated by ActiveChatsSync) may already
    // know. Otherwise ask the server's task registry directly. Either way we
    // try to capture an active task id so the resumed message carries stoppable
    // task metadata (stop/delete can then cancel the server task, not just the
    // local subscription).
    final apiValue = _readApiServiceOrNull(_ref);
    if (apiValue is! ApiService) return;
    final api = apiValue;
    final owner = captureOpenWebUiCompletionOwner(
      _ref,
      chatId: chatId,
      api: api,
    );
    if (activeOpenWebUiChatIdForMutation(_ref, owner) == null) return;
    String? resumeTaskId;
    final kept = _ref.read(_hermesKeptAnswersProvider);
    // The answers the lookup below is for: one that shows up meanwhile may
    // run under a task that started since.
    final eligible = _answersThisAccountRuns();
    final asked = _activeChats.mark();
    final activation = _activeChats.activationToken(chatId);
    var isActive = activation != null;
    if (!isActive) {
      try {
        final taskIds = await api.getTaskIdsByChat(chatId);
        if (activeOpenWebUiChatIdForMutation(_ref, owner) == null) return;
        isActive = taskIds.isNotEmpty;
        resumeTaskId = taskIds.isNotEmpty ? taskIds.first : null;
      } catch (_) {
        // Keep a restored checkpoint recoverable while offline. A later monitor
        // poll will retry both the task registry and authoritative transcript.
        if (openedAsStreaming &&
            _stillOwnsReopenedTail(owner, openedMessageId)) {
          _engageReopenedTailMonitor(openedMessageId);
        }
        return;
      }
    } else {
      // Already known-active; best-effort task-id fetch for stoppable metadata.
      try {
        final taskIds = await api.getTaskIdsByChat(chatId);
        if (activeOpenWebUiChatIdForMutation(_ref, owner) == null) return;
        resumeTaskId = taskIds.isNotEmpty ? taskIds.first : null;
        // This account's tasks leave out another person's.
        if (taskIds.isEmpty && !_tailIsAnotherPersons) {
          _activeChats.setInactiveIfUnchanged(chatId, activation);
          isActive = _activeChats.activationToken(chatId) != null;
        }
      } catch (_) {
        // Best-effort only; resume still proceeds without a task id.
      }
    }

    // Read by now, and not waited for before: an answer that starts meanwhile is no
    // checkpoint. How one ends that Hermes writes, only Hermes says.
    await kept.whenRead();
    if (_disposed ||
        kept.keeps(openedMessageId) ||
        !_stillOwnsReopenedTail(owner, openedMessageId) ||
        this._shouldProtectLocalStreamingState) {
      return;
    }
    // It ended after the tasks were asked for: that one runs is older.
    if (isActive &&
        (openedUnfinished && !_serverReportsRunning(_messages.last) ||
            _activeChats.endedSince(chatId, asked))) {
      return;
    }

    if (!isActive) {
      // An answer of this account's that the server keeps not done, with no
      // task, shown finished because nothing marked it running: the server
      // stopped in the middle of it, and the final fetch below settles it as
      // cut off. One waiting on a saved prompt is not.
      // Nor does one stored here as perhaps still being written: the server is
      // asked how it stands, and it stays as it is while that can't be read.
      final endUnknown =
          !openedAsStreaming &&
          openedTail.metadata?[kEndUnknownMetadataKey] == true;
      final cutOffAsOpened =
          !openedAsStreaming &&
          _isThisAccountsAnswer(openedTail) &&
          (endUnknown ||
              openedTail.metadata?[kMessageServerUnfinishedMetadataKey] ==
                  true) &&
          findPendingOpenWebUiToolPrompt([openedTail]) == null;
      final settlesThroughFetch = openedAsStreaming || cutOffAsOpened;
      // A restored streaming tail settles through the final fetch below:
      // finished first, it would leave nothing to retry that fetch should it
      // fail. Its answers are finished once the fetch succeeds.
      _finishAnswersWithoutTask(
        settlesThroughFetch
            ? eligible.where((id) => id != openedMessageId)
            : eligible,
      );
      if (!settlesThroughFetch) {
        _reopenedStreamingMessageId = null;
        _stopRemoteTaskMonitor();
        return;
      }

      // The app may have closed after the server task completed but before the
      // local checkpoint was finalized. Zero tasks is therefore a terminal
      // signal for an already-streaming restored tail: fetch the final branch
      // instead of waiting forever for a task this process never observed.
      // Another person's reply runs under a task this account's list never
      // shows: it runs on, or is done, as the server's copy of it says.
      final othersReply = !openedTail.isWrittenBy(
        _ref.read(currentUserProvider2)?.id,
      );
      final reconciled = await _refreshReopenedStreamFromServer(
        api: api,
        owner: owner,
        expectedLocalMessageId: openedMessageId,
        streaming: othersReply ? null : false,
        source: 'cold-open completion',
        persist: true,
      );
      if (reconciled && othersReply && _hasStreamingAssistant) {
        // The reply that runs may be a newer one of theirs that the copy ends
        // on: the monitor follows the reply shown.
        _engageReopenedTailMonitor(_messages.last.id);
        return;
      }
      if (reconciled) {
        final reopenedRemoteId = _boundRemoteMessageId;
        _cancelMessageStream();
        // The reopened answer itself; the rest of its comparison, which the
        // final copy may first show, is checked by a fresh lookup, since an
        // answer in it may have started after this one.
        _finishAnswersWithoutTask(<String>{
          ...eligible,
          openedMessageId,
          ?reopenedRemoteId,
        });
        _recheckEarlierAnswers();
        unawaited(_takeStoredCopyThatGoesOn(owner));
      } else if (_stillOwnsReopenedTail(owner, openedMessageId) &&
          (_hasStreamingAssistant || cutOffAsOpened && !endUnknown)) {
        // Its copy could not be read: it is read again on the task checks'
        // schedule, as an answer restored running is, rather than settled
        // with this device's copy, which may hold less than the server's.
        if (!_hasStreamingAssistant) {
          _messages = [
            ..._messages.sublist(0, _messages.length - 1),
            _messages.last.copyWith(isStreaming: true),
          ];
        }
        _engageReopenedTailMonitor(openedMessageId);
      }
      return;
    }

    // Rebase the entire active branch before attaching live deltas. Copying
    // only the assistant body leaves stale/missing user and assistant turns
    // around it after a DB-first reopen.
    _reopenedStreamingMessageId = openedMessageId;
    final rebaselined = await _refreshReopenedStreamFromServer(
      api: api,
      owner: owner,
      expectedLocalMessageId: openedMessageId,
      streaming: true,
      source: 'active-open baseline',
      persist: true,
    );
    if (!rebaselined) {
      if (openedAsStreaming && _stillOwnsReopenedTail(owner, openedMessageId)) {
        // Keep a durable checkpoint recoverable without attaching live socket
        // deltas to an assistant branch that the server snapshot could not
        // identify. The owner-fenced monitor can retry reconciliation later.
        _engageReopenedTailMonitor(openedMessageId);
      } else if (_reopenedStreamingMessageId == openedMessageId) {
        _reopenedStreamingMessageId = null;
      }
      return;
    }

    if (_disposed ||
        activeOpenWebUiChatIdForMutation(_ref, owner) == null ||
        _messages.isEmpty ||
        _messages.last.role != 'assistant' ||
        this._shouldProtectLocalStreamingState) {
      return;
    }

    final currentConversation = _ref.read(activeConversationProvider);
    if (!_hasOpenWebUiTaskRecoverableTail(
      currentConversation,
      requireStreaming: false,
    )) {
      return;
    }

    final last = _messages.last;
    if (!last.isStreaming) {
      _messages = [
        ..._messages.sublist(0, _messages.length - 1),
        last.copyWith(isStreaming: true),
      ];
    }
    _reopenedStreamingMessageId = _messages.last.id;
    // Pre-seed so the monitor's tasksDone finalization resolves once the server
    // task disappears (otherwise tasksDone could never become true).
    _observedRemoteTask = true;
    // Arm the authoritative fallback before socket attachment. The connection
    // can drop between the optimistic connected check and transport binding,
    // which may otherwise leave this chat without deltas or polling while the
    // socket reconnect attempt waits.
    _engageReopenedTailMonitor(_messages.last.id);
    // Attach a socket resume stream so deltas render token-by-token (mirroring
    // Open WebUI) instead of waiting on the recovery poll. The poll stays armed
    // as a safety-net fallback below. When no connected socket is available the
    // attach is a no-op and behaviour is identical to today's poll-only resume.
    await _attachResumeSocketStream(
      currentConversation ?? conversation,
      _messages.last,
      taskId: resumeTaskId,
    );
    if (_disposed ||
        activeOpenWebUiChatIdForMutation(_ref, owner) == null ||
        !_hasStreamingAssistant) {
      return;
    }
    if (this._shouldProtectLocalStreamingState) {
      // One fetch immediately after attachment and one on the next tick close
      // the emit-before-DB-write window in Open WebUI's event emitter. Beyond
      // that, full snapshots are only needed when socket activity stalls.
      _reopenedSocketCatchUpPollsRemaining =
          ChatMessagesNotifier._reopenedSocketCatchUpPolls;
      _awaitingFirstReopenedSocketActivity = true;
      _lastStreamingActivity = clock.now();
    }
    _engageReopenedTailMonitor(_messages.last.id);
  }

  /// Whether the answer at the end is this account's and the server's copy has
  /// it unfinished, or did when no task ran for it, while nothing here follows
  /// it: the server keeps an answer before it starts the task.
  bool get _tailRunsUnfollowed {
    final tail = _messages.lastOrNull;
    return tail != null &&
        tail.role == 'assistant' &&
        !tail.isStreaming &&
        _isThisAccountsAnswer(tail) &&
        (_serverReportsRunning(tail) ||
            tail.metadata?[kEndUnknownMetadataKey] == true);
  }

  /// Follows the answer at the end, asked on another device, as opening the chat
  /// on it does.
  void _followAnswerNotStartedHere() {
    final active = _ref.read(activeConversationProvider);
    if (followsOthers && active != null && _tailRunsUnfollowed) {
      unawaited(_detectActiveOnOpen(active));
    }
  }

  /// Whether the chat is to be read for [event]: it tells of an answer this page
  /// has not read, or of the end of one it doesn't follow. The pieces of an
  /// answer, many a second, ask for it until it is here: again after a pause where
  /// the read failed or came without it, and longer each time. The start of one
  /// that is here has it followed.
  bool _readsChatForAnswer(String type, Map<String, dynamic> event) {
    if (!followsOthers) return false;
    final id = event['message_id']?.toString() ?? '';
    final isNew =
        id.isNotEmpty &&
        !_messages.any(
          (message) =>
              message.id == id || message.versions.any((v) => v.id == id),
        );
    switch (type) {
      case 'response:completion' || 'chat:completion':
        if (!isNew) return false;
        final asked = _askedForAnswer;
        final times = asked?.id == id ? asked!.times : 0;
        if (times > 0 &&
            asked!.since.elapsed < const Duration(seconds: 3) * times) {
          return false;
        }
        _askedForAnswer = (
          id: id,
          since: steadyStopwatch()..start(),
          times: times + 1,
        );
        return true;
      case 'chat:active':
        final active = switch (event['data']) {
          {'data': {'active': final bool active}} => active,
          _ => null,
        };
        if (active == true && !isNew) _followAnswerNotStartedHere();
        return active == false && (isNew || _tailRunsUnfollowed);
      default:
        return false;
    }
  }

  /// Whether the reply at the end is another person's, in a chat shared with
  /// Allow replies. It runs under their task, which this account's task list
  /// never shows, so that list says nothing of whether it is done.
  bool get _tailIsAnotherPersons {
    final tail = _messages.lastOrNull;
    return tail != null &&
        tail.role == 'assistant' &&
        !tail.isWrittenBy(_ref.read(currentUserProvider2)?.id);
  }

  /// Whether the server's copy [message] says it is still running: a
  /// checkpoint a Conduit client keeps while it writes, or `done: false`,
  /// which Open WebUI's web client keeps instead (on the answer itself, or in
  /// the list of its comparison's unfinished answers).
  static bool _serverReportsRunning(ChatMessage message) {
    if (message.isStreaming) return true;
    if (message.metadata?[kMessageServerUnfinishedMetadataKey] == true) {
      return true;
    }
    final unfinished = message.metadata?[kMessageUnfinishedAnswersMetadataKey];
    return unfinished is List && unfinished.contains(message.id);
  }

  /// [messages] as a stored or server copy gives them, with each reply that
  /// runs shown running, which the copy itself may not say.
  List<ChatMessage> _withRunningReplies(List<ChatMessage> messages) =>
      _ref
          .read(_hermesKeptAnswersProvider)
          .shownIn(_withOthersRunningReply(_withOutboxAnswers(messages)));

  /// [messages] with each answer running while its request in the outbox says
  /// it is being written ([AnswerState.written]) and it has not ended.
  /// [messages] itself when that changes nothing.
  List<ChatMessage> _withOutboxAnswers(
    List<ChatMessage> messages, [
    Map<String, AnswerState>? of,
  ]) {
    if (!messages.any(
      (message) =>
          message.role == 'assistant' &&
          !message.isStreaming &&
          answerRuns(message, AnswerState.written),
    )) {
      return messages;
    }
    final states = of ?? _outboxAnswers(_ref);
    bool runs(ChatMessage message) =>
        !message.isStreaming && answerRuns(message, states[message.id]);
    if (states.isEmpty || !messages.any(runs)) return messages;
    return List<ChatMessage>.unmodifiable([
      for (final message in messages)
        runs(message) ? message.copyWith(isStreaming: true) : message,
    ]);
  }

  /// Follows the open chat's requests in the outbox: an answer runs as its
  /// request goes out, and one that a message follows, which no stream here
  /// ends, is taken as stored once its request is done. Weak: what shows the
  /// chat, or runs a turn in it, has the outbox read.
  void _followOutboxAnswers() {
    _ref.listen(_shownChatAnswersProvider, (before, states) {
      if (_disposed || states == null) return;
      // The last answer waits: a task the chat runs is an earlier answer's,
      // and following it here would hold off the stored copies that bring that
      // one's text.
      if (states[_messages.lastOrNull?.id] == AnswerState.waiting) {
        _stopRemoteTaskMonitor();
      }
      // Only those that go out now: one ended here since stays so.
      final next = _withOutboxAnswers(_messages, {
        for (final MapEntry(:key, :value) in states.entries)
          if (before?[key] != value) key: value,
      });
      if (!identical(next, _messages)) _messages = next;
      final last = answersOfTurn(_messages, null).map((m) => m.id).toSet();
      for (final message in _messages) {
        if (message.isStreaming &&
            before?[message.id] == AnswerState.written &&
            !states.containsKey(message.id) &&
            !last.contains(message.id)) {
          unawaited(_takeEndedAnswer(message.id));
        }
      }
    }, weak: true);
  }

  /// Shows answer [id], whose request is done, as the store has it: whole, or
  /// as far as it got, with its versions. The rest of the chat is left, as its
  /// last answer may be streaming.
  Future<void> _takeEndedAnswer(String id) async {
    final chatId = _ref.read(activeConversationProvider)?.id;
    if (chatId == null) return;
    final owner = captureOpenWebUiCompletionOwner(
      _ref,
      chatId: chatId,
      api: _readApiServiceOrNull(_ref),
    );
    ChatMessage? stored;
    try {
      stored = (await _storedAnswer(_ref, owner, id))?.answer;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'ended-answer-read-failed',
        scope: 'chat/providers',
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (_disposed || activeOpenWebUiChatIdForMutation(_ref, owner) == null) {
      return;
    }
    // A model's answer that has a message of its own on screen stays there.
    final shown = {for (final message in _messages) message.id};
    final ended = stored?.copyWith(
      versions: [
        for (final version in stored.versions)
          if (!shown.contains(version.id)) version,
      ],
    );
    _messages = List<ChatMessage>.unmodifiable([
      for (final message in _messages)
        if (message.id == id && message.isStreaming)
          (ended ?? message).copyWith(isStreaming: false)
        else
          message,
    ]);
  }

  /// [messages] with the reply at the end shown running when it is another
  /// person's and the server reports it still running. A reply written in Open
  /// WebUI's web client keeps no `isStreaming`; it is running while its copy is
  /// not done, as the web client takes it. [messages] itself otherwise.
  List<ChatMessage> _withOthersRunningReply(List<ChatMessage> messages) {
    final tail = messages.lastOrNull;
    if (tail == null ||
        tail.role != 'assistant' ||
        tail.isStreaming ||
        tail.isWrittenBy(_ref.read(currentUserProvider2)?.id) ||
        !_serverReportsRunning(tail)) {
      return messages;
    }
    final transport = tail.metadata?['transport'];
    if (transport == kDirectTransport || transport == kHermesTransport) {
      return messages;
    }
    return List<ChatMessage>.unmodifiable(<ChatMessage>[
      ...messages.sublist(0, messages.length - 1),
      tail.copyWith(isStreaming: true),
    ]);
  }

  void _engageReopenedTailMonitor(String messageId) {
    _reopenedStreamingMessageId = messageId;
    _ensureRemoteTaskMonitor();
    // `_ensureRemoteTaskMonitor` may retire a monitor left by an earlier probe
    // and clear the recovery owner while it re-arms.
    _reopenedStreamingMessageId = messageId;
  }

  bool _stillOwnsReopenedTail(
    OpenWebUiCompletionOwner owner,
    String expectedMessageId,
  ) {
    if (_disposed ||
        activeOpenWebUiChatIdForMutation(_ref, owner) == null ||
        _messages.isEmpty ||
        _messages.last.role != 'assistant') {
      return false;
    }
    return _messages.last.id == expectedMessageId ||
        _messages.last.id == _boundRemoteMessageId;
  }

  /// With [streaming] null, the reply is left running or finished as the
  /// server's copy of it says (see [_serverReportsRunning]); with
  /// [onlyOnceStill], finished only once that copy no longer changes.
  Future<bool> _refreshReopenedStreamFromServer({
    required ApiService api,
    required OpenWebUiCompletionOwner owner,
    required String expectedLocalMessageId,
    required bool? streaming,
    required String source,
    bool persist = false,
    bool onlyOnceStill = false,
  }) async {
    try {
      _lastReopenedSnapshotAt = clock.now();
      final before = _messages.lastOrNull;
      final wasWritten = before?.isStreaming ?? false;
      final wasUnfinished = before != null && _serverReportsRunning(before);
      final asked = _activeChats.mark();
      final serverConversation = await api.getConversation(owner.chatId);
      if (!_stillOwnsReopenedTail(owner, expectedLocalMessageId)) {
        return false;
      }
      // It ended after this was asked for: that it runs is older.
      if (streaming == true &&
          (wasWritten && !_messages.last.isStreaming ||
              wasUnfinished && !_serverReportsRunning(_messages.last) ||
              _activeChats.endedSince(owner.chatId, asked))) {
        return false;
      }
      final adopted = _reconcileReopenedServerSnapshot(
        _withoutAnswersFinishedHere(serverConversation.messages),
        expectedLocalMessageId: expectedLocalMessageId,
        streaming: streaming,
        source: source,
        onlyOnceStill: onlyOnceStill,
      );
      if (adopted && persist) {
        schedulePullChatNow(_ref, owner.chatId);
      }
      return adopted;
    } catch (error) {
      DebugLogger.log(
        'Reopened stream snapshot failed: $error',
        scope: 'chat/resume',
      );
      return false;
    }
  }

  /// Takes what the store got while the page followed an answer and took no
  /// stored copy, once it follows none: the pull after it may find nothing
  /// new, and then no database emission would bring it. Only a stored copy
  /// that goes on after what the page shows: one that does not may be older
  /// than the page's last read.
  Future<void> _takeStoredCopyThatGoesOn(OpenWebUiCompletionOwner owner) async {
    final database = owner.database;
    final active = _ref.read(activeConversationProvider);
    if (database == null || active == null) return;
    final generation = _dbMessagesGeneration;
    try {
      await _onDbMessagesChanged(
        active,
        database,
        await database.messagesDao.getForChat(owner.chatId),
        generation,
        owner,
        onlyIfItGoesOn: true,
      );
    } catch (error) {
      DebugLogger.log(
        'Stored copy after a followed answer failed: $error',
        scope: 'chat/resume',
      );
    }
  }

  bool _reconcileReopenedServerSnapshot(
    List<ChatMessage> serverMessages, {
    required String expectedLocalMessageId,
    required bool? streaming,
    required String source,
    bool onlyOnceStill = false,
  }) {
    if (serverMessages.isEmpty || _messages.isEmpty) return false;

    if (_hasStreamingAssistant) {
      // Socket chunks may still be waiting in the coalescing buffer. Fold them
      // into the comparison state before deciding whether the server snapshot
      // is newer.
      _readStreamingMessageComparisonSnapshot(_messages.last.id);
    }
    if (_messages.isEmpty || _messages.last.role != 'assistant') return false;

    final localTail = _messages.last;
    var remoteId = _boundRemoteMessageId;
    var serverIndex = serverMessages.lastIndexWhere(
      (message) =>
          message.role == 'assistant' &&
          (message.id == localTail.id ||
              message.id == expectedLocalMessageId ||
              (remoteId != null && message.id == remoteId)),
    );
    if (serverIndex < 0) {
      final inferredIndex = _inferReopenedRemoteAssistantIndex(
        serverMessages,
        localTail: localTail,
      );
      if (inferredIndex != null) {
        remoteId = serverMessages[inferredIndex].id;
        recordResumeBoundRemoteMessageId(localTail.id, remoteId);
        serverIndex = inferredIndex;
      }
    }
    if (serverIndex < 0) return false;
    final live =
        streaming ?? _serverReportsRunning(serverMessages[serverIndex]);
    // Never mark an older assistant and the current tip as streaming together.
    // An older one that still runs, as when another person wrote on in a shared
    // chat meanwhile, is followed as the page's last; what comes after it is
    // taken at its end.
    if (live && serverIndex != serverMessages.length - 1) {
      if (!_serverReportsRunning(serverMessages[serverIndex])) return false;
      serverMessages = serverMessages.sublist(0, serverIndex + 1);
    }

    final authoritativeServerTail = serverMessages[serverIndex];
    // No task runs for the answer, yet the server's copy is not done: Open
    // WebUI marks an answer done before its task ends, also when it is
    // stopped, so the server itself stopped in the middle of it (a restart,
    // a crash). It never finishes that copy, and keeps no more text than it
    // had stored, often none.
    // An answer waiting for a saved tool approval or an `ask_user` answer is
    // also kept not done with no task, and is not cut off.
    // Another person's answer runs under a task this account's list never
    // shows.
    final cutOff =
        streaming == false &&
        _isThisAccountsAnswer(authoritativeServerTail) &&
        _serverReportsRunning(authoritativeServerTail) &&
        findPendingOpenWebUiToolPrompt([authoritativeServerTail]) == null &&
        findPendingOpenWebUiToolPrompt([localTail]) == null;
    // Unless the server writes it inside the request, as it does without a
    // live connection: no task runs for it then either. With no task ever seen
    // for it here, whether it has ended is not known. One whose request is
    // still out is waited for.
    final endUnknown =
        cutOff &&
        !_observedRemoteTask &&
        localTail.metadata?['taskId'] == null &&
        localTail.metadata?['transport'] !=
            ChatCompletionTransport.taskSocket.name;
    final held =
        endUnknown &&
        (isHeldReplyUnresolvedError(localTail.error?.content) ||
            _ref.read(heldAnswersProvider).containsKey(localTail.id));
    final api = _readApiServiceOrNull(_ref);
    if (held && api is ApiService && api.answerHeld(localTail.id)) return false;
    // A cut-off copy is no catching-up frame of what streamed here: whichever
    // holds more is kept, whether or not one begins as the other does.
    final keepsLocalText = cutOff
        ? answerHoldsMoreThan(
            localTail.content,
            localTail.output,
            authoritativeServerTail.content,
            authoritativeServerTail.output,
          )
        : _shouldPreserveLocalAssistantContent(
            localTail,
            authoritativeServerTail,
          );
    // A failed answer is final however little text it has. Waiting for more
    // would keep it running, its error unshown, for as long as each poll
    // brings the same copy. So would waiting for one that is done and stays
    // short, as a filter on the server leaves it.
    final copy = (
      authoritativeServerTail.id,
      authoritativeServerTail.content,
      localTail.content,
    );
    _sameCopyReads = live
        ? 0
        : copy == _lastReadCopy
        ? _sameCopyReads + 1
        : 1;
    _lastReadCopy = copy;
    if (!live &&
        !cutOff &&
        authoritativeServerTail.error == null &&
        _sameCopyReads < _stillCopyReads &&
        (onlyOnceStill ||
            authoritativeServerTail.content.trim().isEmpty ||
            keepsLocalText)) {
      DebugLogger.log(
        'Deferring reopened completion until the authoritative assistant '
        'body catches up',
        scope: 'chat/resume',
        data: {
          'messageId': localTail.id,
          'serverLength': authoritativeServerTail.content.length,
          'localLength': localTail.content.length,
        },
      );
      return false;
    }

    final mergedServerMessages = _preserveFreshLocalMessageState(
      serverMessages,
    );
    var serverTail = mergedServerMessages[serverIndex];
    final foreignLiveBinding =
        live &&
        remoteId != null &&
        serverTail.id == remoteId &&
        serverTail.id != localTail.id;
    if (foreignLiveBinding) {
      // Keep the local widget/transport identity until completion; every live
      // callback is scoped to it. The final settled snapshot may adopt the
      // server id once transport ownership is released.
      serverTail = serverTail.copyWith(id: localTail.id);
    }
    serverTail = serverTail.copyWith(isStreaming: live);
    if (cutOff) {
      final metadata = <String, dynamic>{...?serverTail.metadata}
        ..remove(kMessageServerUnfinishedMetadataKey);
      if (endUnknown) metadata[kEndUnknownMetadataKey] = true;
      // Text and output go together: the stored text is read from the output
      // when there is one.
      final kept = keepsLocalText ? localTail : authoritativeServerTail;
      serverTail = serverTail.copyWith(
        content: kept.content,
        output: kept.output,
        error:
            serverTail.error ??
            (held
                ? const ChatMessageError(content: kHeldReplyUnresolvedMessage)
                : TemporaryChatResume.connectionLost),
        metadata: metadata.isEmpty ? null : metadata,
      );
    }

    final reconciled = List<ChatMessage>.from(mergedServerMessages);
    reconciled[serverIndex] = serverTail;
    // Following another person's reply as the server's copy has it: a newer
    // reply of theirs that the copy ends on, and reports still running,
    // shows running too, as on open. That is read from the copy itself, as
    // `live` is: the merge with local state above may keep a marker the copy
    // has dropped. (`_withOthersRunningReply` returns the list it is given
    // when the tail does not run.)
    final othersNewerReplyRuns =
        streaming == null &&
        serverIndex != serverMessages.length - 1 &&
        !identical(_withOthersRunningReply(serverMessages), serverMessages);
    if (othersNewerReplyRuns) {
      reconciled[reconciled.length - 1] = reconciled.last.copyWith(
        isStreaming: true,
      );
    }
    _heldOffMessages = null;
    _messages = List<ChatMessage>.unmodifiable(reconciled);
    // Stored finished, with the error, so the chat opens on it with Retry,
    // and the server's copy is given what streamed here when it has less.
    if (cutOff) {
      final target = _endedAnswersTarget([serverTail]);
      if (target != null) {
        unawaited(
          endUnknown ? _storeUnknownEnd(target) : _storeEndedAnswers(target),
        );
      }
    }

    if ((live || othersNewerReplyRuns) && _messages.last.role == 'assistant') {
      _streamingContentTimer?.cancel();
      _streamingContentTimer = null;
      _streamingBuffer = StringBuffer(_messages.last.content);
      _markStreamingBufferChanged();
      _ref
          .read(streamingContentProvider.notifier)
          .set(_messages.last.content.isEmpty ? null : _messages.last.content);
      _syncStreamingProfileWithState();
    } else {
      _clearStreamingBuffer();
      _clearStreamingContent();
      _syncStreamingProfileWithState();
    }

    DebugLogger.log(
      'Reconciled reopened chat from $source '
      '(${serverMessages.length} authoritative messages)',
      scope: 'chat/resume',
    );
    return true;
  }

  int? _inferReopenedRemoteAssistantIndex(
    List<ChatMessage> serverMessages, {
    required ChatMessage localTail,
  }) {
    final localTailIndex = _messages.length - 1;
    final localParentId = _durableBranchParentId(_messages, localTailIndex);
    if (localParentId == null || localParentId.isEmpty) return null;

    int? match;
    for (var index = 0; index < serverMessages.length; index++) {
      final message = serverMessages[index];
      if (message.role != 'assistant' ||
          message.id == localTail.id ||
          _durableBranchParentId(serverMessages, index) != localParentId) {
        continue;
      }
      // Ambiguous siblings must wait for a socket binding or an exact ID. A
      // single assistant with the same durable user-parent is the only safe
      // foreign-ID mapping after process-local socket state has been lost.
      if (match != null) return null;
      match = index;
    }
    return match;
  }

  String? _durableBranchParentId(List<ChatMessage> messages, int messageIndex) {
    final metadataParent = messages[messageIndex].metadata?['parentId']
        ?.toString();
    if (metadataParent != null && metadataParent.isNotEmpty) {
      return metadataParent;
    }
    if (messageIndex <= 0) return null;
    return messages[messageIndex - 1].id;
  }

  /// Feature C: subscribe the reopened, server-active chat to the shared
  /// Socket.IO `events` stream so token deltas render in real time, reusing the
  /// full `dispatchChatTransport` callback wiring via `isResume: true`.
  ///
  /// This is best-effort: it only attaches when a connected socket is present.
  /// Offline / disconnected opens fall through to the 1s task poll unchanged.
  /// Registering the socket subscriptions makes [_shouldProtectLocalStreamingState]
  /// true for the resumed message, which demotes the poll's content-adoption to
  /// a pure fallback (the socket owns content).
  Future<void> _attachResumeSocketStream(
    Conversation conversation,
    ChatMessage last, {
    String? taskId,
  }) async {
    if (_disposed ||
        isTemporaryChat(conversation.id) ||
        !_hasOpenWebUiTaskRecoverableTail(conversation)) {
      return;
    }
    // A genuine local stream already owns this chat — never overwrite it.
    if (this._shouldProtectLocalStreamingState) {
      return;
    }
    if (last.role != 'assistant') {
      return;
    }

    final api = _ref.read(apiServiceProvider);
    if (api == null) {
      return;
    }
    final socketService = _readOpenWebUiSocketForApi(_ref, api);
    if (socketService == null || !socketService.isConnected) {
      // No live socket — rely on the poll fallback (today's behaviour).
      return;
    }

    // Resolve a model item for watchdog timing / logging only — resume content
    // arrives over the socket, so the exact model item is non-critical.
    final selectedModel = _ref.read(selectedModelProvider);
    final resolvedModelId = (last.model != null && last.model!.isNotEmpty)
        ? last.model!
        : (conversation.model ?? selectedModel?.id ?? '');
    final modelItem =
        (selectedModel != null && selectedModel.id == resolvedModelId)
        ? _buildLocalModelItem(selectedModel)
        : <String, dynamic>{'id': resolvedModelId, 'name': resolvedModelId};

    DebugLogger.log(
      'Attaching socket resume stream for in-flight chat',
      scope: 'chat/resume',
      data: {'chatId': conversation.id, 'messageId': last.id},
    );

    final session = ChatCompletionSession.resumeSocket(
      messageId: last.id,
      conversationId: conversation.id,
      // Carry the discovered task id so dispatchChatTransport writes stoppable
      // task metadata onto the resumed message (stop/delete can cancel the
      // server task, not just the local socket subscription).
      taskId: taskId,
    );
    final resumeOwner = captureOpenWebUiCompletionOwner(
      _ref,
      chatId: conversation.id,
      api: api,
    );

    try {
      await dispatchChatTransport(
        ref: _ref,
        session: session,
        assistantMessageId: last.id,
        modelId: resolvedModelId,
        modelItem: modelItem,
        activeConversationId: conversation.id,
        api: api,
        socketService: socketService,
        workerManager: _ref.read(workerManagerProvider),
        webSearchEnabled: false,
        imageGenerationEnabled: false,
        isBackgroundFlow: false,
        modelUsesReasoning: _modelUsesReasoning(resolvedModelId),
        toolsEnabled: false,
        isTemporary: false,
        isResume: true,
        messageNotifier: this,
        ownsActiveConversation: () =>
            activeOpenWebUiChatIdForMutation(_ref, resumeOwner) != null,
        ownsPendingPlaceholder: () =>
            _hasStreamingAssistant &&
            _stillOwnsReopenedTail(resumeOwner, last.id),
        viaTether: answerViaTether(last),
      );
    } catch (error) {
      DebugLogger.log(
        'Socket resume attachment failed: $error',
        scope: 'chat/resume',
      );
    }
  }
}

/// Runs [action] with the id chat [chatId] has in [db] now, under the lock of
/// that id: the server's, once it made the chat. A chat takes that id while
/// its creation holds the lock of the old one, so whoever waited for that lock
/// finds the id moved, and waits for the other.
Future<T> _withChatNow<T>(
  AppDatabase db,
  ChatLocks locks,
  String chatId,
  Future<T> Function(String chatId) action,
) async {
  var id = chatId;
  while (true) {
    final locked = id;
    final result = await locks.runExclusive(locked, () async {
      id = await db.syncMetaDao.getChatRemapTarget(locked) ?? locked;
      return id == locked ? (value: await action(locked)) : null;
    });
    if (result != null) return result.value;
  }
}

/// Stores the answers of [chatId] as the server's filters left them
/// ([textsLeftByOutlet]), sends them, and says which it took: a server that has to be asked for its
/// filters keeps the text from before until the client saves that. The chat is read
/// first: the row can be behind this answer, or behind an edit made elsewhere while
/// the filter ran.
Future<Map<String, TextLeftByOutlet>> Function(
  Map<String, TextLeftByOutlet> left,
)?
storesTextsLeftByOutlet(
  dynamic ref,
  String? chatId,
) {
  final database = ref.read(appDatabaseProvider) as AppDatabase?;
  if (database == null || chatId == null) return null;
  final locks = ref.read(chatLocksProvider) as ChatLocks;
  final engine = ref.read(syncEngineProvider.notifier) as SyncEngine;
  final now = ref.read(syncClockProvider).nowEpochSeconds as int Function();
  return (left) async {
    try {
      await engine.pullChatNow(chatId);
    } catch (_) {
      // The row says it, then.
    }
    try {
      final taken = await _withChatNow(database, locks, chatId, (id) async {
        final taken = <String, TextLeftByOutlet>{};
        for (final MapEntry(key: answerId, value: text) in left.entries) {
          final saved = await database.chatsDao.saveAnswerTextWithOutbox(
            id,
            answerId,
            text: text.left,
            updatedAt: now(),
            leftOf: text.before,
          );
          if (saved == AnswerTextSave.saved) taken[answerId] = text;
        }
        return taken;
      });
      if (taken.isNotEmpty) {
        unawaited(
          engine.drainNowForDatabase(database).catchError((Object _) {}),
        );
      }
      return taken;
    } catch (error) {
      DebugLogger.warning(
        'filtered-answer-not-stored',
        scope: 'chat/streaming',
        data: {'errorType': error.runtimeType.toString()},
      );
      return const {};
    }
  };
}

Map<String, dynamic> _payloadOf(MessageRow stored) {
  final decoded = jsonDecode(stored.payload);
  return decoded is Map ? Map<String, dynamic>.from(decoded) : {};
}

/// [answer] as it is shown, with the text of its row [stored], whose payload is
/// [current], where that holds more: a pull while it ran can have brought it.
ChatMessage _neverCutShort(
  ChatMessage answer,
  MessageRow stored,
  Map<String, dynamic> current,
) {
  final shown = _withOutputAsShown(answer);
  final output = switch (current['output']) {
    final List<Object?> items => [
      for (final item in items)
        if (item is Map) Map<String, dynamic>.from(item),
    ],
    _ => null,
  };
  return storedAnswerHoldsMoreThan(
        stored.content,
        output,
        shown.content,
        shown.output,
      )
      ? shown.copyWith(content: stored.content, output: output)
      : shown;
}

/// Whether a stored [payload] is marked as settled on this device.
bool _isSettledHere(Map<String, dynamic> payload) => switch (payload) {
  {'metadata': {kSettledHereMetadataKey: true}} => true,
  _ => false,
};

/// Whether a stored [payload] is marked as stopped by a Stop the server has not
/// taken.
bool _isStoppedHere(Map<String, dynamic> payload) => switch (payload) {
  {'metadata': {kStoppedHereMetadataKey: true}} => true,
  _ => false,
};

/// Row [stored], whose payload is [current], with [answer], ended here, as
/// finished. [stoppedHere]: by a Stop the server has not accepted, so that a
/// push of the chat carries the answer as the server holds it ([PushSync]).
MessageRowData _endedAnswerRow(
  MessageRow stored,
  Map<String, dynamic> current,
  ChatMessage answer, {
  required bool stoppedHere,
}) {
  final settled = localEchoRowForMessage(stored.chatId, answer).payload;
  final metadata = <String, dynamic>{
    if (current['metadata'] is Map)
      ...Map<String, dynamic>.from(current['metadata'] as Map),
    if (settled['metadata'] is Map)
      ...Map<String, dynamic>.from(settled['metadata'] as Map),
  }..remove(kStoppedHereMetadataKey);
  if (stoppedHere) metadata[kStoppedHereMetadataKey] = true;
  metadata[kSettledHereMetadataKey] = true;
  final payload = <String, dynamic>{
    // Fields this build does not model stay as the server has them.
    ...current,
    ...settled,
    // Where the answer sits in the graph is the stored row's.
    for (final key in const ['parentId', 'childrenIds', 'timestamp'])
      if (current.containsKey(key)) key: current[key],
    'metadata': metadata,
  };
  // The text is read from the output when there is one: an older output of
  // the stored row's would replace the answer's text.
  if (!settled.containsKey('output')) payload.remove('output');
  return MessageRowData(
    id: stored.id,
    chatId: stored.chatId,
    parentId: stored.parentId,
    role: stored.role,
    content: persistedMessageContent(answer),
    model: answer.model ?? stored.model,
    createdAt: stored.createdAt,
    orderIndex: stored.orderIndex,
    payload: payload,
  );
}
