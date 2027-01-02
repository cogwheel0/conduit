part of 'chat_providers.dart';

/// How the open chat takes a stored or server copy of itself: whether it
/// does, what of its own unfinished answer it keeps and stores, and when the
/// copy ends the stream.
extension _ChatMessagesAdoption on ChatMessagesNotifier {
  /// What stays on screen as the client, the socket or the session is
  /// replaced: the messages, for as long as the client sends to the same
  /// account, on whatever address, with the same user signed in. The store
  /// brings a chat the server has up to date; one without a server's id is
  /// kept nowhere else. The user alone is not enough: a server restored from
  /// another's backup has its ids.
  ///
  /// An answer the server writes goes on without this client: it stays running
  /// until its task is found or known to be over ([_detectActiveOnOpen]). One
  /// that nothing can find again has ended with the client.
  List<ChatMessage> _messagesOfSameAccount() {
    final before = _activeOpenWebUiOwner;
    final now = readOpenWebUiOwner(_ref, before);
    _activeOpenWebUiOwner = now;
    if (now.user == null || now != before) return const [];
    // The open chat is still the one it was: a change to its settings is
    // none to its messages.
    _openWebUiContextChangedSinceConversation = false;
    return [
      for (final message in _messages)
        message.isStreaming &&
                (isChatIdOnlyHere(_ref.read(activeConversationProvider)?.id) ||
                    !chatReplyGoesToOpenWebUi(message))
            ? message.copyWith(isStreaming: false)
            : message,
    ];
  }

  /// Database emissions adopt through the exact same protected path as
  /// server snapshots: streaming state is never touched while
  /// [_shouldProtectLocalStreamingState] or [_isResumeStreamingActive] holds,
  /// and all dedupe/protection lives in [_adoptServerMessages].
  Future<void> _onDbMessagesChanged(
    Conversation watchedConversation,
    AppDatabase db,
    List<MessageRow> rows,
    int generation,
    OpenWebUiCompletionOwner? openWebUiOwner, {
    bool onlyIfItGoesOn = false,
  }) async {
    final conversationId = watchedConversation.id;
    bool answerIsWritten() =>
        this._shouldProtectLocalStreamingState || _isResumeStreamingActive;
    // Then only what ended before it is taken.
    final onlyEarlier = answerIsWritten();
    if (_disposed ||
        generation != _dbMessagesGeneration ||
        onlyEarlier && _earlierAnswersEnded(rows).isEmpty) {
      return;
    }
    if (openWebUiOwner != null &&
        activeOpenWebUiChatIdForMutation(_ref, openWebUiOwner) == null) {
      return;
    }
    if (!isSameStoredConversation(
      _ref.read(activeConversationProvider),
      watchedConversation,
    )) {
      return;
    }
    try {
      final chat = await db.chatsDao.getChat(conversationId);
      if (generation != _dbMessagesGeneration) {
        return;
      }
      if (chat == null || !chat.bodySynced) {
        return;
      }
      final conversation = await assembleConversationGuarded(
        chat,
        rows,
        offload: (envelope) => _ref
            .read(workerManagerProvider)
            .schedule(
              parseFullConversationModelWorker,
              envelope,
              debugLabel: 'chat.dbWatch.assembleConversation',
            ),
      );
      if (_disposed ||
          !_ref.mounted ||
          generation != _dbMessagesGeneration ||
          !onlyEarlier && answerIsWritten()) {
        return;
      }
      if (openWebUiOwner != null &&
          activeOpenWebUiChatIdForMutation(_ref, openWebUiOwner) == null) {
        return;
      }
      if (!isSameStoredConversation(
        _ref.read(activeConversationProvider),
        watchedConversation,
      )) {
        return;
      }
      // Rows read from the LibreChat database carry its provenance, stamped
      // here as on every LibreChat load: stored metadata is never trusted
      // for it.
      final adopted =
          chatStorageKindOf(watchedConversation) == ChatStorageKind.libreChat
          ? stampLibreChatProvenance(conversation)
          : conversation;
      if (onlyEarlier) {
        final ended = _earlierAnswersEnded(rows);
        final stored = {
          for (final message in adopted.messages)
            if (ended.contains(message.id)) message.id: message,
        };
        if (stored.isEmpty) return;
        _messages = [
          for (final message in _messages) stored[message.id] ?? message,
        ];
        return;
      }
      if (onlyIfItGoesOn) {
        final shown = _messages.lastOrNull?.id;
        final index = adopted.messages.indexWhere((m) => m.id == shown);
        if (index < 0 || index == adopted.messages.length - 1) return;
      }
      _adoptServerMessages(adopted.messages, source: 'database watch');
    } catch (error, stackTrace) {
      DebugLogger.error(
        'db-adopt-failed',
        scope: 'chat/providers',
        error: error,
        stackTrace: stackTrace,
        data: {'conversationId': conversationId},
      );
    }
  }

  /// The answers before the last that the page still shows as running and that
  /// [rows] has finished: of messages that waited one behind the other, each but
  /// the last is written with no stream here. They are taken even while a later
  /// answer is written, and nothing else is.
  Set<String> _earlierAnswersEnded(List<MessageRow> rows) {
    final waiting = {
      for (final message in _messages.reversed.skip(1))
        if (message.role == 'assistant' &&
            message.isStreaming &&
            message.id != _activeStreamingTransportMessageId &&
            !_slotTransports.containsKey(message.id))
          message.id,
    };
    return {
      if (waiting.isNotEmpty)
        for (final row in rows)
          if (waiting.contains(row.id) &&
              decodeJsonMap(row.payload)['done'] == true)
            row.id,
    };
  }

