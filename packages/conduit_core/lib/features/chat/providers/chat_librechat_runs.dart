part of 'chat_providers.dart';

/// How long Stop waits for the server's aborted final frame before ending
/// the turn here, counted from the press. Tests shorten it.
final libreChatStopFallbackProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 8),
);

/// One LibreChat turn running in this app session.
final class LibreChatRun {
  LibreChatRun._({
    required this.assistantMessageId,
    required this.turn,
    this.userMessageId,
    this.accountId,
  });

  /// The LibreChat account the run writes for. Another account's chat can
  /// share the conversation's id (a copied server), so the run shows only
  /// while this account is in use.
  final String? accountId;

  /// The reply's id: minted here, then the server's once it names it.
  String assistantMessageId;

  /// The user message's id: minted here, then the server's. Null while a
  /// turn followed after reopening a chat has not reported it.
  String? userMessageId;

  /// The body the turn was sent with, which resuming after an approval must
  /// repeat.
  final Map<String, dynamic> turn;

  String? conversationId;
  int? generationCreatedAt;

  /// The messages as the run last showed them, to put back when its chat is
  /// opened again mid-run.
  ChatMessage? user;
  ChatMessage? assistant;

  /// The approval or question the run waits on.
  Map<String, dynamic>? get pendingAction => _pendingAction;
  Map<String, dynamic>? _pendingAction;
  set pendingAction(Map<String, dynamic>? action) {
    _pendingAction = action;
    _generation?.waits = action != null;
  }

  /// The answer going out to the pause the run waits on. A second answer to
  /// the same pause (its card shown again, the chat opened again) joins it
  /// rather than send the decisions twice; a newer pause is answered anew.
  ({Map<String, dynamic> action, Future<void> request})? _answering;

  /// Ids minted here that the server has since replaced, to its ids: a copy
  /// of the chat taken before then shows the server's when it opens again.
  final Map<String, String> _renamed = <String, String>{};

  /// The saved reply a regeneration replaces: kept among the new reply's
  /// versions, so a copy of the chat taken before shows it only there.
  String? _replaces;

  bool get _stopRequested => _stopped.isCompleted;
  final Completer<void> _stopped = Completer<void>();

  /// The server said that it writes the reply no longer. A run can end here
  /// without that: once nothing came of a stop, or the server was lost.
  bool _overThere = false;

  /// The run's place among the app's running generations.
  ChatGenerationHold? _generation;
  void Function()? _settleLocally;
  /// Has the runner read the stream now, if it waits to try again.
  void Function()? _endWait;
  StreamSubscription<LibreChatTurnUpdate>? _subscription;

  /// Cancels the run's requests in flight: its start and its stream.
  final CancelToken _requests = CancelToken();
  final Completer<void> _done = Completer<void>();

  bool get isDone => _done.isCompleted;
  Future<void> get done => _done.future;
}

/// The LibreChat turns running in this app session, by reply and by
/// conversation. Separate from Hermes' registry, whose connection changes
/// cancel everything it holds.
final libreChatRunRegistryProvider = Provider<LibreChatRunRegistry>(
  _libreChatRunRegistry,
);

LibreChatRunRegistry _libreChatRunRegistry(Ref ref) {
  final registry = LibreChatRunRegistry._(
    ref,
    ref.read(_libreChatLiveRunsProvider),
  );
  ref.onDispose(registry._dispose);
  return registry;
}

/// Every LibreChat run going in this app session, whichever registry (the
/// root's or a chat scope's) holds it: two scopes can follow the same
/// generation, so a chat stops counting as generating only when no run of
/// its account is left for it. Never overridden, so every scope shares the
/// root's.
final class _LibreChatLiveRuns {
  final Set<LibreChatRun> _runs = <LibreChatRun>{};

  /// Whether a run other than [run] still writes [run]'s chat for its
  /// account.
  /// The chats a run waits on the user in: paused, not stopped, still
  /// going. Derived from every run, so one scope's answer or end leaves
  /// another scope's pause on the same chat listed.
  Iterable<({String? accountId, String conversationId})> get paused => [
    for (final run in _runs)
      if (!run.isDone &&
          !run._stopRequested &&
          run.pendingAction != null &&
          run.conversationId != null)
        (accountId: run.accountId, conversationId: run.conversationId!),
  ];

  bool othersWrite(LibreChatRun run) => _runs.any(
    (other) =>
        !identical(other, run) &&
        !other.isDone &&
        other.conversationId == run.conversationId &&
        other.accountId == run.accountId,
  );
}

final _libreChatLiveRunsProvider = Provider<_LibreChatLiveRuns>(
  (_) => _LibreChatLiveRuns(),
);

