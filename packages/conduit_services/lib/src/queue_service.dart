part of 'turns_service.dart';

// ---------------------------------------------------------------------------
// queue.* -- messages queued behind a running answer
// ---------------------------------------------------------------------------

/// `queue.*`: the core's [ChatDraftQueueController] in a chat's scope (the
/// app's own, on a phone), and how its batch goes out through
/// [TurnsService]'s turns.
extension TurnsQueue on TurnsService {
  /// The windows' chats that a change of account closes, their queues with
  /// them.
  Iterable<ProviderContainer> get chatsAnAccountChangeEnds => [
    for (final session in _sessions)
      if (!session.root &&
          !session.scope.isDisposed &&
          _endedBy(AccountChange.chatsAccount, session))
        session.scope.container,
  ];

  /// [chatId]'s queue: the core's [ChatDraftQueueController] in the chat's
  /// scope. A chat with no scope has no answer running and nothing queued.
  QueueState queueGet(String chatId) {
    final session = _sessionOf(chatId);
    if (session == null || session.scope.isDisposed) {
      return _asTold(QueueState(chatId: chatId));
    }
    return _asTold(_queueState(session));
  }

  /// `queue.get`: [queueGet], and of a chat with no scope whether a stored
  /// reply still runs in it, and whether that is this account's to stop:
  /// another person's in a shared chat, or one a crash left running, which
  /// only Stop ends.
  Future<QueueState> queueRead(String chatId) async {
    if (hasScope(chatId)) return queueGet(chatId);
    final account = AccountScope.capture(_container);
    final stored = await readStoredConversation(_container, chatId);
    account.require('reading the queue');
    if (stored == null || hasScope(chatId)) return queueGet(chatId);
    final facts = storedReplyFacts(
      withAnswerServerWrites(
        _container,
        chatId,
        stored.messages,
        ownerId: stored.userId,
      ),
      userId: _container.read(currentUserProvider2)?.id,
      ownerId: stored.userId,
      states: _queuedCompletions?.answersOf(chatId) ?? const {},
    );
    return _asTold(
      QueueState(
        chatId: chatId,
        answering: facts.answering,
        stop: facts.stop,
        // Not beside the Stop of one that a crash left running: nothing would send
        // what is queued behind it.
        offer:
            facts.stop &&
            serverWritesAnswerIn(
              _container,
              chatId,
              stored.messages,
              ownerId: stored.userId,
            ),
      ),
    );
  }

  /// Done once the copies of queued files that are being made are.
  Future<void> queuedCopiesMade() async {
    while (_copying.isNotEmpty) {
      await Future.wait([..._copying.values]);
    }
  }

  /// `queue.add`, answered once the message is stored, where it can be: until
  /// then only the window has it. [QueueState.kept] says whether it is. The queue
  /// is told as it is by then.
  Future<QueueState> queueAddStored(QueueAdd request) async {
    final told = _toldElsewhere.contains(request.chatId);
    if (told) await _queuedUntilLookedAt(request);
    final QueueState state;
    try {
      state = await queueAddToShown(request);
    } catch (_) {
      if (told) _publishAnswering(request.chatId);
      rethrow;
    }
    final session = _sessionOf(request.chatId);
    if (session == null || session.root || session.scope.isDisposed) {
      return state;
    }
    final scope = session.scope.container;
    if (scope.read(activeChatDraftQueueProvider) case final queue?
        when scope.read(queueIsKeptProvider)) {
      final kept = await scope
          .read(chatDraftQueueProvider.notifier)
          .allKept(queue.id);
      if (session.scope.isDisposed) return state.copyWith(kept: kept);
      final now = _publishQueue(session);
      return now.copyWith(
        kept: now.kept && kept,
        firstInSession: state.firstInSession,
      );
    }
    return state;
  }

