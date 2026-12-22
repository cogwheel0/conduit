part of 'chat_providers.dart';

/// How many times, a recovery delay apart, the outbox asks whether the server
/// still writes an accepted answer before it leaves the answer to a later copy
/// of the chat: five minutes, as long as it reads a held-open reply
/// ([_headlessStreamDrainTimeout]).
const int kLandingRunningChecks = 150;

/// How the wait for accepted answers ended.
enum _LandingEnd {
  landed,

  /// The attempts ran out with nothing to show for it.
  missing,

  /// The server was still writing when the wait ended.
  running,

  /// Another backend or account is in charge.
  ownerChanged,
}

/// Reads copies of the owner's chat until [landed] says the accepted answers
/// are in one, for [attempts] copies [delay] apart.
///
/// Words are not completion. Open WebUI writes `done: false` on an answer as
/// it starts (0.9.0 on), its copy of the chat holds the words so far, and
/// `done: true` comes at the end. An answer a server restart cut off never
/// gets it, and an older server writes neither. So [landed] is told whether
/// the server was known to have `stopped` writing before the copy was asked
/// for: the mark says nothing then, and an answer with words is as finished
/// as it will be.
///
/// While the server lists a task for the chat, no attempt is spent: it is
/// asked again, up to [runningChecks] times, and the attempts start over once
/// the task ends. A server that cannot say spends its attempts, and its last
/// copy is taken for what it holds.
Future<_LandingEnd> _pullUntilLanded(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required int attempts,
  required Duration delay,
  required int runningChecks,
  required bool Function(Conversation copy, {required bool stopped}) landed,
}) async {
  bool current() => openWebUiCompletionContextIsCurrent(ref, owner);
  if (!current()) return _LandingEnd.ownerChanged;
  final engine = ref.read(syncEngineProvider.notifier);
  Conversation? copy;
  bool? running;
  var stopped = false;
  var pause = false;
  var checks = 0;
  for (var left = attempts; left > 0; left--) {
    if (pause) await Future<void>.delayed(delay);
    pause = true;
    if (!current()) return _LandingEnd.ownerChanged;
    try {
      copy = await engine.pullChatNow(owner.chatId);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'completion-pull-failed',
        scope: 'chat/completion',
        error: error,
        stackTrace: stackTrace,
        data: {'chatId': owner.chatId},
      );
      continue;
    }
    if (!current()) return _LandingEnd.ownerChanged;
    if (copy == null) continue;
    if (landed(copy, stopped: stopped)) return _LandingEnd.landed;
    if (stopped) continue;

    running = await _serverRunsTasks(owner);
    while (running == true && checks < runningChecks) {
      checks += 1;
      await Future<void>.delayed(delay);
      if (!current()) return _LandingEnd.ownerChanged;
      running = await _serverRunsTasks(owner);
      if (running != true) {
        left = attempts + 1;
        pause = false;
      }
    }
    if (!current()) return _LandingEnd.ownerChanged;
    if (running != false) continue;
    stopped = true;
    // Only the mark held this copy back, and the answer may have ended since
    // it was read: one more says.
    if (landed(copy, stopped: true)) {
      pause = false;
      if (left == 1) left = 2;
    }
  }
  if (running == true) return _LandingEnd.running;
  return copy != null && landed(copy, stopped: true)
      ? _LandingEnd.landed
      : _LandingEnd.missing;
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

/// Pulls the chat until the accepted answer [assistantMessageId] is in it.
/// The server saves an answer after its stream ends, so both transports wait
/// here, even once a stream has drained.
Future<_LandingEnd> _pullSubmittedOpenWebUiCompletion(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required String assistantMessageId,
  required int attempts,
  required Duration delay,
  required int runningChecks,
  bool viaTether = false,
}) async {
  ChatMessage? answer;
  final end = await _pullUntilLanded(
    ref,
    owner: owner,
    attempts: attempts,
    delay: delay,
    runningChecks: runningChecks,
    landed: (copy, {required stopped}) {
      answer = copy.messages
          .where((m) => m.id == assistantMessageId)
          .firstOrNull;
      return answer != null &&
          _headlessAssistantLanded(answer!) &&
          (stopped ||
              answer!.metadata?[kMessageServerUnfinishedMetadataKey] != true);
    },
  );
  if (end == _LandingEnd.landed && viaTether && !answerViaTether(answer!)) {
    await _recordLandedTetherAnswer(ref, owner: owner, answerId: answer!.id);
  }
  DebugLogger.log(
    switch (end) {
      _LandingEnd.landed => 'headless-completion-landed',
      _LandingEnd.missing => 'headless-completion-not-yet-landed',
      _LandingEnd.running => 'headless-completion-still-running',
      _LandingEnd.ownerChanged => 'headless-completion-pull-deferred',
    },
    scope: 'chat/completion',
    data: {'chatId': owner.chatId, 'assistantMessageId': assistantMessageId},
  );
  return end;
}

/// [_pullUntilLanded] for every answer of a comparison, with those that had
/// not landed when it ended.
Future<({_LandingEnd end, List<String> missing})>
_pullSubmittedOpenWebUiComparison(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required List<String> assistantMessageIds,
  required int attempts,
  required Duration delay,
  required int runningChecks,
}) async {
  var missing = assistantMessageIds;
  if (missing.isEmpty) return (end: _LandingEnd.landed, missing: missing);
  final end = await _pullUntilLanded(
    ref,
    owner: owner,
    attempts: attempts,
    delay: delay,
    runningChecks: runningChecks,
    landed: (copy, {required stopped}) {
      // Every answer of the turn, whichever one is the chat's current branch:
      // the copy holds the current one, its siblings sit in versions.
      final landed = <String>{};
      for (final message in copy.messages) {
        final unfinished =
            message.metadata?[kMessageUnfinishedAnswersMetadataKey];
        bool counts(String id) =>
            stopped || unfinished is! List || !unfinished.contains(id);
        if (_headlessAssistantLanded(message) && counts(message.id)) {
          landed.add(message.id);
        }
        for (final version in message.versions) {
          if (_comparisonVersionLanded(version) && counts(version.id)) {
            landed.add(version.id);
          }
        }
      }
      missing = [
        for (final id in assistantMessageIds)
          if (!landed.contains(id)) id,
      ];
      return missing.isEmpty;
    },
  );
  return (end: end, missing: missing);
}

/// Whether [message] holds an answer, or the reason it has none. An answer
/// still being written does too: see [_pullUntilLanded].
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
