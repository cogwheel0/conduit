/// The rules that decide what may be done to a transcript's messages, shared
/// by every host that draws one. The shared cases in
/// `test/fixtures/transcript/` hold each rule.
library;

import 'package:conduit_markdown/conduit_markdown.dart'
    show AnswerPartKind, ConduitMarkdownPreprocessor, answerParts;

import '../../../models/chat_comparison.dart';
import '../../../models/chat_message.dart';
import '../../terminal/models/terminal_agent_model.dart'
    show isTerminalAgentModelId;
import '../services/chat_transcript_file.dart' show quotedThinking;

/// Whether a chat's messages can be deleted here: not a LibreChat chat's,
/// which LibreChat keeps on its server, so a delete here would not reach it:
/// the next sync would bring them back, and a reply still running would put
/// its turn back at once.
bool chatMessagesDeletable({required bool libreChatChat}) => !libreChatChat;

/// Whether a chat's questions can be edited and sent again: not in a chat
/// with a coding agent, which Open WebUI answers only in a conversation it
/// has to itself.
bool chatMessagesEditable({required bool terminalAgentChat}) =>
    !terminalAgentChat;

/// Whether an answer by [answerModel] can be regenerated: not in a coding
/// agent's chat, nor an answer a coding agent wrote, nor one whose [error]
/// leaves open whether its turn did the work.
bool assistantAllowsRegenerate({
  required bool terminalAgentChat,
  required String? answerModel,
  required ChatMessageError? error,
}) =>
    !terminalAgentChat &&
    !isTerminalAgentModelId(answerModel) &&
    !(error?.turnMayHaveRun ?? false);

/// A grouped response's rows as one answer, in order: each row's text
/// trimmed, empty rows left out, a blank line between.
String joinGroupedResponseText(Iterable<String?> rowTexts) {
  final parts = <String>[];
  for (final text in rowTexts) {
    final trimmed = text?.trim();
    if (trimmed != null && trimmed.isNotEmpty) parts.add(trimmed);
  }
  return parts.join('\n\n');
}

/// What Copy and Share give for a message drawn as [rowTexts]: one row's
/// text as it is, or a grouped response's rows joined as
/// [joinGroupedResponseText] joins them, then cleaned for the clipboard (no
/// reasoning or tool calls, entities decoded). A [question] is stored as
/// typed, never escaped for display, so it is not cleaned.
String messageCopyText(List<String?> rowTexts, {bool question = false}) {
  final text = _joinedRows(rowTexts);
  return question
      ? text
      : ConduitMarkdownPreprocessor.sanitizeForClipboard(text);
}

/// [messageCopyText] of an answer, with the model's thinking where it stands:
/// each stretch of it a quote under its label, as an exported chat has it.
String messageCopyTextWithThinking(List<String?> rowTexts) {
  final text = _joinedRows(rowTexts);
  var place = '\u0000thinking\u0000';
  while (text.contains(place)) {
    place = '\u0000$place';
  }
  // Cleaned as one text: a link may have its address in a later stretch.
  final words = StringBuffer();
  final thinking = <String>[];
  for (final part in answerParts(text)) {
    switch (part.kind) {
      case AnswerPartKind.text:
        words.write(part.source);
      case AnswerPartKind.thinking:
        words.write('\n\n$place\n\n');
        thinking.add(quotedThinking(part));
      case AnswerPartKind.tool || AnswerPartKind.code:
    }
  }
  final stretches = ConduitMarkdownPreprocessor.sanitizeForClipboard(
    words.toString(),
  ).split(place);
  return [
    for (final (index, stretch) in stretches.indexed) ...[
      stretch.trim(),
      if (index < thinking.length) thinking[index],
    ],
  ].where((text) => text.isNotEmpty).join('\n\n');
}

String _joinedRows(List<String?> rowTexts) => rowTexts.length == 1
    ? rowTexts.single ?? ''
    : joinGroupedResponseText(rowTexts);

/// An action in a question's long-press menu.
enum UserMessageAction {
  edit,
  copy,
  delete;

  /// The action [name] names; an [ArgumentError] for a name no action has.
  static UserMessageAction fromName(String name) => values.byName(name);
}

/// An action in an answer's footer. [id] is the name the Message Actions
/// setting and `messageActionLayout` know it by.
enum AssistantFooterAction {
  copy('copy'),
  copyWithThinking('copy-with-thinking'),
  tts('tts'),
  regenerate('regenerate'),
  retry('retry'),
  retryWithoutEffort('retry-without-effort'),
  stopMerge('stop-merge'),
  merge('merge'),
  usage('usage'),
  fork('fork'),
  hermesBranch('hermes-branch'),
  hermesUndo('hermes-undo'),
  share('share'),
  delete('delete');

