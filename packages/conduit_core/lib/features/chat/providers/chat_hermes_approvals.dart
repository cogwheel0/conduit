part of 'chat_providers.dart';

/// What names one prompt of an answer, an approval or a question, for whatever
/// a host keeps of it. Hermes gives each an [id] of its own, which a replay
/// after a lost connection keeps. Only on the runs API of Hermes before v0.22.1
/// do approvals go by their run's: [asked] tells these apart
/// ([HermesRunRegistry.promptAsked]), and that API replays none.
String hermesPromptKey(String messageId, String id, {int asked = 0}) =>
    '$messageId\u0000$id\u0000$asked';

/// A Hermes approval waiting in the chat for the user: the agent wants to run
/// a command or write a file, and stops until someone answers.
///
/// Read from the answer's `hermesApproval` metadata, where the run transport
/// puts it. Hosts show it and answer through [resolveHermesApproval].
final class HermesPendingApproval {
  const HermesPendingApproval._({
    required this.messageId,
    required this.approvalId,
    required this.runId,
    required this.choices,
    required this.resolving,
    this.unsure = false,
    this.given,
    this.takesOnce = true,
    this.cost,
    this.summary,
    this.summaryHidden = 0,
    this.kind,
    this.access,
    this.executionGeneration,
    this.storedSessionId,
    this.restoredDesktopDecision = false,
    HermesApprovalRun? run,
  }) : _run = run;

  /// The assistant message the approval belongs to.
  final String messageId;
  final String approvalId;
  final String runId;

  /// What the agent wants to do, in its own words.
  final String? summary;

  /// How many characters [summary] leaves out, which the card has to say.
  final int summaryHidden;

  /// Whether a part of [summary] is hidden, which the card has to say, too.
  bool get summaryPartHidden => hermesApprovalHidesPart(summary);

  /// A sandbox's request for a folder (`access`) or a site (`network`),
  /// which [summary] names; null for a command.
  final String? kind;

  /// A folder's access: `read` or `read_write`.
  final String? access;
  final HermesApprovalCost? cost;

  /// A visible card already being answered cannot be answered again.
  final bool resolving;

  /// An answer was sent, and nothing says whether it arrived.
  final bool unsure;

  /// The answer on its way, or the one of which that isn't known ([unsure]).
  final String? given;

  /// Whether Hermes takes one answer to this very approval, so that the same one
  /// can be sent again. Before v0.22.1 its runs API goes by the run alone: an
  /// answer sent again could be taken for the next approval.
  final bool takesOnce;

  /// The answers the server offers, from `once`, `session`, `always` and
  /// `deny`. Empty means a plain yes or no.
  final List<String> choices;

  /// The run execution that asked, which newer Hermes servers require back
  /// with the answer.
  final int? executionGeneration;

  String get promptKey =>
      hermesPromptKey(messageId, approvalId, asked: _run?.prompt ?? 0);

  /// The desktop gateway's session, when the approval came from one.
  final String? storedSessionId;

  /// Whether this approval was restored from the gateway when the chat was
  /// reopened, rather than asked by a run this process started.
  final bool restoredDesktopDecision;

  /// The run that asked, as it was when the approval was read. Null for a
  /// restored approval, which is answered through its gateway session.
  final HermesApprovalRun? _run;

  String get _state => unsure ? 'unsure' : 'pending';
}

/// The exact run an approval was read from. The answer goes to that run
/// alone: one that replaced it, even under the same message and run ids, is
/// not answered.
final class HermesApprovalRun {
  const HermesApprovalRun._({
    required this.key,
    required this.generationToken,
    required this.cancelToken,
    required this.prompt,
  });

  final HermesRunKey key;
  final Object generationToken;
  final CancelToken cancelToken;

  /// Which of its approvals ([HermesRunRegistry.promptOf]).
  final int prompt;
}

