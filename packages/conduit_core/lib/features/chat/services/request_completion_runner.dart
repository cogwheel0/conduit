import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/sync/sync_api_client.dart'
    show SyncTerminalException;

import 'package:conduit_core/providers/app_providers.dart';

import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/conversation_parsing.dart';

import 'package:conduit_core/services/worker_manager.dart';

import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../providers/chat_providers.dart';

part 'request_completion_runner.g.dart';

/// Transient error thrown when a queued completion cannot run RIGHT NOW because
/// a live interactive stream already owns the chat (R5). The drainer's default
/// terminal classifier treats it as transient, so the op stays pending and is
/// re-attempted on a later drain (after the live stream finishes) instead of
/// burning toward the N=5 park budget unfairly.
class CompletionBusyException implements OutboxDeferralException {
  const CompletionBusyException(this.chatId);

  final String chatId;

  @override
  String toString() => 'CompletionBusyException(chat: $chatId)';
}

/// Transient session-switch race: the selected server/database is briefly
/// absent, so the outbox op should retry without burning parking budget.
class CompletionDatabaseUnavailableException
    implements OutboxDeferralException {
  const CompletionDatabaseUnavailableException();

  @override
  String toString() => 'CompletionDatabaseUnavailableException()';
}

/// Concrete [RequestCompletionRunner] (Wiring D). Re-enters the EXISTING
/// streaming pipeline ([runQueuedCompletion]) for a drained `requestCompletion`
/// op — it never forks a second streaming implementation, and it is no-op-safe
/// on re-entry (idempotent if the turn already completed).
///
/// The runner drives the LIVE streaming pipeline only when the target chat is
/// already the user's active conversation (and its placeholder is loaded);
/// otherwise it runs HEADLESS without switching the active conversation. Either
/// way the D-07 echo (`upsertLocalEcho` keyed on the PK
/// `{chatId, assistantMessageId}`) updates the SAME placeholder row the
/// `*WithOutbox` DAO wrote at enqueue, guaranteeing one row per turn (R8).
class ChatRequestCompletionRunner implements RequestCompletionRunner {
  ChatRequestCompletionRunner(
    this._ref, {
    int recoveryAttempts = 6,
    Duration recoveryDelay = const Duration(seconds: 2),
  }) : _recoveryAttempts = recoveryAttempts,
       _recoveryDelay = recoveryDelay;

