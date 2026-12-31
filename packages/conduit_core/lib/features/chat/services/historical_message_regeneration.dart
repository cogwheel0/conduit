import 'package:riverpod/riverpod.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show isNativeHermesConversation;
import 'package:conduit_core/features/librechat/models/librechat_transport.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../providers/chat_providers.dart';

import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_transport_dispatch.dart';

import '../utils/message_targeting.dart';

final _historicalRegenerationRegistryProvider =
    Provider<_HistoricalRegenerationRegistry>(
      (_) => _HistoricalRegenerationRegistry(),
    );

final class _HistoricalRegenerationRegistry {
  final Map<_HistoricalRegenerationOwnerKey, _HistoricalRegenerationMutation>
  _activeByConversation =
      <_HistoricalRegenerationOwnerKey, _HistoricalRegenerationMutation>{};

  _HistoricalRegenerationMutation? tryBegin({
    required dynamic ref,
    required ChatMutationOwnerToken mutationOwner,
    required String assistantMessageId,
  }) {
    // The archived target is deliberately left non-streaming while provider
    // preflight runs, so the ordinary isChatStreaming guard cannot prevent a
    // rapid second tap. Block only an operation that still owns its exact
    // preparation state. A navigation-away/back reload can reuse the same chat
    // id while replacing that state; the new replay must displace the stale
    // operation so the latter cannot reacquire ownership later.
    for (final active in _activeByConversation.values) {
      if (active.ownsAdmission(ref, this)) {
        return null;
      }
    }

    final ownerKey = _HistoricalRegenerationOwnerKey.from(mutationOwner);
    final mutation = _HistoricalRegenerationMutation(
      mutationOwner: mutationOwner,
      ownerKey: ownerKey,
      assistantMessageId: assistantMessageId,
    );
    _activeByConversation[ownerKey] = mutation;
    return mutation;
  }

  bool isCurrent(_HistoricalRegenerationMutation mutation) =>
      identical(_activeByConversation[mutation.ownerKey], mutation);

  void release(_HistoricalRegenerationMutation mutation) {
    if (isCurrent(mutation)) {
      _activeByConversation.remove(mutation.ownerKey);
    }
  }
}

final class _HistoricalRegenerationOwnerKey {
  const _HistoricalRegenerationOwnerKey({
    required this.ownerConversationId,
    required this.usesOpenWebUiContext,
    required this.openWebUiDatabase,
    required this.openWebUiApi,
    required this.openWebUiAuthSessionEpoch,
  });

  factory _HistoricalRegenerationOwnerKey.from(ChatMutationOwnerToken token) =>
      _HistoricalRegenerationOwnerKey(
        ownerConversationId: token.ownerConversationId,
        usesOpenWebUiContext: token.usesOpenWebUiContext,
        openWebUiDatabase: token.openWebUiDatabase,
        openWebUiApi: token.openWebUiApi,
        openWebUiAuthSessionEpoch: token.openWebUiAuthSessionEpoch,
      );

  final String? ownerConversationId;
  final bool usesOpenWebUiContext;
  final Object? openWebUiDatabase;
  final Object? openWebUiApi;
  final Object? openWebUiAuthSessionEpoch;

  @override
  bool operator ==(Object other) =>
      other is _HistoricalRegenerationOwnerKey &&
      other.ownerConversationId == ownerConversationId &&
      other.usesOpenWebUiContext == usesOpenWebUiContext &&
      identical(other.openWebUiDatabase, openWebUiDatabase) &&
      identical(other.openWebUiApi, openWebUiApi) &&
      identical(other.openWebUiAuthSessionEpoch, openWebUiAuthSessionEpoch);

  @override
  int get hashCode => Object.hash(
    ownerConversationId,
    usesOpenWebUiContext,
    identityHashCode(openWebUiDatabase),
    identityHashCode(openWebUiApi),
    identityHashCode(openWebUiAuthSessionEpoch),
  );
}

final class _HistoricalRegenerationMutation {
  _HistoricalRegenerationMutation({
    required this.mutationOwner,
    required this.ownerKey,
    required this.assistantMessageId,
  });

  final ChatMutationOwnerToken mutationOwner;
  final _HistoricalRegenerationOwnerKey ownerKey;
  final String assistantMessageId;
  List<ChatMessage>? _ownedPostArchivePrefix;