/// The newest open prompt, including an approval whose buttons are busy.
/// Run and gateway ownership are checked again when building the card.
ChatMessage? findPendingHermesComposerPrompt(
  List<ChatMessage> messages, {
  DateTime? now,
}) {
  for (final message in messages.reversed) {
    if (_openApproval(message) != null ||
        pendingHermesDecisionOf(message, now: now) != null) {
      return message;
    }
  }
  return null;
}

({
  Map<Object?, Object?> data,
  String runId,
  String approvalId,
  bool restored,
  String? storedSessionId,
})?
_openApproval(ChatMessage message) {
  final metadata = message.metadata;
  if (metadata == null ||
      metadata['transport'] != kHermesTransport ||
      metadata['archivedVariant'] == true) {
    return null;
  }
  final approval = metadata[kHermesApprovalMeta];
  if (approval is! Map) return null;
  final state = approval['state'];
  if (!hermesApprovalIsOpen(state)) return null;
  final approvalId = approval['approvalId'];
  final runId = approval['runId'];
  if (approvalId is! String ||
      approvalId.isEmpty ||
      runId is! String ||
      runId.isEmpty) {
    return null;
  }
  final storedSessionId = approval['storedSessionId']?.toString();
  final restored = metadata['restoredDesktopDecision'] == true;
  if (restored && (storedSessionId == null || storedSessionId.isEmpty)) {
    return null;
  }
  return (
    data: approval,
    runId: runId,
    approvalId: approvalId,
    restored: restored,
    storedSessionId: storedSessionId,
  );
}

/// Capture the exact run now, so a replacement cannot receive the answer.
/// A composer may keep the card visible while a choice is being sent.
HermesPendingApproval? pendingHermesApprovalOf(
  dynamic ref,
  ChatMessage message, {
  bool includeResolving = false,
}) {
  final open = _openApproval(message);
  if (open == null || !hermesCardAskedHere(ref, message)) return null;
  final (:runId, :approvalId, :restored, :storedSessionId, data: approval) =
      open;
  final resolving = approval['state'] == 'resolving';
  if (resolving && !includeResolving) return null;
  // A server's copy has a part of it: nobody allows what they can't read.
  // The run tells it again, whole.
  if (approval[kHermesApprovalSummaryCutKey] == true) return null;
  HermesApprovalRun? run;
  if (!restored) {
    run = _hermesApprovalRunOf(ref, messageId: message.id, runId: runId);
    if (run == null) return null;
  }
  final kind = switch (approval['approvalKind']) {
    'access' || 'network' => approval['approvalKind'] as String,
    _ => null,
  };
  final summary = approval['summary'] is String
      ? approval['summary'] as String
      : null;
  // A folder's or site's name is shown as it is, never read for a price.
  final cost = kind != null
      ? null
      : hermesApprovalCostOf(summary, approval['cost']);
  return HermesPendingApproval._(
    messageId: message.id,
    approvalId: approvalId,
    runId: runId,
    resolving: resolving,
    unsure: approval['state'] == 'unsure',
    given: approval['given'] is String ? approval['given'] as String : null,
    takesOnce:
        restored ||
        approval['executionGeneration'] is int ||
        ref.read(hermesApiServiceProvider) is HermesDesktopApiService,
    summary: summary,
    summaryHidden: switch (approval['summaryHidden']) {
      final int hidden when hidden > 0 => hidden,
      _ => 0,
    },
    kind: kind,
    access: switch (approval['access']) {
      'read' || 'read_write' => approval['access'] as String,
      _ => null,
    },
    cost: cost,
    choices: [
      for (final choice in hermesApprovalChoices(
        approval['choices'],
        overLimit: cost?.overLimit == true,
      ))
        // A folder or site is allowed until the sandbox is switched off, or
        // always: Hermes Desktop offers no session answer for it.
        if (kind == null || choice != 'session') choice,
    ],
    executionGeneration: approval['executionGeneration'] is int
        ? approval['executionGeneration'] as int
        : null,
    storedSessionId: storedSessionId == null || storedSessionId.isEmpty
        ? null
        : storedSessionId,
    restoredDesktopDecision: restored,
    run: run,
  );
}