  const AssistantFooterAction(this.id);

  final String id;

  /// The action [id] names; an [ArgumentError] for an id no action has.
  static AssistantFooterAction fromId(String id) {
    for (final action in values) {
      if (action.id == id) return action;
    }
    throw ArgumentError.value(id, 'id', 'No footer action has this id');
  }
}

/// A question's long-press menu, in order: Edit, Copy, Delete. None
/// while its inline editor is open, or for a message Open WebUI's server
/// wrote ([serverWritten]), as its web client offers none; a read-only chat
/// offers Copy only. [allowsEdit] is [chatMessagesEditable], [deletable] is
/// [chatMessagesDeletable].
List<UserMessageAction> userMessageActions({
  required bool editing,
  required bool readOnly,
  required bool allowsEdit,
  required bool deletable,
  bool serverWritten = false,
}) {
  if (editing || serverWritten) return const [];
  return [
    if (!readOnly && allowsEdit) UserMessageAction.edit,
    UserMessageAction.copy,
    if (!readOnly && deletable) UserMessageAction.delete,
  ];
}

/// Actions for a stored question before an inline editor opens. Editing
/// replaces the rest of the branch, so a partial or pending turn must not
/// be treated as a settled question and answer. [editPermitted] is
/// `ChatActionAvailability.editMessages`.
List<UserMessageAction>? questionActionsForTurn(
  ChatMessage question,
  ChatMessage? reply, {
  required bool terminalAgentChat,
  required bool temporary,
  required bool readOnly,
  required bool busy,
  required bool pending,
  required bool deletable,
  required bool editPermitted,
  required String? currentUserId,
}) {
  if (question.role != 'user' || question.serverWritten != null) return null;
  if (question.id.trim().isEmpty || question.content.trim().isEmpty) {
    return const [];
  }
  final parent = reply?.metadata?['parentId'];
  final settled =
      !busy &&
      !pending &&
      !question.isHeldByServer &&
      !question.isStreaming &&
      question.isWrittenBy(currentUserId) &&
      reply != null &&
      reply.role == 'assistant' &&
      reply.id.trim().isNotEmpty &&
      !reply.isStreaming &&
      (reply.content.trim().isNotEmpty ||
          reply.error != null ||
          (reply.files?.isNotEmpty ?? false) ||
          (reply.output?.isNotEmpty ?? false)) &&
      (parent == null || parent == question.id) &&
      reply.metadata?[kCompletionHeldMetadataKey] != true;
  return userMessageActions(
    editing: false,
    readOnly: readOnly || !settled,
    allowsEdit:
        editPermitted &&
        !temporary &&
        chatMessagesEditable(terminalAgentChat: terminalAgentChat),
    deletable: deletable,
  );
}

/// What an answer's footer needs to know to choose its actions.
///
/// - [responseCompleted]: the shown answer is finished (an earlier version
///   always is).
/// - [uiStreaming]: the row is drawn as still streaming; [chatStreaming]: a
///   reply runs in the chat, or one waits to be sent, when Regenerate is
///   refused (`isChatAnswerOwedProvider`).
/// - [readOnly]: a chat shared by another user, or a Hermes session another
///   app owns. [voiceReply]: a voice call's reply.
/// - [allowsRegenerate]: [assistantAllowsRegenerate]. [regenerateAvailable],
///   [copyAvailable], [deleteAvailable]: the host offers those
///   ([chatMessagesDeletable] for delete).
/// - [hasError]: the shown answer stored an error. [hasText]: its text is not
///   blank. [textLooksLikeError]: its text reads as an error
///   (`assistantContentLooksLikeError`), which hosts may keep from one build
///   to the next.
/// - [hasMessageId]: the answer has an id to read aloud by.
/// - Read-aloud: [readAloudPermitted], the account's server lets it (what is
///   being read can still be stopped); the engine is [ttsInitialized] and
///   [ttsAvailable];
///   [ttsActiveHere] it is on this answer; [ttsPlaying] it is speaking,
///   paused or loading; [preparingTts] this answer's text is being prepared
///   for it.
/// - [mergeRunningHere], [canMerge]: Merge Responses (Open WebUI Advanced).
///   [hasUsageReport]: token usage was reported. [canFork]: Fork Chat is
///   offered. [hermesBranch], [hermesUndo]: the Hermes history actions.
///   [previewingVersion]: an earlier version is on screen.
///   [hasShareableText]: there is text to share. [hasThinking]: the finished
///   answer holds the model's thinking, to read.
typedef AssistantFooterFacts = ({
  bool responseCompleted,
  bool uiStreaming,
  bool chatStreaming,
  bool readOnly,
  bool voiceReply,
  bool allowsRegenerate,
  bool regenerateAvailable,
  bool copyAvailable,
  bool deleteAvailable,
  bool hasError,
  bool hasText,
  bool textLooksLikeError,
  bool hasMessageId,
  bool readAloudPermitted,
  bool ttsInitialized,
  bool ttsAvailable,
  bool ttsActiveHere,
  bool ttsPlaying,
  bool preparingTts,
  bool mergeRunningHere,
  bool canMerge,
  bool hasUsageReport,
  bool canFork,
  bool hermesBranch,
  bool hermesUndo,
  bool previewingVersion,
  bool hasShareableText,
  bool hasThinking,
});

