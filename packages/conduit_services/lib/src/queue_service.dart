part of 'turns_service.dart';

// ---------------------------------------------------------------------------
// queue.* -- messages queued behind a running answer
// ---------------------------------------------------------------------------

/// `queue.*`: the core's [ChatDraftQueueController] in a chat's scope (the
/// app's own, on a phone), and how its batch goes out through
/// [TurnsService]'s turns.
extension TurnsQueue on TurnsService {
  /// [chatId]'s queue: the core's [ChatDraftQueueController] in the chat's
  /// scope. A chat with no scope has no answer running and nothing queued.
  QueueState queueGet(String chatId) {
    final session = _sessionOf(chatId);
    if (session == null || session.scope.isDisposed) {
      return QueueState(chatId: chatId);
    }
    return _queueState(session);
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
    final state = queueGet(chatId);
    if (stored == null || hasScope(chatId)) return state;
    final facts = storedReplyFacts(
      stored.messages,
      userId: _container.read(currentUserProvider2)?.id,
      ownerId: stored.userId,
      states: _queuedCompletions?.answersOf(chatId) ?? const {},
    );
    return state.copyWith(answering: facts.answering, stop: facts.stop);
  }

  /// Queues what the composer holds behind [QueueAdd.chatId]'s running
  /// answer, as mobile's Queue does: its files and context go with it.
  /// With [QueueAdd.openChat], those are the app composer's tray, as the
  /// page showed it.
  QueueState queueAdd(QueueAdd request) {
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
    // Files held on this computer, for Hermes or a Direct model, are not
    // queued yet: a queued message would have to hold them, judged for its
    // model, until its batch goes (docs/parity/desktop.md).
    if (request.fileIds.any(HermesFilesService.holds)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'files held for Hermes go only to a Hermes agent',
      );
    }
    if (request.fileIds.any(DirectFilesService.holds)) {
      throw TurnsService._directFilesElsewhere;
    }
    final session = _queueSession(request.chatId);
    final scope = session.scope.container;
    _refuseUnqueueable(scope);
    // The app composer's tray is the app's own: only what it shows goes.
    if (session.root) _refuseWhileAppComposerHolds(scope);
    // The scope's tray is the draft's: the core captures it for the queue.
    final tray = scope.read(attachedFilesProvider.notifier)..clearAll();
    for (final id in request.fileIds) {
      tray.addRemoteFile(_uploaded(id));
    }
    final context = scope.read(contextAttachmentsProvider.notifier)..clear();
    for (final attachment in request.context) {
      context.add(contextFromDto(attachment));
    }
    try {
      return _enqueue(session, request);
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
  QueueState _enqueue(_ChatSession session, QueueAdd request) {
    final queue = session.scope.container.read(chatDraftQueueProvider.notifier);
    final QueuedChatDraft? draft;
    try {
      draft = queue.enqueue(composerWireText(request.text, request.mentions));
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

  QueueState queueRetry(String chatId) {
    final session = _queueSession(chatId);
    final scope = session.scope.container;
    // Any other queue is not sent again: it goes by itself.
    if (scope.read(activeChatDraftQueueProvider) case final queue?
        when queue.admissionFailed || queue.held) {
      session.queueTakesShownModel = true;
    }
    scope.read(chatDraftQueueProvider.notifier).retryAdmission();
    return _publishQueue(session, force: true);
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

  /// A file this daemon uploaded (or one picked from the server), as the
  /// server describes a file the tray takes as already uploaded.
  FileInfo _uploaded(String id) {
    final known = _files?.describe(id);
    final now = DateTime.now();
    return FileInfo(
      id: id,
      filename: known?.name ?? 'file',
      originalFilename: known?.name ?? 'file',
      size: known?.size ?? 0,
      mimeType: known?.contentType ?? '',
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
    final held = scope.read(queuedDraftAttachmentsProvider);
    return busy.copyWith(
      drafts: <QueuedDraftDto>[
        for (final draft in queue.drafts)
          QueuedDraftDto(
            id: draft.id,
            text: draft.text,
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
    if (session.scope.isDisposed) {
      return QueueState(chatId: session.chatId ?? '');
    }
    final state = _queueState(session);
    if (state.admissionFailed) {
      session.queueTakesShownModel = true;
    } else if (state.drafts.isEmpty) {
      session.queueTakesShownModel = false;
    }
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
    unawaited(() async {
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
                if (shown != null && !session.scope.isDisposed) {
                  _choose(scope, shown, keepContext: true);
                }
              },
              start: (onPlaceholder) => _sendBatch(
                session,
                scope,
                text,
                fileIds,
                attachmentStates: attachmentStates,
                toolIds: toolIds,
                contextAttachments: contextAttachments,
                onPlaceholder: onPlaceholder,
                onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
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
    }());
    return sent.future;
  }

  /// The model [session]'s window shows now, for a queue that was refused or
  /// sent again by the user; null where the batch goes with the chat's own, as
  /// in the app's open chat. Throws when it cannot be told, with the reason
  /// the queue keeps where there is one: the batch is refused then, and never
  /// goes to another model than the one shown.
  Future<Model?> _shownModel(_ChatSession session) async {
    final chatId = session.chatId;
    final modelNow = this.modelNow;
    if (!session.queueTakesShownModel ||
        session.root ||
        chatId == null ||
        modelNow == null) {
      return null;
    }
    try {
      return await _resolveModel(await modelNow(chatId));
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
    List<String>? toolIds,
    List<ChatContextAttachment>? contextAttachments,
    required void Function(ChatSendPlaceholderHandle handle) onPlaceholder,
    void Function(ChatSendPlaceholderHandle handle)?
    onAssistantPlaceholderCreated,
    void Function()? onCommitted,
    required Completer<void> sent,
  }) async {
    final pending = session.pending;
    final sending = durableSend(
      scope,
      text,
      fileIds,
      attachmentStates: attachmentStates,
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
              session.queueTakesShownModel = false;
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

  Future<QueuedCompletionInfo> _queuedInfo(
    _ChatSession session,
    String messageId,
  ) async =>
      await _queuedInfoOrNull(session, messageId) ?? _throwNotQueued();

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
}

/// A queued batch that found its queue held once it could go: nothing was
/// sent ([TurnsService._queuedSend]).
final class _QueueHeld implements Exception {
  const _QueueHeld();
}
