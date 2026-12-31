part of 'chat_providers.dart';

/// What a finished turn's notification calls the chat of [sessionId]: a Bot
/// Chat its bot, as its header does; otherwise the title Hermes has given the
/// session by now, as the open chat has it, else the latest title known for
/// the session ([remembered], from [hermesKnownSessionTitles]), else the
/// title the chat had as the turn began ([began]). Only what is in memory:
/// the session list is not read, as reading it fetches it again after an
/// invalidation. A title Hermes gives a moment later does not reach this
/// notification.
String? _hermesChatTitleAtFinish(
  dynamic ref,
  Conversation? began,
  String sessionId,
  String? remembered,
) {
  final bot = chatHermesBotPresentation(began);
  if (bot != null) return bot.title;
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (isNativeHermesConversation(active) &&
      active!.metadata['hermesSessionId'] == sessionId) {
    return active.title;
  }
  return remembered ?? began?.title;
}

/// The ids of the prompts [metadata]'s answer waits on the user for: a
/// pending approval and a pending decision (a question, a password, a
/// form). An approval whose answer is being sent still waits until Hermes
/// takes it: a send that fails puts it back.
Set<String> _hermesOpenPromptIds(Map<String, dynamic>? metadata) {
  final approval = metadata?[kHermesApprovalMeta];
  final decision = metadata?[kHermesDecisionMeta];
  return {
    if (approval is Map &&
        const {null, 'pending', 'resolving'}.contains(approval['state']) &&
        approval['approvalId'] is String)
      approval['approvalId'] as String,
    if (decision is Map &&
        decision['state'] == 'pending' &&
        decision['requestId'] is String)
      decision['requestId'] as String,
  };
}

/// The chat a prompt's alert names, and opens.
typedef HermesPromptChat = ({
  NotificationScope scope,
  String chatId,
  String group,
  String? title,
});

/// Tells the waiting alerts about the prompts a Hermes turn's answer opens
/// and settles, as its projection changes, and settles those still open
/// when the turn ends.
final class HermesPromptWatch {
  HermesPromptWatch(
    this._ref, {
    required this.connectionId,
    required this.chat,
    this.waits,
  });

  final dynamic _ref;
  final String? connectionId;

  /// The chat that waits, by its answer so far. None opens no prompt; it is
  /// asked again on the next change.
  final HermesPromptChat? Function(ChatMessage message) chat;

  /// Told whether the turn waits for the person, after each change.
  final void Function(bool waits)? waits;

  /// The prompts it waits on, and those of them the alerts were told about.
  Set<String> _waiting = const <String>{};
  Set<String> _open = const <String>{};
  bool _ended = false;

  /// Questions answered here: the answer closes only the chat's row, and
  /// the run's projection names them open until Hermes says otherwise.
  final Set<String> _answered = <String>{};

  /// How often each prompt has opened in this run: an approval the runs API
  /// sends with only the run's id has that id for every approval of the run.
  final Map<String, int> _openings = <String, int>{};

  String _key(String promptId) => switch (_openings[promptId] ?? 1) {
    1 => 'hermes:$connectionId:$promptId',
    final n => 'hermes:$connectionId:$promptId#$n',
  };

  void observe(ChatMessage message) {
    if (_ended) return;
    _waiting = _hermesOpenPromptIds(message.metadata).difference(_answered);
    _open.difference(_waiting).forEach(_settled);
    _open = _open.intersection(_waiting);
    final opened = _waiting.difference(_open);
    final chat = opened.isEmpty ? null : this.chat(message);
    if (chat != null) {
      for (final id in opened) {
        _openings.update(id, (n) => n + 1, ifAbsent: () => 1);
        announceWaitingPrompt(
          _ref,
          WaitingPromptOpened(
            _key(id),
            scope: chat.scope,
            chatId: chat.chatId,
            group: chat.group,
            title: chat.title,
          ),
        );
      }
      _open = _waiting;
    }
    waits?.call(_waiting.isNotEmpty);
  }

  /// Settles the question [promptId], answered here.
  void settle(String promptId) {
    if (_ended || !_answered.add(promptId) || !_waiting.contains(promptId)) {
      return;
    }
    _waiting = _waiting.difference({promptId});
    waits?.call(_waiting.isNotEmpty);
    if (!_open.contains(promptId)) return;
    _open = _open.difference({promptId});
    _settled(promptId);
  }

  void _settled(String promptId) =>
      announceWaitingPrompt(_ref, WaitingPromptSettled(_key(promptId)));

  void end() {
    _ended = true;
    _open.forEach(_settled);
    _open = _waiting = const <String>{};
    waits?.call(false);
  }
}

