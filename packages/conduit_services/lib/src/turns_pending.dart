part of 'turns_service.dart';

final class _PendingTurn {
  _PendingTurn({
    required this.model,
    required this.userMessageId,
    required this.baseline,
    this.compare = false,
  });

  final String model;
  String? userMessageId;

  /// The answer's id, once the core's send has made its placeholder.
  String? assistantMessageId;

  /// The core's send's placeholder, once made.
  ChatSendPlaceholderHandle? handle;

  /// The answers in the transcript before this turn, as they were; the turn
  /// is the answer that starts streaming, or that changed, since.
  final Map<String, ChatMessage> baseline;

  Future<void>? sending;
  bool sendSettled = false;
  Object? sendError;
  final Completer<_Turn> started = Completer<_Turn>();

  /// Dropped by a Stop or an address change before it started
  /// ([TurnsService._dropSend]): a send still waiting to go does not.
  bool get dropped => drop.isCompleted;
  final Completer<void> drop = Completer<void>();

  /// Continue Response: a Stop while it prepares drops it, as one whose
  /// answer comes through the address is, so its request never goes out.
  bool continues = false;

  /// A batch of queued messages the core has committed: the outbox owns
  /// its turn, which starts now rather than once the request has gone out.
  /// No window is waiting on it, and its chat has its server id; the
  /// windows show the chat answering from here on, as the phone does once
  /// the batch's answer appears, instead of offering Send.
  bool committed = false;

  /// An edit, whose words are its window's until the chat has taken it
  /// ([taken]): its turn starts then, not once its answer shows.
  bool startsOnceTaken = false;
  bool taken = false;

  /// A comparison's answers, as they showed before its turn started.
  final Set<String> columns = <String>{};

  /// A Compare Models turn: its other answers are the turn's companions.
  final bool compare;
}

extension _StoppedWordless on _ChatSession {
  /// Notes what a Stop & Send is about to stop: the turn that runs, or the
  /// send not yet one, which the core may end only once it has started.
  void noteStopToSend() {
    final turn = this.turn;
    stoppedToSend = turn != null && !turn.finished ? turn : pending;
  }

  /// Whether a Stop (of this answer alone, in a comparison, or on another
  /// device, too), or the queue's Stop & Send, ended [turn] before its
  /// [answer] had a word here.
  bool stoppedWordless(_Turn turn, ChatMessage? answer) {
    if (turn.text.isNotEmpty || (answer?.content.isNotEmpty ?? false)) {
      return false;
    }
    final pending = turn.pending;
    return turn.stopped ||
        (pending?.dropped ?? false) ||
        identical(stoppedToSend, turn) ||
        pending != null && identical(stoppedToSend, pending) ||
        answer?.metadata?['tasksCancelled'] == true ||
        answer != null && _TurnColumns._stopped(turn, answer);
  }
}

extension _StoppedTurns on TurnsService {
  /// [TurnsService._settle] for [turn], which ended with [answer].
  Future<void> _settleTurn(
    _ChatSession session,
    _Turn turn,
    ChatMessage? answer, {
    required bool failed,
  }) => session.stoppedWordless(turn, answer)
      ? _settleStopped(session, turn)
      : _settle(session, turn, failed: failed);

  /// Settles [turn], stopped with no word here. The server may never have one
  /// either, so none is waited for; but it may have some that did not get
  /// here, and the chat's next save, sent without them, wipes them from a
  /// server older than Open WebUI 0.12. It has saved them when it answers the
  /// stop, or, with several workers, a moment later: the chat is read then,
  /// and once more unless its copy says the answer is finished.
  Future<void> _settleStopped(_ChatSession session, _Turn turn) async {
    final switches = _container.read(accountSwitchCountProvider);
    // The core notes its stop in the same turn as it ends the answer, after.
    await Future<void>.value();
    if (!session.scope.isDisposed) {
      await _atMost(
        openChatStopsAnswered(session.scope.container),
        TurnsService._settleTimeout,
      );
    }
    if (_disposed) return;
    await _settle(session, turn, failed: true, asOf: switches);
    String chatId() => session.scope.isDisposed
        ? turn.chatId
        : (session.scope.conversation?.id ?? turn.chatId);
    bool over() =>
        _disposed || _container.read(accountSwitchCountProvider) != switches;
    if (session.root || turn.clientOwned || over()) return;
    if (await _storedFinished(chatId(), turn.messageId)) return;
    await Future<void>.delayed(TurnsService.syncRetryDelays.first);
    if (!over()) await _announceWhenSynced(chatId, switches: switches);
  }

  /// Whether the stored copy says answer [id] is finished, or has none.
  Future<bool> _storedFinished(String chatId, String id) => _synced(() async {
    try {
      final store = _container.read(appDatabaseProvider)?.messagesDao;
      final row = await store?.getMessage(chatId, id);
      return row == null || (jsonDecode(row.payload) as Map)['done'] == true;
    } on Object {
      return true;
    }
  });
}

/// Another column's answer of a Compare Models turn, streamed beside the
/// turn's own.
final class _Companion {
  _Companion({required this.streamId});

  final int streamId;
  String text = '';
  bool dirty = false;
  int? blockInputs;
  bool blocksDirty = false;
  bool blocksInFlight = false;
  bool blocksReschedule = false;
  int blocksEpoch = 0;
  bool hasParsedBlocks = false;
  String? parsedText;
  int? parsedBlockInputs;
  bool parsedFinished = false;
  StreamingContentPrefix? closedPrefix;
  List<MessageBlockDto> lastBlocks = const <MessageBlockDto>[];
  List<ArtifactDto> lastArtifacts = const <ArtifactDto>[];
  bool finished = false;

  /// How it ended, once [finished], for a window that subscribes while the
  /// turn runs on.
  _Ended? end;
}
