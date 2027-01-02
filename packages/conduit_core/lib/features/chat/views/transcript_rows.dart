/// The rules that decide what a chat's transcript rows show, shared by every
/// host that draws one. The shared cases in
/// `test/fixtures/transcript/` hold each rule.
library;

import 'package:conduit_markdown/conduit_markdown.dart'
    show dropUnterminatedSemanticDetails, stripRenderedSemanticDetails;

import '../../../models/chat_comparison.dart';
import '../../../models/chat_message.dart';
import '../../../models/model.dart';
import '../../../services/chat_completion_transport.dart'
    show
        isHeldReplyUnresolvedError,
        isMessageNotSentError,
        isSettingsUnreadError,
        isSavedServersUnreadError,
        isTailscaleNotConnectedError,
        isTailscaleNoRouteError,
        isTailscaleNotAllowedError,
        isTailscaleNotInBuildError,
        isReplyStillRunningError;
import '../../../utils/model_display_name.dart';
import '../../../services/file_refusal.dart';
import '../../hermes/models/hermes_model.dart' show kHermesModelIdPrefix;
import '../../hermes/services/hermes_answer_text.dart'
    show HermesThought, hermesThoughtsOf, withHermesThoughts;
import '../../librechat/models/librechat_model.dart'
    show isLibreChatLabel, kLibreChatModelIdPrefix;
import '../../direct_connections/services/direct_adapter_helpers.dart'
    show isDirectToolLoopNoAnswerError;
import '../../direct_connections/services/direct_refusal_words.dart'
    show isDirectTooManyImagesError;
import '../../direct_connections/services/direct_model_registry.dart';
import '../../direct_connections/services/model_logo_catalog.dart'
    show installedModelLogoCatalog;
import '../../terminal/models/terminal_agent_model.dart'
    show terminalAgentDisplayName;
import '../../web_search/services/direct_web_search_mode.dart'
    show isDirectToolsUnsupportedError;
import 'assistant_message_blocks.dart' show visibleFollowUps;

/// One row's contribution to the grouped-response pass.
typedef ChatGroupingRow = ({
  bool isUser,
  bool isSkipped,
  bool hasVersions,
  String? displayModelName,
});

/// Where a row sits in its grouped response: whether it paints the identity
/// header, whether it owns the completion action bar, and which rows the bar
/// acts on.
typedef ChatGroupingPlacement = ({
  bool showModelHeader,
  bool showActionBar,
  List<int> groupIndices,
});

/// Whether an assistant row continues the response above it and so must not
/// repeat the avatar + model name.
///
/// [openGroupModelName] is the display model of the response currently being
/// grouped, or null when the row above was a user turn (or nothing). A
/// null/blank model name never groups — unknown identity is not evidence of a
/// shared speaker.
bool assistantRowContinuesGroup({
  required String? openGroupModelName,
  required String? displayModelName,
}) {
  final name = displayModelName?.trim();
  final open = openGroupModelName?.trim();
  if (name == null || name.isEmpty || open == null || open.isEmpty) {
    return false;
  }
  return name == open;
}

/// Whether [message]'s row draws no response of its own.
///
/// Archived variants render as zero-size placeholders, and restored decision
/// cards carry no response text of their own, so neither breaks a grouped
/// response nor is a candidate to host its action bar.
bool transcriptRowIsSkipped(ChatMessage message) =>
    message.role != 'user' &&
    (message.metadata?['archivedVariant'] == true ||
        message.metadata?['restoredDesktopDecision'] == true);

