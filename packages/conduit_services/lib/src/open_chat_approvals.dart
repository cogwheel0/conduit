part of 'turns_service.dart';

// ---------------------------------------------------------------------------
// Hermes and Direct MCP approvals, and Hermes questions, in the app's open
// chat, as `ui.request`s
// ---------------------------------------------------------------------------

/// The Hermes and Direct MCP approvals, and the Hermes question (a clarify
/// form, a sudo password, a secret, an MCP set-up), in the chat the app has
/// open (`followsAppChat`), put to the windows as `ui.request`s naming the
/// chat, found where the app's card finds them: the root's transcript. The
/// app's card asks them too, so nothing here answers one by default: a
/// request goes, unanswered, once the app no longer holds it (answered on
/// that card, the run stopped or timed out, the chat left, another account
/// in charge). A window's answer runs what the app's card runs, on the root,
/// only while the root still has that chat open for the account that was
/// asked.
extension OpenChatApprovals on TurnsService {
  /// Asks [session]'s approvals now, and again whenever they may change,
  /// until it closes.
  void _followAppChatApprovals(_ChatSession session) {
    session.subscriptions.addAll(<ProviderSubscription<Object?>>[
      _container.listen<List<ChatMessage>>(
        chatMessagesProvider,
        (_, _) => _hostAppApprovals(session),
      ),
      // The chat stored under a new id while it stays open: its requests
      // are put again, naming that id.
      _container.listen<Conversation?>(
        activeConversationProvider,
        (_, _) => _hostAppApprovals(session),
      ),
      // Whether Hermes takes an approval's answer, as the app's card reads
      // it: once it says no, the card goes.
      _container.listen<Object?>(
        hermesCapabilitiesProvider,
        (_, _) => _hostAppApprovals(session),
      ),
      // Asked by one Hermes connection, answered through none other.
      _container.listen<String?>(
        hermesConnectionIdentityInUseProvider,
        (_, _) => _hostAppApprovals(session),
      ),
      // Asked under one account, answered under none other.
      _container.listen<int>(accountSwitchCountProvider, (_, _) {
        _releaseAppApprovals(session);
        _hostAppApprovals(session);
      }),
    ]);
    _hostAppApprovals(session);
  }

  /// Takes back every request [session] put.
  void _releaseAppApprovals(_ChatSession session) {
    final asked = session.appApprovals.values.toList();
    session.appApprovals.clear();
    session.appApprovalsSaveFailed.clear();
    session.appApprovalsHeldBack.clear();
    session.appApprovalsFailed.clear();
    for (final until in asked) {
      if (!until.isCompleted) until.complete();
    }
  }

  bool _appHolds(_ChatSession session, AccountScope account) =>
      account.isCurrent && identical(_appChat, session) && _stillOpen(session);