/// The live run [runId] of answer [messageId] in the chat open in [ref].
HermesApprovalRun? _hermesApprovalRunOf(
  dynamic ref, {
  required String messageId,
  required String runId,
}) {
  final conversation = ref.read(activeConversationProvider) as Conversation?;
  if (conversation == null) return null;
  final registry = ref.read(hermesRunRegistryProvider) as HermesRunRegistry;
  final key = hermesRunKeyForConversation(
    ref,
    conversation: conversation,
    assistantMessageId: messageId,
  );
  final generationToken = registry.generationTokenFor(key, runId: runId);
  if (generationToken == null) return null;
  final cancelToken = registry.cancelTokenForGeneration(
    key,
    generationToken: generationToken,
    runId: runId,
  );
  if (cancelToken == null) return null;
  return HermesApprovalRun._(
    key: key,
    generationToken: generationToken,
    cancelToken: cancelToken,
    prompt: registry.promptOf(generationToken),
  );
}

/// Apply a live approval change only to the message and run it was drawn
/// from. A null result leaves both the visible and retained copies alone.
ChatMessage? transitionHermesApproval(
  ChatMessage message, {
  required String messageId,
  required String runId,
  required String approvalId,
  required String expectedState,
  required String nextState,
  String? given,
}) {
  final metadata = message.metadata;
  if (message.id != messageId ||
      metadata == null ||
      metadata['transport'] != kHermesTransport) {
    return null;
  }
  final stored = metadata[kHermesApprovalMeta];
  if (stored is! Map ||
      stored['approvalId'] != approvalId ||
      stored['runId'] != runId ||
      (stored['state'] ?? 'pending') != expectedState) {
    return null;
  }
  return message.copyWith(
    metadata: {
      ...metadata,
      kHermesApprovalMeta: {
        ...stored.cast<String, dynamic>(),
        'state': nextState,
        'given': ?given,
      },
    },
  );
}

/// A stale or already answered request must not be offered for retry.
String hermesApprovalFailureState(String? code) =>
    code == HermesApiErrorCode.approvalNotPending ||
        code == HermesApiErrorCode.staleGeneration
    ? 'settled'
    : 'pending';

/// The state of an approval whose answer ended with [error].
String _approvalStateAfter(Object error) => switch (error) {
  HermesDecisionAlreadySettled() => 'settled',
  _ when answerMayHaveArrived(error) => 'unsure',
  HermesApiException(:final code) => hermesApprovalFailureState(code),
  _ => 'pending',
};

/// The same for [approval], of which an answer sent before may have arrived: that
/// stays so where sending it again failed.
String _approvalStays(HermesPendingApproval approval, String state) =>
    approval.unsure && state == 'pending' ? 'unsure' : state;

HermesDecisionAnswerOutcome _outcomeOf(String state) => switch (state) {
  'settled' => HermesDecisionAnswerOutcome.settled,
  'unsure' => HermesDecisionAnswerOutcome.unsure,
  _ => HermesDecisionAnswerOutcome.failed,
};