  /// Keeps the open [chat]'s settings, and the terminal it was put on, as they are
  /// stored: a sync can change them alone. A save here stores first and then shows, so whatever this
  /// tells late is followed by the newer ones.
  StreamSubscription<Object?> _watchStoredSettings(
    Conversation chat,
    AppDatabase db,
    OpenWebUiCompletionOwner owner,
  ) => watchStoredChatSettings(db, chat.id).listen(
    (stored) {
      final active = _ref.read(activeConversationProvider);
      if (stored == null ||
          !isSameStoredConversation(active, chat) ||
          activeOpenWebUiChatIdForMutation(_ref, owner) == null ||
          active!.metadata[kChatMachineMetadataKey] == stored.terminal &&
              const DeepCollectionEquality().equals(
                active.chatParams,
                stored.params,
              )) {
        return;
      }
      _ref
          .read(activeConversationProvider.notifier)
          .set(
            active.copyWith(
              chatParams: stored.params,
              metadata: {
                ...active.metadata,
                kChatMachineMetadataKey: ?stored.terminal,
              }..removeWhere(
                (key, _) =>
                    key == kChatMachineMetadataKey && stored.terminal == null,
              ),
            ),
          );
    },
    onError: (Object error, StackTrace stackTrace) => DebugLogger.error(
      'settings-watch-failed',
      scope: 'chat/providers',
      error: error,
      stackTrace: stackTrace,
    ),
  );

  /// The open chat goes by the title stored for it, as the list does, whoever
  /// stored it: an event, the chat's own copy, a list, or a rename here.
  StreamSubscription<Object?> _watchStoredTitle(
    Conversation chat,
    AppDatabase db,
    OpenWebUiCompletionOwner owner,
  ) => watchStoredChatTitle(db, chat.id).listen(
    (stored) {
      final active = _ref.read(activeConversationProvider);
      if (stored == null ||
          awaitsGeneratedTitle(stored.trim()) ||
          !isSameStoredConversation(active, chat) ||
          activeOpenWebUiChatIdForMutation(_ref, owner) == null ||
          active!.title == stored) {
        return;
      }
      _ref
          .read(activeConversationProvider.notifier)
          .set(active.copyWith(title: stored));
    },
    onError: (Object error, StackTrace stackTrace) => DebugLogger.error(
      'title-watch-failed',
      scope: 'chat/providers',
      error: error,
      stackTrace: stackTrace,
    ),
  );

  /// Whether the transcript ends in turn state that is still only local, and
  /// that a stored copy would wrongly replace:
  ///
  /// * an answer marked `archivedVariant` that the stored rows do not mark:
  ///   a regeneration is preparing to replace it, and holds its claim on the
  ///   transcript only while that marker stands. Any emission for the chat
  ///   meanwhile -- a sync cycle, a post-turn pull -- would otherwise end the
  ///   regeneration without a word. Held only while a regeneration prepares
  ///   ([whileRegenerationPrepares]): one that gave up before its answer
  ///   left the marker, and the stored copy then puts the answer back;
  /// * an empty, streaming answer placeholder the stored rows do not have
  ///   yet, for the question (or the archived answer) before it: a send or a
  ///   regeneration whose transport has not attached. Once any text arrives
  ///   the stream protects or settles it.
  ///
  /// A model comparison's answers are bound and settled through their own
  /// transports, and their stored copies are what settles them.
  bool _awaitsUnstoredPlaceholder(List<ChatMessage> stored) {
    if (_messages.length < 2 || _slotTransports.isNotEmpty) return false;
    final tail = _messages.last;
    if (tail.role != 'assistant') return false;
    if (tail.metadata?['archivedVariant'] == true) {
      if (_regenerationsPreparing == 0) return false;
      final storedTail = stored.where((m) => m.id == tail.id).firstOrNull;
      return storedTail?.metadata?['archivedVariant'] != true;
    }
    if (!tail.isStreaming || tail.content.isNotEmpty) return false;
    final previous = _messages[_messages.length - 2];
    if (previous.role != 'user' &&
        previous.metadata?['archivedVariant'] != true) {
      return false;
    }
    return !stored.any((message) => message.id == tail.id);
  }

  bool _shouldAdoptServerMessages(
    List<ChatMessage> serverMessages, {
    bool emptied = false,
  }) {
    if (serverMessages.isEmpty && _messages.isNotEmpty) {
      return emptied;
    }
    if (_messagesDifferByCoreFields(serverMessages, _messages)) {
      return true;
    }
    if (_hasStreamingAssistant ||
        (serverMessages.lastOrNull?.role == 'assistant' &&
            serverMessages.lastOrNull?.isStreaming == true)) {
      return _messagesDifferByStreamingSignatures(serverMessages, _messages);
    }
    return !listEquals(serverMessages, _messages);
  }

  bool _messagesDifferByCoreFields(
    List<ChatMessage> left,
    List<ChatMessage> right,
  ) {
    if (left.length != right.length) {
      return true;
    }
    for (var index = 0; index < left.length; index += 1) {
      final leftMessage = left[index];
      final rightMessage = right[index];
      if (leftMessage.id != rightMessage.id ||
          leftMessage.role != rightMessage.role ||
          leftMessage.isStreaming != rightMessage.isStreaming ||
          leftMessage.content != rightMessage.content) {
        return true;
      }
    }
    return false;
  }

