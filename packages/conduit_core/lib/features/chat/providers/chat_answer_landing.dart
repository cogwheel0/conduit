part of 'chat_providers.dart';

/// How long the outbox comes back to an answer the server is still writing
/// before it leaves the answer to a later copy of the chat.
const Duration kLandingLimit = Duration(minutes: 5);

/// How a look for accepted answers ended.
enum _LandingEnd {
  landed,

  /// The server runs nothing for the chat and has nothing to show for it.
  missing,

  /// The server is still writing, or was when it was last heard from.
  unsettled,

  /// Another backend or account is in charge.
  ownerChanged,
}

/// Reads the owner's chat until each of [answerIds] has landed: [attempts]
/// times at most, [delay] apart. Says how that ended, and which had not. With
/// [outbox] the look ends as soon as the server says it is still writing, so
/// the outbox's worker is free meanwhile ([_LandingWaits]).
///
/// An answer lands from what the server said of that answer, in a copy that was
/// stored ([tookMessage]), and words are not completion. Open WebUI writes
/// `done: false` on an answer as it starts (0.9.0 on), its copy of the chat
/// holds the words so far, and `done: true` comes at the end. An answer a
/// server restart cut off never gets it, and an older server writes neither. So
/// an answer that does not say it is done lands only when the server says it
/// runs no task for the chat both before and after the read that brought its
/// words: a question it held back begins in the gap after the turn before it.
/// Until then the answer is neither landed nor missing. An older server that
/// cannot say is taken at its words.
///
/// What the server last said of its tasks stands until it says otherwise,
/// from one look of the outbox to the next too.
Future<({_LandingEnd end, Set<String> missing})> _awaitLanding(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required Iterable<String> answerIds,
  required int attempts,
  required Duration delay,
  required bool outbox,
}) async {
  bool current() => openWebUiCompletionContextIsCurrent(ref, owner);
  final missing = answerIds.toSet();
  final waits = ref.read(_landingWaitsProvider) as _LandingWaits;
  final before = outbox ? waits.last(owner, answerIds) : null;
  var running = before?.running;
  // The answers taken from the server, and those taken since it stopped. The
  // words of any other are this device's own, streamed before it was cut off.
  final given = {...?before?.given};
  final settled = <String>{};
  ({_LandingEnd end, Set<String> missing}) ended(_LandingEnd end) {
    if (outbox) {
      if (end == _LandingEnd.unsettled) {
        waits.note(owner, answerIds, running: running, given: given);
      } else {
        waits.forget(owner);
      }
    }
    return (end: end, missing: missing);
  }

  for (var left = attempts; ; left--) {
    final copy = await pullOwnedChat(ref, owner);
    if (!current()) return ended(_LandingEnd.ownerChanged);
    final taken = [
      for (final id in missing)
        if (copy != null && tookMessage(copy, id)) id,
    ];
    given.addAll(taken);
    if (running == false) settled.addAll(taken);
    final stored = {
      for (final id in missing) id: await _storedAnswer(ref, owner, id, copy),
    };
    bool hasWords(String id) =>
        stored[id] != null && _headlessAssistantLanded(stored[id]!.answer);
    missing.removeWhere((id) => hasWords(id) && stored[id]!.done == true);
    if (missing.isEmpty) return ended(_LandingEnd.landed);

    final runs = await _serverRunsTasks(owner);
    if (!current()) return ended(_LandingEnd.ownerChanged);
    running = runs ?? running;
    if (running == true) settled.clear();
    missing.removeWhere(
      (id) =>
          hasWords(id) &&
          (runs == false && settled.contains(id) ||
              running == null &&
                  given.contains(id) &&
                  stored[id]!.done == null),
    );
    if (missing.isEmpty) return ended(_LandingEnd.landed);
    if (running == true && (outbox || left <= 1)) {
      return ended(_LandingEnd.unsettled);
    }
    if (left <= 1) {
      final open = missing.any(
        (id) =>
            given.contains(id) && hasWords(id) ||
            stored[id]?.done == false && !settled.contains(id),
      );
      return ended(open ? _LandingEnd.unsettled : _LandingEnd.missing);
    }
    await Future<void>.delayed(delay);
  }
}