  final Ref _ref;
  final int _recoveryAttempts;
  final Duration _recoveryDelay;

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) {
    final releaseGeneration = holdLocalChatGeneration(_ref);
    return _run(
      chatId: chatId,
      payload: payload,
    ).whenComplete(releaseGeneration);
  }

  Future<void> _run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    final decoded = RequestCompletionPayload.fromJson(payload);
    final assistantMessageId = decoded.assistantMessageId;

    // Capture database, API, auth epoch, and database certification as one
    // synchronous ownership tuple. Reading only the database first leaves an
    // ABA window where the same object can be reused by a different account
    // before the completion owner is captured.
    final conversationOwnership = captureOpenWebUiConversationRead(_ref);
    final db = conversationOwnership?.database;
    if (db == null) {
      DebugLogger.log(
        'completion-deferred-no-db',
        scope: 'chat/completion',
        data: {'chatId': chatId, 'assistantMessageId': assistantMessageId},
      );
      throw const CompletionDatabaseUnavailableException();
    }
    final ownedConversationSession = conversationOwnership!;

    final owner = OpenWebUiCompletionOwner(
      chatId: chatId,
      database: db,
      api: ownedConversationSession.api,
      authSessionEpoch: ownedConversationSession.authSessionEpoch,
      contextWasCoherent: true,
      authSnapshot: ownedConversationSession.api?.captureAuthSnapshot(),
    );

    void requireCurrentConversationOwner() {
      if (!openWebUiConversationReadIsCurrent(_ref, ownedConversationSession) ||
          !openWebUiCompletionContextIsCurrent(_ref, owner)) {
        throw const CompletionDatabaseUnavailableException();
      }
    }

    requireCurrentConversationOwner();

    if (decoded.held) {
      // The request went out and the server held its question; settling it
      // did not finish. A Stop since reaches nothing on the server.
      await settleHeldOpenWebUiCompletion(
        _liveOwnerOf(owner) ?? _ref,
        api: owner.api,
        owner: owner,
        questionId: decoded.heldQuestionId,
        assistantMessageIds: <String>{
          assistantMessageId,
          ...?decoded.comparison?.slots.map((slot) => slot.assistantMessageId),
        },
        earlierHoldIds: decoded.heldEarlierIds,
      );
      return;
    }

    if (decoded.stopped) {
      await settleStoppedOpenWebUiCompletion(
        _ref,
        api: owner.api,
        owner: owner,
        assistantMessageIds: <String>{
          assistantMessageId,
          ...?decoded.comparison?.slots.map((slot) => slot.assistantMessageId),
        },
      );
      return;
    }

    // Whether a Stop reached this op since it was claimed, settling its
    // [answers] as stopped if so. Called right before the request goes. A run
    // resumed after a restart has no send registered in memory, so a Stop
    // before this is only on the op. The answers' send is registered, then
    // the op is read under the chat lock, behind any Stop's write already
    // asked for. A Stop while it is read is only in memory, its write queued
    // behind the read: both are asked. A delete may have taken the op back.
    Future<bool> settledIfStopped(Iterable<String> answers) async {
      final api = owner.api;
      if (api is ApiService) {
        for (final id in answers) {
          api.beginSend(id, adopt: true);
        }
      }
      final (marked, takenBack) = await _ref
          .read(chatLocksProvider)
          .runExclusive(
            chatId,
            () async => (
              await db.outboxDao.completionStopped(chatId, assistantMessageId),
              await db.outboxDao.completionTakenBack(chatId, answers),
            ),
          );
      requireCurrentConversationOwner();
      if (!marked && !(api is ApiService && answers.any(api.sendStopped))) {
        if (takenBack) throw CompletionBusyException(chatId);
        return false;
      }
      await settleStoppedOpenWebUiCompletion(
        _ref,
        api: api,
        owner: owner,
        assistantMessageIds: answers,
      );
      return true;
    }

    // Streaming-conflict guard (R5): if a LIVE interactive stream owns this
    // exact chat, unsent work defers so it can never clobber that stream. The
    // answers of one comparison own their turn together, so a stream that is
    // any of them is not a conflict. Nor is one that only waits its turn behind
    // this work in the outbox: returns whether the page shows such an answer,
    // which the work then leaves alone by running headless.
    Future<bool> deferIfTargetIsBusy({Set<String>? ownedAssistantIds}) async {
      final waiting = await _answersWaiting(db, chatId);
      requireCurrentConversationOwner();
      // The chat's live owner: the root's own open chat, or a chat session
      // scope that has it open. Neither streaming is no conflict.
      final live = _liveOwnerOf(owner);
      if (live == null || !live.read(isChatStreamingProvider)) {
        return false;
      }
      final activeMessages = live.read(chatMessagesProvider);
      final ownIds = ownedAssistantIds ?? <String>{assistantMessageId};
      final activeStreamingAssistantIds = <String>{};
      var othersWait = false;
      for (var i = activeMessages.length - 1; i >= 0; i -= 1) {
        final candidate = activeMessages[i];
        if (candidate.role != 'assistant') break;
        if (!candidate.isStreaming) continue;
        if (!ownIds.contains(candidate.id) && waiting.contains(candidate.id)) {
          othersWait = true;
          continue;
        }
        activeStreamingAssistantIds.add(candidate.id);
      }
      final activeStreamingAssistantId =
          activeStreamingAssistantIds.isNotEmpty &&
              ownIds.containsAll(activeStreamingAssistantIds)
          ? assistantMessageId
          : activeStreamingAssistantIds.firstOrNull;
      if (activeStreamingAssistantId != assistantMessageId &&
          !(othersWait && activeStreamingAssistantIds.isEmpty)) {
        DebugLogger.log(
          'completion-deferred-busy',
          scope: 'chat/completion',
          data: {
            'chatId': chatId,
            'assistantMessageId': assistantMessageId,
            'activeStreamingAssistantId': activeStreamingAssistantId,
          },
        );
        throw CompletionBusyException(chatId);
      }
      return othersWait;
    }

    final comparison = decoded.comparison;
    if (comparison != null) {
      await _runComparison(
        decoded,
        comparison,
        chatId: chatId,
        db: db,
        owner: owner,
        requireCurrentConversationOwner: requireCurrentConversationOwner,
        deferIfTargetIsBusy: deferIfTargetIsBusy,
        settledIfStopped: settledIfStopped,
      );
      return;
    }

    // 2. Idempotency / already-completed guard (R3): a completed turn leaves a
    //    durable marker on the placeholder row. Non-empty content alone is not
    //    enough: pause checkpoints also persist partial assistant text while
    //    the requestCompletion op is still pending/inFlight.
    final placeholder = await db.messagesDao.getMessage(
      chatId,
      assistantMessageId,
    );
    requireCurrentConversationOwner();
    if (placeholder == null) {
      // An admitted turn dropped unsent: its answer would show as running
      // with nothing behind it. Kept in a warning, which the logs keep.
      DebugLogger.warning(
        'completion-placeholder-absent',
        scope: 'chat/completion',
        data: {'chatId': chatId, 'assistantMessageId': assistantMessageId},
      );
      return;
    }
    if (_placeholderMarkedComplete(placeholder)) {
      DebugLogger.log(
        'completion-already-done',
        scope: 'chat/completion',
        data: {'chatId': chatId, 'assistantMessageId': assistantMessageId},
      );
      return;
    }
    var completionWasSubmitted =
        decoded.submitted || _placeholderMarkedSubmitted(placeholder);
    // Once the POST crossed the server boundary this op is pull-only recovery;
    // another live stream must not prevent collecting the accepted response.
    if (!completionWasSubmitted) {
      await deferIfTargetIsBusy();
      switch (await _sentBefore(decoded, owner, [assistantMessageId])) {
        case SentTurn.held:
          return;
        case SentTurn.taken:
          completionWasSubmitted = true;
          if ((await _unfinished(db, chatId, [assistantMessageId])).isEmpty) {
            return;
          }
        case SentTurn.notTaken || SentTurn.untold:
      }
      requireCurrentConversationOwner();
    }

    // 3. Path choice (Option B):
    //    - The target chat IS the one the user is viewing → drive the LIVE
    //      streaming pipeline so they watch their reply stream in (Option A).
    //    - Otherwise (a different chat is foregrounded, or none is) → run
    //      HEADLESS: fire the completion, let the server persist it, pull it
    //      into the local DB — WITHOUT switching the user's active conversation.
    final chatRow = await db.chatsDao.getChat(chatId);
    requireCurrentConversationOwner();
    if (chatRow == null) {
      // Chat row vanished (e.g. a delete won the race): nothing to complete.
      DebugLogger.log(
        'completion-chat-absent',
        scope: 'chat/completion',
        data: {'chatId': chatId},
      );
      return;
    }

    if (completionWasSubmitted) {
      // The POST already crossed the server boundary before a prior run lost
      // foreground ownership or its byte stream failed. Recover by pull only;
      // replaying the request here would duplicate the assistant generation.
      owner.chatId = await resolveOpenWebUiCompletionChatId(
        _ref,
        owner: owner,
        assistantMessageId: assistantMessageId,
      );
      requireCurrentConversationOwner();
      await recoverSubmittedOpenWebUiCompletion(
        _ref,
        owner: owner,
        assistantMessageId: assistantMessageId,
        recoveryAttempts: _recoveryAttempts,
        recoveryDelay: _recoveryDelay,
      );
      requireCurrentConversationOwner();
      return;
    }

    // Both database reads above are async. Re-read the global owner and stream
    // state now; the user may have navigated while either query was queued.
    final othersWait = await deferIfTargetIsBusy();
    final live = _liveOwnerOf(owner);

    if (live != null &&
        !othersWait &&
        live
            .read(chatMessagesProvider)
            .any((message) => message.id == assistantMessageId)) {
      // Live drive — the placeholder is loaded + marked streaming inside
      // runQueuedCompletion; the stream final + D-07 echo land on the SAME
      // assistantMessageId row (R8 one-row-per-turn). [live] is the root, or
      // the chat session scope that has this chat open.
      if (await settledIfStopped([assistantMessageId])) return;
      await runQueuedCompletion(
        live,
        chatId: chatId,
        assistantMessageId: assistantMessageId,
        model: decoded.model,
        toolIds: decoded.toolIds,
        filterIds: decoded.filterIds,
        terminalId: decoded.terminalId,
        enableWebSearch: decoded.enableWebSearch,
        enableImageGeneration: decoded.enableImageGeneration,
        enableCodeInterpreter: decoded.enableCodeInterpreter,
        isVoiceMode: decoded.isVoiceMode,
        sessionIdOverride: decoded.sessionIdOverride,
        completionOwner: owner,
        chatSettings: decoded.chatSettings,
        askToQueue: decoded.queue,
      );
      return;
    }

    // Headless drive — no active-conversation switch, no chatMessagesProvider
    // mutation. Builds the request from this chat's DB rows.
    final rows = await db.messagesDao.getForChat(chatId);
    requireCurrentConversationOwner();
    // The turn's own branch, whatever the chat shows: its answer is its leaf.
    final conversation = await assembleConversationGuarded(
      chatRow.copyWith(currentMessageId: Value(assistantMessageId)),
      rows,
      offload: (envelope) => _ref
          .read(workerManagerProvider)
          .schedule(
            parseFullConversationModelWorker,
            envelope,
            debugLabel: 'headless.assembleConversation',
          ),
    );
    requireCurrentConversationOwner();
    if (await settledIfStopped([assistantMessageId])) return;
    await runHeadlessCompletion(
      _ref,
      chatId: chatId,
      assistantMessageId: assistantMessageId,
      messages: conversation.messages,
      conversation: conversation,
      model: decoded.model,
      toolIds: decoded.toolIds,
      filterIds: decoded.filterIds,
      terminalId: decoded.terminalId,
      enableWebSearch: decoded.enableWebSearch,
      enableImageGeneration: decoded.enableImageGeneration,
      enableCodeInterpreter: decoded.enableCodeInterpreter,
      isVoiceMode: decoded.isVoiceMode,
      sessionIdOverride: decoded.sessionIdOverride,
      completionOwner: owner,
      chatSettings: decoded.chatSettings,
      askToQueue: decoded.queue,
    );
  }

  /// Where this chat is open, to stream into: the root's own open chat, else
  /// the chat session scope that has it open, else nowhere, which
  /// leaves the completion to run headless.
  dynamic _liveOwnerOf(OpenWebUiCompletionOwner owner) {
    if (activeOpenWebUiChatIdForMutation(_ref, owner) != null) return _ref;
    for (final scope in _ref.read(chatSessionRegistryProvider).scopes) {
      if (scope.isDisposed) continue;
      if (activeOpenWebUiChatIdForMutation(scope.container, owner) != null) {
        return scope.container;
      }
    }
    return null;
  }
}