/// [message]'s part in the grouped-response pass, its row showing
/// [displayModelName].
///
/// A message Open WebUI's server wrote into the chat (a sub-agent's report,
/// a fired timer, a message from another chat) is no question of the
/// person's: like a skipped row it neither ends the response it sits in nor
/// owns its bar, so the reply above it and the server's reply to it read as
/// one answer, as a Hermes turn of several messages does.
ChatGroupingRow chatGroupingRowOf(
  ChatMessage message, {
  required String? displayModelName,
}) {
  final written = message.serverWritten != null;
  final isUser = message.role == 'user' && !written;
  return (
    isUser: isUser,
    isSkipped: written || transcriptRowIsSkipped(message),
    hasVersions: !isUser && message.versions.isNotEmpty,
    displayModelName: displayModelName,
  );
}

/// Assigns every row to a grouped response and picks which member paints the
/// header and which owns the action bar.
///
/// A single Hermes turn lands as several assistant messages. Repeating the
/// avatar + model name and the copy/listen/regenerate bar for each one reads as
/// several answers rather than one, so the first member carries the header and
/// the last carries the bar. Across turns the header is shown only when the
/// responding model differs from the last announced one.
///
/// [rows] is the transcript in display order. A row is `isSkipped` when it
/// renders no response of its own — archived variants (zero-size placeholders)
/// and restored Hermes decision cards. Skipped rows neither break a group nor
/// own its bar; treating them as breaks would re-show a header mid-response.
///
/// A `hasVersions` row keeps its own bar so its version switcher stays
/// reachable, and so acts as its own one-row action group. That does not
/// affect the header pass: header suppression is decided by the model name
/// alone, exactly as before grouped bars existed.
///
/// [followsUnloadedRows] says [rows] continue earlier rows not loaded yet. Its
/// first answer is drawn as if they had announced its model, which is
/// usually so. It is a guess: when the last of them turns out to be another
/// model's answer, the pass run again once they arrive gives that answer its
/// header, and the row grows.
List<ChatGroupingPlacement> resolveAssistantGrouping(
  List<ChatGroupingRow> rows, {
  bool followsUnloadedRows = false,
}) {
  // Display model of the response currently being grouped; null once a user
  // turn closes it. Drives header suppression only.
  String? openGroupModelName;
  // Model most recently announced by a header. Unlike [openGroupModelName] it
  // survives user turns, so consecutive answers from the same model stay
  // unlabeled and a header appears only when the responding model changes.
  String? lastAnnouncedModelName;
  if (followsUnloadedRows) {
    for (final row in rows) {
      if (row.isUser || row.isSkipped) continue;
      lastAnnouncedModelName = row.displayModelName;
      break;
    }
  }
  // Members of the action group being accumulated. It tracks the header group
  // except that a versioned row is always alone in its own.
  var openActionGroup = <int>[];
  final groupByIndex = List<List<int>>.filled(rows.length, const <int>[]);
  final showModelHeader = List<bool>.filled(rows.length, false);
  final ownsActionBar = List<bool>.filled(rows.length, false);

  void closeActionGroup() {
    if (openActionGroup.isEmpty) return;
    final members = List<int>.unmodifiable(openActionGroup);
    for (final index in members) {
      groupByIndex[index] = members;
    }
    // The bar belongs at the bottom of the complete answer.
    ownsActionBar[members.last] = true;
    openActionGroup = <int>[];
  }

  for (var index = 0; index < rows.length; index++) {
    final row = rows[index];
    if (row.isUser) {
      closeActionGroup();
      openGroupModelName = null;
      continue;
    }
    if (row.isSkipped) {
      continue;
    }

    final continuesGroup = assistantRowContinuesGroup(
      openGroupModelName: openGroupModelName,
      displayModelName: row.displayModelName,
    );
    showModelHeader[index] =
        !continuesGroup &&
        !assistantRowContinuesGroup(
          openGroupModelName: lastAnnouncedModelName,
          displayModelName: row.displayModelName,
        );
    if (showModelHeader[index]) {
      lastAnnouncedModelName = row.displayModelName;
    }
    // A versioned row can display a historical version from another model,
    // which this pass cannot see, so the next answer must announce itself.
    if (row.hasVersions) lastAnnouncedModelName = null;
    openGroupModelName = row.displayModelName;

    if (!continuesGroup || row.hasVersions) {
      closeActionGroup();
    }
    openActionGroup.add(index);
    if (row.hasVersions) {
      closeActionGroup();
    }
  }
  closeActionGroup();

  return List<ChatGroupingPlacement>.unmodifiable([
    for (var index = 0; index < rows.length; index++)
      (
        showModelHeader: showModelHeader[index],
        showActionBar: ownsActionBar[index],
        groupIndices: groupByIndex[index],
      ),
  ]);
}