  /// Puts the approvals the app's card would show in [session]'s chat now,
  /// each once, and takes back the ones it no longer would. A request names
  /// its chat, so one is put per chat id: the chat stored under a new id
  /// takes its request back and puts it again.
  void _hostAppApprovals(_ChatSession session) {
    final ask = _uiRequests;
    if (ask == null) return;
    final chatId = session.chatId;
    final found = <String, Future<void> Function(Future<void> until)>{};
    if (chatId != null &&
        identical(_appChat, session) &&
        _stillOpen(session) &&
        !session.scope.isDisposed) {
      final registry = _container.read(directRunRegistryProvider);
      for (final message in session.scope.messages) {
        final metadata = message.metadata;
        if (metadata == null || metadata['archivedVariant'] == true) continue;
        final mcp = metadata[kDirectMcpApprovalMetadataKey];
        if (mcp is Map && mcp['state'] == 'pending') {
          final id = mcp['id']?.toString() ?? '';
          final serverName = mcp['serverName']?.toString() ?? '';
          final toolName = mcp['toolName']?.toString() ?? '';
          if (id.isNotEmpty &&
              serverName.isNotEmpty &&
              toolName.isNotEmpty &&
              registry.hasLiveMcpApproval(id)) {
            found['$chatId mcp:$id'] = (until) => _askAppMcpApproval(
              session,
              ask,
              until,
              chatId: chatId,
              id: id,
              serverName: serverName,
              toolName: toolName,
              argumentsJson: mcp['arguments']?.toString() ?? '{}',
            );
          }
        }
        final hermes = pendingHermesApprovalOf(_container, message);
        if (hermes != null && _appShowsHermesApproval(hermes)) {
          found['$chatId hermes:${hermes.promptKey}'] = (until) =>
              _askAppHermesApproval(session, ask, until, chatId, hermes);
        }
      }
      final cards = hermesCards;
      final question = _appHermesQuestion(session);
      if (cards != null && question != null) {
        // One card per answer, as the app's: the same question asked again
        // under new ids keeps its request, and another one replaces it.
        final key = '$chatId hermes-question:${question.messageId}';
        final waiting = session.appApprovals[key];
        if (waiting != null && !cards.followAppChat(waiting.future, question)) {
          session.appApprovals.remove(key);
          waiting.complete();
        }
        found[key] = (until) =>
            _askAppHermesQuestion(session, cards, until, key, chatId, question);
      }
    }
    final asked = session.appApprovals;
    for (final key in asked.keys.toList()) {
      if (found.containsKey(key)) continue;
      final until = asked.remove(key)!;
      if (!until.isCompleted) until.complete();
    }
    for (final MapEntry(:key, value: put) in found.entries) {
      if (asked.containsKey(key) ||
          session.appApprovalsAnswering.contains(key)) {
        continue;
      }
      // Completed synchronously: a request taken back is settled before
      // the next is put, so a window never holds both.
      final until = asked[key] = Completer<void>.sync();
      unawaited(put(until.future));
    }
  }

  /// Puts the pause the LibreChat run writing [answer] waits on to the
  /// windows ([_answerLibreChatAction]), once per pause, for [session]'s
  /// turn: a window's turn's, or the app's own in its open chat, which the
  /// app's card shows while the run is live in the app. Its card goes when
  /// the pause is answered elsewhere, gives way to another, or is stopped.
  void _hostLibreChatPause(_ChatSession session, ChatMessage answer) {
    final libreChat = session.scope.isDisposed
        ? null
        : libreChatPendingActionFor(session.scope.container, answer.id);
    final actionId = libreChat?.actionId;
    // The pause a card waits on was answered elsewhere (a resumed stream no
    // longer has it) or gave way to another: its card is settled here, in
    // this step, before the next is put.
    final waiting = session.libreChatPause;
    if (waiting != null &&
        waiting.messageId == answer.id &&
        waiting.actionId != actionId) {
      session.libreChatPause = null;
      waiting.withdraw();
    }
    if (libreChat != null &&
        actionId != null &&
        session.asked.add('librechat:$actionId')) {
      unawaited(_answerLibreChatAction(session, answer.id, libreChat));
    }
  }

  /// Whether the app's card shows [approval]: a restored one only for the
  /// gateway binding that asked it, a live one only where the server takes
  /// an answer.
  bool _appShowsHermesApproval(HermesPendingApproval approval) {
    if (approval.restoredDesktopDecision) {
      final service = _container.read(hermesApiServiceProvider);
      final owner = _container.read(activeConversationProvider);
      return service is HermesDesktopApiService &&
          hermesCardIsOpenChats(
            _container,
            service,
            ownerConversationId: owner?.id,
            messageId: approval.messageId,
            storedSessionId: approval.storedSessionId,
          );
    }
    final capabilities = _container
        .read(hermesCapabilitiesProvider)
        .asData
        ?.value;
    return capabilities == null || capabilities.runApproval;
  }