  /// `queue.add`: [queueAdd], its context and held files judged for the model the
  /// message will go to ([_shownModel]), whichever wrote the running answer. Only
  /// judged: the scope keeps the running answer's model until the batch goes.
  Future<QueueState> queueAddToShown(QueueAdd request) async {
    if (request.openChat ||
        request.context.isEmpty &&
            !request.fileIds.any(
              (id) =>
                  DirectFilesService.holds(id) || id.startsWith('data:image/'),
            )) {
      return queueAdd(request);
    }
    final account = AccountScope.capture(_container);
    Model? shown;
    try {
      shown = await _shownModel(_queueSession(request.chatId));
    } on Exception catch (error) {
      // The batch asks again when it goes, and is refused then with the
      // reason; its context is judged by the last answer's model till then.
      DebugLogger.warning(
        'queue-model-unknown',
        scope: 'daemon/turns',
        data: {'error': error.runtimeType.toString()},
      );
    }
    account.require('the message is queued');
    return queueAdd(request, model: shown);
  }

  /// Queues what the composer holds behind [QueueAdd.chatId]'s running
  /// answer, as mobile's Queue does: its files and context go with it.
  /// With [QueueAdd.openChat], those are the app composer's tray, as the
  /// page showed it. [model] is the model the message goes to when that is
  /// not the scope's.
  QueueState queueAdd(QueueAdd request, {Model? model}) {
    // The app composer's tray is the open chat's only files and context,
    // named or not: files of the request's own would be left behind.
    if ((request.shownTray != null && !request.openChat) ||
        (request.openChat &&
            (request.fileIds.isNotEmpty || request.context.isNotEmpty))) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage:
            'shownTray goes only with openChat, as the message\'s only files '
            'and context',
      );
    }
    if (request.openChat) return _queueInOpenChat(request);
    // A Desktop Gateway's chat has a queue of its own, on the gateway.
    if (request.fileIds.any(HermesFilesService.holds)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'files held for Hermes go only to a Hermes agent',
      );
    }
    final session = _queueSession(request.chatId);
    final scope = session.scope.container;
    _refuseUnqueueable(scope);
    // The app composer's tray is the app's own: only what it shows goes.
    if (session.root) _refuseWhileAppComposerHolds(scope);
    final held = _heldForQueue(
      request,
      scope,
      model ?? scope.read(selectedModelProvider),
    );
    // The scope's tray is the draft's: the core captures it for the queue.
    final tray = scope.read(attachedFilesProvider.notifier)..clearAll();
    for (final id in request.fileIds) {
      if (held[id] case final file?) {
        tray.addUploaded([file]);
      } else if (_files?.states([id]) case final file?) {
        tray.addUploaded(file);
      } else {
        tray.addRemoteFile(_uploaded(id));
      }
    }
    final context = scope.read(contextAttachmentsProvider.notifier)..clear();
    for (final attachment in request.context) {
      context.add(contextFromDto(attachment));
    }
    try {
      final state = _enqueue(session, request, model: model);
      _queuedFiles.addAll(held.keys);
      _directFiles?.queuedIn(request.chatId, held.keys);
      _copyQueued(session, held.values);
      return state;
    } on RpcError {
      tray.clearAll();
      context.clear();
      rethrow;
    }
  }

  /// [queueAdd] in the app's open chat: the app composer's whole tray goes
  /// with the message, as the app's own Queue takes it, once it is what the
  /// page showed ([QueueAdd.shownTray]).
  QueueState _queueInOpenChat(QueueAdd request) {
    if (!_followsAppChat) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'this host shows no chat of its own',
      );
    }
    if (request.chatId != _appChatId()) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'closed'},
        debugMessage: 'the app has another chat open',
      );
    }
    final session = _holdAppChat();
    try {
      final scope = _actOn(session);
      _refuseUnqueueable(scope);
      final shown = request.shownTray;
      if (shown == null) {
        _refuseWhileAppComposerHolds(scope);
      } else {
        final named = shown.toSet();
        final present = <String>{
          for (final file in scope.read(attachedFilesProvider))
            composerTrayFileKey(file),
          ..._shownContextKeys(scope),
        };
        if (!const SetEquality<String>().equals(named, present)) {
          throw const RpcError(
            code: ConduitErrorCodes.conflict,
            args: <String, String>{'reason': 'trayChanged'},
            debugMessage: 'the app\'s composer tray is not the one shown',
          );
        }
      }
      return _enqueue(session, request);
    } finally {
      _release(session);
    }
  }

  void _refuseUnqueueable(ProviderContainer scope) {
    if (scope.read(chatDraftQueueOfferProvider)) return;
    throw const RpcError(
      code: ConduitErrorCodes.conflict,
      debugMessage: 'that chat takes no queued message now',
    );
  }

  /// Queues [request]'s words with what [session]'s tray holds, which the
  /// core takes for the draft.
  QueueState _enqueue(_ChatSession session, QueueAdd request, {Model? model}) {
    final queue = session.scope.container.read(chatDraftQueueProvider.notifier);
    final QueuedChatDraft? draft;
    try {
      draft = queue.enqueue(
        composerWireText(request.text, request.mentions, model: null),
        model: model,
      );
    } on ChatContextNotTakenException {
      // As a send carrying it is refused.
      throw TurnsService._contextNotOffered;
    }
    if (draft == null) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        debugMessage: 'the answer ended before the message was queued',
      );
    }
    if (request.fromDraft) queue.takeFromDraft(draft.id);
    final first = queue.takeLifetimeNotice();
    return _publishQueue(session, force: true).copyWith(firstInSession: first);
  }

  QueueState queueEdit(QueueEdit request) {
    final session = _queueSession(request.chatId);
    final edited = session.scope.container
        .read(chatDraftQueueProvider.notifier)
        .editDraft(request.draftId, request.text);
    if (!edited) _refuseQueueChange();
    return _publishQueue(session, force: true);
  }

  /// Takes a message out, keeping it for `queue.restore` for
  /// [_restoreWindow] when every one of its files had finished uploading
  /// (an upload is never resumed), as mobile's Undo does.
  QueueState queueRemove(QueueDraftRef request) {
    final session = _queueSession(request.chatId);
    final scope = session.scope.container;
    final queue = scope.read(activeChatDraftQueueProvider);
    final draft = queue?.draftById(request.draftId);
    final files = queue == null || draft == null
        ? const <QueuedDraftAttachment?>[]
        : chatDraftFiles(
            queue,
            draft,
            scope.read(queuedDraftAttachmentsProvider),
          );
    final removed = scope
        .read(chatDraftQueueProvider.notifier)
        .removeDraft(request.draftId);
    if (!removed) _refuseQueueChange();
    final at = _now();
    _removedDrafts.removeWhere((_, kept) => !kept.restorable(at));
    if (files.every(
      (file) =>
          file != null &&
          file.upload.status == FileUploadStatus.completed &&
          file.upload.fileId != null,
    )) {
      _removedDrafts[request.draftId] = (
        chatId: request.chatId,
        queue: queue!,
        draft: draft!,
        index: queue.drafts.indexOf(draft),
        files: <QueuedDraftAttachment>[for (final file in files) file!],
        seenOrder: <String>[for (final other in queue.drafts) other.id],
        at: at,
      );
      _settleAfterRestoreWindow();
    }
    return _publishQueue(session, force: true);
  }

  /// Puts back a message [queueRemove] took out within [_restoreWindow],
  /// between the neighbours it had. Refused (`conflict`) after that, for
  /// one that cannot come back, and in another chat or account.
  QueueState queueRestore(QueueDraftRef request) {
    final session = _queueSession(request.chatId);
    // Kept until it is back: a refused ask (another chat's, say) leaves it
    // for its own chat to put back.
    final kept = _removedDrafts[request.draftId];
    if (kept == null ||
        kept.chatId != request.chatId ||
        !kept.restorable(_now()) ||
        !session.scope.container
            .read(chatDraftQueueProvider.notifier)
            .restoreDraft(
              kept.queue,
              kept.draft,
              kept.index,
              attachments: kept.files,
              seenOrder: kept.seenOrder,
            )) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        debugMessage: 'that message can no longer be put back',
      );
    }
    _removedDrafts.remove(request.draftId);
    return _publishQueue(session, force: true);
  }

  /// Takes one file out of a queued message, by its
  /// [QueuedAttachmentDto.key].
  QueueState queueRemoveFile(QueueFileRef request) {
    final session = _queueSession(request.chatId);
    final removed = session.scope.container
        .read(chatDraftQueueProvider.notifier)
        .removeDraftAttachment(request.draftId, request.key);
    if (!removed) _refuseQueueChange();
    return _publishQueue(session, force: true);
  }

  /// Stops the running answer and sends one queued message now; the others
  /// wait for that turn, as on mobile.
  Future<QueueSendNowResult> queueSendNow(QueueDraftRef request) async {
    await _refuseSendNowFiles(_queueSession(request.chatId), request.draftId);
    // The chat can have been closed meanwhile, and opened again.
    final session = _queueSession(request.chatId);
    final before = session.stoppedToSend;
    session.noteStopToSend();
    final ChatDraftSendNowOutcome outcome;
    try {
      outcome = await session.scope.container
          .read(chatDraftQueueProvider.notifier)
          .sendNow(request.draftId);
    } finally {
      // Ended by now: held longer, it would keep a whole turn in memory.
      session.stoppedToSend = before;
    }
    return QueueSendNowResult(
      outcome: outcome.name,
      queue: session.scope.isDisposed
          ? QueueState(chatId: request.chatId)
          : _publishQueue(session, force: true),
    );
  }

  Future<QueueState> queueRetry(QueueRetry request) async {
    final session = _queueSession(request.id);
    final scope = session.scope.container;
    session.holds++;
    try {
      final queue = scope.read(chatDraftQueueProvider.notifier);
      EarlierMessages? earlier;
      if (scope.read(selectedModelProvider) case final model?
          when scope.read(activeChatDraftQueueProvider) != null) {
        earlier = _agreedTo(session, model, request.earlierMessages);
      }
      final agreed = earlier == null ? null : await _yesTo(earlier, session);
      if (!session.scope.isDisposed) {
        // The batch takes the chat along as it goes out, if one does.
        queue.retryAdmission(agreed: agreed, draftId: request.draftId);
      }
      return _publishQueue(session, force: true);
    } finally {
      _release(session);
    }
  }

  _ChatSession _queueSession(String chatId) {
    final session = _sessionOf(chatId);
    if (session == null || session.scope.isDisposed) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'chatId': chatId},
        debugMessage: 'nothing is queued in that chat',
      );
    }
    return session;
  }

  Never _refuseQueueChange() => throw const RpcError(
    code: ConduitErrorCodes.conflict,
    debugMessage: 'that message is being sent, or is gone',
  );

  /// A file this daemon did not upload to Open WebUI: LibreChat's, or one
  /// picked from the server, as the tray takes one already uploaded.
  FileInfo _uploaded(String id) {
    final name =
        chatFileName(_container.read(libreChatUploadedFilesProvider)[id]) ??
        'file';
    final now = DateTime.now();
    return FileInfo(
      id: id,
      filename: name,
      originalFilename: name,
      size: 0,
      mimeType: '',
      createdAt: now,
      updatedAt: now,
    );
  }

  bool _queued(_ChatSession session) =>
      !session.scope.isDisposed &&
      (session.scope.container
              .read(activeChatDraftQueueProvider)
              ?.drafts
              .isNotEmpty ??
          false);

  QueueState _queueState(_ChatSession session) {
    final scope = session.scope.container;
    final chatId = session.chatId ?? '';
    final facts = scope.read(composerBusyFactsProvider);
    final busy = QueueState(
      chatId: chatId,
      kept:
          scope.read(queueIsKeptProvider) &&
          !scope.read(queueLacksOneProvider),
      offer: facts.queue,
      answering: facts.answering,
      stop: facts.stop,
      hermes: switch (facts.hermes) {
        ComposerBusyHermes.none => QueueHermes.none,
        ComposerBusyHermes.steer => QueueHermes.steer,
        ComposerBusyHermes.nextOnly => QueueHermes.nextOnly,
      },
    );
    final queue = scope.read(activeChatDraftQueueProvider);
    if (queue == null) return busy;
    final unsaid = queue.admissionFailed ? earlierMessagesNotSent(scope) : null;
    final held = scope.read(queuedDraftAttachmentsProvider);
    return busy.copyWith(
      drafts: <QueuedDraftDto>[
        for (final draft in queue.drafts)
          QueuedDraftDto(
            id: draft.id,
            text: draft.text,
            shownText: shownTextOf(draft.text),
            files: <ChatFileDto>[
              for (final file in chatDraftFiles(queue, draft, held))
                if (file != null)
                  ChatFileDto(
                    id: file.upload.fileId,
                    name: file.upload.fileName,
                    image: file.upload.isImage ?? false,
                  ),
            ],
            context: <ContextAttachmentDto>[
              for (final context in draft.contextAttachments)
                contextToDto(context),
            ],
            frozen: queue.isFrozen(draft.id),
            attachments: <QueuedAttachmentDto>[
              for (final (i, file) in chatDraftFiles(
                queue,
                draft,
                held,
              ).indexed)
                QueuedAttachmentDto(
                  key: draft.attachmentIds[i],
                  name: file?.upload.fileName,
                  image: file?.upload.isImage ?? false,
                  status: switch (file?.upload) {
                    null => QueuedAttachmentStatus.failed,
                    FileUploadState(status: FileUploadStatus.failed) =>
                      QueuedAttachmentStatus.failed,
                    FileUploadState(
                      status: FileUploadStatus.pending ||
                          FileUploadStatus.uploading,
                    ) =>
                      QueuedAttachmentStatus.uploading,
                    FileUploadState(fileId: null) =>
                      QueuedAttachmentStatus.failed,
                    _ => QueuedAttachmentStatus.ready,
                  },
                ),
            ],
            readiness: switch (chatDraftReadiness(queue, draft, held)) {
              ChatDraftReadiness.ready => QueueDraftReadiness.ready,
              ChatDraftReadiness.uploading => QueueDraftReadiness.uploading,
              ChatDraftReadiness.failed => QueueDraftReadiness.failed,
            },
          ),
      ],
      phase: switch (queue.phase) {
        ChatDraftQueuePhase.idle => QueuePhase.idle,
        ChatDraftQueuePhase.stopping => QueuePhase.stopping,
        ChatDraftQueuePhase.admitting => QueuePhase.admitting,
      },
      admissionFailed: queue.admissionFailed,
      refusal: queue.admissionFailed ? queue.refusal : null,
      refusalArgs: switch (queue) {
        _
            when unsaid != null &&
                !mayStartTemporaryChat(
                  scope.read,
                  scope.read(selectedModelProvider),
                ) =>
          _cannotGoOn.args,
        _ when unsaid != null => _notAgreed(unsaid).args,
        ChatDraftQueue(admissionFailed: false) => null,
        ChatDraftQueue(fileRefusal: final refusal?) => OpenChatSend.fileRefused(
          refusal,
        ).args,
        ChatDraftQueue(backendRefusal: final reason?) => backendRefusal(
          reason,
          model: '',
        ).args,
        _ => null,
      },
      held: queue.held,
      sendNowOffered: chatDraftSendNowOffered(
        queue,
        answering: scope.read(chatMainAnswerActiveProvider),
      ),
    );
  }

  /// Tells the windows showing [session]'s chat that its queue changed
  /// (`queue.changed`), once per change, and keeps the scope while anything
  /// is queued.
  QueueState _publishQueue(_ChatSession session, {bool force = false}) {
    _settleQueuedFiles();
    if (session.scope.isDisposed) {
      return QueueState(chatId: session.chatId ?? '');
    }
    final state = _asTold(_queueState(session));
    if (state.drafts.isNotEmpty) {
      session.linger?.cancel();
    } else if (session.lastQueue?.drafts.isNotEmpty ?? false) {
      final turn = session.turn;
      if ((turn == null || turn.finished) &&
          session.pending == null &&
          session.holds == 0) {
        _scheduleLinger(session);
      }
    }
    if (force || state != session.lastQueue) {
      session.lastQueue = state;
      if (state.chatId.isNotEmpty) {
        _events.emit(
          ConduitEventSpecs.queueChanged,
          state,
          scope: state.chatId,
        );
      }
    }
    return state;
  }

  /// The core queue's send for [session]: the batch as one turn, through
  /// [_run] like any other, so its answer reaches the windows. Completes when
  /// the core's send does, as [durableSend] would.
  ///
  /// The batch waits for the chat to be quiet ([_untilQuiet]) without holding
  /// its admission, takes admission only then, and asks [chatQuietForTurnNow] again
  /// once it has it: anything that came in between (an answer, a delete,
  /// a stored copy) sends it back to wait, admission let go. So it claims
  /// the chat in the same moment its placeholder appears. Its turn starts
  /// once the core has committed it ([_PendingTurn.committed]).
  Future<void> _queuedSend(
    _ChatSession session,
    String text,
    List<String>? fileIds, {
    required List<FileUploadState> attachmentStates,
    List<String>? toolIds,
    List<ChatContextAttachment>? contextAttachments,
    void Function(ChatSendPlaceholderHandle handle)?
    onAssistantPlaceholderCreated,
    void Function()? onCommitted,
    EarlierMessagesYes? agreed,
    ChatSendOwner? askedBy,
    SentMessage? kept,
  }) {
    final account = AccountScope.capture(_container);
    final scope = session.scope.container;
    final model = scope.read(selectedModelProvider);
    if (model == null) {
      return Future<void>.error(
        const RpcError(
          code: ConduitErrorCodes.serverError,
          debugMessage: 'the chat has no model to send the queue with',
        ),
      );
    }
    final sent = Completer<void>();
    // On its way as it waits for the chat, too.
    final going = onItsWay(_container, () async {
      try {
        // Stored copies already given their time, for every retry below.
        final waitedOut = <Future<void>>{};
        while (true) {
          // The core sent the batch once it found no answer on screen, but
          // a turn asked for before it (words in a call) may start one, a
          // delete may begin, a stored copy may still be pulled: the batch
          // waits for all of it, without holding admission, so words said
          // meanwhile can still talk over that answer.
          await _untilQuiet(session, waitedOut: waitedOut);
          final shown = await _shownModel(session);
          final files = await _batchFiles(
            session,
            fileIds ?? const <String>[],
            attachmentStates,
            model: shown ?? model,
          );
          account.require('the queued files were read');
          try {
            await _run(
              session,
              account: account,
              modelId: (shown ?? model).id,
              userMessageId: null,
              onAdmitted: () async {
                if (!session.scope.isDisposed &&
                    !chatQuietForTurnNow(
                      session.scope.container,
                      waitedOut: waitedOut,
                    )) {
                  throw const _NotQuietYet();
                }
                // An answer that failed while the batch waited holds it for
                // the user's Send: nothing goes, and the drafts stay.
                if (!session.scope.isDisposed &&
                    scope.read(chatDraftQueueProvider.notifier).holdsNow()) {
                  throw const _QueueHeld();
                }
                // Only now: a turn that went before this one had its own.
                if (shown != null &&
                    !session.scope.isDisposed &&
                    scope.read(selectedModelProvider)?.id != shown.id) {
                  _choose(scope, shown, keepContext: true);
                }
              },
              start: (onPlaceholder) => _sendBatch(
                session,
                scope,
                text,
                files?.attachmentIds ?? fileIds,
                attachmentStates: files?.states ?? attachmentStates,
                filesModelId: files == null ? null : (shown ?? model).id,
                // What rests goes by the model that answers, set since.
                toolIds: shown == null || session.scope.isDisposed
                    ? toolIds
                    : toolIdsInUseFor(scope.read, shown),
                contextAttachments: contextAttachments,
                onPlaceholder: onPlaceholder,
                onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
                agreed: agreed,
                askedBy: askedBy,
                kept: kept,
                onCommitted: onCommitted,
                sent: sent,
              ),
            );
            return;
          } on _NotQuietYet {
            // Admission let go: wait again.
          } on _QueueHeld {
            if (!sent.isCompleted) sent.complete();
            return;
          }
        }
      } on Object catch (error, stackTrace) {
        if (!sent.isCompleted) sent.completeError(error, stackTrace);
      }
    });
    unawaited(going);
    return sent.future;
  }

  /// The model [session]'s window shows now; null in the app's open chat,
  /// whose own selection is the one shown. Throws when it cannot be told, with
  /// the reason the queue keeps where there is one: the batch is refused then,
  /// and never goes to another model than the one shown.
  Future<Model?> _shownModel(_ChatSession session) async {
    final chatId = session.chatId;
    final modelNow = this.modelNow;
    if (session.root || chatId == null || modelNow == null) return null;
    try {
      final id = await modelNow(chatId);
      final last = session.scope.isDisposed
          ? null
          : session.scope.container.read(selectedModelProvider);
      return last?.id == id ? last : await _resolveModel(id);
    } on RpcError catch (error) {
      if (backendRefusalReason(error) case final reason?) {
        throw ChatBackendNotReadyException(reason);
      }
      rethrow;
    }
  }

  /// The batch's send, once admitted while the chat is quiet.
  Future<void> _sendBatch(
    _ChatSession session,
    ProviderContainer scope,
    String text,
    List<String>? fileIds, {
    required List<FileUploadState> attachmentStates,
    String? filesModelId,
    List<String>? toolIds,
    List<ChatContextAttachment>? contextAttachments,
    required void Function(ChatSendPlaceholderHandle handle) onPlaceholder,
    void Function(ChatSendPlaceholderHandle handle)?
    onAssistantPlaceholderCreated,
    void Function()? onCommitted,
    required Completer<void> sent,
    EarlierMessagesYes? agreed,
    ChatSendOwner? askedBy,
    SentMessage? kept,
  }) async {
    final pending = session.pending?..batch = true;
    final sending = durableSend(
      scope,
      // By the window's model, set only once the batch was admitted.
      queuedTextNow(scope, text, agreed: agreed),
      fileIds,
      agreed: agreed,
      sent: kept,
      // The window's model may have been set since the queue asked.
      askedBy: askedBy == null
          ? null
          : askedOnModel(
              askedBy,
              TurnModel.chosenNow(
                scope,
                scope.read(activeConversationProvider),
              ),
            ),
      attachmentStates: attachmentStates,
      filesModelId: filesModelId,
      toolIds: toolIds,
      contextAttachments: contextAttachments,
      onAssistantPlaceholderCreated: (handle) {
        onPlaceholder(handle);
        onAssistantPlaceholderCreated?.call(handle);
      },
      // Once the core commits it: an Open WebUI chat's batch once stored
      // with its outbox operation, any other once it and its answer are in
      // the chat.
      onCommitted: onCommitted == null
          ? null
          : () {
              // Started before the batch leaves the queue, so the
              // windows never see an empty queue with nothing
              // answering.
              if (pending != null && identical(session.pending, pending)) {
                pending.committed = true;
                _project(session);
              }
              onCommitted();
            },
    );
    sending.then(
      (_) {
        if (!sent.isCompleted) sent.complete();
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!sent.isCompleted) sent.completeError(error, stackTrace);
      },
    );
    await sending;
  }
}

