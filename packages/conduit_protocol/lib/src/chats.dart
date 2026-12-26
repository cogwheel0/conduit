import 'package:freezed_annotation/freezed_annotation.dart';

import 'answer_presentation.dart';
import 'blocks.dart';
import 'hermes.dart';
import 'shared_links.dart';
import 'terminal.dart';

part 'chats.freezed.dart';
part 'chats.g.dart';

/// A conversation as the sidebar shows it.
///
/// Deliberately without messages. The sidebar renders hundreds of these and
/// needs none of the transcript; sending it would make opening the app
/// proportional to total history rather than to what is on screen.
@freezed
abstract class ChatSummary with _$ChatSummary {
  const factory ChatSummary({
    required String id,
    required String title,
    required int updatedAtMs,
    @Default(false) bool pinned,
    @Default(false) bool archived,
    String? folderId,
    String? model,
    @Default(<String>[]) List<String> tags,

    /// Whether this chat has a public share link.
    @Default(false) bool shared,

    /// Another user's chat, reached through a folder shared with this
    /// account: it can be read, and every write to it is refused by the
    /// server, so a window offers no composer, follow-ups, edit, regenerate
    /// or rating (issue #710).
    @Default(false) bool readOnly,

    /// Something arrived since the account last read it, or it was marked
    /// unread (the core's `isConversationUnread`). Never true while the chat
    /// is answering; a window draws no dot on the chat it shows.
    @Default(false) bool unread,

    /// Kept on this device only: a Direct or Apple chat with no account
    /// behind it (the core's `isDirectLocalConversation`), which a list
    /// marks "On device".
    @Default(false) bool onDevice,

    /// An answer is being written in it: a turn this host's turns run, or a
    /// chat the core lists as answering (`answeringChatIdsProvider`): an
    /// Open WebUI chat as its server reports it or as the app marked it on
    /// sending, a LibreChat reply the app runs or its server lists, and a
    /// Direct, Apple or Hermes turn the app runs. A LibreChat chat its
    /// server lists may be paused on an approval the app cannot see, and
    /// shows as answering. `chats.changed` is announced again when it
    /// starts or stops.
    @Default(false) bool answering,

    /// It waits for the user to approve a tool call: an Open WebUI chat as
    /// its server reports it, or a LibreChat reply the app runs that paused
    /// on one. A Direct or Apple tool approval is not listed; its chat shows
    /// as answering. `chats.changed` is announced again when that changes.
    @Default(false) bool awaitingApproval,

    /// What its menus offer (the sidebar's context menu, the Chat menu), by
    /// the core's rule for the chat's backend: an Open WebUI chat, a
    /// LibreChat one, an on-device Direct one.
    @Default(ChatMenuAbilities()) ChatMenuAbilities menu,
  }) = _ChatSummary;

  factory ChatSummary.fromJson(Map<String, dynamic> json) =>
      _$ChatSummaryFromJson(json);
}

/// What a listed chat's menus offer, from the core's `chatMenuAvailability`
/// (the phone's conversation menu rules), as loaded when it was listed: a
/// permission still loading reads as not allowed, and the list is sent
/// again once it loads. A window leaves out what is false.
@freezed
abstract class ChatMenuAbilities with _$ChatMenuAbilities {
  const factory ChatMenuAbilities({
    /// Share Chat… (a LibreChat chat where its server allows links).
    @Default(false) bool share,

    /// Duplicate Chat (a LibreChat chat, while online).
    @Default(false) bool duplicate,

    /// Move To a folder (an Open WebUI chat, folders on).
    @Default(false) bool move,

    /// Mark as Unread or Read (an Open WebUI chat).
    @Default(false) bool markUnread,

    /// Generate Title (a chat the server holds).
    @Default(false) bool generateTitle,

    /// Export as a JSON backup or a Markdown transcript.
    @Default(false) bool export,

    /// Tags… (an Open WebUI chat the server holds).
    @Default(false) bool tags,

    /// Delete, wherever a chat can be deleted: the menu, a swipe, a key, a
    /// selection, the archive. False for another user's chat, and where the
    /// Open WebUI account may not delete chats (its server refuses it).
    @Default(false) bool delete,
  }) = _ChatMenuAbilities;

  factory ChatMenuAbilities.fromJson(Map<String, dynamic> json) =>
      _$ChatMenuAbilitiesFromJson(json);
}

/// A folder as the sidebar shows it.
///
/// No member list: a chat names its folder through
/// [ChatSummary.folderId], and carrying the relation both ways would give
/// the renderer two answers to disagree about.
@freezed
abstract class FolderSummary with _$FolderSummary {
  const factory FolderSummary({
    required String id,
    required String name,

    /// Folders nest. Null is the top level.
    String? parentId,

    /// Whether the account last left it open, which is where a new window
    /// should start. `folders.setExpanded` changes it; on a phone it is what
    /// the phone's sidebar shows now.
    @Default(false) bool expanded,

    /// Owned by another user and shared with this account (issue #710). Its
    /// chats are listed by `chats.folder` only, never by `chats.list`, and
    /// another user's chat in it is [ChatSummary.readOnly].
    @Default(false) bool shared,

    /// The display name of a [shared] folder's owner.
    String? ownerName,

    /// Whether chats may be put in it: always for the account's own folders,
    /// and for a [shared] one only with a write grant.
    @Default(true) bool canWrite,

    /// Its icon as the sidebar draws it (an emoji), from the folder's
    /// settings; null draws the plain folder.
    String? icon,
  }) = _FolderSummary;

  factory FolderSummary.fromJson(Map<String, dynamic> json) =>
      _$FolderSummaryFromJson(json);
}

/// Reply to `chats.list`.
@freezed
abstract class ChatList with _$ChatList {
  const factory ChatList({
    @Default(<ChatSummary>[]) List<ChatSummary> chats,

    /// Whether `chats.loadMore` would return anything.
    @Default(false) bool hasMore,

    /// Archived chats are counted even when they are not loaded, so the
    /// sidebar can offer the section without paging them in first.
    @Default(0) int archivedCount,

    /// Whether archived chats are currently included in [chats].
    ///
    /// They are paged separately and off by default: most people never
    /// open the section, and loading it for everyone would make the list
    /// proportional to everything ever archived.
    @Default(false) bool archivedVisible,

    @Default(<FolderSummary>[]) List<FolderSummary> folders,

    /// Whether `chats.markAllRead` can be done: the account in charge keeps
    /// its chats' read state where it can be set (a LibreChat account's and
    /// on-device chats here; an Open WebUI server from 0.11.0). Wider than
    /// `ChatMenuAbilities.markUnread`, which an unread mark needs a server
    /// to keep.
    @Default(false) bool markAllRead,

    /// Whether folders can be made here: an Open WebUI account whose
    /// server has the folders feature on. Without one, `folders.create`
    /// is refused, so the sidebar does not offer New Folder.
    @Default(true) bool foldersEnabled,
  }) = _ChatList;

  factory ChatList.fromJson(Map<String, dynamic> json) =>
      _$ChatListFromJson(json);
}