/// Where Regenerate and Retry of each of [messages] start: the first of its
/// response ([grouping]) after the last message above it that Open WebUI's
/// server wrote. That one is a question of the server's own (a report, a
/// timer), and what follows it answers it, as the web client regenerates it.
/// Null for a row in no response.
List<int?> _writtenAgainFrom(
  List<ChatMessage> messages,
  List<ChatGroupingPlacement> grouping,
) {
  final from = List<int?>.filled(messages.length, null);
  int? start;
  for (var index = 0; index < messages.length; index++) {
    if (messages[index].serverWritten != null) start = null;
    final group = grouping[index].groupIndices;
    if (group.isEmpty) continue;
    if (group.first == index) start = index;
    from[index] = start ??= index;
  }
  return from;
}

/// How one row of a transcript is laid out.
///
/// [showModelHeader], [showActionBar] and [groupIndices] are its place in its
/// grouped response ([resolveAssistantGrouping]). [showFollowUps] marks each
/// row that is not the user's and has no user or assistant row below it:
/// the last answer, and any other row after it. Only user and assistant rows
/// count as below, so an answer followed by a `system` row is marked, and so
/// is the `system` row.
/// [isArchivedVariant] rows are drawn as a placeholder, and
/// [replacesArchivedAssistant] marks the answer right after one.
/// [writtenAgainFrom] is the row a Regenerate or Retry of this one names.
typedef TranscriptRowLayout = ({
  bool isArchivedVariant,
  bool replacesArchivedAssistant,
  bool showFollowUps,
  bool showModelHeader,
  bool showActionBar,
  List<int> groupIndices,
  int? writtenAgainFrom,
});

/// The layout of each of [messages], in display order, whose rows show
/// [displayModelNames] (one per message, from
/// [transcriptRowModelPresentation]). [followsUnloadedRows] as for
/// [resolveAssistantGrouping].
List<TranscriptRowLayout> transcriptRowLayouts(
  List<ChatMessage> messages, {
  required List<String?> displayModelNames,
  bool followsUnloadedRows = false,
}) {
  final grouping = resolveAssistantGrouping([
    for (var index = 0; index < messages.length; index++)
      chatGroupingRowOf(
        messages[index],
        displayModelName: displayModelNames[index],
      ),
  ], followsUnloadedRows: followsUnloadedRows);

  final writtenAgainFrom = _writtenAgainFrom(messages, grouping);

  // Whether a user or assistant row lies below each row.
  final hasResponseRowBelow = List<bool>.filled(messages.length, false);
  var seenResponseRow = false;
  for (var index = messages.length - 1; index >= 0; index--) {
    hasResponseRowBelow[index] = seenResponseRow;
    final role = messages[index].role;
    if (role == 'user' || role == 'assistant') seenResponseRow = true;
  }

  return List<TranscriptRowLayout>.unmodifiable([
    for (var index = 0; index < messages.length; index++)
      _rowLayout(
        messages,
        index,
        grouping[index],
        hasResponseRowBelow: hasResponseRowBelow[index],
        writtenAgainFrom: writtenAgainFrom[index],
      ),
  ]);
}