  void capturePostArchivePrefix(List<ChatMessage> messages) {
    _ownedPostArchivePrefix = List<ChatMessage>.unmodifiable(messages);
  }

  bool ownsContext(dynamic ref, _HistoricalRegenerationRegistry registry) {
    if (!registry.isCurrent(this)) return false;
    return chatMutationTokenStillActive(ref, mutationOwner);
  }

  bool ownsAdmission(dynamic ref, _HistoricalRegenerationRegistry registry) {
    if (!ownsContext(ref, registry)) return false;
    final ownedPostArchivePrefix = _ownedPostArchivePrefix;
    // There is no event-loop yield before capture, but retaining the lock in
    // this tiny synchronous window also protects re-entrant provider listeners.
    if (ownedPostArchivePrefix == null) return true;
    final current = ref.read(chatMessagesProvider) as List<ChatMessage>;
    return historicalRegenerationStateMatchesForTesting(
      current: current,
      ownedPostArchivePrefix: ownedPostArchivePrefix,
      assistantMessageId: assistantMessageId,
    );
  }

  bool ownsCurrentState(dynamic ref, _HistoricalRegenerationRegistry registry) {
    if (!ownsContext(ref, registry)) return false;

    final ownedPostArchivePrefix = _ownedPostArchivePrefix;
    if (ownedPostArchivePrefix == null) return false;
    final current = ref.read(chatMessagesProvider) as List<ChatMessage>;
    return historicalRegenerationStateMatchesForTesting(
      current: current,
      ownedPostArchivePrefix: ownedPostArchivePrefix,
      assistantMessageId: assistantMessageId,
    );
  }
}

@visibleForTesting
bool historicalRegenerationStateMatchesForTesting({
  required List<ChatMessage> current,
  required List<ChatMessage> ownedPostArchivePrefix,
  required String assistantMessageId,
}) {
  if (ownedPostArchivePrefix.isEmpty ||
      current.length != ownedPostArchivePrefix.length) {
    return false;
  }

  final ownedTarget = ownedPostArchivePrefix.last;
  if (ownedTarget.id != assistantMessageId ||
      ownedTarget.role != 'assistant' ||
      ownedTarget.metadata?['archivedVariant'] != true) {
    return false;
  }

  // The entire archived prefix is immutable ownership state.
  // Comparing the complete value (Freezed uses deep collection equality) keeps
  // a late failure from rolling back a same-id edit, metadata update, or status
  // update that landed while regeneration was preparing its transport.
  for (var index = 0; index < ownedPostArchivePrefix.length; index++) {
    if (current[index] != ownedPostArchivePrefix[index]) {
      return false;
    }
  }

  // Once any transport appends or replaces an assistant, its expected output
  // and an independent same-id mutation are no longer distinguishable. Fail
  // closed and preserve that state; only the exact synchronous archive mutation
  // is safe to roll back.
  return true;
}