/// One message, flattened for rendering.
///
/// An assistant message carries its [blocks], parsed once in the daemon:
/// the renderer draws those and keeps [content] for copying and search.
@freezed
abstract class ChatMessageDto with _$ChatMessageDto {
  const factory ChatMessageDto({
    required String id,
    required String role,
    required String content,
    required int timestampMs,
    String? model,

    /// The stored model name, independent of the current catalog.
    String? modelName,

    /// Current assistant rows only. Absent means no footer actions.
    AnswerPresentationDto? answer,

    /// The links in this answer are its Open WebUI server's (the core's
    /// `answerLinksAreOpenWebUi`): one to a channel there is asked about with
    /// `channels.resolveLink`. In any other answer a link is a web link. A
    /// version, and an answer being written, say it for themselves
    /// ([ChatMessageVersionDto.openWebUiLinks], [TurnBlocks.openWebUiLinks]).
    @Default(false) bool openWebUiLinks,

    /// Enabled question actions in menu order (edit, copy, delete). Ignore
    /// unknown ids. Absent or empty means no actions.
    List<String>? questionActions,

    /// True while the daemon is still appending to [content].
    @Default(false) bool streaming,

    /// Set when the turn failed; localized in the UI like every other code.
    String? errorCode,

    /// Earlier answers to the same prompt, oldest first. Regeneration
    /// creates a sibling on the server and leaves the prior answer in place.
    @Default(<ChatMessageVersionDto>[]) List<ChatMessageVersionDto> versions,

    /// What the answer drew on -- web results, files, a knowledge base --
    /// then the sources of earlier answers it cites (Open WebUI numbers
    /// sources across a chat), in the order its `conduit-cite:` links count
    /// them.
    @Default(<ChatSourceDto>[]) List<ChatSourceDto> sources,

    /// Tokens and timing, when the provider reported them.
    ChatUsageDto? usage,

    /// The user's thumb: 1 up, -1 down, null unrated.
    int? rating,

    /// What was attached to a question, or generated with an answer.
    @Default(<ChatFileDto>[]) List<ChatFileDto> files,

    /// An assistant message, ready to draw: files, status, content,
    /// error, code executions, sources and follow-ups, in the order
    /// [MessageBlockKind] gives. Empty for the user's messages.
    @Default(<MessageBlockDto>[]) List<MessageBlockDto> blocks,

    /// An assistant message's artifacts, in order; empty for the user's
    /// messages and for answers without any.
    @Default(<ArtifactDto>[]) List<ArtifactDto> artifacts,

    /// The message this one answers or follows; null for the first.
    String? parentId,

    /// The model column (Open WebUI's `modelIdx`) of an answer whose
    /// question more than one model answered (Compare Models); null for an
    /// ordinary answer.
    int? slot,

    /// The merged response saved on this answer (Merge Responses), when it
    /// has one.
    String? merged,

    /// The answer failed on the reasoning effort the chat or the picker sent
    /// it, and a retry without one would go out differently (the core's
    /// `isReasoningEffortRejection`): Retry Without Reasoning Effort applies.
    @Default(false) bool retryWithoutEffort,

    /// When the question was answered by more than one model: each column,
    /// in order, with its answers (this message and its [versions] by id).
    /// Empty for an ordinary answer, whose versions are regenerations.
    @Default(<ComparisonSlotDto>[]) List<ComparisonSlotDto> comparison,

    /// Of [comparison]'s answers, those a merge may read: finished, without
    /// an error, with text. The current answer of each column, as the core
    /// picks them.
    @Default(<String>[]) List<String> mergeableIds,

    /// This message and its versions in server order, for the version
    /// counter. Empty without versions.
    @Default(<String>[]) List<String> siblingIds,

    /// An assistant answer whose request is waiting to go out: sent while
    /// offline, or retried after failing. Null once it has gone (or for
    /// any other message).
    QueuedCompletionDto? queued,

    /// A question the server holds until a reply still running in the chat
    /// ends, and answers then (Open WebUI 0.13.4). False for any other
    /// message.
    @Default(false) bool held,

    /// Open WebUI's summary of the messages before this one: the chat was
    /// compacted here, and requests send the summary in their place. Plain
    /// text written by the model; null where the chat was not compacted.
    String? contextSummary,

    /// Set on a message Open WebUI's server wrote into the chat itself (a
    /// background sub-agent's report, a timer that fired, a message another
    /// chat sent): what hosts draw in place of the user's bubble, one row
    /// each, at the top of the reply under it (the message whose [parentId]
    /// is this one), or where the bubble was while it has none. Hosts offer
    /// no action on such a message. Empty for every other message.
    @Default(<ServerWrittenRowDto>[]) List<ServerWrittenRowDto> serverRows,

    /// The kind of a message Open WebUI's server wrote, whether or not its
    /// text reads as [serverRows]: hosts never draw it as the user's turn or
    /// offer it an action, and it stays inside the answer it sits in. Null
    /// for every other message.
    ServerWrittenKind? serverWritten,

    /// The transcript draws no row of its own for this message, as the
    /// core's row rule decides: an answer a Regenerate is replacing, and a
    /// restored Hermes decision, whose card shows over the composer. It
    /// neither breaks a grouped response nor carries that response's header
    /// or action bar. It is still sent, so frames that name it stay known.
    /// A replaced answer is hidden until the new one is stored, which keeps
    /// it among the new one's versions, and shows again if the Regenerate
    /// gives up; on a Direct connection the new answer takes over its id as
    /// it starts. False for the user's messages.
    @Default(false) bool hidden,

    /// On the part owning its answer's action row: every part it acts on.
    List<String>? answerParts,

    /// On an answer: the message Regenerate, Regenerate With and Retry name
    /// (`turns.regenerate`) to write it again whole. It is the first of its
    /// [answerParts] after the last [serverWritten] message above it, which
    /// stays. Null for this message itself. A comparison's column names its
    /// own answer.
    String? regenerateFrom,
  }) = _ChatMessageDto;

  factory ChatMessageDto.fromJson(Map<String, dynamic> json) =>
      _$ChatMessageDtoFromJson(json);
}

/// One model's column of a Compare Models answer.
@freezed
abstract class ComparisonSlotDto with _$ComparisonSlotDto {
  const factory ComparisonSlotDto({
    /// Open WebUI's `modelIdx`.
    required int index,

    /// The column's answers, oldest first: regenerating one column adds to
    /// its own. The last is the one it shows.
    @Default(<String>[]) List<String> answerIds,

    /// The model that answered, by id.
    String? model,
  }) = _ComparisonSlotDto;

  factory ComparisonSlotDto.fromJson(Map<String, dynamic> json) =>
      _$ComparisonSlotDtoFromJson(json);
}

/// One source an answer cites.
///
/// Already reduced to what the renderer shows: Open WebUI's source records
/// are nested several ways depending on where they came from, and deciding
/// which field is the name happens once, in the core, for both apps.
@freezed
abstract class ChatSourceDto with _$ChatSourceDto {
  const factory ChatSourceDto({
    required String label,

    /// Only when there is a real http(s) address to open.
    String? url,
    String? snippet,

    /// What an inline citation reads: the source's site, shortened as the
    /// mobile app shortens it. Absent from older daemons; hosts then use
    /// the number.
    String? inlineLabel,

    /// What an inline citation reads with "show citation titles" on: the
    /// source's own title where it has one, else [inlineLabel].
    String? inlineTitle,

    /// The kind of source Open WebUI recorded (`file`, `collection`, …),
    /// shown where there is no address.
    String? type,
  }) = _ChatSourceDto;

  factory ChatSourceDto.fromJson(Map<String, dynamic> json) =>
      _$ChatSourceDtoFromJson(json);
}