TranscriptRowLayout _rowLayout(
  List<ChatMessage> messages,
  int index,
  ChatGroupingPlacement placement, {
  required bool hasResponseRowBelow,
  required int? writtenAgainFrom,
}) {
  final message = messages[index];
  final isUser = message.role == 'user';
  return (
    isArchivedVariant:
        !isUser && (message.metadata?['archivedVariant'] == true),
    replacesArchivedAssistant:
        !isUser &&
        index > 0 &&
        messages[index - 1].role == 'assistant' &&
        (messages[index - 1].metadata?['archivedVariant'] == true),
    showFollowUps: !isUser && !hasResponseRowBelow,
    showModelHeader: placement.showModelHeader,
    showActionBar: placement.showActionBar,
    groupIndices: placement.groupIndices,
    writtenAgainFrom: writtenAgainFrom,
  );
}

/// Moves Hermes tool statuses from a grouped response onto its first tool row.
/// Non-tool statuses stay on their original rows. Returns [histories] itself
/// when nothing moves.
List<List<ChatStatusUpdate>> groupHermesToolStatuses(
  List<List<ChatStatusUpdate>> histories,
) {
  final tools = <ChatStatusUpdate>[];
  var owner = -1;
  for (var index = 0; index < histories.length; index++) {
    final rowTools = histories[index].where(_isHermesToolStatus).toList();
    if (owner < 0 && rowTools.isNotEmpty) owner = index;
    tools.addAll(rowTools);
  }
  if (tools.length < 2 || owner < 0) return histories;

  return List<List<ChatStatusUpdate>>.unmodifiable([
    for (var index = 0; index < histories.length; index++)
      if (index != owner)
        List<ChatStatusUpdate>.unmodifiable(
          histories[index].where((status) => !_isHermesToolStatus(status)),
        )
      else
        List<ChatStatusUpdate>.unmodifiable([
          for (final status in histories[index])
            if (!_isHermesToolStatus(status)) status,
          ...tools,
        ]),
  ]);
}

/// The [parts] of one answer as their rows show them: Hermes's tools on the first row with
/// one ([groupHermesToolStatuses]), and what was thought in a step without words with what
/// was thought before the next words, as it stands while the answer is written. Each part
/// itself where nothing moves.
List<ChatMessage> answerPartsAsShown(List<ChatMessage> parts) {
  final tools = groupHermesToolStatuses([
    for (final part in parts) part.statusHistory,
  ]);
  final shown = [
    for (final (index, part) in parts.indexed)
      identical(tools[index], part.statusHistory)
          ? part
          : part.copyWith(statusHistory: tools[index]),
  ];
  // What was thought since the last words, and the last part that holds any of it.
  final waiting = <String>[];
  var holder = -1;
  void stand(int index, List<HermesThought> own) {
    shown[index] = shown[index].copyWith(
      metadata: withHermesThoughts(shown[index].metadata, [
        (at: 0, text: waiting.join('\n\n')),
        for (final thought in own)
          if (thought.at > 0) thought,
      ]),
    );
    waiting.clear();
  }

  for (final (index, part) in parts.indexed) {
    final thoughts = hermesThoughtsOf(part.metadata);
    final hasWords = part.content.trim().isNotEmpty || part.isStreaming;
    if (thoughts.isEmpty && !(hasWords && waiting.isNotEmpty)) continue;
    if (waiting.isNotEmpty) {
      shown[holder] = shown[holder].copyWith(
        metadata: withHermesThoughts(shown[holder].metadata, const []),
      );
    } else if (hasWords) {
      continue;
    }
    holder = index;
    waiting.addAll([
      for (final thought in thoughts)
        if (!hasWords || thought.at == 0) thought.text,
    ]);
    if (hasWords) stand(index, thoughts);
  }
  if (waiting.length > 1) stand(holder, const []);
  return shown;
}

