import 'package:freezed_annotation/freezed_annotation.dart';

import 'settings.dart' show QuickPillOption;

part 'composer.freezed.dart';
part 'composer.g.dart';

/// A tool the server offers for a turn.
@freezed
abstract class ToolSummary with _$ToolSummary {
  const factory ToolSummary({
    required String id,
    required String name,
    String? description,

    /// One of the user's own devices offers it through Tether, so the menu
    /// lists it under Your Devices.
    @Default(false) bool device,

    /// It wants a sign-in of the user's own, and has none: switching it on
    /// is `composer.beginToolSignIn`, and it is on once that is done. A turn
    /// can name it all the same: the server answers without it, and says in
    /// the answer that it could not reach it.
    @Default(false) bool needsSignIn,

    /// The user is signed in to it themselves: `composer.signOutTool` ends
    /// that.
    @Default(false) bool signedIn,
  }) = _ToolSummary;

  factory ToolSummary.fromJson(Map<String, dynamic> json) =>
      _$ToolSummaryFromJson(json);
}

/// Params for `composer.beginToolSignIn` and `composer.signOutTool`: the
/// tool ([ToolSummary.id]).
@freezed
abstract class ToolSignInStart with _$ToolSignInStart {
  const factory ToolSignInStart({required String toolId}) = _ToolSignInStart;

  factory ToolSignInStart.fromJson(Map<String, dynamic> json) =>
      _$ToolSignInStartFromJson(json);
}

/// Reply to `composer.beginToolSignIn`.
@freezed
abstract class ToolSignInStarted with _$ToolSignInStarted {
  const factory ToolSignInStarted({
    /// This sign-in's own name, for `composer.cancelToolSignIn`: another to
    /// the same tool has the same [callbackPrefix].
    required String attemptId,

    /// The first page of the tool's own sign-in site.
    required String approvalUrl,

    /// The address whose navigation the window catches instead of loading
    /// it, its query aside.
    required String callbackPrefix,
  }) = _ToolSignInStarted;

  factory ToolSignInStarted.fromJson(Map<String, dynamic> json) =>
      _$ToolSignInStartedFromJson(json);
}

/// Params for `composer.cancelToolSignIn`.
@freezed
abstract class ToolSignInCancel with _$ToolSignInCancel {
  const factory ToolSignInCancel({required String attemptId}) =
      _ToolSignInCancel;

  factory ToolSignInCancel.fromJson(Map<String, dynamic> json) =>
      _$ToolSignInCancelFromJson(json);
}

/// Params for `composer.setTemporary`: the app composer's temporary chat
/// switch turned [on] or off.
@freezed
abstract class ComposerTemporary with _$ComposerTemporary {
  const factory ComposerTemporary({required bool on}) = _ComposerTemporary;

  factory ComposerTemporary.fromJson(Map<String, dynamic> json) =>
      _$ComposerTemporaryFromJson(json);
}