/// Pulls the owner's chat. Null when that fails, or gives none.
Future<Conversation?> pullOwnedChat(
  dynamic ref,
  OpenWebUiCompletionOwner owner,
) async {
  if (!openWebUiCompletionContextIsCurrent(ref, owner)) return null;
  try {
    final engine = ref.read(syncEngineProvider.notifier);
    return await engine.pullChatNow(owner.chatId) as Conversation?;
  } catch (error, stackTrace) {
    DebugLogger.error(
      'completion-pull-failed',
      scope: 'chat/completion',
      error: error,
      stackTrace: stackTrace,
      data: {'chatId': owner.chatId},
    );
    return null;
  }
}

/// The stored answer [answerId] and its `done` mark, by its own id: it may be
/// a comparison's other answer, or on a branch the chat no longer shows. A
/// chat the server keeps without a history stores its plain list of messages
/// instead of rows. Of a chat not stored, only [copy], just read, has it.
Future<({ChatMessage answer, bool? done})?> _storedAnswer(
  dynamic ref,
  OpenWebUiCompletionOwner owner,
  String answerId, [
  Conversation? copy,
]) async {
  final db = owner.database;
  final chat = await db?.chatsDao.getChat(owner.chatId);
  final row = await db?.messagesDao.getMessage(owner.chatId, answerId);
  final read = chat == null
      ? copy
      : await assembleConversationGuarded(
          row == null ? chat : chat.copyWith(currentMessageId: Value(answerId)),
          [?row],
          offload: (envelope) =>
              (ref.read(workerManagerProvider) as WorkerManager).schedule(
                parseFullConversationModelWorker,
                envelope,
                debugLabel: 'landing.storedAnswer',
              ),
        );
  final answer = read?.messages.where((m) => m.id == answerId).firstOrNull;
  if (answer == null) return null;
  Object? done;
  if (row != null) {
    done = decodeJsonMap(row.payload)['done'];
  } else if (decodeJsonMap(chat?.rawExtra ?? '{}')['messages']
      case final List list) {
    for (final entry in list) {
      if (entry is Map && entry['id'] == answerId) done = entry['done'];
    }
  }
  return (
    answer: answer,
    done: done is bool
        ? done
        : answer.metadata?[kMessageServerUnfinishedMetadataKey] == true
        ? false
        : null,
  );
}

/// Whether the server runs a task for the owner's chat; null when it cannot
/// say.
Future<bool?> _serverRunsTasks(OpenWebUiCompletionOwner owner) async {
  final api = owner.api;
  if (api is! ApiService) return null;
  try {
    return (await _serverTasks(owner, api)).isNotEmpty;
  } catch (_) {
    return null;
  }
}

/// The tasks the server runs for the owner's chat, asked as the owner's
/// sign-in: once another has replaced it, the ask is refused unsent.
Future<List<String>> _serverTasks(
  OpenWebUiCompletionOwner owner,
  ApiService api,
) => api.getChatTaskIdsRaw(owner.chatId, authSnapshot: owner.authSnapshot);

/// Looks for the one accepted answer [assistantMessageId] ([_awaitLanding]).
/// The server saves an answer after its stream ends, so both transports look
/// here, even once a stream has drained.
///
/// With [outbox] an answer still being written defers its operation
/// ([_LandingWaits]). A send, a regeneration or a continuation has none: its
/// answer is left as it is, for a later copy of the chat.
Future<_LandingEnd> _pullSubmittedOpenWebUiCompletion(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required String assistantMessageId,
  required int attempts,
  required Duration delay,
  required bool outbox,
  bool viaTether = false,
}) async {
  final (:end, missing: _) = await _awaitLanding(
    ref,
    owner: owner,
    answerIds: [assistantMessageId],
    attempts: attempts,
    delay: delay,
    outbox: outbox,
  );
  if (viaTether &&
      (end == _LandingEnd.landed || end == _LandingEnd.unsettled)) {
    // A pull may have written the answer's row, finished or not, without the
    // record that it was asked of one of the user's devices.
    final answer = (await _storedAnswer(
      ref,
      owner,
      assistantMessageId,
    ))?.answer;
    if (answer != null && !answerViaTether(answer)) {
      await _recordLandedTetherAnswer(ref, owner: owner, answerId: answer.id);
    }
  }
  DebugLogger.log(
    switch (end) {
      _LandingEnd.landed => 'headless-completion-landed',
      _LandingEnd.missing => 'headless-completion-not-yet-landed',
      _LandingEnd.unsettled => 'headless-completion-still-running',
      _LandingEnd.ownerChanged => 'headless-completion-pull-deferred',
    },
    scope: 'chat/completion',
    data: {'chatId': owner.chatId, 'assistantMessageId': assistantMessageId},
  );
  if (outbox) _deferUnsettled(ref, owner, end);
  return end;
}