/// Answers [approval] with [choice] (`once`, `session`, `always` or `deny`)
/// for the chat open in [ref], and reports what came of it.
///
/// Only the run read with the approval can receive the answer, even when
/// a replacement reuses its message or run id. The approval moves from
/// `pending` to `resolving` while the answer is sent, and then to `approved`
/// or `denied`. A failed send puts it back to `pending`, unless Hermes said
/// the prompt is no longer waiting or belongs to an older execution: it is
/// then `settled`, since offering it again could only fail the same way. One
/// that may have arrived leaves it `unsure`, until Hermes asks it again, settles
/// it, or takes the answer sent again, also where sending that failed: only the same
/// one is sent then, and only where it counts once
/// ([HermesPendingApproval.takesOnce]). A restored desktop approval is answered
/// through its gateway session.
Future<HermesDecisionAnswerOutcome> resolveHermesApproval(
  dynamic ref,
  HermesPendingApproval approval, {
  required String choice,
  bool Function()? isCurrent,
}) async {
  const failed = HermesDecisionAnswerOutcome.failed;
  if (approval.resolving || isCurrent?.call() == false) return failed;
  // The agent may have its leave already: no other answer goes after it, and none
  // at all where Hermes could take it for the next approval.
  if (approval.unsure &&
      (!approval.takesOnce || choice != approval.given)) {
    return HermesDecisionAnswerOutcome.unsure;
  }
  final approved = choice != 'deny';
  final service = ref.read(hermesApiServiceProvider) as HermesBackendService?;
  if (service == null) {
    DebugLogger.warning('approval-no-service', scope: 'chat/hermes_approval');
    return failed;
  }
  final conversation = ref.read(activeConversationProvider) as Conversation?;
  if (conversation == null ||
      !hermesCardAskedHere(ref, _openChatRow(ref, approval.messageId))) {
    return failed;
  }
  if (approval.restoredDesktopDecision) {
    return _resolveRestoredHermesDesktopApproval(
      ref,
      service: service,
      conversation: conversation,
      isCurrent: isCurrent,
      approval: approval,
      choice: choice,
    );
  }

  final run = approval._run;
  if (run == null) return failed;
  final generationToken = run.generationToken;
  final registry = ref.read(hermesRunRegistryProvider) as HermesRunRegistry;
  final runKey = hermesRunKeyForConversation(
    ref,
    conversation: conversation,
    assistantMessageId: approval.messageId,
  );
  // The chat's key may have moved from a local id to the server's since.
  if (!registry.ownsGeneration(
        run.key,
        generationToken: generationToken,
        runId: approval.runId,
      ) &&
      (runKey == run.key ||
          !registry.ownsGeneration(
            runKey,
            generationToken: generationToken,
            runId: approval.runId,
          ))) {
    return failed;
  }
  final capabilities = (ref.read(
    hermesCapabilitiesProvider,
  ) as AsyncValue<HermesCapabilities>).asData?.value;
  if (capabilities != null && !capabilities.runApproval) return failed;

  final messagesNotifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  final updateProjectionState = captureHermesApprovalProjectionStateUpdater(
    ref,
    cancelToken: run.cancelToken,
    messageId: approval.messageId,
    runId: approval.runId,
    approvalId: approval.approvalId,
  );

  bool setState(String next, {required String expected}) {
    // The run asked for another since, which this answer is not for.
    if (registry.promptOf(generationToken) != run.prompt) return false;
    final projection = updateProjectionState(
      expectedState: expected,
      nextState: next,
      given: choice,
    );
    if (projection.found && !projection.changed) return false;
    // A detached composer still settles the retained projection.
    if (isCurrent?.call() == false) return projection.changed;
    final current = ref.read(activeConversationProvider) as Conversation?;
    final currentKey = current == null
        ? null
        : hermesRunKeyForConversation(
            ref,
            conversation: current,
            assistantMessageId: approval.messageId,
          );
    final visibleOwnsGeneration =
        currentKey != null &&
        (projection.found
            ? currentKey == projection.key
            : registry.ownsGeneration(
                currentKey,
                generationToken: generationToken,
                runId: approval.runId,
              ));
    var visibleChanged = false;
    if (visibleOwnsGeneration) {
      messagesNotifier.updateMessageById(approval.messageId, (message) {
        final updated = transitionHermesApproval(
          message,
          messageId: approval.messageId,
          runId: approval.runId,
          approvalId: approval.approvalId,
          expectedState: expected,
          nextState: next,
          given: choice,
        );
        visibleChanged = updated != null;
        return updated ?? message;
      });
    }
    return projection.found ? projection.changed : visibleChanged;
  }

  if (!setState('resolving', expected: approval._state)) return failed;
  // Still this run's, on the connection it runs on, once the session is there.
  bool stillValid() =>
      identical(ref.read(hermesApiServiceProvider), service) &&
      registry.promptOf(generationToken) == run.prompt;
  try {
    if (service is HermesDesktopApiService) {
      await service.resolveApprovalChoice(
        approval.runId,
        storedSessionId: approval.storedSessionId,
        approvalId: approval.approvalId,
        choice: choice,
        stillValid: stillValid,
      );
    } else if (service is HermesApiService) {
      await service.resolveApproval(
        approval.runId,
        approvalId: approval.approvalId,
        approved: approved,
        executionGeneration: approval.executionGeneration,
        // The scope picked (`session`, `always`) when the approval offered
        // it; otherwise once or deny.
        choice: approval.choices.contains(choice) ? choice : null,
      );
    } else {
      await service.resolveApproval(
        approval.runId,
        approvalId: approval.approvalId,
        approved: approved,
      );
    }
  } catch (error) {
    DebugLogger.error(
      'approval-resolve-failed',
      scope: 'chat/hermes_approval',
      data: {'errorType': error.runtimeType.toString()},
    );
    final state = _approvalStateAfter(error);
    setState(_approvalStays(approval, state), expected: 'resolving');
    return _outcomeOf(state);
  }
  setState(approved ? 'approved' : 'denied', expected: 'resolving');
  return HermesDecisionAnswerOutcome.answered;
}

