part of 'turns_service.dart';

final class _PendingTurn {
  _PendingTurn({
    required this.model,
    required this.userMessageId,
    required this.baseline,
    required this.heldBefore,
    this.compare = false,
  });

  final String model;
  String? userMessageId;

  /// The answer's id, once the core's send has made its placeholder.
  String? assistantMessageId;

  /// The core's send's placeholder, once made.
  ChatSendPlaceholderHandle? get handle => _handle;
  ChatSendPlaceholderHandle? _handle;
  set handle(ChatSendPlaceholderHandle? handle) {
    _handle = handle;
    if (handle != null) follow(handle);
  }

  /// What says whether the turn went out: [handle], or that of a turn whose
  /// failure the core settles itself (an edit, a regeneration, a
  /// continuation).
  ChatSendPlaceholderHandle? followed;

  void follow(ChatSendPlaceholderHandle handle) {
    followed = handle;
    if (withdrawn) handle.withdraw();
    handle.whenTaken.then((_) {
      if (!stored.isCompleted) stored.complete();
    });
  }

  /// Completes once the message will not be lost, whoever goes
  /// ([ChatSendPlaceholderHandle.whenTaken]).
  final Completer<void> stored = Completer<void>();

  /// It took too long: a placeholder made after that is taken back too.
  bool withdrawn = false;

  /// The answers in the transcript before this turn, as they were; the turn
  /// is the answer that starts streaming, or that changed, since.
  final Map<String, ChatMessage> baseline;

  /// The answers held as the turn began ([_HeldTurns._heldPastRefusal]).
  final Map<String, Object> heldBefore;

  Future<void>? sending;

  /// Completes once a Direct answer is stored on this device. Its send lasts
  /// on, until the chat is uploaded.
  Future<void>? get answerStored => (followed ?? handle)?.whenAnswerStored;
  bool sendSettled = false;
  Object? sendError;
  final Completer<_Turn> started = Completer<_Turn>();

  /// Dropped by a Stop or an address change before it started
  /// ([TurnsService._dropSend]): a send still waiting to go does not.
  bool get dropped => drop.isCompleted;
  final Completer<void> drop = Completer<void>();

  /// Its account went before it started ([TurnsService._expirePending]).
  bool expired = false;

  /// Sent while Open WebUI had the chats, whose outbox keeps what is stored.
  bool queues = false;

  /// Continue Response: a Stop while it prepares drops it, as one whose
  /// answer comes through the address is, so its request never goes out.
  bool continues = false;

  /// A batch of queued messages the core has committed: the outbox owns
  /// its turn, which starts now rather than once the request has gone out.
  /// No window is waiting on it, and its chat has its server id; the
  /// windows show the chat answering from here on, as the phone does once
  /// the batch's answer appears, instead of offering Send.
  bool committed = false;

  /// A batch of queued messages: no window has its question yet.
  bool batch = false;

  /// An edit, whose words are its window's until the chat has taken it, or an
  /// answer asked for again, whose old one can come back until then ([taken]):
  /// its turn starts then, not once its answer shows.
  bool startsOnceTaken = false;
  bool taken = false;
  int askedAt = 0;

  /// It was asked at press [asked] ([TurnsService._presses]), and starts once taken.
  /// A Stop of its chat since then, pressed at [stopped], takes it back.
  void askedAgain(int asked, {required int? stopped}) {
    startsOnceTaken = true;
    askedAt = asked;
    if (asked < (stopped ?? 0)) drop.complete();
  }

  /// Refuses one that a Stop took back before the chat had it.
  void requireNotStopped() {
    if (!startsOnceTaken || !dropped || taken) return;
    throw _stoppedBeforeSent;
  }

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
  /// here, and the chat's next save, sent without them, can wipe them there.
  /// It has saved them when it answers the stop, or, with several workers, a
  /// moment later: so the chat is read once the server says the answer is
  /// finished, or has been given that moment.
  Future<void> _settleStopped(_ChatSession session, _Turn turn) async {
    final switches = _container.read(accountSwitchCountProvider);
    bool over() =>
        _disposed || _container.read(accountSwitchCountProvider) != switches;
    // The core notes its stop in the same turn as it ends the answer, after.
    await Future<void>.value();
    if (!session.scope.isDisposed) {
      await _atMost(
        openChatStopsAnswered(session.scope.container),
        TurnsService._settleTimeout,
      );
    }
    if (!session.root &&
        !turn.clientOwned &&
        !over() &&
        !await _serverFinished(session, turn)) {
      await _pause(const Duration(seconds: 1));
    }
    if (!_disposed) await _settle(session, turn, failed: true, asOf: switches);
  }

