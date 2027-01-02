part of 'turns_service.dart';

// ---------------------------------------------------------------------------
// chatPrompts.* for the app's open chat -- Open WebUI's questions and
// approvals as the app's composer shows them
// ---------------------------------------------------------------------------

/// Open WebUI's prompts in the chat the app has open (`followsAppChat`),
/// offered to the windows as the app's own page finds them, from the
/// root's state: the prompt saved in an answer, and the one raised over the
/// socket during a turn. An answer runs what the app's card runs, on the
/// root, and only while the root still has that chat open for the account
/// that was asked; nothing here answers one by itself.
extension OpenChatPrompts on TurnsService {
  /// Whether the answer of [turn] waits for the person in the chat.
  bool _waitsForPerson(_ChatSession session, _Turn turn) {
    final answer = TurnsService._answerOf(session, turn);
    return answer != null &&
        answerWaitsForPerson(
          answer,
          asksHere: session.scope.container.read(openWebUiAsksHereProvider),
        );
  }

  /// Once the answer of [turn] is over, which this ends. The call has asked for
  /// its stop already, and the turn can be finished by that while a Hermes or
  /// Direct run has not let go. A send that lasts on for an upload is over.
  Future<void> _over(_ChatSession session, _Turn turn) async {
    final stop = turn.finished ? null : _stopTurn(session, turn);
    if (!turn.clientOwned) return stop;
    stop?.ignore();
    await Future.any([
      turn.pending?.sending ?? Future<void>.value(),
      ?turn.pending?.answerStored,
    ]);
  }

  /// Follows the root's live prompt for [session] until it closes, and its
  /// saved one again once the chat has loaded.
  void _followAppChatPrompts(_ChatSession session) {
    session.subscriptions.addAll(<ProviderSubscription<Object?>>[
      _container.listen<OpenWebUiLivePromptState?>(
        openWebUiLivePromptProvider,
        (previous, next) => _hostAppLivePrompt(session, previous, next),
      ),
      _container.listen<bool>(
        isLoadingConversationProvider,
        (_, _) => _hostAppSavedPrompt(session),
      ),
    ]);
    _hostAppLivePrompt(
      session,
      null,
      _container.read(openWebUiLivePromptProvider),
    );
  }

  /// The saved prompt the app's page would show for [session] now, offered
  /// once; its card goes once the chat no longer has it. While the chat
  /// loads (the app selecting it again) its card stays as it was, and is
  /// looked at again once it has loaded.
  void _hostAppSavedPrompt(_ChatSession session) {
    final prompts = _chatPrompts;
    final chatId = session.chatId;
    if (prompts == null || chatId == null || !_stillOpen(session)) return;
    final loading = _container.read(isLoadingConversationProvider);
    if (loading) return;
    final conversation = _container.read(activeConversationProvider);
    final shown =
        conversation != null &&
        canUsePersistedOpenWebUiPrompt(
          isLoadingConversation: loading,
          ownerConversationId: chatId,
          activeConversationId: conversation.id,
        ) &&
        conversationUsesOpenWebUiStorage(conversation) &&
        !isTemporaryChat(conversation.id);
    final messages = session.scope.messages;
    prompts
      ..settleAnswered(chatId, messages)
      ..followStored(
        chatId,
        shown ? findPendingOpenWebUiToolPrompt(messages) : null,
        by: session,
      );
    // A live prompt waited behind the saved one: it comes back once that
    // has gone.
    if (prompts.current(chatId) == null) {
      _hostAppLivePrompt(
        session,
        null,
        _container.read(openWebUiLivePromptProvider),
      );
    }
  }

  /// Follows the forms of MCP servers that the root holds, in a host of
  /// windows: one whose chat has no scope, as after a relaunch or once its
  /// scope closed. Each is offered in its own chat, and comes to the front as a
  /// window comes to show that chat.
  List<ProviderSubscription<Object?>> _followKeptForms() {
    void host(OpenWebUiLivePromptState? previous, OpenWebUiLivePromptState? next) {
      final prompts = _chatPrompts;
      if (prompts == null) return;
      if (previous != null &&
          (next == null || next.prompt.identity != previous.prompt.identity)) {
        prompts.withdraw(previous.conversationId, previous.prompt.identity);
      }
      if (next == null ||
          next.prompt.kind != OpenWebUiComposerPromptKind.elicitation) {
        return;
      }
      final identity = next.prompt.identity;
      prompts.offerLive(
        next.conversationId,
        next.prompt,
        // A form takes neither.
        onAnswer: (_) {},
        onDecide: (_) {},
        // Answered only while the root holds this very one.
        onElicit: (response) => _container
            .read(openWebUiLivePromptProvider.notifier)
            .respondElicitation(identity, response),
        by: this,
        expiresAt: next.expiresAt,
        reconnecting: next.reconnecting,
      );
    }

    host(null, _container.read(openWebUiLivePromptProvider));
    return [
      _container.listen<OpenWebUiLivePromptState?>(
        openWebUiLivePromptProvider,
        host,
      ),
      _container.listen<Map<String, String>>(shownChatsProvider, (was, now) {
        for (final MapEntry(key: view, value: chatId) in now.entries) {
          if (was?[view] == chatId) continue;
          _container
              .read(openWebUiLivePromptProvider.notifier)
              .windowOpened(chatId);
        }
      }),
    ];
  }