/// What the composer may offer for the next turn.
///
/// Decided by the daemon from the server's permissions and the selected
/// model, the same way the mobile app decides it, so the two front ends
/// offer the same switches for the same account.
@freezed
abstract class ComposerOptions with _$ComposerOptions {
  const factory ComposerOptions({
    /// The model display name or native Hermes bot title, already shortened
    /// for the localized composer hint. A blank bot title falls back to the
    /// model. Absent without a known model or when the addressed chat or
    /// model could not be resolved. Independent of showModelNameInComposer.
    /// Refresh on models.changed and chats.changed. settings.changed only
    /// affects whether to use this name.
    String? placeholderName,

    @Default(false) bool webSearch,
    @Default(false) bool imageGeneration,
    @Default(<ToolSummary>[]) List<ToolSummary> tools,

    /// The MCP servers the app talks to itself, as tools with the id
    /// `local_mcp:<server id>`. Offered instead of [tools] when the
    /// model is a direct connection's: the server's tools run on the
    /// server, and a direct model never reaches it.
    @Default(<ToolSummary>[]) List<ToolSummary> mcpTools,

    /// What a message to this model can't have beside [mcpTools]: `webSearch`, where
    /// its provider does the search, and `imageGeneration`. While one of these is on, the
    /// servers that were turned on rest: they show as off, with why, and don't go with a
    /// message. They stay chosen. Turning one on turns these off.
    @Default(<String>[]) List<String> mcpRestsBeside,

    /// Open WebUI's toggle filters (the server's `toggle` functions), as
    /// mobile's + panel lists them under Filters.
    @Default(<ToolSummary>[]) List<ToolSummary> filters,

    /// The [filters] the selected model turns on by itself (the core's
    /// `defaultFilterIdsForModel`): where a new message's filters start.
    @Default(<String>[]) List<String> filterDefaults,

    /// The + menu offers the code interpreter: the core's
    /// `codeInterpreterOfferProvider` with nothing chosen yet. Off for a
    /// turn that never reaches an Open WebUI server.
    @Default(false) bool codeInterpreter,

    /// Why the code interpreter cannot run for the selected model, as the
    /// core's `CodeInterpreterBlock` names it (`unsupportedEngine`,
    /// `serverDisabled`, ...); null when it can.
    String? codeInterpreterBlock,

    /// What the + menu may attach for the selected model, as mobile's
    /// `_overflowAttachmentAvailability` decides it. What is dropped, pasted or
    /// shared goes by it as well. Files a message has already still go.
    @Default(AttachmentAvailability()) AttachmentAvailability attachments,

    /// `$` lists Open WebUI skills: an Open WebUI account, and a model
    /// that is not Hermes, LibreChat or an on-device Direct one.
    @Default(false) bool skills,

    /// A message may carry context (notes, knowledge bases, their files and
    /// web pages): where an Open WebUI account is signed in and the send
    /// takes context (the core's `chatSendTakesContext`): not for a Hermes or
    /// LibreChat model, nor a Direct (or Apple) model on this computer. What
    /// may still be added is [attachments]' to say.
    @Default(false) bool context,

    /// `#` includes notes: the account's notes feature is on.
    @Default(false) bool notes,

    /// `@` lists the server's users and channels besides the models.
    @Default(false) bool mentions,

    /// The selected model is Hermes on a Desktop Gateway, in a new chat or a
    /// Hermes session's own: a message typed while it answers goes to the
    /// running turn (`turns.steer`). In an Open WebUI chat it is queued.
    @Default(false) bool steer,

    /// The gateway can also redirect a running turn (`turns.steer` with
    /// `redirect`): where [steer] is, on a Desktop Gateway of contract 4 or
    /// later.
    @Default(false) bool redirect,

    /// `@` completes the gateway's paths and references
    /// (`hermes.completePath`) instead of naming a model.
    @Default(false) bool hermesPaths,

    /// The Hermes connection in use is a Desktop Gateway that takes files
    /// (the core's `hermesGatewayTakesFiles`): a message to Hermes carries
    /// its files and images to the gateway, through
    /// [ConduitHttpRoutes.hermesFiles], never to Open WebUI. Whatever model
    /// is selected: a Hermes agent named with `@` goes there too. False
    /// for the API server and an older gateway, which take no files here;
    /// null while the gateway has not said (not reached yet, or a model
    /// whose options do not wait for it): ask again.
    bool? hermesFiles,

    /// Where files attached now go for the next message, as the core decides
    /// it for this chat and model (`attachmentRouteForChat`): the composer
    /// sends a file where this says, or holds it, or refuses it with the
    /// reason given, and keeps no rule of its own. Null while not known.
    AttachmentRouteDto? attachmentRoute,

    /// What one message to the model may carry, with
    /// [AttachmentRouteDto.destination] `device` (a Direct or Apple model):
    /// the core's `directAttachmentLimits`.
    DirectAttachmentLimitsDto? directLimits,

    /// Image extensions (with the dot, lower case) the composer turns into a
    /// JPEG before uploading, as mobile does: HEIC, RAW and BMP (the core's
    /// `alwaysConvertImageFormats`).
    @Default(<String>[]) List<String> imageConversions,

    /// "Compare Models" may send one message to two models: an Open WebUI
    /// account that may, and its model, a stored chat, and the Advanced setting
    /// on, as the core's `comparisonCommandAvailableProvider` decides. It says
    /// whether the command shows; what was chosen goes by [comparedAnswer].
    @Default(false) bool compareModels,

    /// Models chosen to answer beside this one may do so (the core's
    /// `comparisonAnswersFor`), also with Advanced off, which only hides the
    /// command. If not, the first one answers, and the composer says so.
    @Default(false) bool comparedAnswer,

    /// The quick pills Settings › Chats chose that this model can turn on,
    /// in their order (the core's `composerQuickPills`, as mobile's composer
    /// draws them); none outside Open WebUI.
    @Default(<QuickPillOption>[]) List<QuickPillOption> quickPills,

    /// A voice call can start with the selected model: the core's
    /// `voiceCallEligibilityProvider`, the phone's admission. A model is
    /// chosen, and it is Hermes while its connection is usable (a Hermes
    /// chat's call is a Standard one on the desktop), an on-device Direct
    /// model while its connection is there, or else a signed-in Open WebUI
    /// account's. The composer's call button and Start Voice Call follow it.
    @Default(false) bool voiceCall,

    /// False where the Open WebUI account may not call its models. A call
    /// that cannot start for another reason ([voiceCall]) leaves this true:
    /// a composer that says why keeps its button.
    @Default(true) bool voiceCallAllowed,

    /// False where the Open WebUI account may not dictate to its models: no
    /// microphone then, though this device could listen itself.
    @Default(true) bool dictation,

    /// Whose Auto-Send sends a finished dictation here (the core's
    /// `accountAutoSendCounts`): the Open WebUI account's
    /// (`InterfaceSettingsDto.speechAutoSend`), or with false this device's
    /// (`AppSettingsDto.voiceAutoSendFinal`). Null while not known: nothing is
    /// sent then.
    bool? accountAutoSend,

    /// The chat talks to a coding agent (Open WebUI 0.13.1 and later): the
    /// selected model is one, or the chat was started with one or has a
    /// reply from one (core's `chatUsesTerminalAgent`). Open WebUI answers an
    /// agent only with a new message at the end of the chat, so Regenerate,
    /// Retry, Edit and Compare Models are not offered.
    @Default(false) bool agentChat,

    /// The selected model has a reasoning-effort control of its own (a
    /// coding agent's, or a `model_controls` entry: `models.controls`), which
    /// takes the place of the app's Reasoning Effort.
    @Default(false) bool ownEffortControl,

    /// The account keeps a new chat on this model, so it goes in the folder
    /// it is sent with. False where chats have none: one kept on this device,
    /// a Hermes or a LibreChat one, and for a chat that is open already.
    @Default(false) bool chatInFolder,

    /// The machine the chat's turns run on whatever the account selects, so the
    /// Terminal section offers no other: a coding agent's own, or the one that the
    /// chat's folder holds every chat in it to (Open WebUI 0.13.5). Null where a
    /// terminal can be chosen, as in a new chat in which an agent was only picked.
    FolderTerminal? folderTerminal,

    /// The terminal the saved chat is on where each chat has its own (Open WebUI
    /// 0.13.4 and later): the Terminal section ticks it, and `terminal.select` from
    /// the chat changes that chat's alone. Null where `terminal.servers` says it
    /// for all: in a new chat, on an older server, and under [folderTerminal].
    ChatTerminal? chatTerminal,
  }) = _ComposerOptions;