  bool _messagesDifferByStreamingSignatures(
    List<ChatMessage> left,
    List<ChatMessage> right,
  ) {
    if (left.length != right.length) {
      return true;
    }
    for (var index = 0; index < left.length; index += 1) {
      if (_streamingMessageSignature(left[index]) !=
          _streamingMessageSignature(right[index])) {
        return true;
      }
    }
    return false;
  }

  int _streamingMessageSignature(ChatMessage message) {
    return Object.hash(
      message.id,
      message.role,
      message.model,
      message.isStreaming,
      message.content,
      message.error?.content,
      _statusHistoryStreamingSignature(message.statusHistory),
      _stringListStreamingSignature(message.followUps),
      _stringListStreamingSignature(message.attachmentIds ?? const <String>[]),
      _dynamicMapListStreamingSignature(message.files),
      _dynamicMapListStreamingSignature(message.output),
      _dynamicMapListStreamingSignature(message.embeds),
      _sourceStreamingSignature(message.sources),
      _codeExecutionStreamingSignature(message.codeExecutions),
      _versionStreamingSignature(message.versions),
      _mapStreamingSignature(message.metadata),
      _mapStreamingSignature(message.usage),
    );
  }

  int _statusHistoryStreamingSignature(List<ChatStatusUpdate> statuses) {
    return Object.hashAll(
      statuses.map(
        (status) => Object.hash(
          status.action,
          status.description,
          status.done,
          status.hidden,
          status.count,
          status.query,
          Object.hashAll(status.queries),
          Object.hashAll(status.urls),
          _statusItemsStreamingSignature(status.items),
          status.occurredAt?.millisecondsSinceEpoch,
        ),
      ),
    );
  }

  int _stringListStreamingSignature(List<String> values) =>
      Object.hashAll(values);

  int _sourceStreamingSignature(List<ChatSourceReference> sources) {
    return Object.hashAll(
      sources.map(
        (source) => Object.hash(
          source.id,
          source.title,
          source.url,
          source.snippet,
          source.type,
          _mapStreamingSignature(source.metadata),
        ),
      ),
    );
  }

  int _codeExecutionStreamingSignature(List<ChatCodeExecution> executions) {
    return Object.hashAll(
      executions.map(
        (execution) => Object.hash(
          execution.id,
          execution.name,
          execution.language,
          execution.code,
          execution.result?.output,
          execution.result?.error,
          _executionFilesStreamingSignature(
            execution.result?.files ?? const <ChatExecutionFile>[],
          ),
          _mapStreamingSignature(execution.result?.metadata),
          _mapStreamingSignature(execution.metadata),
        ),
      ),
    );
  }

  int _versionStreamingSignature(List<ChatMessageVersion> versions) {
    return Object.hashAll(
      versions.map(
        (version) => Object.hash(
          version.id,
          version.model,
          version.content,
          version.error?.content,
          _dynamicMapListStreamingSignature(version.files),
          _dynamicMapListStreamingSignature(version.output),
          _dynamicMapListStreamingSignature(version.embeds),
          _sourceStreamingSignature(version.sources),
          _stringListStreamingSignature(version.followUps),
          _codeExecutionStreamingSignature(version.codeExecutions),
          _mapStreamingSignature(version.usage),
        ),
      ),
    );
  }

  int _statusItemsStreamingSignature(List<ChatStatusItem> items) {
    return Object.hashAll(
      items.map(
        (item) => Object.hash(
          item.title,
          item.link,
          item.snippet,
          _mapStreamingSignature(item.metadata),
        ),
      ),
    );
  }

  int _executionFilesStreamingSignature(List<ChatExecutionFile> files) {
    return Object.hashAll(
      files.map(
        (file) => Object.hash(
          file.name,
          file.url,
          _mapStreamingSignature(file.metadata),
        ),
      ),
    );
  }

  int _dynamicMapListStreamingSignature(List<Map<String, dynamic>>? values) {
    if (values == null || values.isEmpty) {
      return 0;
    }
    return Object.hash(
      values.length,
      Object.hashAll(values.map(_mapStreamingSignature)),
    );
  }

  int _mapStreamingSignature(Map<String, dynamic>? value) {
    if (value == null || value.isEmpty) {
      return 0;
    }
    final entries = value.entries.toList(growable: false)
      ..sort((left, right) => left.key.compareTo(right.key));
    return Object.hashAll(
      entries.map((entry) {
        return Object.hash(
          entry.key,
          _dynamicValueStreamingSignature(entry.value),
        );
      }),
    );
  }

  int _dynamicValueStreamingSignature(Object? value) {
    if (value == null) {
      return 0;
    }
    if (value is String || value is num || value is bool) {
      return Object.hash(value.runtimeType, value);
    }
    if (value is DateTime) {
      return Object.hash(DateTime, value.microsecondsSinceEpoch);
    }
    if (value is Map) {
      final normalized = <String, dynamic>{
        for (final entry in value.entries)
          entry.key?.toString() ?? '': entry.value,
      };
      return _mapStreamingSignature(normalized);
    }
    if (value is Iterable) {
      final entries = value.toList(growable: false);
      return Object.hash(
        entries.length,
        Object.hashAll(entries.map(_dynamicValueStreamingSignature)),
      );
    }
    return Object.hash(value.runtimeType, value.toString());
  }