extension on ChatRequestCompletionRunner {
  /// What the server made of the request for [answerIds] when it was made
  /// before and its reply never came ([lookForSentTurn]): recorded as taken,
  /// or settled as held, so that it is not made again.
  Future<SentTurn> _sentBefore(
    RequestCompletionPayload decoded,
    OpenWebUiCompletionOwner owner,
    List<String> answerIds,
  ) async {
    final db = owner.database!;
    final tried = await db.outboxDao.completionTried(
      owner.chatId,
      decoded.assistantMessageId,
    );
    if (tried == null) return SentTurn.notTaken;
    final questionId = (await db.messagesDao.getMessage(
      owner.chatId,
      answerIds.first,
    ))?.parentId;
    final sent = await lookForSentTurn(
      _ref,
      owner: owner,
      tried: tried,
      questionId: questionId,
      answerIds: answerIds.toSet(),
      delay: _recoveryDelay,
    );
    DebugLogger.log(
      'completion-sent-before',
      scope: 'chat/completion',
      data: {'chatId': owner.chatId, 'turn': sent.name},
    );
    switch (sent) {
      case SentTurn.untold:
        break;
      case SentTurn.notTaken || SentTurn.taken:
        await db.outboxDao.noteTryFound(
          owner.chatId,
          decoded.assistantMessageId,
          taken: sent == SentTurn.taken,
        );
      case SentTurn.held:
        await settleHeldOpenWebUiCompletion(
          _liveOwnerOf(owner) ?? _ref,
          api: owner.api,
          owner: owner,
          questionId: questionId,
          assistantMessageIds: answerIds,
          earlierHoldIds: decoded.heldEarlierIds,
        );
        // Answered since, the question goes for the server's copy of it.
        await pullOwnedChat(_ref, owner);
    }
    return sent;
  }