/// A file on a message.
///
/// By id: the renderer loads it from the daemon's `/files/{server}/{id}`,
/// which proxies it with the server's credentials, so the window never
/// holds one. [dataUrl] is only for old conversations whose images were
/// stored inline; a remote URL is deliberately not carried, because an
/// image fetched from anywhere is a tracking pixel.
@freezed
abstract class ChatFileDto with _$ChatFileDto {
  const factory ChatFileDto({
    String? id,
    required String name,
    @Default(false) bool image,
    String? contentType,
    String? dataUrl,

    /// An Open WebUI library item (`canvas`, `artifact`, `chat` or
    /// `collection`, the core's `LibraryAttachmentKind`) rather than a
    /// file: its [name] alone, with no [id] and nothing to open.
    String? libraryKind,

    /// A terminal's file the model showed: nothing is loaded for it until
    /// it is opened, a picture included. Such an entry has no [id], as no
    /// `/files` route holds it.
    ChatFileTerminalDto? terminal,
  }) = _ChatFileDto;

  factory ChatFileDto.fromJson(Map<String, dynamic> json) =>
      _$ChatFileDtoFromJson(json);
}

/// How an answer was produced, in the figures people read.
///
/// Computed by the core's `UsageSummary` from whatever shape the provider used:
/// a field is null when it did not say, never zero. Hermes's own speed is its
/// average over its last model calls, not this answer's: a line of its own.
@freezed
abstract class ChatUsageDto with _$ChatUsageDto {
  const factory ChatUsageDto({
    double? generationPerSecond,
    int? generationTokens,
    double? promptPerSecond,
    int? promptTokens,
    int? reasoningTokens,
    int? totalTokens,
    double? totalSeconds,
    double? queueSeconds,
    double? loadSeconds,
    double? hermesRecentCallsPerSecond,

    /// The context window of the model that answered, in tokens, when the
    /// model says (or one is set for a Direct model).
    int? contextLength,

    /// How much of that window the reply used (the core's
    /// `UsageSummary.contextTokens`).
    int? contextTokens,

    /// Some steps of the reply (a tool round, say) reported no usage, so
    /// the figures may be low.
    @Default(false) bool incomplete,
  }) = _ChatUsageDto;

  factory ChatUsageDto.fromJson(Map<String, dynamic> json) =>
      _$ChatUsageDtoFromJson(json);
}

/// One alternative answer to the prompt a message answers.
@freezed
abstract class ChatMessageVersionDto with _$ChatMessageVersionDto {
  const factory ChatMessageVersionDto({
    required String id,
    required String content,
    required int timestampMs,
    String? model,

    /// Its model's name when it answered, as [ChatMessageDto.modelName].
    String? modelName,

    /// This version's own sources (a regenerated answer searches again),
    /// then those of earlier answers it cites, as [ChatMessageDto.sources].
    @Default(<ChatSourceDto>[]) List<ChatSourceDto> sources,
    ChatUsageDto? usage,

    /// This answer, ready to draw, as [ChatMessageDto.blocks]. A version
    /// keeps no status timeline.
    @Default(<MessageBlockDto>[]) List<MessageBlockDto> blocks,

    /// This answer's artifacts, as [ChatMessageDto.artifacts].
    @Default(<ArtifactDto>[]) List<ArtifactDto> artifacts,

    /// Its model column, as [ChatMessageDto.slot].
    int? slot,

    /// Its saved merged response, as [ChatMessageDto.merged].
    String? merged,

    /// The server still reports it as being written (another column of a
    /// comparison that is still answering).
    @Default(false) bool streaming,

    /// Set when this answer failed.
    String? errorCode,

    /// Its links, as [ChatMessageDto.openWebUiLinks].
    @Default(false) bool openWebUiLinks,
  }) = _ChatMessageVersionDto;

  factory ChatMessageVersionDto.fromJson(Map<String, dynamic> json) =>
      _$ChatMessageVersionDtoFromJson(json);
}

/// Reply to `chats.get`: one conversation with its transcript.
@freezed
abstract class ChatDetail with _$ChatDetail {
  const factory ChatDetail({
    required ChatSummary summary,
    @Default(<ChatMessageDto>[]) List<ChatMessageDto> messages,

    /// The conversation's own system prompt, when it has one.
    /// Null means turns use the account's default from its settings.
    String? systemPrompt,

    /// As [ChatSummary.readOnly], decided from the whole conversation as it
    /// was opened (its owner is known once the server's copy is loaded,
    /// before it is ever listed).
    @Default(false) bool readOnly,

    /// What this chat offers, as the core decides it for a phone.
    @Default(ChatAbilities()) ChatAbilities abilities,

    /// A temporary chat: never stored, until Save Chat makes it a normal one.
    @Default(false) bool temporary,

    /// The public link's share id, when the chat has one.
    String? shareId,

    /// Open WebUI's task checklist for this chat, in order; empty when it
    /// has none. A running turn sends newer ones with `turn.blocks`.
    @Default(<ChatTaskDto>[]) List<ChatTaskDto> tasks,

    /// A Hermes session's chat (`local:hermes_<session>`): its session, and
    /// whether this app may continue it.
    HermesChatDto? hermes,

    /// A shared chat opened from its link (`chats.openShared`), shown
    /// read-only: its link, and whether Clone Chat is offered.
    SharedLinkChatDto? sharedLink,

    /// Whether older messages remain on the server before [messages] and can
    /// be fetched on demand with `chats.loadOlder`.
    @Default(false) bool hasOlder,
  }) = _ChatDetail;

  factory ChatDetail.fromJson(Map<String, dynamic> json) =>
      _$ChatDetailFromJson(json);
}

/// What one open chat offers right now, from the core's own rules (the
/// account, the server's permissions, the backend). A window hides what is
/// false rather than offering something the daemon would refuse.
@freezed
abstract class ChatAbilities with _$ChatAbilities {
  const factory ChatAbilities({
    /// Fork Chat: a new chat from a message (Open WebUI's fork, which needs
    /// the account's `chat.import`).
    @Default(false) bool fork,

    /// An Open WebUI account's chat (a temporary one too): the account's own
    /// settings apply to it. Direct, Hermes and LibreChat chats keep what is
    /// set on this device instead (Detect Artifacts Automatically).
    @Default(false) bool openWebUi,

    /// Export: a JSON backup or a Markdown transcript (`chat.export`).
    @Default(false) bool export,

    /// Export offers the JSON backup only (a Hermes chat's file, as Hermes
    /// Desktop exports it).
    @Default(false) bool exportJsonOnly,

    /// Checkpoints: a Hermes chat's working-directory checkpoints, to look
    /// at and restore (`hermes.rollback.*`).
    @Default(false) bool rollback,

    /// Merge Responses on a Compare Models answer (Advanced is on).
    @Default(false) bool merge,

    /// Switching versions and branches on the server, and Continue from
    /// This Response: the account's own stored Open WebUI chat.
    @Default(false) bool branch,

    /// Deleting messages.
    @Default(false) bool deleteMessages,

    /// False where the Open WebUI account may not edit questions and answers.
    /// An editor already open may still be sent. The rules a message has of
    /// its own come on top, for this and the next two.
    @Default(true) bool editMessages,

    /// False where the account may not have an answer written again
    /// (Regenerate, Retry, Regenerate With).
    @Default(true) bool regenerate,

    /// False where the account may not have answers read aloud, in the
    /// server's voice or the device's. One being read can still be stopped.
    @Default(true) bool readAloud,

    /// Rating an answer: the account's own stored Open WebUI chat, where the
    /// server takes ratings and the account may give them.
    @Default(false) bool rate,

    /// Mark as Unread (the server keeps read state).
    @Default(false) bool markUnread,

    /// Generate Title (the server holds the chat).
    @Default(false) bool generateTitle,

    /// Share: a public link and who may open it.
    @Default(false) bool share,

    /// Save Chat: a temporary chat with messages, which can become a
    /// normal one.
    @Default(false) bool saveTemporary,

    /// Compare Models: one question to two or more models side by side
    /// (Advanced is on, a stored Open WebUI chat).
    @Default(false) bool compare,

    /// Stop This Response: one answer of a Compare Models turn stopped
    /// while the others run on (`turns.stop` with a message id). Open
    /// WebUI stops one task for an admin only.
    @Default(false) bool stopAnswer,

    /// Branch from Here on a reply of a Hermes chat this app may continue:
    /// a new session with the chat up to that reply (`hermes.history.branch`).
    @Default(false) bool branchFromHere,

    /// Undo Last Turn on a Hermes chat's last reply: a Desktop Gateway
    /// session, whose transcript the gateway keeps (`hermes.history.undo`).
    @Default(false) bool undoLastTurn,

    /// A Hermes agent works in this chat: its subagents, processes and plan
    /// can be watched (`hermes.work.watch`).
    @Default(false) bool hermesWork,

    /// Context & Usage: the chat is a Hermes session whose context window
    /// and usage can be read (`hermes.context.get`).
    @Default(false) bool hermesContext,

    /// Continue Response on the chat's last answer, once it has finished
    /// (`turns.continue`): the account's own stored Open WebUI chat, with
    /// `chat.continue_response`, never a coding agent's.
    @Default(false) bool continueResponse,

    /// Run on its Python code blocks, when `capabilities.codeExecution`
    /// says the server runs them: an Open WebUI chat (never a Direct,
    /// LibreChat or Hermes session's chat).
    @Default(false) bool runCode,

    /// Compact (`chats.compact`): the account's own stored Open WebUI chat,
    /// on a server with context compaction on. Refused while it answers.
    @Default(false) bool compact,
  }) = _ChatAbilities;