  factory ComposerOptions.fromJson(Map<String, dynamic> json) =>
      _$ComposerOptionsFromJson(json);
}

/// Params for `composer.options`: the chat the composer is for. Nothing set
/// answers for a new chat.
@freezed
abstract class ComposerOptionsQuery with _$ComposerOptionsQuery {
  const factory ComposerOptionsQuery({
    /// The open chat; null for a new one.
    String? chatId,

    /// The model the composer shows, which the next turn goes to; null for
    /// the account's selection.
    String? modelId,

    /// The folder a new chat is started in ("New Chat in Folder"); an open
    /// chat's own folder is used instead.
    String? folderId,

    /// The window's own temporary switch for a new chat, which decides with
    /// the model whether its message is refused, and its files with it
    /// ([ComposerOptions.attachmentRoute]). Null for the app's own.
    bool? temporary,
  }) = _ComposerOptionsQuery;

  factory ComposerOptionsQuery.fromJson(Map<String, dynamic> json) =>
      _$ComposerOptionsQueryFromJson(json);
}

/// Params for `composer.comparison`.
@freezed
abstract class ComparisonQuery with _$ComparisonQuery {
  const factory ComparisonQuery({
    /// The open chat; null for a new one.
    String? chatId,

    /// The models chosen, in their order.
    @Default(<String>[]) List<String> models,

    /// The chat is the one the app has open, sent with its composer's switches
    /// and, while new, its settings (`SendTurn.openChat`): a switch that is off
    /// there names no model. Without it the window goes by its own switches. A
    /// host with an open chat of its own sends that chat so either way: say it
    /// for that one.
    @Default(false) bool openChat,

    /// A new chat's own settings, as it would be sent with
    /// (`SendTurn.chatParams`). Not read for a stored chat. With [openChat]
    /// and none here, the ones that chat keeps.
    Map<String, dynamic>? chatParams,
  }) = _ComparisonQuery;