/// What the tools of a whole answer report, for the message [id] of [messages]
/// where the answer ends: of all its messages, as [resolveAssistantGrouping]
/// puts them together. None for one that the answer goes on after, and null where
/// [messages] don't have it. [displayModelName] is asked for the messages beside
/// it alone.
///
/// Hermes stores what it says after a tool as a message of its own; what stands
/// under an answer stands under the last of them.
List<ChatStatusUpdate>? toolsOfAnswerEndingAt(
  List<ChatMessage> messages,
  String id, {
  required String? Function(ChatMessage message) displayModelName,
}) {
  final at = messages.lastIndexWhere((message) => message.id == id);
  if (at < 0) return null;
  bool asks(ChatMessage message) =>
      chatGroupingRowOf(message, displayModelName: null).isUser;
  var start = at;
  while (start > 0 && !asks(messages[start - 1])) {
    start--;
  }
  var end = at + 1;
  while (end < messages.length && !asks(messages[end])) {
    end++;
  }
  final rows = messages.sublist(start, end);
  final place = resolveAssistantGrouping([
    for (final row in rows)
      chatGroupingRowOf(
        row,
        displayModelName: rows.length == 1 ? null : displayModelName(row),
      ),
  ])[at - start];
  return [
    if (place.showActionBar)
      for (final member in place.groupIndices) ...rows[member].statusHistory,
  ];
}

bool _isHermesToolStatus(ChatStatusUpdate status) =>
    status.action?.startsWith('hermes_tool_') ?? false;

/// Whether [message] says or holds anything of an answer, a tool's work alone
/// included: not one that was stopped before its first word. What Hermes thought
/// counts where that is [thoughtsShown].
bool holdsAnswer(ChatMessage message, {bool thoughtsShown = true}) =>
    message.content.trim().isNotEmpty ||
    (thoughtsShown && hermesThoughtsOf(message.metadata).isNotEmpty) ||
    (message.attachmentIds?.isNotEmpty ?? false) ||
    (message.files?.isNotEmpty ?? false) ||
    (message.output?.isNotEmpty ?? false) ||
    (message.embeds?.isNotEmpty ?? false) ||
    message.codeExecutions.isNotEmpty ||
    message.sources.isNotEmpty ||
    message.statusHistory.any(_isHermesToolStatus);

/// Whether a row of a grouped response, its tool statuses moved away
/// ([groupHermesToolStatuses]), has nothing left to show and is drawn as
/// nothing.
bool canCollapseGroupedAssistantRow(
  ChatMessage message, {
  required bool showModelHeader,
  required bool showActionBar,
  bool thoughtsShown = true,
}) {
  return !showModelHeader &&
      !showActionBar &&
      !holdsAnswer(message, thoughtsShown: thoughtsShown) &&
      message.statusHistory.isEmpty &&
      message.followUps.isEmpty &&
      message.error == null;
}

/// What an answer's footer does with follow-up suggestions: [shown] makes
/// room for them, and [offered] are those drawn, each a tap that sends it.
typedef AssistantFollowUpsView = ({bool shown, List<String> offered});

/// The follow-ups an answer shows under its footer.
///
/// Only the last answer ([rowShowsFollowUps], [TranscriptRowLayout]) offers
/// them, once its footer is up ([footerShown]) and its shown answer is
/// finished ([responseCompleted]). A follow-up is a send, so a read-only chat
/// offers none, though the room is still made for them.
AssistantFollowUpsView assistantFollowUpsView({
  required bool rowShowsFollowUps,
  required bool footerShown,
  required bool responseCompleted,
  required bool readOnly,
  required List<String> followUps,
}) {
  final shown =
      footerShown &&
      rowShowsFollowUps &&
      followUps.isNotEmpty &&
      responseCompleted;
  return (
    shown: shown,
    offered: shown && !readOnly ? visibleFollowUps(followUps) : const [],
  );
}

/// The model name a row shows, and the listed model it names when there is
/// one.
typedef ChatModelPresentation = ({String? displayName, Model? matchedModel});