  factory ChatAbilities.fromJson(Map<String, dynamic> json) =>
      _$ChatAbilitiesFromJson(json);
}

/// Params for `chats.runCode`: a code block of [chatId] to run on the
/// server, as it is shown.
@freezed
abstract class RunCode with _$RunCode {
  const factory RunCode({required String chatId, required String code}) =
      _RunCode;

  factory RunCode.fromJson(Map<String, dynamic> json) =>
      _$RunCodeFromJson(json);
}

/// Reply to `chats.runCode`: what the run printed and returned, as plain
/// text (terminal colour codes taken out), and the pictures it drew.
@freezed
abstract class CodeRunResult with _$CodeRunResult {
  const factory CodeRunResult({
    /// What the code printed.
    @Default('') String stdout,

    /// Its errors: a traceback, or the server's own note (a run that went
    /// past the server's time limit says so here).
    @Default('') String stderr,

    /// The value of the last line, as text.
    @Default('') String result,

    /// Each picture it drew, PNG bytes in base64.
    @Default(<String>[]) List<String> images,

    /// Some of the output was left out (each text is kept to 100,000
    /// characters, and at most 10 pictures of 16 MB together).
    @Default(false) bool truncated,
  }) = _CodeRunResult;

  factory CodeRunResult.fromJson(Map<String, dynamic> json) =>
      _$CodeRunResultFromJson(json);
}

/// What a queued answer is waiting for.
@freezed
abstract class QueuedCompletionDto with _$QueuedCompletionDto {
  const factory QueuedCompletionDto({
    /// It stopped retrying: only Retry (or Remove) moves it on.
    @Default(false) bool failed,

    /// It waits for the connection to come back, and goes out on its own
    /// then.
    @Default(false) bool offline,

    /// The last failure, in the server's or the core's words. Absent when
    /// [errorType] names it.
    String? error,

    /// Why it stopped retrying, or why its last try failed while it waits for
    /// the next, when the apps have their own words for that, as
    /// `MessageBlockDto.type` names it: `settingsUnread`, or `httpsOnly` while
    /// the server takes messages at its https address only. A type a screen
    /// does not know reads as none. Absent otherwise.
    String? errorType,

    /// The provider refused the reasoning effort it was sent with: Retry
    /// Without Reasoning Effort is offered.
    @Default(false) bool reasoningEffortRejected,

    /// The server refused it because the message it follows is no longer in
    /// the chat (deleted here or elsewhere): sent again it would be refused
    /// again, so only Remove is offered.
    @Default(false) bool parentGone,

    /// Why it waits, when that is its server being set to always use
    /// Tailscale while Tailscale can't reach it, or a list of saved servers
    /// that could not be read: the refusal's `reason` (`off`, `needsLogin`,
    /// `notInBuild`, `noRoute`, `savedServersUnread`, …), as an `RpcError` of
    /// `net.tailscaleNotConnected` names it. A screen then says that instead
    /// of waiting for the server to be reachable. Null otherwise, and while
    /// the refusal is still pending (the node starting).
    String? alwaysRefused,
  }) = _QueuedCompletionDto;

  factory QueuedCompletionDto.fromJson(Map<String, dynamic> json) =>
      _$QueuedCompletionDtoFromJson(json);
}

/// One item of Open WebUI's task checklist.
@freezed
abstract class ChatTaskDto with _$ChatTaskDto {
  const factory ChatTaskDto({
    @Default('') String id,
    required String content,

    /// `pending`, `in_progress`, `completed` or `cancelled`.
    @Default('pending') String status,
  }) = _ChatTaskDto;

  factory ChatTaskDto.fromJson(Map<String, dynamic> json) =>
      _$ChatTaskDtoFromJson(json);
}

/// One message in a conversation's tree, for the overview.
@freezed
abstract class ChatTreeNode with _$ChatTreeNode {
  const factory ChatTreeNode({
    required String id,
    String? parentId,
    required String role,

    /// The start of the message, on one line.
    required String preview,
    required int timestampMs,
    String? model,

    /// A message Open WebUI's server wrote ([ChatMessageDto.serverRows]):
    /// hosts name it by its rows, not as the user's.
    @Default(<ServerWrittenRowDto>[]) List<ServerWrittenRowDto> serverRows,

    /// As [ChatMessageDto.serverWritten]: the kind of a message Open WebUI's
    /// server wrote, rows or none; never the user's. Null for every other.
    ServerWrittenKind? serverWritten,
  }) = _ChatTreeNode;

  factory ChatTreeNode.fromJson(Map<String, dynamic> json) =>
      _$ChatTreeNodeFromJson(json);
}

/// What kind of message Open WebUI's server wrote.
enum ServerWrittenKind {
  /// A background sub-agent's report.
  subagent,
  /// A timer that fired: its prompt.
  timer,
  /// A message another chat sent.
  message,
  /// A command that outlived its tool call (Open WebUI 0.14): its result.
  process,
}

/// How a sub-agent's run ended, by its report: hosts say "Sub-agent
/// finished", "Sub-agent stopped" or "Sub-agent failed". A command's
/// finished or failed by its exit code, or was lost: its stream ended with
/// none ("Command lost").
enum SubAgentOutcome { finished, stopped, failed, lost }

/// One row of a message Open WebUI's server wrote: one report, timer or
/// message (a message the server merged from several holds a row each).
@freezed
abstract class ServerWrittenRowDto with _$ServerWrittenRowDto {
  const factory ServerWrittenRowDto({
    required ServerWrittenKind kind,

    /// `subagent`, `process`: how its run ended.
    SubAgentOutcome? outcome,

    /// `subagent`: its title, else its task. `message`: its chat's title.
    /// `process`: the command. Empty for a timer. Plain text.
    @Default('') String title,

    /// `subagent`: how long it ran (`12.3s`).
    @Default('') String duration,

    /// What opens under the row: `subagent`, `message`: markdown, drawn as
    /// the web client draws it (`allowHtml={false}`): raw HTML as text, its
    /// images as any answer's; `timer`, `process`: its prompt or output, as
    /// plain text (a command's in a fixed width, else "No output").
    @Default('') String body,

    /// `process`: a failed command's exit code, when the server read one.
    int? exitCode,

    /// `subagent`: its own chat, as its report and the message's `meta` both
    /// name it: what the row's Thread opens, read-only.
    String? chatId,
  }) = _ServerWrittenRowDto;