/// [messages], the stored copy of LibreChat chat [chatId], with the question of the
/// reply that [page] follows there and didn't ask for: the server tells it with the
/// reply, and the copy has it only once that has ended.
List<ChatMessage> withFollowedLibreChatQuestion(
  ProviderContainer? page,
  String chatId,
  List<ChatMessage> messages,
) {
  final run = page?.read(libreChatRunRegistryProvider).forConversation(chatId);
  final asked = run != null && run.turn.isEmpty ? run.user : null;
  return asked == null || messages.any((message) => message.id == asked.id)
      ? messages
      : [...messages, asked];
}

/// This file's share of a chat session scope ([ChatSessionScope]): a run
/// shows its reply through its registry's `ref`, so a scope keeps its own
/// registry and a reply streams into that scope's transcript, not the
/// root's. Which generations run (`libreChatActiveGenerationsProvider`)
/// stays the account's, shared.
List<Override> chatSessionScopedLibreChatOverrides() => <Override>[
  libreChatRunRegistryProvider.overrideWith(_libreChatRunRegistry),
];

/// Whether a reply this session follows still runs on one of the LibreChat
/// accounts it is given, in any chat.
final libreChatRepliesRunProvider =
    Provider<bool Function(Iterable<String> accountIds)>((ref) {
      final live = ref.read(_libreChatLiveRunsProvider);
      return (accountIds) => live._runs.any(
        (run) => !run.isDone && accountIds.contains(run.accountId),
      );
    });

/// Stops every LibreChat reply this session follows, in any chat, once the
/// user has agreed to leave the account anyway: the open chat's Stop does
/// not reach the others, and the server would go on writing them for the
/// account left. Each is aborted through the account it runs on, read
/// before the switch goes ahead.
///
/// Each chat session scope's registry is visited too: a reply streaming in a
/// scope runs on the same account.
///
/// Completes once every server has answered, or was given up on.
final stopAllLibreChatRunsProvider = Provider<Future<void> Function()>(
  (ref) =>
      () => _stopLibreChatRuns(ref, (_) => true),
);

/// [stopAllLibreChatRunsProvider] for the replies on the accounts it is
/// given only ([libreChatRepliesRunProvider]), those already stopping left to
/// it.
final stopLibreChatRunsOnProvider =
    Provider<void Function(Iterable<String> accountIds)>(
      (ref) =>
          (accountIds) => _stopLibreChatRuns(
            ref,
            (run) =>
                !run._stopRequested && accountIds.contains(run.accountId),
          ),
    );

/// Ends here the replies [stopLibreChatRunsOnProvider] stopped on the
/// accounts it is given: their connection is gone, so the server's last word
/// on them no longer comes.
final endStoppedLibreChatRunsOnProvider =
    Provider<void Function(Iterable<String> accountIds)>(
      (ref) =>
          (accountIds) => _forLibreChatRunRegistries(
            ref,
            (registry) => registry._endStopped(accountIds),
          ),
    );

Future<void> _stopLibreChatRuns(
  Ref ref,
  bool Function(LibreChatRun run) which,
) {
  final stops = <Future<bool>>[];
  _forLibreChatRunRegistries(
    ref,
    (registry) => stops.addAll(registry._stopWhere(which)),
  );
  return Future.wait(stops);
}

void _forLibreChatRunRegistries(
  Ref ref,
  void Function(LibreChatRunRegistry registry) act,
) {
  act(ref.read(libreChatRunRegistryProvider));
  for (final scope in ref.read(chatSessionRegistryProvider).scopes) {
    if (scope.isDisposed) continue;
    act(scope.container.read(libreChatRunRegistryProvider));
  }
}

final class LibreChatRunRegistry {
  LibreChatRunRegistry._(this._ref, this._live);

  final _LibreChatLiveRuns _live;

  final Ref _ref;
  final List<LibreChatRun> _runs = <LibreChatRun>[];

  /// The run generating in [conversationId] for the LibreChat account in
  /// use, if any. Another account's chat can share the id (a copied
  /// server): its run, still stopping after a switch, is not this chat's.
  LibreChatRun? forConversation(String? conversationId) {
    if (conversationId == null) return null;
    final accountId = _ref.read(activeLibreChatAccountProvider)?.id;
    return _runs
        .where(
          (run) =>
              run.conversationId == conversationId &&
              run.accountId == accountId &&
              !run.isDone,
        )
        .lastOrNull;
  }