/// What the server made of a turn's request whose reply never came.
enum SentTurn {
  /// Nothing, or it lost it before a word: ask again.
  notTaken,

  /// It wrote an answer, or runs a task for one: read it.
  taken,

  /// It holds the question until a reply running in the chat ends, or has
  /// answered it since.
  held,

  /// It cannot be told, and the person asked for the request again.
  untold,
}

/// Reads what the server made of the request for [answerIds] when it was made
/// before ([tried]) and its reply never came: asked a second time while the
/// answer is empty, Open WebUI runs it again beside the first.
///
/// Each read stores the chat, so what is found is on the device, and a copy the
/// sync did not take as the chat's says nothing. A server from
/// 0.9.0 on writes `done: false` as it takes a request, and a moment later
/// starts a task, whose id the answer carries from 0.12.5 on. It lost one it
/// marked and runs no task for, seen twice, [delay] apart, and before a last
/// read. A held question ([ChatCompletionHeld]) has no answer; answered, it is
/// gone, for a copy of it under another id.
///
/// Whatever does not tell puts the operation off, unsent, at no cost to its
/// tries: it shows as queued, with Cancel. A read that fails is waited out. A
/// server that answers and still does not tell is asked for [kLandingLimit]:
/// no such chat, a request it lists no task for, or a task it does not say is
/// whose, which it may never clear. Then the operation fails. The person's
/// Retry ([OutboxCompletionTries.noteRetryAsked]) looks once more, and where
/// that does not tell either, it is [SentTurn.untold]: send it.
Future<SentTurn> lookForSentTurn(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required CompletionTried tried,
  required String? questionId,
  required Set<String> answerIds,
  required Duration delay,
}) async {
  final api = owner.api;
  if (api is! ApiService) return SentTurn.notTaken;
  final waits = ref.read(_landingWaitsProvider) as _LandingWaits;
  const later = _AnswerStillWritten(Duration(seconds: 15));
  void requireOwner() {
    if (!openWebUiCompletionContextIsCurrent(ref, owner)) throw later;
  }

  // Null when the server answers without saying. A server error is no answer
  // about the chat; once the chat [wasRead], it is one that does not say.
  Future<T?> ask<T>(
    Future<T?> Function() request, {
    bool wasRead = false,
  }) async {
    requireOwner();
    T? answer;
    try {
      answer = await request();
    } catch (error) {
      if (tailscaleRefusalIn(error) != null) {
        waits.forget(owner);
        rethrow;
      }
      final status = error is DioException ? error.response?.statusCode : null;
      final refused =
          status != null && status >= 400 && (wasRead || status < 500);
      if (!refused &&
          error is! SyncTerminalException &&
          error is! FormatException &&
          error is! TypeError) {
        // Out of reach: the limit is for a server that answers.
        waits.forget(owner);
        throw later;
      }
    }
    requireOwner();
    return answer;
  }

  SentTurn untold({required bool readable}) => tried.retried
      ? SentTurn.untold
      : waits.deferUntold(owner, answerIds, readable: readable);

  final landed = <String>{};
  // What a read says, or the answers it shows begun and no more.
  Future<({SentTurn? turn, List<Map> begun})> read() async {
    Map<Object?, Object?>? messages;
    final engine = ref.read(syncEngineProvider.notifier) as SyncEngine;
    final stored = await ask(
      () => engine.fetchChatNow(
        owner.chatId,
        // A copy with no messages to read would replace the ones here.
        storeIf: (copy) => (messages = savedMessages(copy)) != null,
      ),
    );
    final given = stored == null || !tookCopy(stored) ? null : messages;
    if (given == null) return (turn: untold(readable: false), begun: <Map>[]);
    if (waits.last(owner, answerIds)?.given.isEmpty ?? false) {
      waits.forget(owner);
    }
    final answers = [
      for (final id in answerIds)
        if (given[id] case final Map answer) answer,
    ];
    for (final id in answerIds) {
      if (given[id] case final Map answer when _savedAnswerLanded(answer)) {
        landed.add(id);
      }
    }
    final question = given[questionId];
    final held = question is Map
        ? switch (question['meta']) {
            {'status': 'pending', 'internal': true} => false,
            {'status': 'pending'} => true,
            _ => false,
          }
        : tried.queued;
    return (
      turn: landed.isNotEmpty
          ? SentTurn.taken
          : held
          ? SentTurn.held
          : null,
      begun: [
        for (final answer in answers)
          if (answer['done'] == false) answer,
      ],
    );
  }

  Future<SentTurn> look() async {
    final first = await read();
    if (first.turn case final turn?) return turn;
    final begun = first.begun.isNotEmpty;
    if (!begun && await api.marksAnswersTaken()) return SentTurn.notTaken;
    final ours = _runsOf(first.begun);
    for (var look = 0; look < (begun ? 2 : 1); look++) {
      if (look > 0) await Future<void>.delayed(delay);
      final tasks = await ask(() => _serverTasks(owner, api), wasRead: true);
      if (tasks == null) return untold(readable: true);
      if (tasks.any(ours.contains)) return SentTurn.taken;
      // Another reply's, or this one's on a server that does not say.
      if (tasks.isNotEmpty && (!begun || ours.length < first.begun.length)) {
        return untold(readable: true);
      }
    }
    final last = await read();
    if (last.turn case final turn?) return turn;
    // A run the looks came too early for, whether or not its answer names it.
    if (last.begun.length > first.begun.length ||
        !ours.containsAll(_runsOf(last.begun))) {
      return SentTurn.taken;
    }
    return tried.listed ? SentTurn.notTaken : untold(readable: true);
  }

  final turn = await look();
  waits.forget(owner);
  // What it saw stands, though the reads that follow may fail.
  if (landed.isNotEmpty) {
    waits.note(owner, answerIds, running: null, given: landed);
  }
  return turn;
}

