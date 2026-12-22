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
    final copy = await _pullOwnedChat(ref, owner);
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
Future<Conversation?> _pullOwnedChat(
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
    return (await api.getTaskIdsByChat(owner.chatId)).isNotEmpty;
  } catch (_) {
    return null;
  }
}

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
  String toString() => 'The server is still writing this answer.';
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