  /// Keeps each answer of a comparison that is still running as its own message.
  ///
  /// A stored multi-model turn shows one answer and holds its siblings as
  /// `versions`, which carry no task, stream or stop. A snapshot taken while the
  /// turn is admitted but not yet bound (its chat being created, remapped and
  /// watched) would fold the running answers into that form, and the request
  /// would find only one of them on screen. The group keeps the messages the
  /// transcript already holds for as long as an answer of it is still running
  /// and the stored copy has nothing for it yet or the server still reports it
  /// not done (partial text is not a finished answer); once it settles, the stored
  /// form takes over as usual.
  List<ChatMessage> _keepRunningComparisonAnswers(
    List<ChatMessage> storedMessages,
  ) {
    final heldAnswers = <String, ChatMessage>{
      for (final message in _messages)
        if (message.role == 'assistant' &&
            message.metadata?[kMessageModelIdxMetadataKey] is int)
          message.id: message,
    };
    if (!heldAnswers.values.any((answer) => answer.isStreaming)) {
      return storedMessages;
    }
    var changed = false;
    final kept = <ChatMessage>[];
    for (final message in storedMessages) {
      final parentId = message.metadata?['parentId'];
      final siblings = [
        for (final version in message.versions)
          if (heldAnswers[version.id] case final held?
              when parentId != null && held.metadata?['parentId'] == parentId)
            held,
      ];
      // Text on a stored copy is not completion: the server's own `done` is.
      final unfinished = {
        ...?(message.metadata?[kMessageUnfinishedAnswersMetadataKey] as List?)
            ?.whereType<String>(),
      };
      final running =
          (heldAnswers[message.id]?.isStreaming == true &&
              (!answerLanded(message) ||
                  unfinished.contains(message.id))) ||
          message.versions.any(
            (version) =>
                heldAnswers[version.id]?.isStreaming == true &&
                (!_comparisonVersionLanded(version) ||
                    unfinished.contains(version.id)),
          );
      if (siblings.isEmpty || !running) {
        kept.add(message);
        continue;
      }
      changed = true;
      final revived = {for (final sibling in siblings) sibling.id};
      kept
        ..add(
          message.copyWith(
            versions: [
              for (final version in message.versions)
                if (!revived.contains(version.id)) version,
            ],
          ),
        )
        ..addAll(siblings);
    }
    return changed ? List<ChatMessage>.unmodifiable(kept) : storedMessages;
  }

  /// [copy] with each answer that ended here as it is shown, where the copy
  /// still has it running only because its end waits to be stored
  /// ([_endsBeingStored]), or was stopped here. So is one shown whole, as the
  /// server has it by now, where the copy still doubts that it has ended
  /// ([kEndUnknownMetadataKey]). A comparison is taken as stored: the copy holds the
  /// other answers as versions, which on screen are messages of their own.
  List<ChatMessage> _withEndsShownHere(List<ChatMessage> copy) {
    final db = _maybeDatabase();
    final chatId = _ref.read(activeConversationProvider)?.id;
    if (db == null || chatId == null) return copy;
    bool doubted(ChatMessage message) =>
        message.metadata?[kEndUnknownMetadataKey] == true;
    final ended = {
      for (final message in _messages)
        if (!message.isStreaming &&
            (_endsBeingStored.contains((db, chatId, message.id)) ||
                message.metadata?[kSettledHereMetadataKey] == true ||
                doubted(message)))
          message.id: message,
    };
    final whole = {
      for (final message in _messages)
        if (message.role == 'assistant' &&
            !message.isStreaming &&
            message.content.trim().isNotEmpty &&
            !_ChatMessagesDoneRecovery._serverReportsRunning(message) &&
            !doubted(message))
          message.id: message,
    };
    if (ended.isEmpty && whole.isEmpty) return copy;
    return [
      for (final message in copy)
        if ((doubted(message) ? whole : ended)[message.id] case final shown?
            when (doubted(message) ||
                    answerRuns(message, AnswerState.written)) &&
                message.versions.every(
                  (version) => shown.versions.any((v) => v.id == version.id),
                ))
          shown
        else
          message,
    ];
  }

  /// [copy], and at its end the messages shown that the LibreChat server refused,
  /// each with why, or that were stopped before it took them: no copy has them, and they are there to be sent again. Not one
  /// that the copy has after all, under the id its server gave it.
  List<ChatMessage> _withRefusedHere(List<ChatMessage> copy) {
    final shown = {for (final message in _messages) message.id};
    bool has(ChatMessage question) => copy.any(
      (message) =>
          message.id == question.id ||
          message.role == 'user' &&
              !shown.contains(message.id) &&
              message.content.trim() == question.content.trim() &&
              message_tree.chatMessageParentId(message) ==
                  message_tree.chatMessageParentId(question),
    );
    final refused = [
      for (final (at, answer) in _messages.indexed)
        if (at > 0 && answer.role == 'assistant' && !answer.isStreaming)
          if (_messages[at - 1] case final question
              when question.role == 'user' &&
                  question.metadata?[_kLibreChatPendingKey] == true &&
                  !has(question)) ...[question, answer],
    ];
    return refused.isEmpty ? copy : [...copy, ...refused];
  }

  /// [copy] with the answers as a server's filters left them, until the store has
  /// them so: one read before that still has the text from before, or less. Once it
  /// says anything else, what was left counts no more.
  List<ChatMessage> _withTextsLeftByOutlet(List<ChatMessage> copy) {
    if (leftByOutlet.isEmpty) return copy;
    return [
      for (final message in copy)
        switch (leftByOutlet[message.id]) {
          null => message,
          (:final before, :final left)
              when message.content == left ||
                  !hasStillTextGiven(before, message.content) &&
                      !serverBodyTruncatesLocal(before, message.content) =>
            () {
              leftByOutlet.remove(message.id);
              return message;
            }(),
          final changed => changed.shownIn(message),
        },
    ];
  }