  /// Replays a comparison turn: ONE request for the whole group, or pull-only
  /// recovery once any answer shows the request was accepted.
  ///
  /// The decision is made for the group, never for the first answer alone: an
  /// answer that landed first must not mark its siblings complete, and an op
  /// that finds any sign of acceptance (a submitted marker, or a finished
  /// answer) must not send again.
  Future<void> _runComparison(
    RequestCompletionPayload decoded,
    ComparisonGroupSnapshot group, {
    required String chatId,
    required AppDatabase db,
    required OpenWebUiCompletionOwner owner,
    required void Function() requireCurrentConversationOwner,
    required Future<bool> Function({Set<String>? ownedAssistantIds})
    deferIfTargetIsBusy,
    required Future<bool> Function(Iterable<String> answers) settledIfStopped,
  }) async {
    final slotIds = [for (final slot in group.slots) slot.assistantMessageId];
    final ownIds = slotIds.toSet();

    if (!group.isUsable) {
      // A damaged snapshot is never sent as a lone answer: that would quietly
      // turn a comparison into a different request.
      DebugLogger.log(
        'completion-comparison-snapshot-unusable',
        scope: 'chat/completion',
        data: {'chatId': chatId, 'slots': slotIds.length},
      );
      throw const SyncTerminalException(
        message:
            'This comparison could not be sent because its saved details are '
            'incomplete.',
      );
    }

    final rows = <String, MessageRow>{};
    for (final id in slotIds) {
      final row = await db.messagesDao.getMessage(chatId, id);
      requireCurrentConversationOwner();
      if (row != null) rows[id] = row;
    }
    if (rows.isEmpty) {
      DebugLogger.warning(
        'completion-placeholder-absent',
        scope: 'chat/completion',
        data: {'chatId': chatId, 'assistantMessageId': slotIds.first},
      );
      return;
    }
    var unfinished = [
      for (final id in slotIds)
        if (rows[id] != null && !_placeholderMarkedComplete(rows[id]!)) id,
    ];
    if (unfinished.isEmpty) {
      DebugLogger.log(
        'completion-already-done',
        scope: 'chat/completion',
        data: {'chatId': chatId, 'assistantMessageId': slotIds.first},
      );
      return;
    }
    var accepted =
        decoded.submitted ||
        rows.values.any(
          (row) =>
              _placeholderMarkedSubmitted(row) ||
              _placeholderMarkedComplete(row),
        );
    // Once the POST crossed the server boundary this op is pull-only recovery;
    // another live stream must not prevent collecting the accepted answers.
    if (!accepted) {
      await deferIfTargetIsBusy(ownedAssistantIds: ownIds);
      switch (await _sentBefore(decoded, owner, slotIds)) {
        case SentTurn.held:
          return;
        case SentTurn.taken:
          accepted = true;
          unfinished = await _unfinished(db, chatId, slotIds);
          if (unfinished.isEmpty) return;
        case SentTurn.notTaken || SentTurn.untold:
      }
      requireCurrentConversationOwner();
    }

    // A comparison is sent with a socket session or not at all.
    Future<bool> settledOrNoted() async {
      if (await settledIfStopped(slotIds)) return true;
      await db.outboxDao.noteCompletionTry(
        owner.chatId,
        decoded.assistantMessageId,
        listed: true,
      );
      return false;
    }

    final chatRow = await db.chatsDao.getChat(chatId);
    requireCurrentConversationOwner();
    if (chatRow == null) {
      DebugLogger.log(
        'completion-chat-absent',
        scope: 'chat/completion',
        data: {'chatId': chatId},
      );
      return;
    }

    if (accepted) {
      owner.chatId = await resolveOpenWebUiCompletionChatId(
        _ref,
        owner: owner,
        assistantMessageId: slotIds.first,
      );
      requireCurrentConversationOwner();
      await recoverSubmittedOpenWebUiComparison(
        _ref,
        owner: owner,
        assistantMessageIds: unfinished,
        recoveryAttempts: _recoveryAttempts,
        recoveryDelay: _recoveryDelay,
      );
      requireCurrentConversationOwner();
      return;
    }

    final othersWait = await deferIfTargetIsBusy(ownedAssistantIds: ownIds);
    final liveOwner = _liveOwnerOf(owner);
    final List<ChatMessage> activeMessages = liveOwner == null
        ? const <ChatMessage>[]
        : liveOwner.read(chatMessagesProvider);
    final live =
        liveOwner != null &&
        !othersWait &&
        slotIds.every(
          (id) => activeMessages.any((message) => message.id == id),
        );
    if (live) {
      await runComparisonCompletion(
        liveOwner,
        chatId: chatId,
        group: group,
        messages: messagesThroughAnswers(activeMessages, slotIds.toSet()),
        conversation: liveOwner.read(activeConversationProvider),
        live: true,
        toolIds: decoded.toolIds,
        filterIds: decoded.filterIds,
        terminalId: decoded.terminalId,
        enableWebSearch: decoded.enableWebSearch,
        enableImageGeneration: decoded.enableImageGeneration,
        enableCodeInterpreter: decoded.enableCodeInterpreter,
        isVoiceMode: decoded.isVoiceMode,
        sessionIdOverride: decoded.sessionIdOverride,
        completionOwner: owner,
        chatSettings: decoded.chatSettings,
        recoveryAttempts: _recoveryAttempts,
        recoveryDelay: _recoveryDelay,
        settledIfStopped: settledOrNoted,
      );
      return;
    }

    final messageRows = await db.messagesDao.getForChat(chatId);
    requireCurrentConversationOwner();
    final conversation = await assembleConversationGuarded(
      chatRow.copyWith(currentMessageId: Value(slotIds.first)),
      messageRows,
      offload: (envelope) => _ref
          .read(workerManagerProvider)
          .schedule(
            parseFullConversationModelWorker,
            envelope,
            debugLabel: 'headless.assembleConversation',
          ),
    );
    requireCurrentConversationOwner();
    await runComparisonCompletion(
      _ref,
      chatId: chatId,
      group: group,
      messages: conversation.messages,
      conversation: conversation,
      live: false,
      toolIds: decoded.toolIds,
      filterIds: decoded.filterIds,
      terminalId: decoded.terminalId,
      enableWebSearch: decoded.enableWebSearch,
      enableImageGeneration: decoded.enableImageGeneration,
      enableCodeInterpreter: decoded.enableCodeInterpreter,
      isVoiceMode: decoded.isVoiceMode,
      sessionIdOverride: decoded.sessionIdOverride,
      completionOwner: owner,
      chatSettings: decoded.chatSettings,
      recoveryAttempts: _recoveryAttempts,
      recoveryDelay: _recoveryDelay,
      settledIfStopped: settledOrNoted,
    );
  }
}

