part of 'turns_service.dart';

/// One chat's scope and the turn running in it.
final class _ChatSession {
  _ChatSession(this.scope, {required this.requestedChatId, this.root = false});

  final ChatSessionScope scope;

  /// The id the scope was opened for; null for a new chat.
  String? requestedChatId;

  /// The app's own open chat, over the root ([TurnsService._appChat]): the
  /// chat it follows is [requestedChatId], whatever the root opens next.
  final bool root;

  /// The account in charge while the app's open chat is followed
  /// ([TurnsService._accountNow]); null for a scope's chat.
  Object? account;

  /// Answers in the app's open chat that another session was telling, while
  /// the app still shows them streaming as they were
  /// ([TurnsService._followAppTurn]).
  final Set<String> toldElsewhere = <String>{};

  /// The next answer to stream here with no request of ours is another
  /// device's ([_AnswersElsewhere]).
  bool followsElsewhere = false;

  /// The turns that were followed in this Hermes chat, by their key: each is one answer
  /// here still ([withHermesRunningAnswer]), for as long as Hermes has it.
  final Map<String, HermesTurnPlace> hermesTurns = {};

  /// Hears what becomes of each answer that was stopped, by its id.
  final Map<String, ProviderSubscription<Object?>> lateFailures = {};

  /// Reads the one that is followed now again.
  void Function()? hermesReads;

  /// The last of them, if Stop ended it here: Hermes can say for a moment that it runs.
  String? hermesTurnStopped;

  _PendingTurn? pending;
  _Turn? turn;

  /// The answer that ended last here by coming to wait
  /// ([TurnsService._handOffQueued]), until the next one begins. Other answers
  /// of the chat may wait as well: a Stop that comes late means this one.
  String? cameToWait;
  Object? stoppedToSend; // See [_StoppedWordless.noteStopToSend].
  Timer? linger;

  /// Since when the transcript has ended with a question the server holds:
  /// the scope is kept past its linger for that question's answer, which
  /// comes on its socket ([TurnsService._scheduleLinger]). Null otherwise.
  DateTime? heldSince;

  /// A held request's end was told while its empty answers still showed:
  /// the chat is announced once they go.
  bool heldUnannounced = false;

  /// The wait for that answer now running ([TurnsService._waitForHeld]).
  Object? heldWait;

  /// Save Chat is making this temporary chat a stored one.
  bool saving = false;

  /// Messages in this chat are being deleted.
  bool deleting = false;

  /// A Hermes restore took turns off this chat but its transcript could
  /// not be read again: the scope's messages are not current until a read
  /// from the same connection ([TurnsService.adoptHermesRead]) installs
  /// the gateway's.
  ({String sessionId, String connection, int revision})? staleHermes;

  /// Requests preparing a turn in this chat; it is not let go meanwhile.
  int holds = 0;

  /// Changes to a temporary chat's settings under way
  /// ([TurnsService.inTemporary]).
  final Set<Future<void>> changes = <Future<void>>{};

  /// An account change ended this temporary chat: its transcript goes with
  /// its scope rather than being kept for the next account.
  bool forgetsTemporary = false;

  /// Requests a window made that [TurnsService._requireIdle] let through and
  /// that have not yet started their turn or ended: a queued batch waits for
  /// them ([TurnsService._untilQuiet]).
  int claims = 0;

  /// The last turn's post-turn sync, while it runs.
  Future<void>? settling;

  /// Until the last answer is stored here, which is all the next turn waits
  /// for: a Direct one's [settling] lasts on, until its chat is uploaded.
  Future<void>? storing;

  /// [sync] is the last turn's, whose answer is [stored] here first, if so.
  void settlesWith(Future<void> sync, {Future<void>? stored}) {
    settling = sync;
    final here = storing = stored == null ? sync : Future.any([sync, stored]);
    here.then((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(storing, here)) storing = null;
    }).ignore();
    unawaited(
      sync.whenComplete(() {
        if (identical(settling, sync)) settling = null;
      }),
    );
  }

  /// The last turn's final blocks and terminal event, for a window that adds
  /// this chat after they went out.
  _Ended? ended;
  final List<ProviderSubscription<Object?>> subscriptions =
      <ProviderSubscription<Object?>>[];

  /// Approvals already put to the user, so each is asked once.
  final Set<String> asked = <String>{};

  /// The app's open chat's approvals put to the windows, each with what
  /// takes its request back ([OpenChatApprovals]).
  final Map<String, Completer<void>> appApprovals = <String, Completer<void>>{};

  /// Those of [appApprovals]' keys asked again because a window's Always
  /// could not be saved: the next request says so ([OpenChatApprovals]).
  final Set<String> appApprovalsSaveFailed = <String>{};

  /// Those Tailscale held an answer back for, and why.
  final Map<String, Map<String, String>> appApprovalsHeldBack = {};

  /// Those an answer did not arrive for.
  final Set<String> appApprovalsFailed = <String>{};

  /// Completes once a window's own Hermes approval gives way to the next.
  Completer<void>? hermesApprovalGone;

  /// Those a window's answer is out for. The core has one wait again before it
  /// tells that its answer failed: put again only then, with why.
  final Set<String> appApprovalsAnswering = <String>{};

  /// The LibreChat pause a card waits on: the answer it paused, and how to
  /// take its card back, at once, once that answer no longer waits on it.
  ({String messageId, String? actionId, void Function() withdraw})?
  libreChatPause;

  /// The queue as `queue.changed` last published it.
  QueueState? lastQueue;

  /// A merge (Merge Responses) writing in this chat.
  _Merge? merge;

  /// A call in a new chat: the window's temporary and folder choices, for
  /// the turn that makes the chat.
  ({ChatOwner owner, bool temporary, String? folderId})? callNewChat;

  /// The call in the chat, told when its scope closes under it.
  CallScopeHold? call;

  /// The last send asked for, until its turn has started (or it failed): a
  /// send that comes meanwhile waits for it ([TurnsService._run]).
  Future<void>? admitting;

  /// Whether what goes on here was asked again after a Stop pressed at [stop]
  /// ([TurnsService._presses]), which waited for the chat meanwhile.
  bool askedSince(int stop) {
    final turn = this.turn;
    final now = turn == null || turn.finished ? pending : turn.pending;
    return (now?.askedAt ?? 0) > stop;
  }

  String? get chatId {
    if (root) return requestedChatId ?? turn?.chatId;
    if (!scope.isDisposed) {
      final id = scope.conversation?.id;
      if (id != null) return id;
    }
    return turn?.chatId ?? requestedChatId;
  }
}