  factory ServerWrittenRowDto.fromJson(Map<String, dynamic> json) =>
      _$ServerWrittenRowDtoFromJson(json);
}

/// Reply to `chats.tree`: every message, on every branch.
///
/// The transcript shows one path through this; the rest are edits and
/// regenerations the user moved away from, which only the overview reaches.
@freezed
abstract class ChatTree with _$ChatTree {
  const factory ChatTree({
    required String chatId,
    @Default(<ChatTreeNode>[]) List<ChatTreeNode> nodes,

    /// The last message of the path the transcript shows.
    String? currentId,
  }) = _ChatTree;

  factory ChatTree.fromJson(Map<String, dynamic> json) =>
      _$ChatTreeFromJson(json);
}

/// Params for `chats.setCurrent`: show the branch through [messageId].
@freezed
abstract class ChatCurrent with _$ChatCurrent {
  const factory ChatCurrent({
    required String chatId,
    required String messageId,

    /// The message the window shows in [messageId]'s place (Continue from
    /// This Response, a version's arrows): [messageId] must then be another
    /// answer to the same message in the same role, or nothing changes.
    String? alternativeTo,
  }) = _ChatCurrent;

  factory ChatCurrent.fromJson(Map<String, dynamic> json) =>
      _$ChatCurrentFromJson(json);
}

/// Params for `chats.folder`.
@freezed
abstract class FolderRef with _$FolderRef {
  const factory FolderRef({required String folderId}) = _FolderRef;

  factory FolderRef.fromJson(Map<String, dynamic> json) =>
      _$FolderRefFromJson(json);
}

/// An automation that files its chats in a folder (Open WebUI's folder
/// page), whoever made it.
@freezed
abstract class FolderAutomationDto with _$FolderAutomationDto {
  const factory FolderAutomationDto({
    required String id,
    required String name,

    /// Who made it.
    @Default('') String userName,

    /// It runs on its schedule (not paused).
    @Default(true) bool active,

    /// When it last ran, in epoch milliseconds, and how that run ended
    /// (`success`, `error`, ...).
    int? lastRunAt,
    String? lastRunStatus,

    /// When it runs next, in epoch milliseconds.
    int? nextRunAt,

    /// This account made it, so may edit it.
    @Default(false) bool canEdit,
  }) = _FolderAutomationDto;

  factory FolderAutomationDto.fromJson(Map<String, dynamic> json) =>
      _$FolderAutomationDtoFromJson(json);
}

/// Someone who owns or wrote in a folder's chats, and in how many.
@freezed
abstract class FolderParticipantDto with _$FolderParticipantDto {
  const factory FolderParticipantDto({
    required String id,
    required String name,
    @Default(0) int count,

    /// The signed-in account.
    @Default(false) bool you,
  }) = _FolderParticipantDto;

  factory FolderParticipantDto.fromJson(Map<String, dynamic> json) =>
      _$FolderParticipantDtoFromJson(json);
}

/// A tag on a folder's chats, and on how many.
@freezed
abstract class FolderTagCountDto with _$FolderTagCountDto {
  const factory FolderTagCountDto({
    required String id,
    required String name,
    @Default(0) int count,
  }) = _FolderTagCountDto;

  factory FolderTagCountDto.fromJson(Map<String, dynamic> json) =>
      _$FolderTagCountDtoFromJson(json);
}

/// Reply to `folders.overview`: what a folder's page shows beside its
/// settings. A list the server does not offer (an older server, automations
/// turned off or not allowed) is empty and its flag false.
@freezed
abstract class FolderOverview with _$FolderOverview {
  const factory FolderOverview({
    required String folderId,
    @Default(false) bool automationsAvailable,
    @Default(<FolderAutomationDto>[]) List<FolderAutomationDto> automations,
    @Default(false) bool participantsAvailable,
    @Default(<FolderParticipantDto>[]) List<FolderParticipantDto> participants,
    @Default(false) bool tagsAvailable,
    @Default(<FolderTagCountDto>[]) List<FolderTagCountDto> tags,
  }) = _FolderOverview;

  factory FolderOverview.fromJson(Map<String, dynamic> json) =>
      _$FolderOverviewFromJson(json);
}

/// One of the icons a folder may take.
@freezed
abstract class FolderIconChoice with _$FolderIconChoice {
  const factory FolderIconChoice({
    /// The shortcode alias the folder saves.
    required String alias,

    /// What it draws as.
    required String emoji,
  }) = _FolderIconChoice;

  factory FolderIconChoice.fromJson(Map<String, dynamic> json) =>
      _$FolderIconChoiceFromJson(json);
}

/// A model a folder may start its chats on.
@freezed
abstract class FolderModelChoice with _$FolderModelChoice {
  const factory FolderModelChoice({required String id, required String name}) =
      _FolderModelChoice;

  factory FolderModelChoice.fromJson(Map<String, dynamic> json) =>
      _$FolderModelChoiceFromJson(json);
}

/// One item of a folder's project knowledge.
@freezed
abstract class FolderKnowledgeItem with _$FolderKnowledgeItem {
  const factory FolderKnowledgeItem({
    /// `collection`, `file` or `note`.
    @Default('file') String type,
    required String id,
    @Default('') String name,

    /// The server says the file is gone.
    @Default(false) bool missing,
  }) = _FolderKnowledgeItem;

  factory FolderKnowledgeItem.fromJson(Map<String, dynamic> json) =>
      _$FolderKnowledgeItemFromJson(json);
}

/// Settings returned by `folders.get` and `folders.update`.
@freezed
abstract class FolderSettings with _$FolderSettings {
  const factory FolderSettings({
    required String id,
    required String name,
    String? icon,

    /// Applied by the server to every chat in the folder.
    @Default('') String systemPrompt,

    /// The models new chats in the folder start on, in slot order.
    @Default(<String>[]) List<String> modelIds,

    /// Knowledge applied to every chat in the folder.
    @Default(<FolderKnowledgeItem>[]) List<FolderKnowledgeItem> knowledge,

    /// Owned by another user and shared with this account.
    @Default(false) bool shared,
    String? ownerName,

    /// The name and icon may be changed (the account owns the folder).
    @Default(false) bool canRename,

    /// The owner or a writer can change the models and knowledge.
    @Default(false) bool canWrite,

    /// System prompts also require the account's chat permission.
    @Default(false) bool canEditSystemPrompt,

    /// Its access may be changed (Share Folder).
    @Default(false) bool canShare,

    @Default(<FolderIconChoice>[]) List<FolderIconChoice> iconChoices,

    /// Only server models can be folder defaults.
    @Default(<FolderModelChoice>[]) List<FolderModelChoice> modelChoices,
  }) = _FolderSettings;

  factory FolderSettings.fromJson(Map<String, dynamic> json) =>
      _$FolderSettingsFromJson(json);
}

/// Params for `folders.update`: what changed; a null field stays as it is.
@freezed
abstract class FolderUpdate with _$FolderUpdate {
  const factory FolderUpdate({
    required String id,
    String? name,

    /// An empty alias clears the icon.
    String? icon,
    String? systemPrompt,
    List<String>? modelIds,
    List<FolderKnowledgeItem>? knowledge,
  }) = _FolderUpdate;

