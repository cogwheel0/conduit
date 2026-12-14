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
  /// Follows the root's live prompt for [session] until it closes.
  void _followAppChatPrompts(_ChatSession session) {
    session.subscriptions.add(
      _container.listen<OpenWebUiLivePromptState?>(
        openWebUiLivePromptProvider,
        (previous, next) => _hostAppLivePrompt(session, previous, next),
      ),
    );
    _hostAppLivePrompt(
      session,
      null,
      _container.read(openWebUiLivePromptProvider),
    );
  }

  /// The saved prompt the app's page would show for [session] now, offered
  /// once; its card goes once the chat no longer has it.
  void _hostAppSavedPrompt(_ChatSession session) {
    final prompts = _chatPrompts;
    final chatId = session.chatId;
    if (prompts == null || chatId == null) return;
    final conversation = _container.read(activeConversationProvider);
    final shown =
        conversation != null &&
        canUsePersistedOpenWebUiPrompt(
          isLoadingConversation: _container.read(isLoadingConversationProvider),
          ownerConversationId: chatId,
          activeConversationId: conversation.id,
        ) &&
        conversationUsesOpenWebUiStorage(conversation) &&
        !isTemporaryChat(conversation.id);
    prompts.followStored(
      chatId,
      shown ? findPendingOpenWebUiToolPrompt(session.scope.messages) : null,
    );
  }

  /// [session] no longer follows the app's chat: its prompts are not
  /// answered through it.
  void _leaveAppChatPrompts(_ChatSession session) {
    final chatId = session.chatId;
    if (chatId != null) _chatPrompts?.withdrawAny(chatId);
  }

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
    // The app's page shows only its open chat's.
    if (next == null || chatId == null || next.conversationId != chatId) {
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
    );
  }
}
