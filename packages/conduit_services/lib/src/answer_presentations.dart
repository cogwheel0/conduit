import 'package:conduit_core/features/chat/attachments/other_model_files.dart'
    show answerGoesAgain;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isUnconfirmedLibreChatMessage;
import 'package:conduit_core/features/chat/utils/message_action_layout.dart';
import 'package:conduit_core/features/chat/views/chat_turn_render_state.dart';
import 'package:conduit_core/features/chat/views/transcript_actions.dart';
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directContextLengthOverridesProvider, directModelRegistryProvider;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show directModelAdvertisedContextLength;
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show kHermesDefaultModelId;
import 'package:conduit_core/features/hermes/services/hermes_answer_choices.dart'
    show hermesQuestionToAnswer;
import 'package:conduit_core/features/hermes/services/hermes_bot_chat.dart'
    show chatHermesBotPresentation;
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/message_voice.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_core/utils/usage_summary.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart' show ProviderContainer;

/// The parts each answer's action row acts on, by the part owning the row,
/// as the core groups a transcript's rows ([transcriptRowLayouts]) for the
/// phone: several messages of one answer (a Hermes turn, an Open WebUI reply
/// split by a row its server wrote) have one row, on the last. A page of a window is placed in
/// the whole window, where its answers can run on.
///
/// With them, where each answer written again starts (`regenerateFrom`), for
/// those that don't start at themselves.
typedef AnswerPlaces = ({
  Map<String, List<String>> parts,
  Map<String, String> from,
});

/// The [AnswerPlaces] of [rows].
AnswerPlaces answerPlacesOf(
  List<ChatMessage> rows, {
  required List<Model> models,
  required Map<String, Model>? lookup,
  required String? botTitle,
}) {
  final layouts = transcriptRowLayouts(
    rows,
    displayModelNames: [
      for (final row in rows)
        transcriptRowModelPresentation(
          row,
          models: models,
          modelLookup: lookup,
          botTitle: botTitle,
        ).displayName,
    ],
  );
  return (
    parts: {
      for (var i = 0; i < rows.length; i++)
        if (layouts[i].showActionBar)
          rows[i].id: [for (final at in layouts[i].groupIndices) rows[at].id],
    },
    from: {
      for (var i = 0; i < rows.length; i++)
        if (layouts[i].writtenAgainFrom case final from? when from != i)
          rows[i].id: rows[from].id,
    },
  );
}

/// [rows], by id, each part of an answer as its row shows it
/// ([answerPartsAsShown]): a Hermes answer has its tools and thoughts where they
/// stood while it was written.
Map<String, ChatMessage> answersAsShown(
  Map<String, ChatMessage> rows,
  AnswerPlaces places,
) => {
  ...rows,
  for (final ids in places.parts.values)
    if (ids.length > 1)
      for (final part in answerPartsAsShown([for (final id in ids) ?rows[id]]))
        part.id: part,
};

/// The messages of a window an older [page] joined that are not in it, though
/// their [places] name a part of the page: their answers run on past the
/// page's edge, so they go again with it, every part: what one shows can have
/// gone to a part of the page ([answersAsShown]).
Set<String> answersAcross(List<ChatMessage> page, AnswerPlaces places) {
  final paged = {for (final m in page) m.id};
  return {
    for (final ids in places.parts.values)
      if (ids.any(paged.contains)) ...ids.where((id) => !paged.contains(id)),
    for (final MapEntry(key: answer, value: from) in places.from.entries)
      if (!paged.contains(answer) && paged.contains(from)) answer,
  };
}

/// The name each of [answers], being written in [chat], shows: what
/// [AnswerPresentations] says of it once it is stored. By the id a window was
/// told of, which LibreChat's own answer no longer has once its server names it.
Map<String, String> writtenAnswerNames(
  ProviderContainer container,
  Conversation? chat,
  Map<String, ChatMessage> answers,
) {
  final nameOf = answerNameReader(container, chat);
  return {
    for (final MapEntry(key: id, value: answer) in answers.entries)
      id: ?nameOf(answer),
  };
}

/// What reads the name an answer of [chat] shows, by the models as they are now.
String? Function(ChatMessage answer) answerNameReader(
  ProviderContainer container,
  Conversation? chat,
) {
  final models = container.read(modelsProvider).value;
  final lookup = chatModelLookup(
    models,
    directModelRegistry: container.read(directModelRegistryProvider),
  );
  final botTitle = chatHermesBotPresentation(chat)?.title;
  return (answer) => transcriptRowModelPresentation(
    answer,
    models: models,
    modelLookup: lookup,
    botTitle: botTitle,
  ).displayName;
}

/// The words of the answer whose row acts on [parts] (`answerParts`, in drawn
/// order) of [messages], by id, joined, when it has more than one; null for
/// one alone.
String? wholeAnswerText(
  Map<String, ChatMessage> messages,
  List<String>? parts,
) {
  if (parts == null || parts.length < 2) return null;
  return [for (final id in parts) ?messages[id]?.content.trim()].join('\n\n');
}