  factory FolderUpdate.fromJson(Map<String, dynamic> json) =>
      _$FolderUpdateFromJson(json);
}

/// Reply to `folders.draftModel`: what a new chat in the folder starts on.
@freezed
abstract class FolderDraftModel with _$FolderDraftModel {
  const factory FolderDraftModel({
    required String folderId,

    /// Available slots in order. Use the first or the account default if empty.
    @Default(<String>[]) List<String> modelIds,
    /// The folder saved models, but the server offers none of them.
    @Default(false) bool missing,
    /// Start a stored draft with both slots, even with Advanced off.
    @Default(false) bool compare,
    /// Warn that some saved slots could not be used, even if two remain.
    @Default(false) bool comparisonFallback,
  }) = _FolderDraftModel;

  factory FolderDraftModel.fromJson(Map<String, dynamic> json) =>
      _$FolderDraftModelFromJson(json);
}

/// Reply to `chats.folder`: every conversation in a folder, newest first.
///
/// All of them, rather than the part of the sidebar's list that happens to
/// be loaded: a folder page that stops at the sidebar's page size would
/// look complete and not be. The account's own chats come from the local
/// database; other users' chats in a folder shared with the account, or
/// written into one of its own by a user with a write grant, come from the
/// server, as a phone lists them, and are [ChatSummary.readOnly].
@freezed
abstract class FolderContents with _$FolderContents {
  const factory FolderContents({
    required FolderSummary folder,
    @Default(<ChatSummary>[]) List<ChatSummary> chats,
  }) = _FolderContents;

  factory FolderContents.fromJson(Map<String, dynamic> json) =>
      _$FolderContentsFromJson(json);
}

/// Params for `folders.create`.
@freezed
abstract class CreateFolder with _$CreateFolder {
  const factory CreateFolder({
    required String name,

    /// The folder it goes in, or null for the top level. Another user's
    /// folder takes one only with a write grant
    /// ([FolderSummary.canWrite]).
    String? parentId,
  }) = _CreateFolder;

  factory CreateFolder.fromJson(Map<String, dynamic> json) =>
      _$CreateFolderFromJson(json);
}

/// Reply to `folders.create`: the folder as the server made it, and the
/// list afterwards (which holds it).
@freezed
abstract class FolderCreated with _$FolderCreated {
  const factory FolderCreated({
    required FolderSummary folder,
    required ChatList list,
  }) = _FolderCreated;

  factory FolderCreated.fromJson(Map<String, dynamic> json) =>
      _$FolderCreatedFromJson(json);
}

/// Params for `folders.rename`.
@freezed
abstract class RenameFolder with _$RenameFolder {
  const factory RenameFolder({required String id, required String name}) =
      _RenameFolder;

  factory RenameFolder.fromJson(Map<String, dynamic> json) =>
      _$RenameFolderFromJson(json);
}

/// Params for `folders.move`.
@freezed
abstract class MoveFolder with _$MoveFolder {
  const factory MoveFolder({
    required String id,

    /// Another of the account's own folders, or null for the top level.
    String? parentId,
  }) = _MoveFolder;

  factory MoveFolder.fromJson(Map<String, dynamic> json) =>
      _$MoveFolderFromJson(json);
}

/// Params for `folders.setExpanded`.
@freezed
abstract class SetFolderExpanded with _$SetFolderExpanded {
  const factory SetFolderExpanded({
    required String id,
    required bool expanded,
  }) = _SetFolderExpanded;

  factory SetFolderExpanded.fromJson(Map<String, dynamic> json) =>
      _$SetFolderExpandedFromJson(json);
}

/// Params for `chats.setSystemPrompt`.
@freezed
abstract class ChatSystemPrompt with _$ChatSystemPrompt {
  const factory ChatSystemPrompt({
    required String chatId,

    /// Empty clears it, and turns fall back to the account's default.
    required String prompt,
  }) = _ChatSystemPrompt;

  factory ChatSystemPrompt.fromJson(Map<String, dynamic> json) =>
      _$ChatSystemPromptFromJson(json);
}

/// A tag, as Open WebUI keeps it.
///
/// [id] is what a chat's `tags` lists -- the name lower-cased, spaces as
/// underscores -- and [name] is what the user typed.
@freezed
abstract class TagDto with _$TagDto {
  const factory TagDto({required String id, required String name}) = _TagDto;

  factory TagDto.fromJson(Map<String, dynamic> json) => _$TagDtoFromJson(json);
}

/// Reply to `chats.tags.all`, and to adding or removing one: the tags in
/// question, by name.
@freezed
abstract class TagList with _$TagList {
  const factory TagList({@Default(<TagDto>[]) List<TagDto> tags}) = _TagList;

  factory TagList.fromJson(Map<String, dynamic> json) =>
      _$TagListFromJson(json);
}

/// What `chats.bulk` does to every conversation it is given.
enum BulkChatAction { archive, unarchive, delete, move }

/// Params for `chats.bulk`.
@freezed
abstract class BulkChats with _$BulkChats {
  const factory BulkChats({
    required List<String> chatIds,
    required BulkChatAction action,

    /// For [BulkChatAction.move]: the folder, or null for none.
    String? folderId,
  }) = _BulkChats;

  factory BulkChats.fromJson(Map<String, dynamic> json) =>
      _$BulkChatsFromJson(json);
}

/// Reply to `chats.bulk`: the list afterwards, and which ones failed.
///
/// Partial success is the normal case to design for. Twenty deletes where
/// one conversation was already gone should delete nineteen and say so,
/// not roll back or stop at the first.
@freezed
abstract class BulkChatsResult with _$BulkChatsResult {
  const factory BulkChatsResult({
    required ChatList list,
    @Default(<String>[]) List<String> failed,
  }) = _BulkChatsResult;

  factory BulkChatsResult.fromJson(Map<String, dynamic> json) =>
      _$BulkChatsResultFromJson(json);
}

/// Params for `chats.move`: into a folder, or out of all of them.
@freezed
abstract class MoveChat with _$MoveChat {
  const factory MoveChat({
    required String chatId,

    /// Null takes it out of any folder.
    String? folderId,
  }) = _MoveChat;

  factory MoveChat.fromJson(Map<String, dynamic> json) =>
      _$MoveChatFromJson(json);
}

/// Params for `chats.tags.add` and `chats.tags.remove`.
@freezed
abstract class ChatTagEdit with _$ChatTagEdit {
  const factory ChatTagEdit({required String chatId, required String name}) =
      _ChatTagEdit;

  factory ChatTagEdit.fromJson(Map<String, dynamic> json) =>
      _$ChatTagEditFromJson(json);
}

/// Params for methods addressing one chat.
@freezed
abstract class ChatRef with _$ChatRef {
  const factory ChatRef({required String id}) = _ChatRef;

  factory ChatRef.fromJson(Map<String, dynamic> json) =>
      _$ChatRefFromJson(json);
}

/// Params for `chats.search`.
@freezed
abstract class ChatSearchQuery with _$ChatSearchQuery {
  const factory ChatSearchQuery({
    required String query,
    @Default(50) int limit,
  }) = _ChatSearchQuery;

  factory ChatSearchQuery.fromJson(Map<String, dynamic> json) =>
      _$ChatSearchQueryFromJson(json);
}