extension _QueuedAnswers on TurnsService {
  Future<QueuedCompletionInfo?> _queuedInfoOrNull(
    _ChatSession session,
    String messageId,
  ) async => (await readSettled(
    session.scope.container,
    queuedCompletionInfoByMessageProvider.future,
  ))[messageId];

  /// Removes the queued answer that shows [info], and says whether it did.
  Future<bool> _removeWaiting(
    _ChatSession session,
    QueuedCompletionInfo info,
  ) async {
    final messageId = info.assistantMessageId;
    final removed = await _actOn(session)
        .read(queuedCompletionActionsProvider)
        .cancel(info);
    // Nothing removed: the drain took the answer first, and it goes out as
    // the queued turn still followed.
    if (removed > 0) {
      _queuedCompletions?.followed(session.chatId ?? info.chatId, messageId);
      // Removed before its hand-off was seen: the send waiting for it ends.
      final pending = session.pending;
      if (pending != null &&
          !pending.started.isCompleted &&
          pending.assistantMessageId == messageId) {
        _endQueuedBeforeStart(session, pending, messageId);
      }
    }
    _announce(session.chatId ?? info.chatId);
    return removed > 0;
  }

  /// [_removeWaiting] for the stopped answer [messageId], where it waits.
  Future<void> _takeBackWaiting(
    _ChatSession? session,
    String? messageId,
    AccountScope account,
  ) async {
    if (session == null || messageId == null || session.scope.isDisposed) {
      return;
    }
    try {
      final info = await _queuedInfoOrNull(session, messageId);
      if (info == null || !account.isCurrent) return;
      await _removeWaiting(session, info);
    } on Object catch (error, stackTrace) {
      DebugLogger.error(
        'turn-stop-waiting-failed',
        scope: 'daemon/turns',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Never _throwNotQueued() => throw const RpcError(
    code: ConduitErrorCodes.notFound,
    debugMessage: 'that answer is not waiting to go out',
  );

  /// Cancel came as the request of answer [ref] went out: Stop is what is left,
  /// of that answer alone.
  Future<void> _stopAsItWent(_ChatSession session, QueuedTurnRef ref) async {
    final turn = session.turn;
    if (turn != null && !turn.finished && turn.messageId == ref.messageId) {
      await _stopTurn(session, turn);
    } else if (await session.scope.container.read(stopAnswerProvider)(
          ref.messageId,
        ) ==
        null) {
      _throwNotQueued();
    }
    _announce(session.chatId ?? ref.chatId);
  }
}

/// How long a message `queue.remove` took out can be put back.
const Duration _restoreWindow = Duration(seconds: 5);

/// A message `queue.remove` took out, as `queue.restore` puts it back: the
/// queue it left (its chat and account), its place, its files and the
/// order it was in.
typedef _RemovedDraft = ({
  String chatId,
  ChatDraftQueue queue,
  QueuedChatDraft draft,
  int index,
  List<QueuedDraftAttachment> files,
  List<String> seenOrder,
  DateTime at,
});

extension on _RemovedDraft {
  bool restorable(DateTime now) => now.difference(at) <= _restoreWindow;

  /// The same, once its chat goes on as [chatId].
  _RemovedDraft inChat(String chatId) => (
    chatId: chatId,
    queue: queue,
    draft: draft,
    index: index,
    files: files,
    seenOrder: seenOrder,
    at: at,
  );
}

/// A queued batch that found its queue held once it could go: nothing was
/// sent ([TurnsService._queuedSend]).
final class _QueueHeld implements Exception {
  const _QueueHeld();
}