/// The chat of [owner]'s turn: its Open WebUI chat, or the session of
/// connection [connectionId] that [message] is answered in. [fallbackSessionId]
/// is the one the turn began in, for an answer Hermes has not yet named its
/// session in.
HermesPromptChat? _hermesPromptChat(
  dynamic ref,
  _HermesConversationOwner owner,
  ChatMessage message, {
  required String? connectionId,
  required String? fallbackSessionId,
  required String? Function(String sessionId) knownTitle,
}) {
  if (owner.usesOpenWebUiBackend) {
    final place = _openWebUiPlace(ref, owner, 'waiting', connectionId);
    if (place == null) return null;
    return (
      scope: NotificationScope.openWebUi(place.accountId),
      chatId: place.chatId,
      group: 'chat:${place.chatId}',
      title: place.title,
    );
  }
  final named = message.metadata?['hermesSessionId'];
  final sessionId = named is String && named.isNotEmpty
      ? named
      : fallbackSessionId;
  if (connectionId == null ||
      connectionId.isEmpty ||
      sessionId == null ||
      sessionId.isEmpty) {
    return null;
  }
  return (
    scope: NotificationScope.hermes(connectionId),
    chatId: sessionId,
    group: 'hermes:$sessionId',
    title: _hermesChatTitleAtFinish(
      ref,
      owner._conversationSnapshot,
      sessionId,
      knownTitle(sessionId),
    ),
  );
}

/// [owner]'s chat, in the Open WebUI account that keeps it. That server only
/// stores what Hermes answers, so only this device can tell of a prompt or an
/// end there. None for a temporary chat, which a tap could not open again, nor
/// where Hermes's own push tells of [event], as it does of a turn that Hermes
/// [took].
({String accountId, String chatId, String? title})? _openWebUiPlace(
  dynamic ref,
  _HermesConversationOwner owner,
  String event,
  String? connectionId, {
  bool took = true,
}) {
  final database = owner._mutationOwner.openWebUiDatabase;
  final chatId = owner._conversationId;
  final began = owner._conversationSnapshot;
  if (database == null ||
      chatId == null ||
      isUnstoredChat(began) ||
      took && _hermesPushesEvery(ref, event, connectionId)) {
    return null;
  }
  final accountId = (ref.read(databaseManagerProvider) as DatabaseManager)
      .serverIdForDatabase(database);
  if (accountId == null || accountId.isEmpty) return null;
  return (
    accountId: accountId,
    chatId: chatId,
    title: owner.isActive(ref)
        ? (ref.read(activeConversationProvider) as Conversation?)?.title
        : _listedOpenWebUiTitle(ref, accountId, chatId) ?? began?.title,
  );
}

/// The name that Open WebUI account [accountId] has listed for chat [chatId]. Null
/// where it isn't, or no list of that account is there.
String? _listedOpenWebUiTitle(dynamic ref, String accountId, String chatId) {
  if (!(ref.exists(conversationsProvider) as bool)) return null;
  final rows = (ref.read(conversationsProvider) as AsyncValue<List<Conversation>>)
      .value;
  final lists = ref.read(conversationsProvider.notifier) as Conversations;
  if (rows == null || lists.openWebUiAccountOf(rows) != accountId) return null;
  return rows
      .where((chat) => chat.id == chatId && conversationUsesOpenWebUiStorage(chat))
      .firstOrNull
      ?.title;
}

/// What to tell of the end of [owner]'s turn, answered by [message] in run
/// [runId], which Hermes [took] or not; the rest as for [_hermesPromptChat]. Null when no chat can be named,
/// or another way tells of it.
HermesTurnCompletion? _hermesTurnCompletion(
  dynamic ref,
  _HermesConversationOwner owner,
  ChatMessage message, {
  required String runId,
  required bool took,
  required String? connectionId,
  required String? fallbackSessionId,
  required String? Function(String sessionId) knownTitle,
}) {
  final named = message.metadata?['hermesSessionId'] ?? fallbackSessionId;
  final sessionId = named is String ? named : '';
  if (owner.usesOpenWebUiBackend) {
    final event = message.error == null ? 'reply' : 'reply_failed';
    final place = _openWebUiPlace(
      ref,
      owner,
      event,
      connectionId,
      took: took,
    );
    if (place == null) return null;
    return HermesTurnCompletion(
      connectionId: connectionId ?? '',
      sessionId: sessionId,
      message: message,
      runId: runId,
      title: place.title,
      openWebUiChat: (accountId: place.accountId, chatId: place.chatId),
    );
  }
  if (connectionId == null || connectionId.isEmpty || sessionId.isEmpty) {
    return null;
  }
  return HermesTurnCompletion(
    connectionId: connectionId,
    sessionId: sessionId,
    message: message,
    runId: runId,
    title: _hermesChatTitleAtFinish(
      ref,
      owner._conversationSnapshot,
      sessionId,
      knownTitle(sessionId),
    ),
  );
}
