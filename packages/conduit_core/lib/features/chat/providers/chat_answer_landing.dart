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
/// Words are not completion. Open WebUI writes `done: false` on an answer as
/// it starts (0.9.0 on), its copy of the chat holds the words so far, and
/// `done: true` comes at the end. An answer a server restart cut off never
/// gets it, and an older server writes neither. So an answer marked unfinished
/// lands only in a copy read after the server said it runs no task for the
/// chat; without such a copy it is neither landed nor missing. What the server
/// last said of its tasks stands until it says otherwise.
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
  ({_LandingEnd end, Set<String> missing}) ended(_LandingEnd end) =>
      (end: end, missing: missing);
  final waits = ref.read(_landingWaitsProvider) as _LandingWaits;
  var running = outbox && answerIds.any(waits.contains) ? true : null;
  var readSinceStopped = false;
  for (var left = attempts; ; left--) {
    final read = await _pullOwnedChat(ref, owner);
    if (!current()) return ended(_LandingEnd.ownerChanged);
    readSinceStopped = running == false && (readSinceStopped || read);
    final stored = <String, ChatMessage?>{};
    for (final id in missing.toList()) {
      final answer = stored[id] = await _storedAnswer(ref, owner, id);
      if (_answerLanded(answer, stopped: readSinceStopped)) missing.remove(id);
    }
    if (missing.isEmpty) return ended(_LandingEnd.landed);

    running = await _serverRunsTasks(owner) ?? running;
    if (!current()) return ended(_LandingEnd.ownerChanged);
    if (running == true && (outbox || left <= 1)) {
      return ended(_LandingEnd.unsettled);
    }
    if (left <= 1) {
      final marked = missing.any((id) => _serverUnfinished(stored[id]));
      return ended(
        marked && !readSinceStopped
            ? _LandingEnd.unsettled
            : _LandingEnd.missing,
      );
    }
    await Future<void>.delayed(delay);
  }
}

/// Pulls the owner's chat into its stored rows, and says whether it did.
Future<bool> _pullOwnedChat(dynamic ref, OpenWebUiCompletionOwner owner) async {
  if (!openWebUiCompletionContextIsCurrent(ref, owner)) return false;
  try {
    final engine = ref.read(syncEngineProvider.notifier);
    return await engine.pullChatNow(owner.chatId) != null;
  } catch (error, stackTrace) {
    DebugLogger.error(
      'completion-pull-failed',
      scope: 'chat/completion',
      error: error,
      stackTrace: stackTrace,
      data: {'chatId': owner.chatId},
    );
    return false;
  }
}

/// The stored answer [answerId], by its own id: it may be a comparison's
/// other answer, or on a branch the chat no longer shows.
Future<ChatMessage?> _storedAnswer(
  dynamic ref,
  OpenWebUiCompletionOwner owner,
  String answerId,
) async {
  final db = owner.database;
  final chat = await db?.chatsDao.getChat(owner.chatId);
  final row = await db?.messagesDao.getMessage(owner.chatId, answerId);
  if (chat == null || row == null) return null;
  final read = await assembleConversationGuarded(
    chat.copyWith(currentMessageId: Value(answerId)),
    [row],
    offload: (envelope) => ref
        .read(workerManagerProvider)
        .schedule(
          parseFullConversationModelWorker,
          envelope,
          debugLabel: 'landing.storedAnswer',
        ),
  );
  return read.messages.where((m) => m.id == answerId).firstOrNull;
}

/// Whether [answer] is as finished as it will be, the server known to have
/// [stopped] writing or not. Words this device streamed itself before it was
/// cut off (`isStreaming`, which no server copy has) are not the server's.
bool _answerLanded(ChatMessage? answer, {required bool stopped}) =>
    answer != null &&
    !answer.isStreaming &&
    _headlessAssistantLanded(answer) &&
    (stopped || !_serverUnfinished(answer));

bool _serverUnfinished(ChatMessage? answer) =>
    answer?.metadata?[kMessageServerUnfinishedMetadataKey] == true;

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
    final answer = await _storedAnswer(ref, owner, assistantMessageId);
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
  if (outbox) _landingLooked(ref, assistantMessageId, end);
  return end;
}

/// Defers the outbox operation of [answerId] while its answer is unsettled,
/// by throwing; returns once there is nothing more to come back for.
void _landingLooked(dynamic ref, String answerId, _LandingEnd end) {
  final waits = ref.read(_landingWaitsProvider) as _LandingWaits;
  if (end == _LandingEnd.unsettled) {
    waits.defer(answerId);
  } else {
    waits.forget(answerId);
  }
}

final _landingWaitsProvider = Provider<_LandingWaits>((ref) {
  final waits = _LandingWaits(ref);
  ref.onDispose(waits.close);
  return waits;
});

/// The accepted answers the outbox comes back to, each since when. Kept in
/// memory: after a restart the wait starts over.
final class _LandingWaits {
  _LandingWaits(this._ref);

  final Ref _ref;
  final Map<String, int> _since = <String, int>{};
  final Set<Timer> _wakes = <Timer>{};

  /// Throws the deferral of [answerId]'s operation, and drains the outbox
  /// again as it comes due, which nothing else does. Past [kLandingLimit] it
  /// returns: the chat's later changes wait behind the operation, and a task
  /// the server never ends would hold them for good.
  void defer(String answerId) {
    final now = _ref.read(syncClockProvider).nowEpochSeconds();
    final waited = now - _since.putIfAbsent(answerId, () => now);
    if (waited >= kLandingLimit.inSeconds) return forget(answerId);
    // Each look downloads the chat: often at first, then four a minute.
    final pause = Duration(seconds: waited < 15 ? 3 : 15);
    late final Timer wake;
    wake = Timer(pause, () {
      _wakes.remove(wake);
      unawaited(
        _ref.read(syncEngineProvider.notifier).drainOutbox().catchError((
          Object error,
          StackTrace stackTrace,
        ) {
          DebugLogger.error(
            'landing-drain-failed',
            scope: 'chat/completion',
            error: error,
            stackTrace: stackTrace,
          );
        }),
      );
    });
    _wakes.add(wake);
    throw _AnswerStillWritten(pause);
  }

  bool contains(String answerId) => _since.containsKey(answerId);

  void forget(String answerId) => _since.remove(answerId);

  void close() {
    for (final wake in _wakes) {
      wake.cancel();
    }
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