/// The runs the answers [begun], as the server gave them, say write them.
Set<String> _runsOf(Iterable<Map> begun) => {
  for (final answer in begun)
    if (answer['meta']
        case {'run_id': final String id} || {'task_id': final String id})
      id,
};

/// Stops what the server still runs for the answers [answerIds], whose request
/// was cancelled here though the server may have it: one look, in the
/// background. Open WebUI lets only an administrator stop a run by its id, so
/// the chat's are stopped, and only when no other reply is among them.
Future<void> stopCancelledTurn(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required Set<String> answerIds,
}) async {
  final api = owner.api;
  if (api is! ApiService) return;
  try {
    final copy = await api.getChatRaw(
      owner.chatId,
      authSnapshot: owner.authSnapshot,
    );
    final messages = savedMessages(copy) ?? const {};
    final ours = _runsOf([
      for (final id in answerIds)
        if (messages[id] case final Map answer when answer['done'] == false)
          answer,
    ]);
    if (ours.isEmpty) return;
    final running = await _serverTasks(owner, api);
    if (running.isEmpty || !ours.containsAll(running)) return;
    await api.stopChatTasksRaw(owner.chatId, authSnapshot: owner.authSnapshot);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'cancelled-turn-stop-failed',
      scope: 'chat/completion',
      error: error,
      stackTrace: stackTrace,
      data: {'chatId': owner.chatId},
    );
  }
}

/// Whether [message], an answer as the server gave it, has ended or holds what
/// makes an answer ([_headlessAssistantLanded]).
bool _savedAnswerLanded(Map message) {
  if (message['done'] == true) return true;
  final id = '${message['id']}';
  final alone = <String, dynamic>{...message, 'id': id, 'parentId': null};
  final read = parseFullConversationModel({
    'chat': <String, dynamic>{
      'history': <String, dynamic>{
        'currentId': id,
        'messages': <String, dynamic>{id: alone},
      },
    },
  });
  return read.messages.any(_headlessAssistantLanded);
}

/// Defers the outbox operation of [owner]'s chat when a look left its answers
/// unsettled, by throwing; returns once they have been come back to for
/// [kLandingLimit].
void _deferUnsettled(
  dynamic ref,
  OpenWebUiCompletionOwner owner,
  _LandingEnd end,
) {
  if (end != _LandingEnd.unsettled) return;
  (ref.read(_landingWaitsProvider) as _LandingWaits).defer(owner);
}