/// One snapshot per transcript. Index the catalog and question boundary once,
/// so resolving the whole history doesn't rescan either for every answer.
final class AnswerPresentations {
  AnswerPresentations({
    required this.messages,
    this.currentUserId,
    this.inlineMessageActions,
    this.terminalAgentChat = false,
    this.questionsReadOnly = false,
    this.queuedIds = const {},
    required this.models,
    required this.lookup,
    required this.abilities,
    required this.readOnly,
    required this.temporary,
    required this.botTitle,
    this.answeredBy,
    required this.mergeTarget,
    this.chatId,
    this.latestWritten,
    required String? chatModel,
    required bool answering,
    required bool includesLatest,
  }) : _terminal = isTerminalAgentModelId(chatModel),
       _busy =
           answering ||
           mergeTarget != null ||
           queuedIds.isNotEmpty ||
           messages.any(_messageHasRunningAnswer),
       _firstQuestion = messages.indexWhere((m) => m.role == 'user'),
       _last = includesLatest ? messages.length - 1 : -1;

  final List<ChatMessage> messages;
  final String? currentUserId;
  final List<String>? inlineMessageActions;
  final bool terminalAgentChat;
  final bool questionsReadOnly;
  final Set<String> queuedIds;
  final List<Model> models;
  final Map<String, Model>? lookup;
  final ChatAbilities abilities;
  final bool readOnly;
  final bool temporary;
  final String? botTitle;

  /// The connection of a Hermes chat that is not on the one in use.
  final String? answeredBy;
  final String? mergeTarget;

  /// The chat, and the last message's text as its backend wrote it.
  final String? chatId;
  final String? latestWritten;
  final bool _terminal;
  final bool _busy;
  final int _firstQuestion;
  final int _last;

  /// The name [message]'s answer goes by, where it says one. A Hermes agent's
  /// id is the same on every connection.
  String? modelNameOf(ChatMessage message) =>
      _connectionOf(message) ?? answerModelNameOf(message);

  String? _connectionOf(ChatMessage message) =>
      message.role == 'assistant' && message.model == kHermesDefaultModelId
      ? answeredBy
      : null;

  List<String>? questionActionsAt(int index) {
    final question = messages[index];
    if (question.role != 'user') return null;
    final reply = messages.elementAtOrNull(index + 1);
    final actions = questionActionsForTurn(
      question,
      reply,
      terminalAgentChat: terminalAgentChat || _terminal,
      temporary: temporary,
      readOnly: readOnly || questionsReadOnly,
      busy: _busy,
      pending:
          isUnconfirmedLibreChatMessage(question) ||
          (reply != null &&
              (queuedIds.contains(reply.id) ||
                  isUnconfirmedLibreChatMessage(reply) ||
                  transcriptRowIsSkipped(reply))),
      deletable: abilities.deleteMessages,
      editPermitted: abilities.editMessages,
      currentUserId: currentUserId,
    );
    return actions?.map((action) => action.name).toList(growable: false);
  }

  /// The name the row shows for [version] of an answer: null where it names no
  /// model.
  String? versionNameOf(ChatMessageVersion version) =>
      botTitle ??
      chatModelPresentation(
        rawModel: version.model,
        fallbackModelName: version.modelName,
        models: models,
        modelLookup: lookup,
      ).displayName;