  /// Shows [copy], the server's. One without a message is taken for a chat not
  /// read yet, unless it was [justRead]: the chat is empty then.
  void _adoptServerMessages(
    List<ChatMessage> copy, {
    required String source,
    bool justRead = false,
  }) {
    final storedMessages = _withEndsShownHere(_withTextsLeftByOutlet(copy));
    final serverMessages = _withRefusedHere(
      _keepRunningComparisonAnswers(
        _withRunningReplies(_withoutAnswersFinishedHere(storedMessages)),
      ),
    );
    if (!_shouldAdoptServerMessages(
      serverMessages,
      emptied: justRead && copy.isEmpty,
    )) {
      _recheckEarlierAnswers();
      return;
    }

    if (this._shouldProtectLocalStreamingState) {
      DebugLogger.log(
        'Skipping server _messages adoption during active streaming '
        '(source: $source, message: ${_messages.lastOrNull?.id ?? "unknown"})',
        scope: 'chat/providers',
      );
      return;
    }

    // A send's answer placeholder is local until its transport attaches,
    // and only then is it protected. A copy of the chat that lands first --
    // a new chat pulled into the database, the chat read again after its
    // tags changed -- has the question and not the placeholder: adopting it
    // dropped the placeholder, and the stream that attached a moment later
    // had no answer to write into.
    // Continue Response, until its stream attaches: the stored copy still
    // has the answer finished, and adopting it would end the continuation
    // before it starts.
    final continuing = _continuationPending;
    if (continuing != null &&
        _messages.lastOrNull?.id == continuing &&
        _messages.last.isStreaming) {
      DebugLogger.log(
        'Skipping server _messages adoption while an answer is being continued '
        '(source: $source)',
        scope: 'chat/providers',
      );
      return;
    }

    if (_awaitsUnstoredPlaceholder(storedMessages)) {
      DebugLogger.log(
        'Skipping server _messages adoption while an answer is only local '
        '(source: $source)',
        scope: 'chat/providers',
      );
      return;
    }

    final needsCleanup = _shouldCleanupStreamingFromServer(serverMessages);

    _heldOffMessages = null;
    _clearStreamingBuffer();
    _streamingSyncTimer?.cancel();
    _streamingSyncTimer = null;
    _streamingContentTimer?.cancel();
    _streamingContentTimer = null;
    _clearStreamingContent();

    final tailBefore = _messages.lastOrNull?.id;
    shownIds.reread(_messages, serverMessages);
    // Preserve while `_boundRemoteMessageId` is still set. Dropping transport
    // first cleared that binding (and the resume task monitor), so a stale
    // empty echo under the foreign server id could replace the local streaming
    // tail and retire the stream early.
    _messages = _restoreLiveTransportRunState(
      _preserveFreshLocalMessageState(serverMessages),
      _ref.read(activeConversationProvider),
      fromCopy: true,
    );
    _syncStreamingProfileWithState();

    // Only tear down transport when this adopt ends the stream. A preserved
    // still-streaming echo must keep the resume monitor / socket binding /
    // bound remote id intact for later polls and socket deltas.
    // Genuine completion uses the full cancellation path so streaming profile
    // state is finalized. The fallback below only retires stale transport
    // ownership after adoption leaves no streaming assistant.
    if (needsCleanup) {
      _cancelMessageStream();
    } else if (!_hasStreamingAssistant) {
      if (_hasTrackedStreamingTransport) {
        _dropStreamingTransportState(source: 'server adoption from $source');
      }
    }

    DebugLogger.log(
      'Adopted server conversation snapshot from $source '
      '(${serverMessages.length} messages)',
      scope: 'chat/providers',
    );
    // Another person's reply this copy is the first to show running is
    // followed to its end: no event of this account's would end it here.
    // A monitor still on another reply, one a branch change replaced, moves
    // to this one.
    if (_tailIsAnotherPersons &&
        (_messages.lastOrNull?.isStreaming ?? false) &&
        _remoteTaskMonitorMessageId != _messages.last.id) {
      _engageReopenedTailMonitor(_messages.last.id);
    }
    if (_messages.lastOrNull?.id != tailBefore) _followAnswerNotStartedHere();
    // After adoption: the copy may be the first to show the answers.
    _recheckEarlierAnswers();
  }