  /// Whether the server's own copy says [turn]'s answer is finished, or has
  /// none. One with a finished answer is stored: the next read may fail. The
  /// row stored here cannot tell: the core finishes a comparison's stopped
  /// answer there itself.
  Future<bool> _serverFinished(_ChatSession session, _Turn turn) =>
      _synced(() async {
        final chatId = session.scope.isDisposed
            ? turn.chatId
            : (session.scope.conversation?.id ?? turn.chatId);
        if (TemporaryChats.isTemporary(chatId)) return true;
        var finished = false;
        try {
          await _container
              .read(syncEngineProvider.notifier)
              .fetchChatNow(
                chatId,
                storeIf: (chat) {
                  Object? answer;
                  if (chat case {
                    'chat': {
                      'history': {'messages': final Map<Object?, Object?> all},
                    },
                  }) {
                    answer = all[turn.messageId];
                    finished = answer is! Map || answer['done'] == true;
                  }
                  return finished && answer is Map;
                },
              );
        } on Object {
          // Not said: given its moment.
        }
        return finished;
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

  /// The answer it was last told over with.
  ChatMessage? over;

  /// How it ended, once [finished], for a window that subscribes while the
  /// turn runs on.
  _Ended? end;
}

extension _FailedSend on TurnsService {
  /// How long a send whose account went may take to store its message.
  static const _storingWait = Duration(seconds: 5);

  /// Ends [session]'s send still on its way: its account went. A message
  /// stored under an Open WebUI account is told as taken, as it goes by itself
  /// once the account signs in; a refusal would put its words back in the box,
  /// to be sent twice. One not stored within [_storingWait] is taken back, and
  /// only then refused: what can't be taken back is told by its own end.
  void _expirePending(_ChatSession session) {
    final pending = session.pending;
    if (pending == null || pending.started.isCompleted || pending.expired) {
      return;
    }
    pending.expired = true;
    Future<void> tell() async {
      // It can come while the send begins, before there is one to wait for.
      if (pending.sending == null) await Future<void>.value();
      if (pending.queues && !pending.stored.isCompleted) {
        final decided = Future.any([pending.stored.future, ?pending.sending]);
        await Future.any([decided, _pause(_storingWait)]);
        if (!pending.stored.isCompleted && !pending.sendSettled) {
          pending.withdrawn = true;
          if (pending.followed?.withdraw() != true) await decided;
        }
      }
      if (pending.started.isCompleted) return;
      final handle = pending.followed;
      final chatId = handle?.chatId;
      if (!pending.queues ||
          handle == null ||
          !handle.taken ||
          chatId == null) {
        pending.started.completeError(
          const RpcError(
            code: ConduitErrorCodes.sessionExpired,
            debugMessage: 'the account changed before the answer started',
          ),
        );
        return;
      }
      final turn = _Turn(
        streamId: _nextStreamId++,
        chatId: chatId,
        messageId: handle.assistantMessageId,
        model: pending.model,
        userMessageId: handle.userMessageId ?? pending.userMessageId,
        clientOwned: false,
      );
      for (final id in pending.columns) {
        if (id == turn.messageId) continue;
        turn.companions[id] = _Companion(streamId: _nextStreamId++);
      }
      pending.started.complete(turn);
      _endExpired(session, turn);
    }

    unawaited(tell());
  }

  /// The refusal [error] is already, or stands for by its reason.
  RpcError? _toldRefusal(Object error) => switch (error) {
    RpcError() => error,
    ChatBackendNotReadyException(:final reason) =>
      backendRefusal(reason, model: ''),
    HermesTurnStopped() => _stoppedBeforeSent,
    _ => null,
  };
}

const _stoppedBeforeSent = RpcError(
  code: ConduitErrorCodes.conflict,
  args: <String, String>{'reason': 'stopped'},
  debugMessage: 'the question was stopped before it was sent',
);

/// Save Chat for an account that may only have temporary chats: its server
/// would refuse the chat ([temporaryChatEnforcedProvider]).
const _keptTemporary = RpcError(
  code: ConduitErrorCodes.unsupported,
  args: <String, String>{'reason': 'temporaryChatsOnly'},
  debugMessage: 'the account may only have temporary chats',
);