  /// What the row of [message] offers. [wholeText] is its answer's, when that
  /// is of several messages ([wholeAnswerText]).
  AnswerPresentationDto? at(
    int index,
    ChatMessage message, {
    String? wholeText,
    required bool queued,
    required bool retryWithoutEffort,
    required bool mergeable,
  }) {
    if (message.role != 'assistant' || transcriptRowIsSkipped(message)) {
      return null;
    }
    final model = transcriptRowModelPresentation(
      message,
      models: models,
      modelLookup: lookup,
      botTitle: botTitle,
    );
    final whole = wholeText ?? message.content;
    final phase = chatTurnPhaseForMessage(message);
    final voice = voiceReplayFor(message).spokenOnly;
    final identified = message.id.trim().isNotEmpty;
    final held = message.metadata?[kCompletionHeldMetadataKey] == true;
    // An older page can start in the middle of a turn. Until its question
    // is present, don't offer mutations on that incomplete turn.
    final writable =
        identified &&
        _firstQuestion >= 0 &&
        index > _firstQuestion &&
        !readOnly &&
        !queued &&
        !held;
    final idle = writable && !_busy;
    final actions = assistantFooterActions((
      responseCompleted: chatTurnPhaseShowsCompletedFooter(phase),
      uiStreaming: chatTurnPhaseShowsRunningFooter(phase),
      chatStreaming: _busy,
      readOnly: readOnly,
      voiceReply: voice,
      allowsRegenerate:
          abilities.regenerate &&
          assistantAllowsRegenerate(
            terminalAgentChat: terminalAgentChat || _terminal,
            answerModel: message.model,
            error: message.error,
            goesAgain: answerGoesAgain(messages, index),
          ),
      regenerateAvailable: writable && !voice,
      copyAvailable: identified && !held,
      deleteAvailable: idle && abilities.deleteMessages,
      hasError: message.error != null,
      hasText: message.content.trim().isNotEmpty,
      textLooksLikeError: assistantContentLooksLikeError(message.content),
      hasMessageId: identified,
      readAloudPermitted: abilities.readAloud,
      // Neither protocol host supplies a playback engine or its state.
      ttsInitialized: true,
      ttsAvailable: false,
      ttsActiveHere: false,
      ttsPlaying: false,
      preparingTts: false,
      mergeRunningHere: writable && mergeTarget == message.id,
      canMerge: idle && abilities.merge && mergeable,
      hasUsageReport: usageHasReport(message.usage),
      canFork:
          idle && abilities.fork && !isUnconfirmedLibreChatMessage(message),
      hermesBranch: idle && abilities.branchFromHere,
      hermesUndo: idle && abilities.undoLastTurn && index == _last,
      previewingVersion: false,
      hasShareableText: ConduitMarkdownPreprocessor.hasClipboardText(whole),
      hasThinking: hasThinking(whole),
    ), rejectsReasoningEffort: () => retryWithoutEffort);
    final layout = messageActionLayout([
      for (final a in actions) a.action.id,
    ], inlineMessageActions);
    final question = hermesQuestionToAnswer(
      latestWritten ?? '',
      chatId: chatId,
      model: message.model,
      isLast: index == _last,
      finished: !_busy && chatTurnPhaseShowsCompletedFooter(phase),
      readOnly: readOnly,
      waiting: () => queued || held,
    );
    return AnswerPresentationDto(
      question: question == null
          ? null
          : AnswerQuestionDto(
              options: question.options,
              danger: question.danger,
              several: question.several,
            ),
      inlineActionIds: layout.inline,
      moreActionIds: layout.more,
      displayName: botTitle ?? _connectionOf(message) ?? model.displayName,
      matchedModelId: model.matchedModel?.id,
      canRegenerate: actions.any(
        (a) =>
            a.enabled &&
            (a.action == AssistantFooterAction.regenerate ||
                a.action == AssistantFooterAction.retry),
      ),
      footerActions: [
        for (final a in actions)
          AnswerFooterActionDto(
            id: a.action.id,
            enabled: a.enabled,
            showsStop: a.showsStop,
          ),
      ],
    );
  }
}

/// A saved merge's text, from Open WebUI's `{status, content}`.
String? mergedAnswerText(Map<String, dynamic>? raw) {
  final text = ChatMergedResponse.tryFrom(raw)?.content.trim();
  return text == null || text.isEmpty ? null : text;
}

/// The context window of [modelId], as the phone's usage card reads it:
/// the one the model advertises, else the one set for a Direct model.
int? answerContextLength(
  ProviderContainer container,
  String? modelId,
  Map<String, Model> models,
) {
  final model = models[modelId?.trim()];
  if (model == null) return null;
  try {
    return directModelAdvertisedContextLength(model) ??
        container.read(directContextLengthOverridesProvider)[model.id];
  } on Object {
    return null;
  }
}

/// The core's reading of whatever shape the provider reported in; null
/// when it reported nothing usable.
ChatUsageDto? answerUsage(Map<String, dynamic>? usage, {int? contextLength}) {
  if (usage == null) return null;
  final summary = UsageSummary.fromUsage(usage);
  if (summary.isEmpty) return null;
  return ChatUsageDto(
    contextLength: contextLength,
    contextTokens: summary.contextTokens,
    incomplete: summary.incomplete,
    generationPerSecond: summary.generationPerSecond,
    generationTokens: summary.generationTokens,
    promptPerSecond: summary.promptPerSecond,
    promptTokens: summary.promptTokens,
    reasoningTokens: summary.reasoningTokens,
    totalTokens: summary.totalTokens,
    totalSeconds: summary.totalSeconds,
    queueSeconds: summary.queueSeconds,
    loadSeconds: summary.loadSeconds,
    hermesRecentCallsPerSecond: summary.hermesRecentCallsPerSecond,
  );
}

bool _messageHasRunningAnswer(ChatMessage message) {
  if (message.isStreaming) return true;
  final unfinished = message.metadata?[kMessageUnfinishedAnswersMetadataKey];
  return unfinished is List &&
      unfinished.any((id) => id is String && id.isNotEmpty);
}

String? answerModelNameOf(ChatMessage message) => messageModelName(message);