/// One search hit: the chat, and where the match was.
///
/// The account in charge's server answers while it can, so a hit may be a
/// chat this device has not pulled; chats kept on this device only are
/// among the hits too.
@freezed
abstract class ChatSearchHit with _$ChatSearchHit {
  const factory ChatSearchHit({
    required String chatId,
    required String title,

    /// The matching text with the query in context, as the database's
    /// full-text index produced it -- not re-derived in the UI, which would
    /// have to reimplement the tokenizer to agree with it.
    String? snippet,
    required int updatedAtMs,

    /// The chat as the list has it, for a row's menus and markers; null
    /// for a chat the host's list does not hold (one past the loaded page,
    /// or found only by the server), which a window can open but has no
    /// menu rules for.
    ChatSummary? summary,
  }) = _ChatSearchHit;

  factory ChatSearchHit.fromJson(Map<String, dynamic> json) =>
      _$ChatSearchHitFromJson(json);
}

/// Reply to `chats.search`.
@freezed
abstract class ChatSearchResults with _$ChatSearchResults {
  const factory ChatSearchResults({
    @Default(<ChatSearchHit>[]) List<ChatSearchHit> hits,

    /// False while the local index may be missing conversations: before
    /// the first full sync has finished, or while one is running.
    ///
    /// Search runs against the database, which is right, but the database
    /// fills over the first minute after sign-in. Without this, a search
    /// in that window answered "Nothing matched" as though that were
    /// settled.
    @Default(true) bool complete,
  }) = _ChatSearchResults;

  factory ChatSearchResults.fromJson(Map<String, dynamic> json) =>
      _$ChatSearchResultsFromJson(json);
}

/// Params for `chats.rename`.
@freezed
abstract class RenameChat with _$RenameChat {
  const factory RenameChat({required String id, required String title}) =
      _RenameChat;

  factory RenameChat.fromJson(Map<String, dynamic> json) =>
      _$RenameChatFromJson(json);
}

/// Params for `chats.setPinned` and `chats.setArchived`.
///
/// One type for both because they are the same shape, and a caller that
/// muddles them gets a compile error at the method name rather than a
/// silently wrong flag.
@freezed
abstract class SetChatFlag with _$SetChatFlag {
  const factory SetChatFlag({required String id, required bool value}) =
      _SetChatFlag;

  factory SetChatFlag.fromJson(Map<String, dynamic> json) =>
      _$SetChatFlagFromJson(json);
}

/// Who may open a chat's link, beyond the people and groups given access:
/// nobody else, every user on the server, or anyone with the link (the
/// core's `ResourceAudience`).
enum ShareAudience { private, public, open }

/// Why a chat has no link to share here (the core's
/// `ShareLinkUnavailable`).
enum ChatShareUnavailable {
  /// A Direct or Apple chat kept on this device: no server holds it.
  onDevice,

  /// A temporary chat: never stored, so no server holds it either.
  temporary,

  /// A Hermes session's chat: Hermes makes no links.
  hermes,

  /// Another user's chat, reached through a shared folder: its server
  /// refuses every change to it.
  readOnly,

  /// A chat its Open WebUI server does not have yet: it can be shared once
  /// the server has made it.
  unsent,
}

/// Params for `chats.share`.
@freezed
abstract class ShareChat with _$ShareChat {
  const factory ShareChat({
    required String id,

    /// Makes the link, or updates it to the chat as it is now. False only
    /// reads what the chat has (and sets [audience], when given).
    @Default(true) bool publish,

    /// Who may open it, chosen on purpose; null leaves it as it is.
    ShareAudience? audience,

    /// For a publish after a read that was not [ChatShare.confirmed]: the
    /// share id that read gave, empty for none. The server is asked first,
    /// and a link other than this one is handed out as it is rather than
    /// updated, which would show its recipients newer messages unasked; the
    /// publish is refused while the server still cannot say. Null after a
    /// confirmed read.
    String? unconfirmedShareId,
  }) = _ShareChat;

  factory ShareChat.fromJson(Map<String, dynamic> json) =>
      _$ShareChatFromJson(json);
}

/// Reply to `chats.share` and `chats.unshare`.
@freezed
abstract class ChatShare with _$ChatShare {
  const factory ChatShare({
    required String chatId,

    /// The share id, or null once unshared.
    String? shareId,

    /// The link to copy, built by the core from the account's server (Open
    /// WebUI serves it at `/s/{shareId}`); null without a link.
    String? url,

    /// Who may open it, when the server said.
    ShareAudience? audience,

    /// Why the chat has no link to share here; null when it can have one.
    /// Every other field is then empty, and no server was asked.
    ChatShareUnavailable? unavailable,

    /// The chat's server said just now whether the chat has a link (Open
    /// WebUI's chat, LibreChat's link for the chat). False when it could
    /// not answer in time (`chats.share` waits five seconds): [shareId] is
    /// then what this device holds, and a publish sends it back as
    /// [ShareChat.unconfirmedShareId].
    @Default(false) bool confirmed,

    /// This account may make a link, or update the one there is: an Open
    /// WebUI chat of its own where the account is an admin or has
    /// `chat.share`, or a LibreChat chat where the role may make public
    /// links. A permission that cannot be read reads as no. A link there is
    /// still shows, to copy as it is, and can be deleted either way.
    @Default(false) bool canPublish,

    /// Who may open the link can be chosen ([audience]): an Open WebUI
    /// chat's. A LibreChat link opens for whoever has it.
    @Default(false) bool audienceOffered,
  }) = _ChatShare;

  factory ChatShare.fromJson(Map<String, dynamic> json) =>
      _$ChatShareFromJson(json);
}

/// Params for `chats.setArchivedVisible`.
@freezed
abstract class ArchivedVisibility with _$ArchivedVisibility {
  const factory ArchivedVisibility({required bool visible}) =
      _ArchivedVisibility;

  factory ArchivedVisibility.fromJson(Map<String, dynamic> json) =>
      _$ArchivedVisibilityFromJson(json);
}

/// Payload of `chats.changed`.
///
/// Published unscoped, so every window hears it. Every window's sidebar
/// may need to reorder, including windows showing a different chat.
/// [chatId] says whether it is about one conversation. A transcript only
/// refetches for its own chat, or when the change is general (a sync that
/// may have touched anything).
@freezed
abstract class ChatsChanged with _$ChatsChanged {
  const factory ChatsChanged({String? chatId}) = _ChatsChanged;

  factory ChatsChanged.fromJson(Map<String, dynamic> json) =>
      _$ChatsChangedFromJson(json);
}

/// Reply to `chats.open` and payload of `chats.openChanged`: the chat the
/// phone app's own interface has open, which a native screen shows rather
/// than a copy of its own.
///
/// While it is open its transcript is the app's, and every turn in it,
/// whoever started it, streams to the windows subscribed to [chatId] as
/// any chat's does. `turns.*` naming it act in the app's chat.
@freezed
abstract class OpenChat with _$OpenChat {
  const factory OpenChat({
    /// Null while the app shows a new chat that has no answer yet: send in
    /// it with `turns.send` and [SendTurn.openChat].
    String? chatId,
  }) = _OpenChat;

  factory OpenChat.fromJson(Map<String, dynamic> json) =>
      _$OpenChatFromJson(json);
}

/// Payload of `route.remap`.
///
/// A chat made on this computer -- a direct-connection chat mirrored to
/// Open WebUI -- starts with a `local:` id and is given the server's on its
/// first sync. A window showing it rewrites its address rather than
/// losing the conversation.
///
/// A host inside the phone's app also sends it for its open chat when a
/// Hermes answer is continued in another session: the same chat, open
/// still, under the new session's id.
@freezed
abstract class RouteRemap with _$RouteRemap {
  const factory RouteRemap({required String fromId, required String toId}) =
      _RouteRemap;

  factory RouteRemap.fromJson(Map<String, dynamic> json) =>
      _$RouteRemapFromJson(json);
}