  /// The Hermes question the app's card shows in [session]'s chat: the
  /// newest answer's that waits on one, unless the card shows that answer's
  /// approval first.
  HermesPendingDecision? _appHermesQuestion(_ChatSession session) {
    final message = findPendingHermesComposerPrompt(session.scope.messages);
    if (message == null) return null;
    final approval = pendingHermesApprovalOf(
      _container,
      message,
      includeResolving: true,
    );
    if (approval != null && _appShowsHermesApproval(approval)) return null;
    return answerableHermesDecisionOf(_container, message);
  }

  Future<void> _askAppHermesQuestion(
    _ChatSession session,
    HermesCardsService cards,
    Future<void> until,
    String key,
    String chatId,
    HermesPendingDecision question,
  ) async {
    final owner = _container.read(activeConversationProvider)?.id;
    if (owner == null) return;
    final account = AccountScope.capture(_container);
    final took = await cards.askAppChat(
      chatId,
      _container,
      owner,
      question,
      until: until,
      holds: () => _appHolds(session, account),
    );
    if (!took) _askAgain(session, key, until);
  }

  Future<void> _askAppMcpApproval(
    _ChatSession session,
    UiRequestsService ask,
    Future<void> until, {
    required String chatId,
    required String id,
    required String serverName,
    required String toolName,
    required String argumentsJson,
  }) async {
    final account = AccountScope.capture(_container);
    final key = '$chatId mcp:$id';
    final choice = await ask.askAppMcpApproval(
      chatId: chatId,
      serverName: serverName,
      toolName: toolName,
      argumentsJson: argumentsJson,
      saveFailed: session.appApprovalsSaveFailed.remove(key),
      until: until,
    );
    if (choice == null || !_appHolds(session, account)) return;
    try {
      // Refused (another Always for it still saving): asked again, so the
      // window can answer if that save then fails.
      if (!await _decideMcpApproval(id, choice)) _askAgain(session, key, until);
    } on Object catch (error, stackTrace) {
      // As the app's card: a remembered approval that could not be saved
      // leaves the approval waiting.
      DebugLogger.error(
        'mcp-approval-failed',
        scope: 'daemon/turns',
        error: error,
        stackTrace: stackTrace,
      );
      _askAgain(session, key, until, saveFailed: true);
    }
  }

  /// A window's answer the core did not take, for the request [until] put
  /// under [key]: the approval, if it still waits, is asked again, as the
  /// app's card stays with its buttons live. Only through this attempt's
  /// own request: one put meanwhile (another account in charge) already
  /// asks it. A new request waits for a person's answer, so an answer
  /// refused every time is tried only as often as someone answers.
  /// [saveFailed]: a window's Always could not be saved, which the new
  /// request says (`detail.askedAgain`), as the app's card says it. [heldBack]:
  /// Tailscale held the answer back, which it says too, as it does where it [failed]
  /// otherwise.
  void _askAgain(
    _ChatSession session,
    String key,
    Future<void> until, {
    bool saveFailed = false,
    bool failed = false,
    Map<String, String>? heldBack,
  }) {
    final asked = session.appApprovals[key];
    if (asked != null && !identical(asked.future, until)) return;
    if (saveFailed) session.appApprovalsSaveFailed.add(key);
    if (failed) session.appApprovalsFailed.add(key);
    if (heldBack != null) session.appApprovalsHeldBack[key] = heldBack;
    session.appApprovals.remove(key)?.complete();
    _hostAppApprovals(session);
    // Gone meanwhile, nothing took it.
    session.appApprovalsHeldBack.remove(key);
    session.appApprovalsFailed.remove(key);
  }

  /// Answers Direct MCP approval [id] with [choice] as the app's card does:
  /// `allow`, `allowSession`, `allowAlways` (remembered on the server's
  /// settings), anything else denies. False when the registry did not take
  /// the answer.
  Future<bool> _decideMcpApproval(String id, String choice) async {
    final registry = _container.read(directRunRegistryProvider);
    switch (choice) {
      case 'allow':
        return registry.resolveMcpApprovalById(
          id,
          DirectToolApprovalDecision.allowOnce,
        );
      case 'allowSession':
        return registry.resolveMcpApprovalById(
          id,
          DirectToolApprovalDecision.allowSession,
        );
      case 'allowAlways':
        final servers = _container.read(directMcpServersProvider.notifier);
        return registry.resolveMcpApprovalAlwaysById(
          id,
          servers.rememberApproval,
          servers.revokeRememberedApproval,
        );
      default:
        return registry.resolveMcpApprovalById(
          id,
          DirectToolApprovalDecision.deny,
        );
    }
  }