  /// A run still starting a new chat from the draft that shows [shown]: the
  /// server has not named its chat, and its reply is on screen there. New
  /// Chat empties the draft, so another draft has none.
  LibreChatRun? forDraft(Iterable<ChatMessage> shown) {
    final ids = {for (final message in shown) message.id};
    return _runs
        .where(
          (run) =>
              run.conversationId == null &&
              !run.isDone &&
              ids.contains(run.assistantMessageId),
        )
        .lastOrNull;
  }

  /// The run whose reply is [messageId], if any.
  LibreChatRun? forMessage(String messageId) =>
      _runs.where((run) => run.assistantMessageId == messageId).lastOrNull;

  /// Message ids minted here that the server has since replaced, to its
  /// ids, newest last. Kept past the run, for a host that follows a turn by
  /// the ids it began with (the desktop's daemon streams a reply to its
  /// windows by the id it announced).
  final Map<String, String> _replacedIds = <String, String>{};

  /// [messageId] as the server knows it now: the id the server gave a
  /// message minted here, else [messageId] itself.
  String currentMessageId(String messageId) {
    var current = messageId;
    // Each id is replaced at most once; the bound only guards a loop.
    for (var step = 0; step < 4; step++) {
      final next = _replacedIds[current];
      if (next == null || next == current) break;
      current = next;
    }
    return current;
  }

  void _noteReplaced(String minted, String server) {
    if (minted == server) return;
    _replacedIds.remove(minted);
    _replacedIds[minted] = server;
    while (_replacedIds.length > 256) {
      _replacedIds.remove(_replacedIds.keys.first);
    }
  }

  bool isGenerating(String conversationId) =>
      forConversation(conversationId) != null;

  void _add(LibreChatRun run) {
    _runs.add(run);
    _live._runs.add(run);
  }

  /// The account's running generations, as [_bind] last read them: the
  /// root's, which outlive a scope's registry, so its disposal can still
  /// take its runs out of them.
  LibreChatActiveGenerations? _generations;
  LibreChatAwaitingApproval? _awaiting;

  void _bind(LibreChatRun run, String conversationId) {
    run.conversationId = conversationId;
    // The generations a pull holds back are the account in use's: a run of
    // one left, named late, is not among them.
    if (run.accountId != _ref.read(activeLibreChatAccountProvider)?.id) return;
    final generations = _ref.read(libreChatActiveGenerationsProvider.notifier);
    _generations = generations;
    _awaiting = _ref.read(libreChatAwaitingApprovalProvider.notifier);
    generations.add(conversationId);
  }

  void _finish(LibreChatRun run) {
    _runs.remove(run);
    _live._runs.remove(run);
    if (!run._done.isCompleted) run._done.complete();
    // Where the server didn't say so, the chat can show the same pause again.
    if (run._overThere) _forgetFilledIn(run);
    final conversationId = run.conversationId;
    if (conversationId != null && !_live.othersWrite(run)) {
      _ref
          .read(libreChatActiveGenerationsProvider.notifier)
          .removeFor(run.accountId, conversationId);
    }
    _publishAwaiting();
  }

  /// [run] waits on [action] now, or on nobody.
  void _waitsOn(LibreChatRun run, Map<String, dynamic>? action) {
    if (!_sameLibreChatPause(run.pendingAction, action)) _forgetFilledIn(run);
    run.pendingAction = action;
    _publishAwaiting();
  }

  /// The pause [run] waits in is over, and with it what was filled in for it.
  void _forgetFilledIn(LibreChatRun run) {
    if (run.pendingAction?['actionId'] case final String id) {
      _ref.read(libreChatPausesAsideProvider).forget(id);
    }
  }

  /// Lists the chats a run waits on the user in
  /// ([libreChatAwaitingApprovalProvider]), after a pause began or ended.
  void _publishAwaiting([LibreChatAwaitingApproval? awaiting]) {
    final LibreChatAwaitingApproval notifier =
        awaiting ?? _ref.read(libreChatAwaitingApprovalProvider.notifier);
    notifier.publish(_live.paused);
  }