  factory ComparisonQuery.fromJson(Map<String, dynamic> json) =>
      _$ComparisonQueryFromJson(json);
}

/// Reply to `composer.comparison` (the core's `comparisonFeatures`): the models
/// that use a switch of the composer once it is on, while others of the
/// comparison don't. Empty: no difference to tell, as all of them do, none can,
/// or it isn't known.
@freezed
abstract class ComparisonFeaturesDto with _$ComparisonFeaturesDto {
  const factory ComparisonFeaturesDto({
    @Default(<String>[]) List<String> webSearch,
    @Default(<String>[]) List<String> images,
  }) = _ComparisonFeaturesDto;

  factory ComparisonFeaturesDto.fromJson(Map<String, dynamic> json) =>
      _$ComparisonFeaturesDtoFromJson(json);
}

/// The terminal a chat is on ([ComposerOptions.chatTerminal]).
@freezed
abstract class ChatTerminal with _$ChatTerminal {
  const factory ChatTerminal({
    /// As `terminal.select` names it; null for none, and for one that the account
    /// can't use or that is gone: its turns name none then.
    String? id,
  }) = _ChatTerminal;

  factory ChatTerminal.fromJson(Map<String, dynamic> json) =>
      _$ChatTerminalFromJson(json);
}

/// The one machine a chat's turns run on: the one its folder fixes, or its coding
/// agent's own.
@freezed
abstract class FolderTerminal with _$FolderTerminal {
  const factory FolderTerminal({
    /// The terminal (as `terminal.select` names it) the chat runs on; null
    /// when the account cannot use the machine, so its turns run on none.
    String? id,

    /// The machine's name, else its id.
    required String name,

    /// It is the coding agent's own, whatever the folder fixes: say that the agent
    /// runs there, and not that the folder allows no other.
    @Default(false) bool ofAgent,
  }) = _FolderTerminal;

  factory FolderTerminal.fromJson(Map<String, dynamic> json) =>
      _$FolderTerminalFromJson(json);
}

/// A knowledge base, as the `#` menu lists it.
@freezed
abstract class KnowledgeSummary with _$KnowledgeSummary {
  const factory KnowledgeSummary({
    required String id,
    required String name,
    String? description,
  }) = _KnowledgeSummary;

  factory KnowledgeSummary.fromJson(Map<String, dynamic> json) =>
      _$KnowledgeSummaryFromJson(json);
}

/// Params for `composer.knowledge`.
@freezed
abstract class KnowledgeQuery with _$KnowledgeQuery {
  const factory KnowledgeQuery({
    @Default('') String query,

    /// One-based for a picker with its own pages. Omit for the # menu.
    int? page,
  }) = _KnowledgeQuery;

  factory KnowledgeQuery.fromJson(Map<String, dynamic> json) =>
      _$KnowledgeQueryFromJson(json);
}

/// Reply to `composer.knowledge`.
@freezed
abstract class KnowledgeList with _$KnowledgeList {
  const factory KnowledgeList({
    @Default(<KnowledgeSummary>[]) List<KnowledgeSummary> items,

    /// Matching collections across all pages, for a paged request.
    int? total,
  }) = _KnowledgeList;

  factory KnowledgeList.fromJson(Map<String, dynamic> json) =>
      _$KnowledgeListFromJson(json);
}

/// Which attachment kinds the + menu offers for the selected model.
///
/// Mobile's table (`_overflowAttachmentAvailability`): Open WebUI takes
/// every kind but MCP content; a Direct model takes files, images and, with
/// an enabled MCP server, MCP content; Hermes takes files, and images when
/// the server reads them; LibreChat files and images.
/// Where a message's files go (the core's `AttachmentRoute`).
///
/// [destination]: `openWebUi` (uploaded to the signed-in server, `/upload`),
/// `hermes` (held for the Hermes gateway, `/hermes-files`), `device` (held on
/// this computer and carried by the model's own request, `/direct-files`),
/// `libreChat` (the LibreChat account's server), `pending` (keep the bytes,
/// send nowhere yet) or `refused`. [refusal] (`hermesNotItsOwnChat`,
/// `hermesTakesNoFiles`) or [sendRefusal] (the core's `ChatSendRefusal`,
/// when the message itself would be refused) says why.
@freezed
abstract class AttachmentRouteDto with _$AttachmentRouteDto {
  const factory AttachmentRouteDto({
    required String destination,
    String? refusal,
    String? sendRefusal,
  }) = _AttachmentRouteDto;