  Future<void> _askAppHermesApproval(
    _ChatSession session,
    UiRequestsService ask,
    Future<void> until,
    String chatId,
    HermesPendingApproval approval,
  ) async {
    final account = AccountScope.capture(_container);
    final key = '$chatId hermes:${approval.promptKey}';
    final choice = await ask.askAppHermesApproval(
      chatId: chatId,
      summary: approval.summary ?? '',
      summaryHidden: approval.summaryHidden,
      summaryPartHidden: approval.summaryPartHidden,
      // As the core worked them out; none when Hermes offered none, which
      // the cards show as Approve (`once`) and Deny.
      choices: approval.unsure ? [approval.given!] : approval.choices,
      cost: _hermesApprovalCost(approval),
      approvalKind: approval.kind,
      access: approval.access,
      heldBack: session.appApprovalsHeldBack.remove(key),
      last: _lastAnswer(approval, failed: session.appApprovalsFailed.remove(key)),
      until: until,
    );
    if (choice == null || !_appHolds(session, account)) return;
    ({HermesDecisionAnswerOutcome? told, Map<String, String>? heldBack}) sent = (
      told: null,
      heldBack: null,
    );
    session.appApprovalsAnswering.add(key);
    try {
      sent = await sentOrHeldBack(
        () => resolveHermesApproval(
          _container,
          approval,
          choice: choice,
          isCurrent: () => _appHolds(session, account),
        ),
      );
    } finally {
      session.appApprovalsAnswering.remove(key);
      if (sent.told != HermesDecisionAnswerOutcome.answered) {
        DebugLogger.warning('hermes-approval-not-taken', scope: 'daemon/turns');
        if (_appHolds(session, account)) _tellApproval(sent.told);
        _askAgain(
          session,
          key,
          until,
          failed: sent.told == HermesDecisionAnswerOutcome.failed,
          heldBack: sent.heldBack,
        );
      }
    }
  }

  /// What a card of [approval] says of the last answer to it.
  static LastAnswer? _lastAnswer(
    HermesPendingApproval approval, {
    required bool failed,
  }) => approval.unsure
      ? (
          failed: failed,
          unsure: true,
          again: approval.takesOnce,
          given: approval.given,
        )
      : failed
      ? kAnswerFailed
      : null;

  /// An approval that was settled before its answer came takes its card with it.
  void _tellApproval(HermesDecisionAnswerOutcome? outcome) {
    if (outcome != HermesDecisionAnswerOutcome.settled) return;
    _uiRequests?.notify(
      UiNoticeLevel.warning,
      _container.read(coreStringsProvider).hermesClarifyAlreadySettled,
    );
  }

  /// A scope's Hermes approval's choices, as the Mac's card takes them:
  /// once and deny when Hermes offered none. Only the one given of which
  /// nothing is known. The app's open chat sends the offered list as it is
  /// ([_askAppHermesApproval]).
  static List<String> _hermesApprovalChoices(HermesPendingApproval approval) =>
      approval.unsure
      ? [approval.given!]
      : approval.choices.isEmpty
      ? const <String>['once', 'deny']
      : approval.choices;

  /// A paid tool's cost, as the card's chips show it.
  static Map<String, dynamic>? _hermesApprovalCost(
    HermesPendingApproval approval,
  ) {
    final cost = approval.cost;
    if (cost == null) return null;
    return <String, dynamic>{
      'price': ?cost.cost,
      'approximate': cost.approximate,
      'note': ?cost.note,
      'spent': ?cost.spent,
      'limit': ?cost.limit,
      'server': ?cost.server,
      'overLimit': cost.overLimit,
    };
  }
}