/// [models] by id and by name, for [chatModelPresentation]; null when there
/// are none. A Direct model reached through an Open WebUI server is also
/// found by the server's id for it, which only [directModelRegistry] trusts.
Map<String, Model>? chatModelLookup(
  List<Model>? models, {
  DirectModelRegistry? directModelRegistry,
}) {
  if (models == null || models.isEmpty) return null;
  final lookup = <String, Model>{};
  final trustedOpenWebUiWireModels = <String, Model>{};
  for (final model in models) {
    lookup[model.id] = model;
    lookup[model.name] = model;
    final binding = directModelRegistry?.resolve(model);
    final wireModelId = binding?.source == DirectModelSource.openWebUi
        ? binding?.openWebUiModelId
        : null;
    if (wireModelId != null && wireModelId.isNotEmpty) {
      trustedOpenWebUiWireModels[wireModelId] = model;
    }
  }
  // Apply trusted wire aliases after ordinary ids/names so a later untrusted
  // same-id server model cannot replace the current direct binding.
  lookup.addAll(trustedOpenWebUiWireModels);
  return lookup;
}

/// The name shown for a reply by [rawModel], which stored
/// [fallbackModelName]: the listed model's name when [rawModel] names one
/// (through [modelLookup], else [models]), else the stored name, else the id.
/// A Hermes agent's id is the same on every connection, whose name it goes by:
/// what the reply stored says which one it was. Some chats store the id there.
/// A LibreChat server's reply names the bare model, and a preset's or an
/// agent's label beside it: that label wins ([isLibreChatLabel]).
ChatModelPresentation chatModelPresentation({
  required String? rawModel,
  String? fallbackModelName,
  required List<Model>? models,
  Map<String, Model>? modelLookup,
}) {
  final trimmedModel = rawModel?.trim();
  final trimmedFallback = fallbackModelName?.trim();
  final fallback = trimmedFallback == null || trimmedFallback.isEmpty
      ? null
      : trimmedFallback;
  if (trimmedModel == null || trimmedModel.isEmpty) {
    return (
      displayName: fallback == null ? null : _formatModelName(fallback),
      matchedModel: null,
    );
  }

  String? keptFor(Model listed) {
    if (fallback == null) return null;
    final keeps = trimmedModel.startsWith(kHermesModelIdPrefix)
        ? fallback != trimmedModel
        : listed.id.startsWith(kLibreChatModelIdPrefix) &&
              listed.id != trimmedModel &&
              isLibreChatLabel(fallback);
    return keeps ? fallback : null;
  }

  final matched = modelLookup?[trimmedModel];
  if (matched != null) {
    return (
      displayName: keptFor(matched) ?? displayNameForModel(matched),
      matchedModel: matched,
    );
  }

  if (models != null && modelLookup == null) {
    for (final model in models) {
      if (model.id == trimmedModel || model.name == trimmedModel) {
        return (
          displayName: keptFor(model) ?? displayNameForModel(model),
          matchedModel: model,
        );
      }
    }
  }

  return (
    // A coding agent's reply names the agent, as the picker does.
    displayName:
        terminalAgentDisplayName(trimmedModel) ??
        _formatModelName(fallback ?? trimmedModel),
    matchedModel: null,
  );
}

/// A model name as shown above replies: a name someone chose as written, a
/// raw id as its models.dev name or without its provider prefix.
String _formatModelName(String name) =>
    modelDisplayName(name: name, id: name, catalog: installedModelLogoCatalog);

/// The model name [message]'s row shows. In a Hermes bot chat
/// ([botTitle]), every answer shows the bot's title instead.
ChatModelPresentation transcriptRowModelPresentation(
  ChatMessage message, {
  required List<Model>? models,
  Map<String, Model>? modelLookup,
  String? botTitle,
}) {
  if (message.role != 'user' && botTitle != null) {
    return (displayName: botTitle, matchedModel: null);
  }
  return chatModelPresentation(
    rawModel: message.model,
    fallbackModelName: messageModelName(message),
    models: models,
    modelLookup: modelLookup,
  );
}