Future<HermesDecisionAnswerOutcome> _resolveRestoredHermesDesktopApproval(
  dynamic ref, {
  required HermesBackendService service,
  required bool Function()? isCurrent,
  required Conversation conversation,
  required HermesPendingApproval approval,
  required String choice,
}) async {
  const failed = HermesDecisionAnswerOutcome.failed;
  final storedSessionId = approval.storedSessionId;
  if (service is! HermesDesktopApiService || storedSessionId == null) {
    return failed;
  }
  final configController =
      ref.read(hermesConfigProvider.notifier) as HermesConfigController;
  final admission = configController.captureSessionActionAdmission();
  bool ownsDecision() =>
      isCurrent?.call() != false &&
      identical(ref.read(hermesApiServiceProvider), service) &&
      hermesCardIsOpenChats(
        ref,
        service,
        ownerConversationId: conversation.id,
        messageId: approval.messageId,
        storedSessionId: storedSessionId,
      );

  if (admission == null || !ownsDecision()) return failed;
  final messagesNotifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  bool update(String expected, String next) {
    var changed = false;
    messagesNotifier.updateMessageById(approval.messageId, (message) {
      final metadata = Map<String, dynamic>.from(message.metadata ?? const {});
      final stored = metadata[kHermesApprovalMeta];
      if (stored is! Map ||
          stored['approvalId'] != approval.approvalId ||
          (stored['state'] ?? 'pending') != expected) {
        return message;
      }
      metadata[kHermesApprovalMeta] = <String, dynamic>{
        ...stored.cast<String, dynamic>(),
        'state': next,
        'given': choice,
      };
      changed = true;
      return message.copyWith(metadata: metadata);
    });
    return changed;
  }

  // Only the answer that moved it from pending is sent: another one already
  // under way owns it.
  if (!update(approval._state, 'resolving')) return failed;
  try {
    await service.resolveApprovalChoice(
      approval.runId,
      storedSessionId: storedSessionId,
      approvalId: approval.approvalId,
      choice: choice,
      stillValid: () =>
          configController.sessionActionAdmissionIsCurrent(admission) &&
          ownsDecision(),
    );
  } catch (error) {
    final state = _approvalStateAfter(error);
    // Nothing went out of one withdrawn: it can be answered again, whoever has it.
    if (error is HermesDecisionAnswerWithdrawn || ownsDecision()) {
      update('resolving', _approvalStays(approval, state));
    }
    return _outcomeOf(state);
  }
  if (!ownsDecision() ||
      !configController.sessionActionAdmissionIsCurrent(admission)) {
    return HermesDecisionAnswerOutcome.answered;
  }
  update('resolving', choice == 'deny' ? 'denied' : 'approved');
  return HermesDecisionAnswerOutcome.answered;
}