  factory AttachmentRouteDto.fromJson(Map<String, dynamic> json) =>
      _$AttachmentRouteDtoFromJson(json);
}

/// What one message to a Direct (or Apple) model may carry (the core's
/// `DirectAttachmentLimits`). [documentExtensions] are without the dot.
@freezed
abstract class DirectAttachmentLimitsDto with _$DirectAttachmentLimitsDto {
  const factory DirectAttachmentLimitsDto({
    required bool images,
    required bool pdf,
    required int maxImages,
    required int maxDocuments,
    required int maxDocumentBytes,
    required int maxPdfBytesTotal,
    required int maxImageBytesTotal,
    @Default(<String>[]) List<String> documentExtensions,
  }) = _DirectAttachmentLimitsDto;

  factory DirectAttachmentLimitsDto.fromJson(Map<String, dynamic> json) =>
      _$DirectAttachmentLimitsDtoFromJson(json);
}

@freezed
abstract class AttachmentAvailability with _$AttachmentAvailability {
  const factory AttachmentAvailability({
    @Default(true) bool files,

    /// Files already on the Open WebUI server (`files.list`).
    @Default(false) bool serverFiles,
    @Default(true) bool images,

    /// A web page's readable text or a YouTube video's transcript
    /// (`context.fetchUrl`).
    @Default(false) bool webPage,

    /// A Direct MCP server's prompts and resources (`mcp.content`).
    @Default(false) bool mcpContent,

    /// `#` lists notes and knowledge bases with their files, which go with
    /// the files' permission. What the message has already still goes
    /// ([ComposerOptions.context]).
    @Default(false) bool notesAndKnowledge,
  }) = _AttachmentAvailability;

  factory AttachmentAvailability.fromJson(Map<String, dynamic> json) =>
      _$AttachmentAvailabilityFromJson(json);
}

/// Params for the composer's searches: `mentions.search`, `skills.search`,
/// `context.search` and `files.list`.
@freezed
abstract class ComposerSearch with _$ComposerSearch {
  const factory ComposerSearch({
    @Default('') String query,

    /// For `skills.search`: asks for the skills on this chat's Open Terminal
    /// alone, each marked [SkillSummary.onTerminal]. A search without it lists
    /// the server's.
    ComposerOptionsQuery? onTerminalOf,
  }) = _ComposerSearch;

  factory ComposerSearch.fromJson(Map<String, dynamic> json) =>
      _$ComposerSearchFromJson(json);
}

/// A user or channel the `@` menu offers.
@freezed
abstract class MentionTarget with _$MentionTarget {
  const factory MentionTarget({
    required String id,
    required String name,

    /// A second line: a user's email, a channel's description.
    String? detail,
  }) = _MentionTarget;

  factory MentionTarget.fromJson(Map<String, dynamic> json) =>
      _$MentionTargetFromJson(json);
}

/// Reply to `mentions.search`.
@freezed
abstract class MentionList with _$MentionList {
  const factory MentionList({
    @Default(<MentionTarget>[]) List<MentionTarget> users,
    @Default(<MentionTarget>[]) List<MentionTarget> channels,
  }) = _MentionList;

  factory MentionList.fromJson(Map<String, dynamic> json) =>
      _$MentionListFromJson(json);
}

/// An Open WebUI skill, as the `$` menu lists it.
@freezed
abstract class SkillSummary with _$SkillSummary {
  const factory SkillSummary({
    required String id,
    required String name,
    String? description,

    /// It is on the chat's Open Terminal, not on the server.
    @Default(false) bool onTerminal,
  }) = _SkillSummary;

  factory SkillSummary.fromJson(Map<String, dynamic> json) =>
      _$SkillSummaryFromJson(json);
}

/// Reply to `skills.search`.
@freezed
abstract class SkillList with _$SkillList {
  const factory SkillList({
    @Default(<SkillSummary>[]) List<SkillSummary> items,
  }) = _SkillList;

  factory SkillList.fromJson(Map<String, dynamic> json) =>
      _$SkillListFromJson(json);
}

/// What a `#` suggestion attaches.
enum ContextSuggestionKind { note, knowledgeBase, knowledgeFile }

/// A `#` suggestion: the core's `ComposerContextSuggestion`.
@freezed
abstract class ContextSuggestion with _$ContextSuggestion {
  const factory ContextSuggestion({
    required ContextSuggestionKind kind,
    required String id,
    required String name,
    String? subtitle,

    /// A knowledge file's base.
    String? collectionName,
  }) = _ContextSuggestion;