/// What an answer's error banner says. Each value but [failure],
/// [serverText] and [generic] is named after the app string
/// (`lib/l10n/app_en.arb`) it shows.
enum AssistantErrorWording {
  /// The sentence of the error's [AnswerFailure] ([AnswerErrorCode]), with
  /// its words, if any, on a second line.
  failure,

  /// A Direct model refused tool definitions (web search's).
  directModelToolsUnsupported,

  /// A provider refused a request for carrying too many images.
  directModelTooManyImages,

  /// A model kept asking for tools after Conduit stopped offering them.
  directToolLoopNoAnswer,

  /// The server was still writing a held reply when Conduit stopped waiting.
  heldReplyStillRunning,

  /// A send refused while it was prepared, before anything went out.
  channelSendError,

  /// The account's settings could not be read, so no answer was asked for.
  settingsUnread,

  /// A Tether relay broke after the request went out.
  tetherRelayInterrupted,

  /// The Tether device is offline or no longer offers the connection.
  tetherRelayUnavailable,

  /// The Tether device is running as much as it allows.
  tetherRelayBusy,

  /// A held regeneration while another reply in the chat still runs.
  chatDataControlsResponseRunning,

  /// Its server is set to Always use Tailscale, and Tailscale isn't
  /// connected: nothing went to the server.
  tailscaleAlwaysNotConnected,

  /// Its server is set to Always use Tailscale, which this build lacks.
  tailscaleAlwaysNotInBuild,

  /// Its server is set to Always use Tailscale, which has no route to its
  /// address.
  tailscaleAlwaysNoRoute,

  /// Its server's device turned this one away on the tailnet.
  tailscaleNotAllowed,

  /// A list of saved servers could not be read: nothing went to the server.
  savedServersUnread,

  /// A file or an image of the message was not taken: said by its
  /// [FileRefusal] (`fileRefusalOfStoredText`), one of the `fileRefusal…`
  /// strings.
  fileRefused,

  /// The error's own content, as it is.
  serverText,

  /// No content: the banner's fixed sentence, "An error occurred while
  /// generating this response.", which has no app string.
  generic,
}

/// What the banner says for [error]: a known failure in the app's words,
/// else the error's content, else that an error occurred.
///
/// Why it failed decides, where that is stored. An older answer, and a reason
/// a newer version stored, are read from the text.
AssistantErrorWording assistantErrorWording(ChatMessageError error) {
  final content = error.content;
  switch (error.failure?.known) {
    case AnswerErrorCode.toolsUnsupported:
      return AssistantErrorWording.directModelToolsUnsupported;
    case AnswerErrorCode.tooManyImages:
      return AssistantErrorWording.directModelTooManyImages;
    case _?:
      return AssistantErrorWording.failure;
    case null:
      break;
  }
  if (isDirectToolsUnsupportedError(content)) {
    return AssistantErrorWording.directModelToolsUnsupported;
  }
  if (isDirectTooManyImagesError(content)) {
    return AssistantErrorWording.directModelTooManyImages;
  }
  if (isDirectToolLoopNoAnswerError(content)) {
    return AssistantErrorWording.directToolLoopNoAnswer;
  }
  if (isHeldReplyUnresolvedError(content)) {
    return AssistantErrorWording.heldReplyStillRunning;
  }
  if (isMessageNotSentError(content)) {
    return AssistantErrorWording.channelSendError;
  }
  if (isSettingsUnreadError(content)) {
    return AssistantErrorWording.settingsUnread;
  }
  if (isTailscaleNotConnectedError(content)) {
    return AssistantErrorWording.tailscaleAlwaysNotConnected;
  }
  if (isTailscaleNotInBuildError(content)) {
    return AssistantErrorWording.tailscaleAlwaysNotInBuild;
  }
  if (isTailscaleNoRouteError(content)) {
    return AssistantErrorWording.tailscaleAlwaysNoRoute;
  }
  if (isTailscaleNotAllowedError(content)) {
    return AssistantErrorWording.tailscaleNotAllowed;
  }
  if (isSavedServersUnreadError(content)) {
    return AssistantErrorWording.savedServersUnread;
  }
  if (fileRefusalOfStoredText(content) != null) {
    return AssistantErrorWording.fileRefused;
  }
  switch (error.relay) {
    case TetherRelayFailure.interrupted:
      return AssistantErrorWording.tetherRelayInterrupted;
    case TetherRelayFailure.unavailable:
      return AssistantErrorWording.tetherRelayUnavailable;
    case TetherRelayFailure.busy:
      return AssistantErrorWording.tetherRelayBusy;
    case null:
      break;
  }
  if (isReplyStillRunningError(content)) {
    return AssistantErrorWording.chatDataControlsResponseRunning;
  }
  return content != null && content.isNotEmpty
      ? AssistantErrorWording.serverText
      : AssistantErrorWording.generic;
}