  /// [session] has closed: what it offered is nobody's. The app's open chat,
  /// left, takes its prompts with it (they are not answered through it); a
  /// scope's saved prompt stays offered for whoever follows its chat next.
  void _releasePrompts(_ChatSession session) =>
      _chatPrompts?.release(session, keepStored: !session.root);

  void _hostAppLivePrompt(
    _ChatSession session,
    OpenWebUiLivePromptState? previous,
    OpenWebUiLivePromptState? next,
  ) {
    final prompts = _chatPrompts;
    if (prompts == null) return;
    if (previous != null &&
        (next == null || next.prompt.identity != previous.prompt.identity)) {
      prompts.withdraw(previous.conversationId, previous.prompt.identity);
    }
    final chatId = session.chatId;
    // The app's page shows only its open chat's, and a saved prompt before
    // a live one.
    if (next == null ||
        chatId == null ||
        next.conversationId != chatId ||
        prompts.holdsStored(chatId)) {
      return;
    }
    final identity = next.prompt.identity;
    final kind = next.prompt.kind;
    final account = AccountScope.capture(_container);
    // The root's notifier, while it still holds this very prompt for this
    // chat, under the account that was asked.
    OpenWebUiLivePromptNotifier? live() {
      if (!account.isCurrent ||
          !identical(_appChat, session) ||
          !_stillOpen(session)) {
        return null;
      }
      final now = _container.read(openWebUiLivePromptProvider);
      if (now?.prompt.identity != identity || now?.conversationId != chatId) {
        return null;
      }
      return _container.read(openWebUiLivePromptProvider.notifier);
    }

    prompts.offerLive(
      chatId,
      next.prompt,
      onAnswer: (answers) => live()?.answer(identity, answers),
      onDecide: (approved) {
        final notifier = live();
        if (notifier == null) return;
        if (kind == OpenWebUiComposerPromptKind.confirmation) {
          notifier.decide(identity, approved);
        } else {
          // Questions declined, as the app's card declines them.
          notifier.cancel();
        }
      },
      onElicit: (response) => live()?.respondElicitation(identity, response),
      by: session,
      expiresAt: next.expiresAt,
      reconnecting: next.reconnecting,
    );
  }
}

/// Answers to the prompts Open WebUI saved.
extension StoredPromptAnswers on TurnsService {
  /// Answers [pending], a prompt saved in [chatId]'s answer: the server
  /// resolves the tool call, and the answer goes on where it stopped, as a
  /// turn of its own (the windows see it stream again).
  Future<void> resolveStoredPrompt(
    String chatId,
    OpenWebUiPendingToolPrompt pending,
    OpenWebUiToolCallAction action,
    Map<String, dynamic>? answers,
  ) async {
    final account = AccountScope.capture(_container);
    if (_moved(chatId) case final moved?) chatId = await moved;
    final session = await _sessionFor(chatId, account: account);
    _Claim? claim;
    Object? outcome;
    try {
      final running = session.turn;
      if (running != null &&
          !running.finished &&
          running.messageId == pending.messageId) {
        // A coding agent waits on its card inside the turn still running:
        // the server hands that turn the answer and it goes on, so nothing
        // new is started and the busy check does not apply.
        await resolvePersistedOpenWebUiPrompt(
          _actOn(session),
          ownerConversationId: session.chatId ?? chatId,
          pending: pending,
          action: action,
          answers: answers,
          isMounted: () => !session.scope.isDisposed,
        );
        return;
      }
      claim = await _requireIdle(session);
      final answer = session.scope.messages
          .where((m) => m.id == pending.messageId)
          .lastOrNull;
      if (answer == null) {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'the answer that asked is no longer in that chat',
        );
      }
      await _run(
        session,
        account: account,
        refuseIfBusy: true,
        modelId: answer.model ?? '',
        userMessageId: null,
        assistantMessageId: pending.messageId,
        start: (_) async {
          try {
            await resolvePersistedOpenWebUiPrompt(
              session.scope.container,
              ownerConversationId: session.chatId ?? chatId,
              pending: pending,
              action: action,
              answers: answers,
              isMounted: () => !session.scope.isDisposed,
            );
          } on Object catch (error) {
            if (error is PromptAlreadySettled || answerMayHaveArrived(error)) {
              outcome = error;
            }
            rethrow;
          }
        },
      );
    } on RpcError {
      // A turn that doesn't start is told in the windows' words.
      if (outcome case final told?) throw told;
      rethrow;
    } finally {
      claim?.end();
      _release(session);
    }
  }
}