final _landingWaitsProvider = Provider<_LandingWaits>(_LandingWaits.new);

/// What the last look at accepted answers left to know: which they were, since
/// when they are looked for, what the server last said of its tasks, and which
/// of them a copy of the chat had.
typedef _LandingWait = ({
  Set<String> ids,
  int since,
  bool? running,
  Set<String> given,
});

/// The accepted answers the outbox comes back to, one operation at a time in
/// each account's chat. Kept in memory: after a restart the wait starts over.
final class _LandingWaits {
  _LandingWaits(this._ref);

  final Ref _ref;
  final _waits = <(AppDatabase?, String), _LandingWait>{};

  int get _now => _ref.read(syncClockProvider).nowEpochSeconds();

  /// The wait for [answerIds]: those of a comparison that have landed since
  /// are no longer asked for.
  _LandingWait? last(
    OpenWebUiCompletionOwner owner,
    Iterable<String> answerIds,
  ) {
    final wait = _waits[(owner.database, owner.chatId)];
    return wait != null && wait.ids.containsAll(answerIds) ? wait : null;
  }

  void note(
    OpenWebUiCompletionOwner owner,
    Iterable<String> answerIds, {
    required bool? running,
    required Set<String> given,
  }) => _waits[(owner.database, owner.chatId)] = (
    ids: answerIds.toSet(),
    since: last(owner, answerIds)?.since ?? _now,
    running: running,
    given: given,
  );

  /// Defers a request the server may have ([lookForSentTurn]), as [defer]
  /// does, and fails the operation past the limit. [readable]: the chat could
  /// be read, and does not say; a wait for that is another than for a chat that
  /// cannot be.
  Never deferUntold(
    OpenWebUiCompletionOwner owner,
    Set<String> answerIds, {
    required bool readable,
  }) {
    if (last(owner, answerIds)?.given.isNotEmpty != readable) forget(owner);
    note(
      owner,
      answerIds,
      running: null,
      given: readable ? answerIds : const {},
    );
    defer(owner);
    // No words: the failed answer says all there is to say.
    throw const SyncTerminalException(message: '');
  }

  void forget(OpenWebUiCompletionOwner owner) =>
      _waits.remove((owner.database, owner.chatId));

  /// Throws the deferral of the operation [owner]'s chat waits for. Past
  /// [kLandingLimit] it returns: the chat's later changes wait behind the
  /// operation, and a task the server never ends would hold them for good.
  void defer(OpenWebUiCompletionOwner owner) {
    final since = _waits[(owner.database, owner.chatId)]?.since ?? _now;
    final waited = _now - since;
    if (waited >= kLandingLimit.inSeconds) return forget(owner);
    // Each look downloads the chat: often at first, then four a minute.
    throw _AnswerStillWritten(Duration(seconds: waited < 15 ? 3 : 15));
  }
}

class _AnswerStillWritten implements TimedOutboxDeferral {
  const _AnswerStillWritten(this.retryAfter);

  @override
  final Duration retryAfter;

  @override
  String toString() => 'The server may be writing this answer.';
}

/// Whether [message] holds an answer, or the reason it has none. An answer
/// still being written does too: see [_awaitLanding].
bool _headlessAssistantLanded(ChatMessage message) {
  if (message.content.trim().isNotEmpty) return true;
  if (message.output?.isNotEmpty == true) return true;
  if (message.files?.isNotEmpty == true) return true;
  if (message.embeds?.isNotEmpty == true) return true;
  if (message.sources.isNotEmpty) return true;
  if (message.codeExecutions.isNotEmpty) return true;
  if (message.followUps.isNotEmpty) return true;
  if (message.error != null) return true;

  return false;
}

@visibleForTesting
bool headlessAssistantLandedForTest(ChatMessage message) =>
    _headlessAssistantLanded(message);

/// Whether the stored alternative holds an answer, or the reason it has none.
bool _comparisonVersionLanded(ChatMessageVersion version) =>
    version.content.trim().isNotEmpty ||
    version.output?.isNotEmpty == true ||
    version.error != null ||
    version.files?.isNotEmpty == true;