  /// [serverMessages] with what this device recorded on its own copies of
  /// the answers (see [withTetherRecordOf]): Open WebUI's copies keep
  /// neither that one of the user's devices was asked nor the relay that
  /// failed.
  ///
  /// Matched by answer id, wherever either side keeps the answer: on screen
  /// or among another answer's versions, as a comparison's other answers and
  /// a regeneration's earlier ones are kept. A version holds no record of its
  /// own, so [_deviceAnswerIds] keeps it for an answer seen on screen first.
  List<ChatMessage> _withLocalTetherRecords(List<ChatMessage> serverMessages) {
    final viaTether = <String>{};
    final relayErrors = <String, ChatMessageError>{};
    for (final message in _messages) {
      if (message.role != 'assistant') continue;
      for (final version in message.versions) {
        if (_deviceAnswerIds.contains(version.id)) viaTether.add(version.id);
        if (version.error case final error? when _readHere(error)) {
          relayErrors[version.id] = error;
        }
      }
      if (answerViaTether(message)) viaTether.add(message.id);
      if (message.error case final error? when _readHere(error)) {
        relayErrors[message.id] = error;
      }
    }
    _deviceAnswerIds = viaTether;
    if (viaTether.isEmpty && relayErrors.isEmpty) return serverMessages;
    bool recorded(String id) =>
        viaTether.contains(id) || relayErrors.containsKey(id);

    var changed = false;
    final kept = <ChatMessage>[];
    for (final message in serverMessages) {
      // A resumed tail may be bound to the server's id for it.
      final localId =
          !recorded(message.id) &&
              message.id == _boundRemoteMessageId &&
              _messages.isNotEmpty
          ? _messages.last.id
          : message.id;
      var next = recorded(localId)
          ? withTetherRecordOf(
              message,
              localError: relayErrors[localId],
              viaTether: viaTether.contains(localId),
            )
          : message;
      final versions = next.versions;
      final keptVersions = [
        for (final version in versions)
          recorded(version.id)
              ? withTetherRecordOfVersion(
                  version,
                  localError: relayErrors[version.id],
                  viaTether: viaTether.contains(version.id),
                )
              : version,
      ];
      for (var index = 0; index < versions.length; index++) {
        if (!identical(keptVersions[index], versions[index])) {
          next = next.copyWith(versions: keptVersions);
          break;
        }
      }
      changed = changed || !identical(next, message);
      kept.add(next);
    }
    return changed ? List<ChatMessage>.unmodifiable(kept) : serverMessages;
  }

  /// [serverMessages] with what this device read of their documents, which a
  /// copy straight from the server does not have.
  List<ChatMessage> _withDeviceText(List<ChatMessage> serverMessages) {
    final shown = {for (final message in _messages) message.id: message};
    return [
      for (final message in serverMessages)
        if (shown[message.id] case final earlier?)
          messageWithDeviceText(message, earlier)
        else
          message,
    ];
  }

  /// Whether this device read more in [error] than its text.
  static bool _readHere(ChatMessageError error) =>
      error.relay != null || error.failure != null;

  /// [incomingMessages] with what the messages on screen have and they lack.
  /// As they are when not [ofShownChat]: another chat, a branch of the one on
  /// screen perhaps, can have the same message ids.
  List<ChatMessage> _preserveFreshLocalMessageState(
    List<ChatMessage> incomingMessages, {
    bool ofShownChat = true,
  }) {
    if (!ofShownChat || _messages.isEmpty || incomingMessages.isEmpty) {
      return incomingMessages;
    }
    final serverMessages = _withDeviceText(
      _withLocalTetherRecords(incomingMessages),
    );

    final localTrailingUserId = _messages
        .where((message) => message.role == 'user')
        .lastOrNull
        ?.id;
    final serverTrailingUserId = serverMessages
        .where((message) => message.role == 'user')
        .lastOrNull
        ?.id;
    final localById = <String, ChatMessage>{
      for (final message in _messages)
        // Also index empty placeholders that still carry a local-only
        // streaming state or `modelName`, so a stale pre-first-token snapshot
        // can't drop local turn state before the metadata merge runs. Keep the
        // trailing user's attachments for the same lagging-snapshot window.
        if ((message.role == 'assistant' &&
                (message.isStreaming ||
                    message.content.trim().isNotEmpty ||
                    message.statusHistory.isNotEmpty ||
                    message.followUps.isNotEmpty ||
                    messageModelName(message) != null)) ||
            (message.id == localTrailingUserId &&
                message.id == serverTrailingUserId &&
                (message.attachmentIds?.isNotEmpty == true ||
                    message.files?.isNotEmpty == true)))
          message.id: message,
    };
    if (localById.isEmpty) {
      return serverMessages;
    }

    // Content preservation only protects the streaming tail — the one message
    // that may be mid-finalization when a lagging snapshot arrives. Older,
    // already-completed assistant messages must defer to the server so an
    // authoritative refresh can correct or truncate them.
    final localTailId = _messages.last.role == 'assistant'
        ? _messages.last.id
        : null;
    final serverHasAdditionalMessages =
        serverMessages.length > _messages.length;

    var changed = false;
    final merged = <ChatMessage>[];
    for (final serverMessage in serverMessages) {
      // A socket resume binds a foreign server message_id to the local tail; a
      // lagging snapshot may carry that remote id instead of the local
      // placeholder id, so resolve it back to the tail.
      final boundToTail =
          _boundRemoteMessageId != null &&
          serverMessage.id == _boundRemoteMessageId &&
          localTailId != null;
      final localMessage =
          localById[serverMessage.id] ??
          (boundToTail ? localById[localTailId] : null);
      if (localMessage == null) {
        merged.add(serverMessage);
        continue;
      }
      final isStreamingTail = serverMessage.id == localTailId || boundToTail;
      final preserveContent =
          isStreamingTail &&
          _shouldPreserveLocalAssistantContent(localMessage, serverMessage);
      final shouldPreserveStreamingState =
          _shouldPreserveLocalAssistantStreamingState(
            localMessage,
            serverMessage,
            isStreamingTail: isStreamingTail,
            serverHasAdditionalMessages: serverHasAdditionalMessages,
          );
      final sameResponseContent = _sameAssistantResponseText(
        localMessage.content,
        serverMessage.content,
      );
      final shouldPreserveFollowUps =
          localMessage.followUps.isNotEmpty &&
          serverMessage.role == 'assistant' &&
          serverMessage.followUps.isEmpty &&
          (sameResponseContent || preserveContent);
      final serverStatusHistory = serverMessage.statusHistory;
      final mergedStatusHistory =
          localMessage.statusHistory.isNotEmpty &&
              serverMessage.role == 'assistant' &&
              isStreamingTail &&
              (sameResponseContent || preserveContent)
          ? mergeStatusHistoryPreservingSettledLocal(
              localMessage.statusHistory,
              serverStatusHistory,
            )
          : serverStatusHistory;
      final shouldPreserveStatusHistory = !identical(
        mergedStatusHistory,
        serverStatusHistory,
      );
      final shouldPreserveUserAttachments =
          localMessage.role == 'user' &&
          serverMessage.role == 'user' &&
          localMessage.content == serverMessage.content &&
          (localMessage.attachmentIds?.isNotEmpty == true ||
              localMessage.files?.isNotEmpty == true) &&
          serverMessage.attachmentIds?.isNotEmpty != true &&
          serverMessage.files?.isNotEmpty != true;
      // Preserve a local-only modelName the server snapshot hasn't caught up to
      // (notably an empty placeholder whose first token hasn't landed).
      final shouldPreserveModelName =
          serverMessage.role == 'assistant' &&
          messageModelName(localMessage) != null &&
          messageModelName(serverMessage) == null;
      if (!preserveContent &&
          !shouldPreserveFollowUps &&
          !shouldPreserveStatusHistory &&
          !shouldPreserveUserAttachments &&
          !shouldPreserveModelName &&
          !shouldPreserveStreamingState) {
        merged.add(serverMessage);
        continue;
      }

      changed = true;
      final preservedLocalMessage = localMessage;
      // Merge local + server metadata so local-only fields (e.g. `modelName`)
      // survive a server snapshot captured before the durable payload was
      // finalized. Server values take precedence; local fills only the gaps.
      final metadata = <String, dynamic>{
        ...?preservedLocalMessage.metadata,
        ...?serverMessage.metadata,
      };
      if (shouldPreserveFollowUps) {
        // Overwrite (not putIfAbsent): the merged map may carry a stale
        // `followUps` from the server snapshot (e.g. an explicit empty list),
        // which must mirror the preserved typed `.followUps` field below.
        metadata['followUps'] = List<String>.from(
          preservedLocalMessage.followUps,
        );
      }
      if (shouldPreserveModelName) {
        // The raw server map may carry an empty/whitespace `modelName` that the
        // union spread on top of the local one; restore the normalized local
        // value so an empty server field can't blank the displayed model name.
        metadata['modelName'] = messageModelName(preservedLocalMessage);
      }
      merged.add(
        serverMessage.copyWith(
          isStreaming: shouldPreserveStreamingState
              ? true
              : serverMessage.isStreaming,
          content: preserveContent
              ? preservedLocalMessage.content
              : serverMessage.content,
          followUps: shouldPreserveFollowUps
              ? List<String>.from(preservedLocalMessage.followUps)
              : serverMessage.followUps,
          statusHistory: mergedStatusHistory,
          attachmentIds: shouldPreserveUserAttachments
              ? preservedLocalMessage.attachmentIds
              : serverMessage.attachmentIds,
          files: shouldPreserveUserAttachments
              ? preservedLocalMessage.files
              : serverMessage.files,
          metadata: metadata.isEmpty ? null : metadata,
        ),
      );
    }

    return changed ? List<ChatMessage>.unmodifiable(merged) : serverMessages;
  }