/// Whether an answer's shown [content] reads as an error, which names its
/// Regenerate button Retry even when the answer stored no error. Only its own
/// words count: a tool, a code run or a thought in it may have met an error,
/// also one the answer was cut off in.
bool assistantContentLooksLikeError(String content) =>
    _namesAnError(content) &&
    _namesAnError(
      dropUnterminatedSemanticDetails(stripRenderedSemanticDetails(content)),
    );

bool _namesAnError(String text) =>
    text.contains('⚠️') ||
    text.contains('Error') ||
    text.contains('timeout') ||
    text.contains('retry options');

/// The answers [message]'s version pager steps through, as indexes into its
/// `versions` with -1 for the message itself, oldest first, while
/// [activeVersionIndex] is on screen (-1 for the message). In a comparison
/// that is the shown column's own answers only: the other columns are
/// reached by their tabs. Empty without versions; [group] is
/// `ChatComparisonGroup.fromMessage(message)` when the caller holds it.
List<int> assistantVersionPagerIndices(
  ChatMessage message, {
  required int activeVersionIndex,
  ChatComparisonGroup? group,
}) {
  if (message.versions.isEmpty) return const <int>[];
  final resolved = group ?? ChatComparisonGroup.fromMessage(message);
  if (resolved.isComparison) {
    final activeId =
        activeVersionIndex >= 0 && activeVersionIndex < message.versions.length
        ? message.versions[activeVersionIndex].id
        : message.id;
    final slot = resolved.slots.firstWhere(
      (candidate) => candidate.answers.any((a) => a.messageId == activeId),
    );
    return [for (final answer in slot.answers) answer.versionIndex ?? -1];
  }
  return [for (var i = 0; i < message.versions.length; i += 1) i, -1];
}

/// Where [activeVersionIndex] stands among the pager's [indices]: the last
/// one when it is not among them.
int assistantVersionPagerPosition(List<int> indices, int activeVersionIndex) {
  final position = indices.indexOf(activeVersionIndex);
  return position < 0 ? indices.length - 1 : position;
}

/// Whether a running answer's footer says "Thinking…": only while the reply
/// has nothing else on screen. Text, a visible status row, files, or code
/// runs each say more than the label would, and a streamed reasoning block
/// arrives as content with its own "Thinking…" header.
/// [hasStreamedContent] says text has streamed in that [message] does not
/// hold yet.
bool assistantShowsThinkingLabel({
  required ChatMessage message,
  required bool hasStreamedContent,
}) {
  if (hasStreamedContent || message.content.trim().isNotEmpty) return false;
  if (message.statusHistory.any((update) => update.hidden != true)) {
    return false;
  }
  if (message.files?.isNotEmpty ?? false) return false;
  if (message.codeExecutions.isNotEmpty) return false;
  return true;
}