  /// Stops [run]: asks the server to abort, whose final aborted frame ends
  /// the run with the reply so far. When the server does not answer in
  /// time, counted from the press, the run ends here: its requests are
  /// cancelled, and nothing waits on them, an abort that stalls included.
  /// Completes with whether the server said that the reply is over.
  Future<bool> stop(LibreChatRun run) async {
    if (run.isDone) return run._overThere;
    if (!run._stopRequested) run._stopped.complete();
    // A pause the run waits on is over from the press: its card goes now,
    // not when the server's aborted frame comes.
    if (run.pendingAction != null) {
      _forgetFilledIn(run);
      final assistant = run.assistant;
      if (assistant != null) run.assistant = _withoutPendingAction(assistant);
      _ref
          .read(chatMessagesProvider.notifier)
          .updateMessageById(run.assistantMessageId, _withoutPendingAction);
    }
    _publishAwaiting();
    final streams = _ref.read(libreChatStreamClientProvider);
    if (streams == null) {
      // Without a session there is nobody to ask.
      _endHere(run);
      return run._overThere;
    }
    final fallback = Timer(_ref.read(libreChatStopFallbackProvider), () {
      if (run.isDone) return;
      DebugLogger.warning('stop-fallback', scope: 'librechat/turn');
      _endHere(run);
    });
    final conversationId = run.conversationId;
    if (conversationId != null) {
      unawaited(() async {
        try {
          await streams.abort(
            conversationId,
            generationCreatedAt: run.generationCreatedAt,
          );
          run._overThere = true;
          run._endWait?.call();
        } on LibreChatApiException catch (error) {
          // Stopped, but not saved; or another reply runs there by now.
          if (error.code == 'ABORT_PERSISTENCE_FAILED' ||
              error.code == 'RUN_REPLACED') {
            run._overThere = true;
          }
          DebugLogger.warning(
            'abort-failed',
            scope: 'librechat/turn',
            data: {'status': error.statusCode},
          );
          if (error is LibreChatSessionExpiredException && !run.isDone) {
            _endHere(run);
          }
        }
      }());
    }
    await run.done;
    fallback.cancel();
    return run._overThere;
  }

  /// Ends [run] without the server's last word on it.
  void _endHere(LibreChatRun run) {
    // The cancelled requests fail as the stream winds down; nobody is
    // listening for that any more.
    run._subscription?.cancel().ignore();
    if (!run._requests.isCancelled) run._requests.cancel('stopped');
    run._settleLocally?.call();
  }

  void _endStopped(Iterable<String> accountIds) => _runs
      .where((run) => run._stopRequested && accountIds.contains(run.accountId))
      .toList()
      .forEach(_endHere);

  List<Future<bool>> _stopWhere(bool Function(LibreChatRun run) which) => [
    for (final run in _runs.where(which).toList()) stop(run),
  ];

  /// Ends the runs still going here without settling them, as the
  /// registry's container closes (a chat session scope's, while the root
  /// lives on). Each run's share of the account's state is let go, once:
  /// its hold on the running generations, and its chat among the account's
  /// running ones. Nothing of the closing container is read for it, and it
  /// happens just after, since a provider may not change another while it
  /// is disposed.
  void _dispose() {
    final ended = <LibreChatRun>[];
    for (final run in List<LibreChatRun>.of(_runs)) {
      run._subscription?.cancel().ignore();
      if (!run._requests.isCancelled) run._requests.cancel('closed');
      if (run._done.isCompleted) continue;
      run._done.complete();
      ended.add(run);
    }
    // Out of the live runs at once, so two ended here do not keep each
    // other's chat marked.
    _live._runs.removeAll(_runs);
    _runs.clear();
    final generations = _generations;
    if (ended.isEmpty) return;
    final awaiting = _awaiting;
    scheduleMicrotask(() {
      for (final run in ended) {
        run._generation?.release();
        final conversationId = run.conversationId;
        if (conversationId == null || generations == null) continue;
        // Another scope may still follow the same generation.
        if (_live.othersWrite(run)) continue;
        try {
          generations.removeFor(run.accountId, conversationId);
        } catch (_) {
          // The root closed as well.
        }
      }
      try {
        if (awaiting != null) _publishAwaiting(awaiting);
      } catch (_) {
        // The root closed as well.
      }
    });
  }
}

/// Starts [request] and follows it, trying a start the server deferred
/// again with the same request id, so the server takes it once.
Stream<LibreChatTurnUpdate> _startLibreChatTurn(
  LibreChatRun run,
  LibreChatTurnRunner runner,
  LibreChatTurnRequest request,
  Future<void> Function(Duration) sleep,
) async* {
  for (var attempt = 1; ; attempt++) {
    // `yield*` would pass the start's error on rather than throw it here.
    var started = false;
    try {
      await for (final update in runner.run(request)) {
        started = true;
        yield update;
      }
      return;
    } on LibreChatTurnDeferredException catch (error) {
      if (started || attempt >= _libreChatStartAttempts) rethrow;
      final wait = error.retryAfter ?? Duration(seconds: 2 * attempt);
      if (!run._stopRequested) {
        await Future.any([
          sleep(
            wait > const Duration(seconds: 30)
                ? const Duration(seconds: 30)
                : wait,
          ),
          run._stopped.future,
        ]);
      }
      if (run._stopRequested) {
        // Each start was answered with a "not yet", so the server has none of them.
        run._overThere = true;
        return;
      }
    }
  }
}