  bool _shouldPreserveLocalAssistantStreamingState(
    ChatMessage localMessage,
    ChatMessage serverMessage, {
    required bool isStreamingTail,
    required bool serverHasAdditionalMessages,
  }) {
    if (!isStreamingTail || serverHasAdditionalMessages) {
      return false;
    }
    // The role / streaming / responseDone / error guards are all re-checked by
    // _isStaleStreamingAssistantEcho, so delegate directly rather than
    // duplicating them here.
    return _isStaleStreamingAssistantEcho(localMessage, serverMessage);
  }

  bool _isStaleStreamingAssistantEcho(
    ChatMessage localMessage,
    ChatMessage serverMessage,
  ) {
    if (localMessage.role != 'assistant' ||
        serverMessage.role != 'assistant' ||
        !localMessage.isStreaming ||
        serverMessage.isStreaming) {
      return false;
    }
    if (serverMessage.metadata?['responseDone'] == true ||
        serverMessage.metadata?[kSettledHereMetadataKey] == true ||
        serverMessage.error != null) {
      return false;
    }
    // Deliberately does NOT gate on statusHistory, versions, or usage. Those
    // fields are populated on the assistant message *during* streaming — the
    // server pushes status/usage updates as content-empty, non-streaming
    // snapshots before the answer tokens arrive (see streaming_helper's status/
    // usage patches). Treating their presence as "a real completed update"
    // therefore retires the active stream prematurely and drops the typing
    // footer mid-turn. Real completion is proven by responseDone/error (guarded
    // above) or by non-empty content/output/files/embeds/followUps/sources/
    // codeExecutions, so a genuinely finished turn is never a metadata-only echo.
    return serverMessage.content.trim().isEmpty &&
        serverMessage.output?.isNotEmpty != true &&
        serverMessage.files?.isNotEmpty != true &&
        serverMessage.embeds?.isNotEmpty != true &&
        serverMessage.followUps.isEmpty &&
        serverMessage.sources.isEmpty &&
        serverMessage.codeExecutions.isEmpty;
  }