/// Those of [answerIds] whose rows, as a look just stored them, are not marked
/// complete.
Future<List<String>> _unfinished(
  AppDatabase db,
  String chatId,
  List<String> answerIds,
) async => [
  for (final id in answerIds)
    if (await db.messagesDao.getMessage(chatId, id) case final row?
        when !_placeholderMarkedComplete(row))
      id,
];

bool _placeholderMarkedComplete(MessageRow placeholder) {
  final payload = _decodeMessagePayload(placeholder.payload);
  final metadata = _asJsonMap(payload['metadata']);
  // A turn refused before it was sent is settled for display, not completed:
  // the retry must reach the eligibility recheck. A response, or a submission
  // (which recovers by pull, never by a second POST), fences it as before.
  if (metadata['completionRefused'] == true &&
      metadata['responseDone'] != true) {
    return false;
  }
  return metadata['responseDone'] == true ||
      payload['done'] == true ||
      payload['isStreaming'] == false;
}

bool _placeholderMarkedSubmitted(MessageRow placeholder) {
  final payload = _decodeMessagePayload(placeholder.payload);
  final metadata = _asJsonMap(payload['metadata']);
  return metadata['completionSubmitted'] == true;
}

Map<String, dynamic> _decodeMessagePayload(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) {
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    }
  } catch (_) {
    // Malformed legacy rows are treated as not-complete so the op re-runs
    // rather than being marked done against an ambiguous partial reply.
  }
  return const <String, dynamic>{};
}

Map<String, dynamic> _asJsonMap(Object? value) {
  if (value is Map<String, dynamic>) return value;
  if (value is Map) {
    return value.map((key, value) => MapEntry(key.toString(), value));
  }
  return const <String, dynamic>{};
}

/// Concrete runner provider; overrides the core/sync seam at startup.
/// `keepAlive` so its `ref` survives for the engine's lifetime.
@Riverpod(keepAlive: true)
RequestCompletionRunner chatRequestCompletionRunner(Ref ref) =>
    ChatRequestCompletionRunner(ref);

/// The answers of chat [chatId] whose requests still wait in the outbox.
Future<Set<String>> _answersWaiting(AppDatabase db, String chatId) async {
  final ops = await db.outboxDao.pendingForChat(chatId);
  final waiting = <String>{};
  for (final op in ops) {
    if (op.kind != OutboxKind.requestCompletion.name) continue;
    final turn = RequestCompletionPayload.fromJson(
      jsonDecode(op.payload) as Map<String, dynamic>,
    );
    if (turn.submitted) continue;
    waiting
      ..add(turn.assistantMessageId)
      ..addAll([
        ...?turn.comparison?.slots.map((slot) => slot.assistantMessageId),
      ]);
  }
  return waiting;
}