/// [columnAnswerId]: in a comparison, the answer shown when it is another
/// column's, kept among [assistantMessageId]'s alternatives; that column is
/// the one regenerated.
Future<void> regenerateHistoricalMessageById(
  dynamic ref,
  String assistantMessageId, {
  String? columnAnswerId,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,

  /// Hermes has the question of a chat of its own again, or may have it. Until then
  /// the old answer comes back where it is refused ([HermesTurnRefused]).
  void Function()? onHermesTaken,

  /// The person's yes to what this takes to the account's server.
  EarlierMessagesYes? agreed,

  /// The model it was asked of; the chat's now without one.
  TurnModel? model,
}) async {
  if (ref.read(isChatAnswerOwedProvider)) {
    DebugLogger.log(
      'historical regenerate blocked while another message streams',
      scope: 'chat/regeneration',
      data: {'assistantMessageId': assistantMessageId},
    );
    return;
  }
  // A LibreChat reply followed after reopening its chat runs before its
  // message streams here: one turn at a time, refused before the
  // transcript changes.
  final openChat = ref.read(activeConversationProvider) as Conversation?;
  if (isLibreChatConversation(openChat) &&
      isLibreChatReplyRunning(ref, openChat)) {
    throw const LibreChatReplyRunningException();
  }
  // Taken as it is asked for: another pick is the next turn's.
  final turn = model ?? TurnModel.chosenNow(ref, openChat);
  final hermesQuestion = HermesHistoryQuestion();
  if (offerHermesConnectionForChat(ref, question: hermesQuestion)
      case final offered?) {
    final owner = captureChatMutationOwner(ref, openChat);
    await offered;
    if (!chatMutationTokenStillActive(ref, owner) ||
        ref.read(isChatAnswerOwedProvider) == true) {
      return;
    }
    turn.afterHermesOffer(ref);
  }
  // A comparison's answer runs on its own column's model, whatever the chat's.
  final asked = resolveAssistantRegenerationTarget(
    ref.read(chatMessagesProvider) as List<ChatMessage>,
    assistantMessageId,
  );
  final columnModel = asked == null
      ? null
      : comparisonColumnModelId(
          question: asked.userMessage,
          answer: asked.assistantMessage,
          picked: turn.pick,
          answerId: columnAnswerId,
        );
  if (waitForAnswerer(ref, openChat, columnModel) case final waiting?) {
    await waiting;
    if (ref.read(isChatAnswerOwedProvider)) return;
  }
  if (asked != null && agreed == null && columnModel == null) {
    final model = turn.find(
      ref,
      askedAs: captureChatMutationOwner(ref, openChat),
    );
    if (model is Future) {
      await model;
      if (ref.read(isChatStreamingProvider)) return;
    }
  }
  // Before the answer is archived: a backend that cannot take the turn
  // leaves the transcript as it was. Asked of the model that answers, which
  // for a comparison's column is the column's, not the composer's.
  final ownerBeforeCheck = captureChatSendOwner(ref);
  final shown = resolveAssistantRegenerationTarget(
    ref.read(chatMessagesProvider) as List<ChatMessage>,
    assistantMessageId,
  );
  if (shown != null) {
    final backendReady = requireChatBackendReady(
      ref,
      agreed != null
          ? turnModelNow(ref, agreed, turn)
          : regenerationModelFor(
              ref,
              question: shown.userMessage,
              answer: shown.assistantMessage,
              turn: turn,
              answerId: columnAnswerId,
            ),
      conversation: openChat,
      openChatDecides: true,
    );
    if (backendReady != null) {
      await backendReady;
      // Another chat since: this regenerate was not for it; an
      // answer started meanwhile blocks it as one running before did.
      if (!chatSendOwnerIsCurrent(ref, ownerBeforeCheck) ||
          ref.read(isChatAnswerOwedProvider) == true) {
        return;
      }
    }
  }

  if (readyToTakeEarlierMessages(ref, agreed) case final ready?) {
    final owner = captureChatSendOwner(ref);
    await ready;
    if (!chatSendOwnerIsCurrent(ref, owner) ||
        ref.read(isChatAnswerOwedProvider) == true) {
      return;
    }
  }

  final originalMessages = List<ChatMessage>.from(
    ref.read(chatMessagesProvider),
    growable: false,
  );
  final target = resolveAssistantRegenerationTarget(
    originalMessages,
    assistantMessageId,
  );
  if (target == null) {
    return;
  }

  final targetAssistant = target.assistantMessage;
  final targetUser = target.userMessage;
  // Gone since, or none to begin with: only a comparison's answer, which runs
  // on its own column's model, has a model to regenerate with.
  if (turnModelNow(ref, agreed, turn) == null &&
      comparisonColumnModelId(
            question: targetUser,
            answer: targetAssistant,
            answerId: columnAnswerId,
          ) ==
          null) {
    throw ChatBackendNotReadyException(
      whyModelIsGone(ref, openChat?.model ?? ''),
    );
  }
  // Before the transcript is cut.
  takeEarlierMessagesToRegenerate(ref, targetUser, agreed, turn);
  final truncatedMessages = truncateMessagesAfterId(
    originalMessages,
    assistantMessageId,
    includeTarget: true,
  );
  final activeAtStart = ref.read(activeConversationProvider);
  final mutationOwner = captureChatMutationOwner(ref, activeAtStart);
  final mutationRegistry = ref.read(_historicalRegenerationRegistryProvider);
  final notifier = ref.read(chatMessagesProvider.notifier);
  // Another column's answer, regenerated in its own column: its own files
  // say whether it was an image.
  final column = targetAssistant.versions
      .where((version) => version.id == columnAnswerId)
      .firstOrNull;
  final isImageRegeneration = assistantHasNormalizedImageFiles(
    column == null
        ? targetAssistant
        : targetAssistant.copyWith(files: column.files),
  );
  final mutation = mutationRegistry.tryBegin(
    ref: ref,
    mutationOwner: mutationOwner,
    assistantMessageId: assistantMessageId,
  );
  if (mutation == null) {
    DebugLogger.log(
      'historical regenerate blocked while another replay is preparing',
      scope: 'chat/regeneration',
      data: {'assistantMessageId': assistantMessageId},
    );
    return;
  }
  var mutatedState = false;
  // A Hermes chat has the old answer back by itself, still set aside. What
  // changed above the question meanwhile stays.
  List<ChatMessage>? hermesRowsAgain() {
    final page = ref.read(chatMessagesProvider) as List<ChatMessage>;
    if (page.lastOrNull?.id != assistantMessageId ||
        page.last.metadata?['archivedVariant'] != true ||
        !isNativeHermesConversation(activeAtStart)) {
      return null;
    }
    return [
      ...page.take(page.length - 1),
      ...originalMessages.skipWhile((it) => it.id != assistantMessageId),
    ];
  }

  // What the page had, where that can come back.
  List<ChatMessage>? rowsToShowAgain() {
    if (mutation.ownsCurrentState(ref, mutationRegistry)) {
      return originalMessages;
    }
    return mutation.ownsContext(ref, mutationRegistry)
        ? hermesRowsAgain()
        : null;
  }

  // The archive marker holds stored copies of the chat off only while the
  // regeneration prepares; one that gives up shows the answer again.
  await (notifier as ChatMessagesNotifier).whileRegenerationPrepares(() async {
    try {
      if (truncatedMessages.length != originalMessages.length) {
        notifier.setMessages(truncatedMessages);
        mutatedState = true;
      }

      notifier.updateLastMessageWithFunction((ChatMessage message) {
        final metadata = Map<String, dynamic>.from(
          message.metadata ?? const {},
        );
        metadata['archivedVariant'] = true;
        return message.copyWith(metadata: metadata, isStreaming: false);
      });
      mutatedState = true;
      mutation.capturePostArchivePrefix(
        ref.read(chatMessagesProvider) as List<ChatMessage>,
      );

      await regenerateMessage(
        ref,
        targetUser.content,
        targetUser.attachmentIds,
        forceImageGeneration: isImageRegeneration,
        ownsPreparationState: () =>
            mutation.ownsCurrentState(ref, mutationRegistry),
        comparisonAnswerId: columnAnswerId,
        onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
        agreed: agreed,
        model: turn,
        hermesQuestion: hermesQuestion,
        onHermesTaken: onHermesTaken,
        onHermesBackLate: () {
          if (hermesRowsAgain() case final rows?) showRowsAgain(ref, rows);
        },
      );
      // It gave up without an error: nothing took the answer's place.
      if (rowsToShowAgain() case final rows?) showRowsAgain(ref, rows);
    } catch (error, stackTrace) {
      final rows = mutatedState ? rowsToShowAgain() : null;
      if (rows != null) {
        _cancelPendingHistoricalRegeneration(
          ref: ref,
          api: ref.read(apiServiceProvider),
        );
        showRowsAgain(ref, rows);
      } else if (mutatedState) {
        DebugLogger.log(
          'historical regeneration recovery skipped after ownership changed',
          scope: 'chat/regeneration',
          data: {'assistantMessageId': assistantMessageId},
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    } finally {
      mutationRegistry.release(mutation);
    }
  });
}

void _cancelPendingHistoricalRegeneration({
  required dynamic ref,
  required ApiService? api,
}) {
  final messages = ref.read(chatMessagesProvider);
  if (messages.isEmpty) {
    return;
  }

  final lastMessage = messages.last;
  if (lastMessage.role != 'assistant' || !lastMessage.isStreaming) {
    return;
  }

  // A LibreChat reply settles through its own run, which the failure that
  // got here has already ended; only Open WebUI transports are stopped here.
  final libreChat = lastMessage.metadata?['transport'] == kLibreChatTransport;
  if (!libreChat) stopActiveTransport(lastMessage, api);
  ref
      .read(chatMessagesProvider.notifier)
      .cancelActiveMessageStreamPreservingContent();
  ref
      .read(chatMessagesProvider.notifier)
      .finishStreamingMessage(lastMessage.id, persistTurn: !libreChat);
}