/// A window's request that [TurnsService._requireIdle] let through: it has
/// [session] until [end], which its `finally` calls once.
final class _Claim {
  _Claim(this.session, HermesBackendService? hermes)
    : _over = switch ((hermes, hermesSessionOf(session.chatId ?? ''))) {
        (final HermesDesktopApiService gateway, final String id) =>
          gateway.questionAhead(id),
        _ => null,
      } {
    session.claims++;
  }

  final _ChatSession session;

  /// Lets what is sent to the queue of a Hermes chat go on.
  final void Function()? _over;
  bool _ended = false;

  void end() {
    if (_ended) return;
    _ended = true;
    session.claims--;
    _over?.call();
  }
}

/// A turn asked for whose answer has not appeared yet.
/// A queued batch admitted while the chat had stopped being quiet: it lets
/// admission go and waits again ([TurnsService._queuedSend]).
final class _NotQuietYet implements Exception {
  const _NotQuietYet();
}

/// Whether a chat's answer arrives through the active account's address,
/// so an address change has to wait for it, or stop it: an Open WebUI one,
/// running ([running]) or sent and not yet started ([sending]), unlike a
/// direct or Hermes one, which this process talks to the provider for
/// itself, or a LibreChat one, which its own server writes. [transport] is
/// the answer's; a send whose answer is not there yet has none, and counts,
/// so a change waits the moment it takes to show.
/// The answer a send that named none is writing, as its turn takes it: the
/// one streaming at the end of [messages] that was not streaming before the
/// send ([before]), or, once the send has returned ([settled]), the last
/// answer it changed (a quick provider's, over before it was seen
/// streaming). A regenerate may stream into the answer it replaces, keeping
/// its id and moving the old text into its versions, as the core does for a
/// direct chat.
ChatMessage? sentAnswerAtTail(
  List<ChatMessage> messages, {
  required Map<String, ChatMessage> before,
  required bool settled,
}) {
  final tail = messages.where((m) => m.role == 'assistant').lastOrNull;
  if (tail == null) return null;
  if (tail.isStreaming && !(before[tail.id]?.isStreaming ?? false)) {
    return tail;
  }
  if (settled && TurnsService._changed(before[tail.id], tail)) return tail;
  return null;
}

bool answersThroughAddress({
  required bool running,
  required bool sending,
  required Object? transport,
}) =>
    (running || sending) &&
    transport != kDirectTransport &&
    transport != kHermesTransport &&
    transport != kLibreChatTransport;

/// A chat session's own holds on its chat, as the core's turn gate reads
/// them ([ChatTurnHostHolds]); [session] is read when asked, as the scope is
/// opened before its session is made.
final class _SessionHolds implements ChatTurnHostHolds {
  _SessionHolds(this._session);

  final _ChatSession Function() _session;

  @override
  bool get closed => _session().scope.isDisposed;

  @override
  Future<void>? answer({required bool ownPending}) {
    final session = _session();
    final pending = session.pending;
    if (!ownPending && pending != null && !pending.started.isCompleted) {
      return pending.started.future.then((_) {}, onError: (Object _) {});
    }
    final turn = session.turn;
    if (turn != null && !turn.finished) return turn.ended.future;
    return null;
  }

  @override
  Future<void>? get storedCopy => _session().storing;

  /// A merge, a delete or a Save Chat out, or (unless the turn is already
  /// admitted, [ownPending]) a window's request on its way.
  @override
  bool held({required bool ownPending}) {
    final session = _session();
    return session.merge != null ||
        session.deleting ||
        session.saving ||
        (!ownPending && session.claims > 0);
  }
}

/// A `turns.continue` from its arrival until its turn has started: a Stop
/// meanwhile marks it ([TurnsService.stop]).
final class _ContinueAsk {
  _ContinueAsk(this.messageId);

  final String messageId;
  bool stopped = false;
}

/// Who a new chat's settings were checked for.
/// A chat scope a voice call holds ([TurnsService.holdForCall]).
final class CallScopeHold {
  CallScopeHold._(
    this.scope, {
    required String? Function() chatId,
    required void Function() release,
    this.agreed,
  }) : _chatId = chatId,
       _release = release;

  final ChatSessionScope scope;

  /// The person's yes to what the call takes to the account's server: the
  /// call's own, gone with it.
  final EarlierMessagesYes? agreed;
  final String? Function() _chatId;
  final void Function() _release;

  /// Called when the scope closes while the call still holds it, as a change
  /// of account closes its chats: the call can go on no more.
  void Function()? onClosed;

  /// The chat's id now: null for a new chat until its first turn made it.
  String? get chatId => _chatId();

  /// Lets the scope go; it lingers as any finished chat's does.
  void release() => _release();
}