  factory ContextSuggestion.fromJson(Map<String, dynamic> json) =>
      _$ContextSuggestionFromJson(json);
}

/// Reply to `context.search`: notes first, then knowledge bases, then
/// knowledge files, up to four of each (the core's per-type cap).
@freezed
abstract class ContextSuggestions with _$ContextSuggestions {
  const factory ContextSuggestions({
    @Default(<ContextSuggestion>[]) List<ContextSuggestion> items,
  }) = _ContextSuggestions;

  factory ContextSuggestions.fromJson(Map<String, dynamic> json) =>
      _$ContextSuggestionsFromJson(json);
}

/// What a context attachment is.
enum ContextAttachmentKind { web, youtube, knowledge, note }

/// Context that goes with a message without being a file: a web page's
/// text, a YouTube transcript, a note, a knowledge file. The core's
/// `ChatContextAttachment`.
@freezed
abstract class ContextAttachmentDto with _$ContextAttachmentDto {
  const factory ContextAttachmentDto({
    required String id,
    required ContextAttachmentKind kind,
    required String name,
    String? url,

    /// A page's readable text or a video's transcript, as the server
    /// extracted it.
    String? content,
    String? collectionName,

    /// A knowledge file's id.
    String? fileId,
  }) = _ContextAttachmentDto;

  factory ContextAttachmentDto.fromJson(Map<String, dynamic> json) =>
      _$ContextAttachmentDtoFromJson(json);
}

/// Params for `context.fetchUrl`.
@freezed
abstract class FetchUrl with _$FetchUrl {
  const factory FetchUrl({required String url}) = _FetchUrl;

  factory FetchUrl.fromJson(Map<String, dynamic> json) =>
      _$FetchUrlFromJson(json);
}

/// Reply to `context.fetchUrl`: the attachment, or why there is none.
@freezed
abstract class FetchedUrl with _$FetchedUrl {
  const factory FetchedUrl({
    ContextAttachmentDto? attachment,

    /// `invalidUrl`, `noContent` (a page with no readable text, a video
    /// with no transcript) or `failed`; null with an attachment.
    String? error,
  }) = _FetchedUrl;

  factory FetchedUrl.fromJson(Map<String, dynamic> json) =>
      _$FetchedUrlFromJson(json);
}

/// A file already on the Open WebUI server, for the server-file picker.
@freezed
abstract class ServerFile with _$ServerFile {
  const factory ServerFile({
    required String id,
    required String name,
    int? size,
    String? contentType,
    int? updatedAtMs,
  }) = _ServerFile;

  factory ServerFile.fromJson(Map<String, dynamic> json) =>
      _$ServerFileFromJson(json);
}

/// Reply to `files.list`.
@freezed
abstract class ServerFileList with _$ServerFileList {
  const factory ServerFileList({
    @Default(<ServerFile>[]) List<ServerFile> items,
  }) = _ServerFileList;

  factory ServerFileList.fromJson(Map<String, dynamic> json) =>
      _$ServerFileListFromJson(json);
}

/// What a mention stands for.
enum MentionKind { entity, skill }

/// A mention in a message: the core's `ComposerMention`. For a channel and a
/// model on Open WebUI's server, the daemon turns the text into its wire format
/// (`<@U:id|Name>`, `<$id|Name>`) with the core's tracker.
@freezed
abstract class ComposerMentionDto with _$ComposerMentionDto {
  const factory ComposerMentionDto({
    /// UTF-16 offsets into the message text, [end] exclusive.
    required int start,
    required int end,
    required String id,
    required String label,

    /// `M` a model, `U` a user, `C` a channel.
    @Default('M') String idType,
    @Default(MentionKind.entity) MentionKind kind,
  }) = _ComposerMentionDto;

  factory ComposerMentionDto.fromJson(Map<String, dynamic> json) =>
      _$ComposerMentionDtoFromJson(json);
}

/// Payload of `composer.insertText`: words the core gives a chat's
/// composer: text Hermes prefills. (A message kept back when the user
/// declined a model switch stays in the chat, never in the composer.)
@freezed
abstract class ComposerInsertText with _$ComposerInsertText {
  const factory ComposerInsertText({
    required String chatId,
    required String text,
  }) = _ComposerInsertText;

  factory ComposerInsertText.fromJson(Map<String, dynamic> json) =>
      _$ComposerInsertTextFromJson(json);
}
