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

/// Tells the waiting alerts about the prompts a Hermes turn's answer opens
/// and settles, as its projection changes, and settles those still open
/// when the turn ends. A Hermes turn inside an Open WebUI chat belongs to that
/// chat, and has no [connectionId]: it only says whether it [waits].
final class HermesPromptWatch {
  HermesPromptWatch(
    this._ref, {
    required this.connectionId,
    required this.fallbackSessionId,
    required this.title,
    this.waits,
  });

  final dynamic _ref;
  final String? connectionId;

  /// The session the turn began in, for an answer Hermes has not yet named
  /// its session in.
  final String? fallbackSessionId;
  final String? Function(String sessionId) title;

  /// Told whether the turn waits for the person, after each change.
  final void Function(bool waits)? waits;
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
    final now = _hermesOpenPromptIds(
      message.metadata,
    ).difference(_answered);
    final connectionId = this.connectionId;
    if (connectionId == null || connectionId.isEmpty) {
      _open = now;
      waits?.call(now.isNotEmpty);
      return;
    }
    _open.difference(now).forEach(_settled);
    final named = message.metadata?['hermesSessionId'];
    final sessionId = named is String && named.isNotEmpty
        ? named
        : fallbackSessionId;
    if (sessionId == null || sessionId.isEmpty) {
      // Not yet attributable: tried again on the next change.
      _open = _open.intersection(now);
      waits?.call(_open.isNotEmpty);
      return;
    }
    for (final id in now.difference(_open)) {
      _openings.update(id, (n) => n + 1, ifAbsent: () => 1);
      announceWaitingPrompt(
        _ref,
        WaitingPromptOpened(
          _key(id),
          scope: NotificationScope.hermes(connectionId),
          chatId: sessionId,
          group: 'hermes:$sessionId',
          title: title(sessionId),
        ),
      );
    }
    _open = now;
    waits?.call(_open.isNotEmpty);
  }

  /// Settles the question [promptId], answered here.
  void settle(String promptId) {
    if (_ended || !_answered.add(promptId) || !_open.contains(promptId)) {
      return;
    }
    _open = _open.difference({promptId});
    waits?.call(_open.isNotEmpty);
    _settled(promptId);
  }

  void _settled(String promptId) {
    if (connectionId?.isNotEmpty != true) return;
    announceWaitingPrompt(_ref, WaitingPromptSettled(_key(promptId)));
  }

  void end() {
    _ended = true;
    _open.forEach(_settled);
    _open = const <String>{};
    waits?.call(false);
  }
}
