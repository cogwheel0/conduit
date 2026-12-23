part of 'chats_service.dart';

/// What a share sheet and the app's open chat need of [ChatsService]: a
/// chat's share state, whether it answers now, and the app's open chat
/// following a change made here. And the retry its answers offer.
extension _ChatsServiceShare on ChatsService {
  /// What [id]'s share sheet starts from ([lookUpChatShareLink]), its
  /// link asked of its server unless [askServer] is false.
  Future<ChatShareLinkState> _shareState(
    String id, {
    required bool askServer,
  }) async {
    // Neither is loaded here: a Hermes session's chat is its gateway's, and
    // a temporary one lives in this service alone.
    if (hermesSessionOf(id) != null) {
      return _notShared(ShareLinkUnavailable.hermes);
    }
    // The app's own open temporary chat is its page's alone: no server has
    // it to load.
    if (_temporary.contains(id) || (turns?.appChatTemporary(id) ?? false)) {
      return _notShared(ShareLinkUnavailable.temporary);
    }
    final conversation = await _load(id);
    try {
      return await lookUpChatShareLink(
        _container,
        conversation,
        askServer: askServer,
      );
    } on OpenWebUiConversationOwnershipException {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the account changed while the link was read',
      );
    }
  }

  /// Whether an answer of [conversation] failed over the reasoning effort
  /// [model] was sent (the core's [isReasoningEffortRejection], as a phone's
  /// footer asks it).
  bool _effortRefused(
    core.ChatMessageError? failure,
    String content,
    Model? model,
    Conversation? conversation,
  ) {
    if (conversation == null) return false;
    final error = failure?.content;
    if (error == null && !assistantContentLooksLikeError(content)) return false;
    try {
      return isReasoningEffortRejection(
        _ConversationReader(_container, conversation),
        errorText: '${error ?? ''}\n$content',
        retryModel: model,
      );
    } on Object {
      return false;
    }
  }

  /// Whether [conversation] answers now: a turn of these services, a chat
  /// the core lists as answering (on the phone, the app runs its own turns,
  /// which these services never see), or the app's open chat while its
  /// answer streams, which a server may never report.
  bool _answersNow(Conversation conversation) {
    if (turns?.isRunning(conversation.id) ?? false) return true;
    if (conversationIsAmong(
      conversation,
      _container.read(answeringChatIdsProvider),
    )) {
      return true;
    }
    final open = _container.read(activeConversationProvider);
    return open != null &&
        conversationScopedId(open) == conversationScopedId(conversation) &&
        _container.read(isChatStreamingProvider);
  }

  /// The Open WebUI chat the app shows, when it is the one asked for as [id]
  /// that went by [now] ([openChatAskedFor]), as [change] leaves it: the app's own pin, archive and move change it as well, and
  /// `chats.get` reads it for its envelope. A pull keeps the chat it holds as
  /// it was.
  /// Nothing once [session], that of the change, has ended.
  void _onOpenChat(
    String id,
    String now,
    Object session,
    Conversation Function(Conversation open) change,
  ) {
    final open = openChatAskedFor(_container, session, asked: id, now: now);
    if (open == null) return;
    _container.read(activeConversationProvider.notifier).set(change(open));
  }
}

ChatShareLinkState _notShared(ShareLinkUnavailable why) => (
  unavailable: why,
  shareId: '',
  confirmed: false,
  canPublish: false,
  audienceOffered: false,
);

ChatShareUnavailable _shareUnavailable(ShareLinkUnavailable why) =>
    switch (why) {
      ShareLinkUnavailable.onDevice => ChatShareUnavailable.onDevice,
      ShareLinkUnavailable.temporary => ChatShareUnavailable.temporary,
      ShareLinkUnavailable.hermes => ChatShareUnavailable.hermes,
      ShareLinkUnavailable.readOnly => ChatShareUnavailable.readOnly,
    };