/// Payload of `sync.status`.
///
/// Published whenever the sync engine starts or finishes a cycle. The
/// sidebar shows it, and search re-runs on it, because the index fills
/// while a sync runs and a search typed during the first one should pick up
/// what lands.
@freezed
abstract class SyncState with _$SyncState {
  const factory SyncState({
    @Default(false) bool running,

    /// Between 0 and 1 while running, when the engine knows the total.
    double? progress,

    /// Whether a full cycle has ever succeeded. Before the first one, the
    /// local database is known to be missing conversations.
    @Default(false) bool everCompleted,

    /// The last cycle's failure, as the engine reported it.
    String? lastError,

    /// False when this computer has no network at all. Narrow on
    /// purpose: "an interface exists" is all the daemon can know without
    /// asking the server, and a server that will not answer is what
    /// [lastError] is for.
    @Default(true) bool online,
  }) = _SyncState;

  factory SyncState.fromJson(Map<String, dynamic> json) =>
      _$SyncStateFromJson(json);
}

/// Reply to `chats.get`, `chats.setSystemPrompt` and `chats.setCurrent`.
///
/// Wrapped so the absence travels as data rather than as an error: opening
/// a chat that was deleted on another device is ordinary.
@freezed
abstract class ChatResult with _$ChatResult {
  const factory ChatResult({
    /// Null when there is no such chat. Always on the wire, as `null`.
    @JsonKey(includeIfNull: true) ChatDetail? chat,
  }) = _ChatResult;

  factory ChatResult.fromJson(Map<String, dynamic> json) =>
      _$ChatResultFromJson(json);
}

/// Reply to `chats.loadOlder`: the older messages to add before the ones the
/// window holds, in chronological order, and whether even older messages
/// remain on the server.
///
/// With [hasOlder] false the page used up the older rows, and [messages] is
/// the whole window the chat now holds rather than only the rows just read:
/// a window that missed pages while another one paged takes them from this
/// reply. Consumers take that window in the order given, keeping what only
/// they hold where they showed it, even with [reset] unset: prepending the
/// rows they lack could put them before rows they already hold. A page with
/// [hasOlder] true is prepended, by id, unless [reset] is set, in which case
/// [messages] replaces the window.
@freezed
abstract class ChatOlderResult with _$ChatOlderResult {
  const factory ChatOlderResult({
    @Default(<ChatMessageDto>[]) List<ChatMessageDto> messages,
    @Default(false) bool hasOlder,

    /// True when the server reset its paging cursor (for example after a
    /// compaction rotation) and [messages] replaces the transcript instead
    /// of prepending to it.
    @Default(false) bool reset,
  }) = _ChatOlderResult;

  factory ChatOlderResult.fromJson(Map<String, dynamic> json) =>
      _$ChatOlderResultFromJson(json);
}

/// Params for `chats.fork`: a new chat from the start of [chatId] to
/// [messageId], as Open WebUI's fork makes it.
@freezed
abstract class ForkChat with _$ForkChat {
  const factory ForkChat({required String chatId, required String messageId}) =
      _ForkChat;

  factory ForkChat.fromJson(Map<String, dynamic> json) =>
      _$ForkChatFromJson(json);
}

/// Reply to `chats.fork` and `chats.saveTemporary`: the new chat.
@freezed
abstract class ChatForked with _$ChatForked {
  const factory ChatForked({required String chatId}) = _ChatForked;

  factory ChatForked.fromJson(Map<String, dynamic> json) =>
      _$ChatForkedFromJson(json);
}

/// What `chats.export` writes.
enum ChatExportFormat {
  /// The whole chat, every branch, as the JSON Open WebUI imports.
  json,

  /// The branch the transcript shows, as readable Markdown.
  markdown,
}

/// Params for `chats.export`.
@freezed
abstract class ExportChat with _$ExportChat {
  const factory ExportChat({
    required String chatId,
    required ChatExportFormat format,
  }) = _ExportChat;

  factory ExportChat.fromJson(Map<String, dynamic> json) =>
      _$ExportChatFromJson(json);
}

/// Reply to `chats.export`: the file to save, read from the chat's stored
/// copy. The window asks where to save it.
@freezed
abstract class ChatExportFile with _$ChatExportFile {
  const factory ChatExportFile({
    /// The name the save panel suggests: the title, then a stamp.
    required String fileName,
    required String content,
    required String mimeType,

    /// Edits made here that have not reached the server yet are in it.
    @Default(false) bool hasUnsyncedChanges,
  }) = _ChatExportFile;

  factory ChatExportFile.fromJson(Map<String, dynamic> json) =>
      _$ChatExportFileFromJson(json);
}

/// How `chats.generateTitle` ended.
enum GenerateTitleOutcome {
  /// A new title was saved.
  saved,

  /// The model wrote the title the chat already had.
  unchanged,

  /// The model wrote no title.
  none,
}

/// Params for `chats.compact`.
@freezed
abstract class CompactChat with _$CompactChat {
  const factory CompactChat({
    required String chatId,

    /// The model to write the summary with (the one chosen for the chat);
    /// the server takes the last answer's when none.
    String? modelId,
  }) = _CompactChat;

  factory CompactChat.fromJson(Map<String, dynamic> json) =>
      _$CompactChatFromJson(json);
}

/// Why Compact left a chat as it was.
enum ChatCompactSkip {
  /// One message: nothing before it to summarize.
  tooShort,

  /// No messages.
  empty,

  /// The server's context compaction is off.
  disabled,

  /// A reason this app does not know.
  other,
}

/// Reply to `chats.compact`.
@freezed
abstract class ChatCompacted with _$ChatCompacted {
  const factory ChatCompacted({
    /// The server stored a summary.
    required bool compacted,

    /// Why it did not, when it did not.
    ChatCompactSkip? skipped,

    /// The chat as stored afterwards, for the account that asked; null when
    /// another account is in charge by then.
    ChatDetail? chat,
  }) = _ChatCompacted;

  factory ChatCompacted.fromJson(Map<String, dynamic> json) =>
      _$ChatCompactedFromJson(json);
}

/// Reply to `chats.generateTitle`.
@freezed
abstract class GeneratedTitle with _$GeneratedTitle {
  const factory GeneratedTitle({
    required GenerateTitleOutcome outcome,
    String? title,
  }) = _GeneratedTitle;

  factory GeneratedTitle.fromJson(Map<String, dynamic> json) =>
      _$GeneratedTitleFromJson(json);
}

/// Params for `chats.markUnread`.
@freezed
abstract class MarkUnread with _$MarkUnread {
  const factory MarkUnread({
    required String chatId,

    /// False marks it read, as opening it does.
    @Default(true) bool unread,

    /// With [unread] false: the user's own Mark as Read. It also ends a hold
    /// on the chat for the server's text not stored here yet, which a read
    /// the app makes itself (opening or leaving the chat) leaves in place.
    @Default(false) bool explicit,
  }) = _MarkUnread;

  factory MarkUnread.fromJson(Map<String, dynamic> json) =>
      _$MarkUnreadFromJson(json);
}

/// A view of a window that shows one chat at a time.
enum ChatView {
  /// The main window's chat pane.
  main,

  /// The Quick Ask panel.
  quickAsk,
}

/// Params for `chats.setShown`: the chat [view] shows on screen now, or
/// none (a new chat, another area's item, a hidden window).
@freezed
abstract class ShownChat with _$ShownChat {
  const factory ShownChat({required ChatView view, String? chatId}) =
      _ShownChat;

  factory ShownChat.fromJson(Map<String, dynamic> json) =>
      _$ShownChatFromJson(json);
}