  bool _shouldPreserveLocalAssistantContent(
    ChatMessage localMessage,
    ChatMessage serverMessage,
  ) {
    if (serverMessage.role != 'assistant') {
      return false;
    }
    if (!_hasLocalStreamingProvenance(localMessage)) {
      return false;
    }
    if (serverBodyDropsLocalSemanticDetails(
      localMessage.content,
      serverMessage.content,
    )) {
      return true;
    }
    if (serverBodyDropsLocalReasoningTiming(
      localMessage.content,
      serverMessage.content,
    )) {
      return true;
    }
    // An answer of blocks alone has no words to compare.
    return serverBodyTruncatesLocal(
          localMessage.content,
          serverMessage.content,
        ) ||
        (localMessage.content.trim().isNotEmpty &&
            serverMessage.content.trim().isEmpty);
  }

  bool _hasLocalStreamingProvenance(ChatMessage message) {
    final metadata = message.metadata;
    return message.isStreaming ||
        metadata?['responseDone'] == true ||
        metadata?['transport'] != null ||
        metadata?['taskId'] != null ||
        metadata?['hasActiveAbortHandle'] == true;
  }

  bool _sameAssistantResponseText(String left, String right) {
    return left == right || left.trim() == right.trim();
  }

  /// Checks if streaming cleanup is needed when adopting server messages.
  /// Must be called BEFORE updating state, as it compares current local state
  /// with incoming server state.
  bool _shouldCleanupStreamingFromServer(List<ChatMessage> serverMessages) {
    if (serverMessages.isEmpty) return false;
    if (!_hasStreamingAssistant) return false;

    // Find the local streaming assistant message
    final localStreamingMsg = _messages.lastWhere(
      (m) => m.role == 'assistant' && m.isStreaming,
      orElse: () => _messages.last,
    );

    // Find the same message in server messages by local id, or by the foreign
    // id a socket resume bound to this tail (`_boundRemoteMessageId`).
    final serverMsg = serverMessages.where(
      (m) =>
          m.id == localStreamingMsg.id ||
          (_boundRemoteMessageId != null && m.id == _boundRemoteMessageId),
    );
    if (serverMsg.isNotEmpty && !serverMsg.first.isStreaming) {
      final serverMessage = serverMsg.first;
      // A stale empty non-streaming echo of the in-flight assistant must not
      // retire the stream — UNLESS the server has already moved past this turn
      // (it carries more messages than we hold locally), which proves the turn
      // completed and the echo is no longer the tail. Mirrors the
      // additional-messages guard in _shouldPreserveLocalAssistantStreamingState
      // so the cleanup and preserve paths agree.
      final serverHasAdditionalMessages =
          serverMessages.length > _messages.length;
      if (!serverHasAdditionalMessages &&
          _isStaleStreamingAssistantEcho(localStreamingMsg, serverMessage)) {
        DebugLogger.log(
          'Ignoring stale non-streaming server echo for active message '
          '${localStreamingMsg.id}',
          scope: 'chat/providers',
        );
        return false;
      }
      DebugLogger.log(
        'Server indicates streaming complete for message ${localStreamingMsg.id}',
        scope: 'chat/providers',
      );
      return true;
    }

    // Also check if server has MORE messages than local - if so, streaming must be done
    // (e.g., server has [assistant(done), user] but local only has [assistant(streaming)])
    if (serverMessages.length > _messages.length) {
      // Server has additional messages, so any local streaming must have completed
      DebugLogger.log(
        'Server has more messages (${serverMessages.length} vs ${_messages.length}) - '
        'streaming must be complete',
        scope: 'chat/providers',
      );
      return true;
    }

    return false;
  }

  /// Stores what the shown answer has by now, where no run of its own does.
  Future<void> _echoShownAnswer() async {
    if (!_hasStreamingAssistant) return;
    final activeId = _ref.read(activeConversationProvider)?.id;
    if (activeId == null || activeId.isEmpty || isTemporaryChat(activeId)) {
      return;
    }
    final db = _maybeDatabase();
    if (db == null) {
      return;
    }
    syncStreamingBuffer();
    final messages = _messages;
    final assistant = messages.lastOrNull;
    if (assistant?.role != 'assistant' ||
        assistant!.metadata?['transport'] == kDirectTransport ||
        _writesHermesAnswer(_ref, activeId, assistant.id)) {
      return;
    }
    final trailingUser = _trailingUserMessage(messages);
    final ChatLocks locks;
    try {
      locks = _ref.read(chatLocksProvider);
    } catch (_) {
      return;
    }
    await _writeTurnEcho(
      db: db,
      locks: locks,
      chatId: activeId,
      trailingUser: trailingUser,
      assistant: assistant,
    );
  }
}

/// The open chat after Open WebUI said that one of its prompts was settled before.
extension ChatSettledPrompts on ChatMessagesNotifier {
  /// Reads the chat again; whether [pending] waits no more in it.
  Future<bool> readAfterSettledPrompt(
    OpenWebUiPendingToolPrompt pending,
  ) async {
    final chatId = _ref.read(activeConversationProvider)?.id;
    if (chatId == null) return false;
    final api = _ref.read(apiServiceProvider);
    final session = _ref.read(openWebUiAuthSessionEpochProvider);
    try {
      final pulled = await _ref
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
      if (pulled == null ||
          _disposed ||
          !identical(_ref.read(apiServiceProvider), api) ||
          !identical(_ref.read(openWebUiAuthSessionEpochProvider), session) ||
          _ref.read(activeConversationProvider)?.id != chatId) {
        return false;
      }
      _adoptServerMessages(pulled.messages, source: 'settled prompt');
    } catch (_) {
      return false;
    }
    final row = _messages.where((m) => m.id == pending.messageId).toList();
    return findPendingOpenWebUiToolPrompt(row)?.prompt.identity !=
        pending.prompt.identity;
  }
}