/// One footer action: which [action], whether it is [enabled], and for
/// read-aloud whether it shows Stop ([showsStop]).
typedef AssistantFooterActionState = ({
  AssistantFooterAction action,
  bool enabled,
  bool showsStop,
});

/// An answer's footer actions, in the order the footer offers them; the
/// host lays them out with `messageActionLayout`.
///
/// Regenerate is Retry on an answer that reads as an error, and Merge is Stop
/// Merging while a merge runs here.
/// [rejectsReasoningEffort] says the error was the model refusing the
/// reasoning effort it was sent; it is asked only for an error answer that
/// can be regenerated.
List<AssistantFooterActionState> assistantFooterActions(
  AssistantFooterFacts facts, {
  required bool Function() rejectsReasoningEffort,
}) {
  final isErrorMessage = facts.hasError || facts.textLooksLikeError;

  final contentActionsBlockedByStreaming =
      facts.uiStreaming && !facts.ttsActiveHere;
  final ttsUsable = !facts.ttsInitialized || facts.ttsAvailable;
  final showStopState = facts.ttsActiveHere && facts.ttsPlaying;
  final showTts =
      (showStopState ||
          facts.preparingTts ||
          (facts.hasText && facts.readAloudPermitted)) &&
      facts.hasMessageId;
  final canStartTts =
      showTts &&
      !contentActionsBlockedByStreaming &&
      ttsUsable &&
      !facts.preparingTts;

  final canRegenerate =
      facts.allowsRegenerate &&
      facts.regenerateAvailable &&
      !facts.chatStreaming;
  final canRetryWithoutEffort =
      isErrorMessage && canRegenerate && rejectsReasoningEffort();

  AssistantFooterActionState action(
    AssistantFooterAction action, {
    bool enabled = true,
    bool showsStop = false,
  }) => (action: action, enabled: enabled, showsStop: showsStop);

  return [
    action(
      AssistantFooterAction.copy,
      enabled: facts.responseCompleted && facts.copyAvailable,
    ),
    if (facts.hasThinking && facts.responseCompleted && facts.copyAvailable)
      action(AssistantFooterAction.copyWithThinking),
    if (showTts)
      action(
        AssistantFooterAction.tts,
        enabled: showStopState || canStartTts,
        showsStop: showStopState || facts.preparingTts,
      ),
    if (!facts.readOnly && !facts.voiceReply && facts.allowsRegenerate)
      action(
        isErrorMessage
            ? AssistantFooterAction.retry
            : AssistantFooterAction.regenerate,
        enabled: canRegenerate,
      ),
    if (canRetryWithoutEffort) action(AssistantFooterAction.retryWithoutEffort),
    if (facts.mergeRunningHere)
      action(AssistantFooterAction.stopMerge)
    else if (facts.canMerge)
      action(AssistantFooterAction.merge),
    if (facts.hasUsageReport) action(AssistantFooterAction.usage),
    if (facts.canFork) action(AssistantFooterAction.fork),
    // Hermes branches from the reply it stores, not an older version shown
    // in its place.
    if (facts.hermesBranch && !facts.previewingVersion)
      action(AssistantFooterAction.hermesBranch),
    if (facts.hermesUndo) action(AssistantFooterAction.hermesUndo),
    if (facts.hasShareableText)
      action(AssistantFooterAction.share, enabled: facts.responseCompleted),
    if (!facts.readOnly && facts.deleteAvailable)
      action(AssistantFooterAction.delete),
  ];
}
