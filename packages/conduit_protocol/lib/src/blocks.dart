import 'package:freezed_annotation/freezed_annotation.dart';

import 'chats.dart';
import 'hermes_work.dart';
import 'mcp_apps.dart';

part 'blocks.freezed.dart';
part 'blocks.g.dart';

/// What a [MessageBlockDto] is.
///
/// An assistant answer is an ordered list of blocks, in the order the
/// mobile app draws them (its `AssistantMessageWidget`, top to bottom):
///
/// 1. [files] -- at most one;
/// 2. [embeds] -- at most one;
/// 3. [status] -- at most one;
/// 4. the content, in the order it was written: [text], [alert],
///    [reasoning], [toolCalls], [codeInterpreter] and [details], any number
///    of each; reasoning, tool calls and code-interpreter runs with nothing
///    between them may show as one group ([MessageBlockDto.group]);
/// 5. [madeArtifacts], [madeItems], then [hermesShown] -- at most one of each;
/// 6. [error] -- at most one;
/// 7. [codeExecution] -- one per execution;
/// 8. [sources] -- at most one;
/// 9. [followUps] -- at most one, only once the answer is finished.
///
/// A kind this build does not know (from a newer daemon) is skipped.
enum MessageBlockKind {
  /// Answer markdown: [MessageBlockDto.markdown].
  text,

  /// A reasoning (thinking) section: [MessageBlockDto.title],
  /// [MessageBlockDto.summary], [MessageBlockDto.durationSeconds],
  /// [MessageBlockDto.done], [MessageBlockDto.pending] and
  /// [MessageBlockDto.body]. Collapsed by default.
  reasoning,

  /// Tool calls that sit directly next to each other:
  /// [MessageBlockDto.calls].
  toolCalls,

  /// A code-interpreter run written into the content, or Open WebUI's own
  /// `execute_code` tool: [MessageBlockDto.code], [MessageBlockDto.language],
  /// [MessageBlockDto.output], [MessageBlockDto.done] and
  /// [MessageBlockDto.pending]; when the server's run was read,
  /// [MessageBlockDto.isError] with [MessageBlockDto.error] and
  /// [MessageBlockDto.files] too.
  codeInterpreter,

  /// Any other `<details>` section, as a plain disclosure:
  /// [MessageBlockDto.type], [MessageBlockDto.summary],
  /// [MessageBlockDto.body], [MessageBlockDto.done] and
  /// [MessageBlockDto.pending].
  details,

  /// The answer's files, above everything else: generated images, files the
  /// model showed. [MessageBlockDto.files].
  files,

  /// The status timeline (searching the web, reading a knowledge base,
  /// Hermes tools): [MessageBlockDto.statuses], [MessageBlockDto.pending]
  /// and, for a run of Hermes tools, [MessageBlockDto.summary]. The row
  /// shows the last status (or the summary) and opens to all of them.
  status,

  /// The error banner under the content: [MessageBlockDto.error] and
  /// [MessageBlockDto.type]. A Hermes turn that Hermes classified also
  /// carries [MessageBlockDto.hermesError], drawn as its error card.
  error,

  /// One code execution, a header that opens to its code and result:
  /// [MessageBlockDto.id], [MessageBlockDto.name], [MessageBlockDto.code],
  /// [MessageBlockDto.language], [MessageBlockDto.output],
  /// [MessageBlockDto.error], [MessageBlockDto.files],
  /// [MessageBlockDto.done], [MessageBlockDto.pending] and
  /// [MessageBlockDto.isError].
  codeExecution,

  /// What the answer cites: [MessageBlockDto.sources]. A
  /// `conduit-cite:n` link in a text block names `sources[n - 1]`. The
  /// mobile app shows them as a pill in the action row once the answer is
  /// finished.
  sources,

  /// Suggested follow-ups, at most three: [MessageBlockDto.followUps].
  /// The mobile app offers them under the last answer of a chat only.
  followUps,

  /// A GitHub-style alert written at the top level of the answer
  /// (`> [!NOTE]`): its kind in [MessageBlockDto.type] (`note`, `tip`,
  /// `important`, `warning` or `caution`) and its body in
  /// [MessageBlockDto.markdown]. Hosts label it in their own words.
  alert,

  /// Rich content the answer carries: tool-returned HTML, a page to embed,
  /// or an MCP App ([MessageBlockDto.embeds]). Each loads only when the
  /// user opens it.
  embeds,

  /// The files a Hermes reply's tools changed, with their added and removed
  /// lines ([MessageBlockDto.changedFiles]): a card that opens each file's
  /// coloured diff.
  changedFiles,

  /// A compaction Open WebUI's server ran while it wrote the answer, in its
  /// place among the content (its older messages replaced by a summary for
  /// the model): running ([MessageBlockDto.pending]), failed
  /// ([MessageBlockDto.isError]), or done, with the summary it made in
  /// [MessageBlockDto.summary] (plain text, the model's own words; absent
  /// without one). Hosts word each state themselves.
  compaction,

  /// A drawing that Open WebUI's plugin "Inline Visualizer" has in the answer's
  /// text, in its place among the content: only the web client can draw it. It
  /// has no fields; hosts say so in words of their own, and link to the chat's
  /// page where it has one.
  pluginDrawing,

  /// The artifacts the answer made or changed with Open WebUI's
  /// `manage_artifact` tool, which its server keeps
  /// ([MessageBlockDto.madeArtifacts]): one chip each, which opens its page
  /// with `embeds.artifact`. Not [ChatMessageDto.artifacts], which are written
  /// into the answer's text.
  madeArtifacts,

  /// The notes and canvases the answer made or changed with Open WebUI's
  /// `manage_note` and `manage_canvas` tools, which its server keeps
  /// ([MessageBlockDto.madeItems]): one chip each, under those of
  /// [madeArtifacts].
  madeItems,

  /// What a Hermes agent asked its own desktop app to show beside the chat
  /// ([MessageBlockDto.hermesShown]). The model was told that it is open: a
  /// line for each says what it was.
  hermesShown,
}

/// Where a [HermesShownDto] is.
enum HermesShownPlaceDto {
  /// A web page: a press opens [HermesShownDto.target] as it would a link in
  /// the answer, through the same check.
  web,

  /// On the computer Hermes runs on: offer to copy it, and open nothing. The
  /// same name here is another file, or another server.
  hermesComputer,

  /// Nothing that may be opened: offer to copy it.
  other,
}

/// An address or a file a Hermes agent asked to have shown. Never opened by
/// itself.
@freezed
abstract class HermesShownDto with _$HermesShownDto {
  const factory HermesShownDto({
    /// The address or the path, always shown whole.
    required String target,

    /// The model's words for it: plain text on one line, never markdown, and
    /// shown and read out after [target]. Null when it gave none, or some that
    /// could pass for an address.
    String? label,
    required HermesShownPlaceDto place,
  }) = _HermesShownDto;

  factory HermesShownDto.fromJson(Map<String, dynamic> json) =>
      _$HermesShownDtoFromJson(json);
}

/// What a [MadeItemDto] is.
enum MadeItemKindDto { note, canvas }

/// A note or a canvas Open WebUI's server keeps, as an answer names it.
@freezed
abstract class MadeItemDto with _$MadeItemDto {
  const factory MadeItemDto({
    required MadeItemKindDto kind,
    required String id,

    /// The model's words: plain text on one line, never markdown. May be
    /// empty.
    required String title,

    /// Whether a click opens it: a note in the app's own Notes, by [id]; a
    /// canvas in the browser, at [webAddress]. Otherwise the chip is its title
    /// alone, and not a button.
    @Default(false) bool opens,

    /// The canvas in the server's web client, which asks for a sign-in; null
    /// for a note, and where no browser can reach the server.
    String? webAddress,
  }) = _MadeItemDto;

  factory MadeItemDto.fromJson(Map<String, dynamic> json) =>
      _$MadeItemDtoFromJson(json);
}

/// An artifact Open WebUI's server keeps, as an answer names it.
@freezed
abstract class MadeArtifactDto with _$MadeArtifactDto {
  const factory MadeArtifactDto({
    required String id,

    /// The model's words: plain text on one line, never markdown. May be
    /// empty.
    required String title,
  }) = _MadeArtifactDto;

  factory MadeArtifactDto.fromJson(Map<String, dynamic> json) =>
      _$MadeArtifactDtoFromJson(json);
}

/// What an [EmbedDto] shows.
enum EmbedKind {
  /// Inline HTML (or SVG) a tool returned: [EmbedDto.source].
  html,

  /// A web page to embed: [EmbedDto.source] is its http(s) address.
  url,

  /// An MCP App: [EmbedDto.app].
  mcpApp,
}

/// One piece of rich content in an answer or a tool call's result.
@freezed
abstract class EmbedDto with _$EmbedDto {
  const factory EmbedDto({
    required EmbedKind kind,

    /// [EmbedKind.html]: the markup. [EmbedKind.url]: the address.
    String? source,

    /// A tool call's arguments as written, which an HTML embed may read as
    /// `window.args`; empty for an answer's own embeds.
    @Default('') String argsText,

    /// [EmbedKind.mcpApp]: the app, to open with `mcpApps.open`.
    McpAppDto? app,
  }) = _EmbedDto;

  factory EmbedDto.fromJson(Map<String, dynamic> json) =>
      _$EmbedDtoFromJson(json);
}

/// What an [ArtifactDto] is.
enum ArtifactKindDto {
  /// A page made from the answer's HTML, CSS and JavaScript.
  html,

  /// An SVG picture.
  svg,
}

/// One of an answer's artifacts: a page the side pane shows, made by Open
/// WebUI's rule (`answerArtifacts` in `conduit_markdown`), in the order the
/// web's Artifacts panel lists them.
@freezed
abstract class ArtifactDto with _$ArtifactDto {
  const factory ArtifactDto({
    required ArtifactKindDto kind,

    /// [ArtifactKindDto.html]: the whole document. [ArtifactKindDto.svg]: the SVG.
    required String content,
  }) = _ArtifactDto;

  factory ArtifactDto.fromJson(Map<String, dynamic> json) =>
      _$ArtifactDtoFromJson(json);
}

/// What a reasoning block's header reads.
enum ReasoningTitle {
  /// "Thinking…": not done yet.
  thinking,

  /// "Thought for N seconds", N being [MessageBlockDto.durationSeconds].
  thoughtFor,

  /// The block's own [MessageBlockDto.summary].
  summary,

  /// "Thoughts": done, with no timing.
  thoughts,
}

/// One block of an assistant answer, already parsed by the daemon.
///
/// One flat record for every [MessageBlockKind]: [kind] says which fields
/// are set, and the rest are left out. Markdown fields ([markdown], [body],
/// and [output] of a code-interpreter run) are written for a plain markdown
/// renderer (CommonMark + GFM + `$` math): prose dollars are escaped, math
/// is `$…$` or a `$$` block, raw HTML is escaped, and a citation `[n]` is a
/// link to `conduit-cite:m`, where `m` is the place of the source it cites
/// in the answer's `sources` block (Open WebUI numbers sources across a
/// chat, so `m` need not be `n`). Code, tool arguments and results are as
/// written.
@freezed
abstract class MessageBlockDto with _$MessageBlockDto {
  const factory MessageBlockDto({
    required MessageBlockKind kind,

    /// `text`: the markdown. `alert`: its body, as markdown.
    String? markdown,

    /// `reasoning`, `details`: the `<summary>` text (may be empty).
    /// `compaction`: the summary it made, as plain text.
    /// `status`: what a run of Hermes tools did (`terminal (2), search`),
    /// for the row's own "Exploring …" or "Explored …".
    String? summary,

    /// `reasoning`: what the header reads.
    ReasoningTitle? title,

    /// `reasoning`: the seconds a [ReasoningTitle.thoughtFor] header reads
    /// (the section's duration, or the timing an older answer kept only in
    /// its summary); otherwise the duration, when the section has one.
    int? durationSeconds,

    /// `reasoning`, `codeInterpreter`, `details`, `codeExecution`: finished.
    bool? done,

    /// `reasoning`, `codeInterpreter`, `details`, `codeExecution`: not
    /// finished, and says so -- show a spinner. `status`: the row shimmers.
    bool? pending,

    /// `reasoning`, `details`: the section's markdown.
    String? body,

    /// `toolCalls`: the calls, in order.
    List<ToolCallDto>? calls,

    /// `codeInterpreter`, `codeExecution`: the code.
    String? code,

    /// `codeInterpreter`, `codeExecution`: its language (`python`, …); may
    /// be empty.
    String? language,

    /// `codeInterpreter`: the run's output, as markdown; as plain text
    /// (what it printed, then its result) when [isError] is set.
    /// `codeExecution`: its output, as plain text.
    String? output,

    /// `codeExecution`: the execution's id.
    String? id,

    /// `codeExecution`: its name, when it has one (hosts say "Execution"
    /// otherwise).
    String? name,

    /// `codeExecution`, `codeInterpreter`: the error it ended with, as plain
    /// text.
    /// `error`: the server's or provider's words, as plain text; empty when
    /// it gave none.
    String? error,

    /// `codeExecution`: it ended with [error]. `codeInterpreter`: set when
    /// the server's run was read (its output is then plain text); true when
    /// it failed.
    bool? isError,

    /// `details`: the section's `type` attribute; empty when absent.
    /// `alert`: its kind (`note`, `tip`, `important`, `warning`,
    /// `caution`).
    /// `error`: why, when hosts should say something other than [error]:
    /// `directToolsUnsupported` (the model refused tool definitions; advise
    /// turning web search off), `heldReplyStillRunning` (a polling-only
    /// server may still be writing the reply; open the chat again later),
    /// `settingsUnread` (the account's settings, which hold a tool server or
    /// terminal picked for the turn, could not be read; no answer was asked for),
    /// and a failed relay to one of the user's Tether devices:
    /// `tetherInterrupted` (it may have run; check before repeating it),
    /// `tetherUnavailable`, `tetherBusy`. Or why the answer failed, as
    /// `failure.<code>` (the core's `AnswerErrorCode`): hosts say that
    /// code's sentence, naming [errorName], and [error] for a code they do
    /// not know. Or a file the message's model did not take, as the core's
    /// `FileRefusalReason`, with [errorName] and [errorLimit]. Absent
    /// otherwise.
    String? type,

    /// `error` of a `failure.<code>` [type]: the connection or server it is
    /// about, as the person named it, else its kind; absent for a provider of
    /// no known kind, which hosts call by a word of their own. Of a refused
    /// file: the file's name, absent where the reason is about no one file.
    String? errorName,

    /// `error` of a refused file: how many files, images or pages, or how
    /// many MB, where the reason has a limit.
    int? errorLimit,

    /// `error` of a `failure.<code>` [type]: what the server said, for a
    /// second line. Untrusted: plain text, never markdown or a link.
    String? serverWords,

    /// `status`: the timeline, oldest first.
    List<MessageStatusDto>? statuses,

    /// `files`: the answer's files. `codeExecution`: files it wrote.
    /// `codeInterpreter`: the pictures the run made.
    List<ChatFileDto>? files,

    /// `sources`: what the answer cites, in the order `conduit-cite:`
    /// links count them.
    List<ChatSourceDto>? sources,

    /// `followUps`: the suggestions.
    List<String>? followUps,

    /// `embeds`: what the answer carries, in order.
    List<EmbedDto>? embeds,

    /// `madeArtifacts`: in the order the answer last changed them.
    List<MadeArtifactDto>? madeArtifacts,

    /// `madeItems`: in the order the answer last changed them.
    List<MadeItemDto>? madeItems,

    /// `hermesShown`: each target once, in the order they were asked for, the
    /// last five.
    List<HermesShownDto>? hermesShown,

    /// `changedFiles`: each changed file, in the order the tools changed
    /// them.
    List<ChangedFileDto>? changedFiles,

    /// `error`: a Hermes failure as Hermes classified it, for its card.
    HermesErrorDto? hermesError,

    /// `reasoning`, `toolCalls`, `codeInterpreter`: the group the block
    /// shows in, under one header with the blocks next to it that carry the
    /// same group; absent when it shows on its own.
    SectionGroupDto? group,
  }) = _MessageBlockDto;

  factory MessageBlockDto.fromJson(Map<String, dynamic> json) =>
      _$MessageBlockDtoFromJson(json);
}

/// Reasoning, tool calls and code-interpreter runs with nothing between
/// them, shown as one group under one header that opens to them, as Open
/// WebUI 0.14 shows them (its `ConsecutiveDetailsGroup`). Closed at first; a
/// call that [ToolCallDto.waiting] shows under the header while it is
/// closed. Every block of a group carries the same value.
@freezed
abstract class SectionGroupDto with _$SectionGroupDto {
  const factory SectionGroupDto({
    /// The same while the answer grows: a key for the group's open state.
    required String id,

    /// Which section still runs, for the header to name it (a reasoning
    /// section's or a call's own title): its place among the group's
    /// sections, each tool call counted on its own. Absent when none runs:
    /// the header then sums the group up.
    int? step,

    /// The tools called that ran or run (not waiting, not refused), by name,
    /// in the order first called.
    @Default(<ToolCountDto>[]) List<ToolCountDto> tools,

    /// Code-interpreter runs in the group.
    @Default(0) int analyses,

    /// Tool calls that failed.
    @Default(0) int failed,

    /// Tool calls the user refused.
    @Default(0) int denied,
  }) = _SectionGroupDto;

  factory SectionGroupDto.fromJson(Map<String, dynamic> json) =>
      _$SectionGroupDtoFromJson(json);
}

/// A tool a [SectionGroupDto] called, and how many times.
@freezed
abstract class ToolCountDto with _$ToolCountDto {
  const factory ToolCountDto({
    /// The tool's name; may be empty (hosts say "tool").
    @Default('') String name,
    @Default(1) int count,
  }) = _ToolCountDto;

  factory ToolCountDto.fromJson(Map<String, dynamic> json) =>
      _$ToolCountDtoFromJson(json);
}

/// One tool call in a `toolCalls` block.
@freezed
abstract class ToolCallDto with _$ToolCallDto {
  const factory ToolCallDto({
    /// The call's id; may be empty.
    @Default('') String id,

    /// The tool's name; may be empty (hosts say "tool").
    @Default('') String name,

    /// The arguments as written, usually a JSON object; empty when none.
    @Default('') String arguments,

    /// The result as shown: JSON, a JSON string or plain text; an Open
    /// WebUI 0.13 result of content parts as their text. Empty until it has
    /// one.
    @Default('') String result,

    /// Finished, or ended (failed, rejected, incomplete).
    @Default(false) bool done,

    /// Not finished, and says so: show a spinner.
    @Default(false) bool pending,

    /// Open WebUI's approval status (`pending`, `completed`, `failed`,
    /// `rejected`, `incomplete`, …), when it has one.
    String? status,

    /// The call failed, or its result reads as an error.
    @Default(false) bool isError,

    /// Files the tool returned, as the JSON array Open WebUI wrote.
    String? files,

    /// Embeds the tool returned, as the JSON array Open WebUI wrote.
    String? embeds,

    /// [embeds], read: what to show under the call, in order (HTML with
    /// the call's arguments, a page, or an MCP App).
    @Default(<EmbedDto>[]) List<EmbedDto> shownEmbeds,

    /// What heads the call in place of its name, as the server stored it
    /// (Open WebUI's tool call labels): plain text, the server's or the
    /// model's own words, shown as given. Null when the call goes by its
    /// name: without labels, while it waits on the user, or once refused or
    /// cut off.
    String? label,

    /// [name] is a title the model wrote (a sub-agent's task): shown as
    /// written, where a tool's id is read as words.
    @Default(false) bool nameIsTitle,

    /// Waits on the user to allow or answer it ([status] `pending`, `queued`
    /// or `requires_approval`): kept in sight while its group is closed.
    @Default(false) bool waiting,

    /// The call is Open WebUI's `render_visualization` (0.13.4+): what to
    /// draw inline in its place. Null for any other call. A host that does
    /// not draw visualizations shows the call as any other.
    VisualizationDto? visualization,
  }) = _ToolCallDto;

  factory ToolCallDto.fromJson(Map<String, dynamic> json) =>
      _$ToolCallDtoFromJson(json);
}

/// Where a [VisualizationDto] stands.
enum VisualizationStateDto {
  /// Its arguments may still stream, or the server has not accepted it:
  /// show [VisualizationDto.html] with scripts off. Once the answer is no
  /// longer running, it stays incomplete.
  streaming,

  /// The server accepted it: run [VisualizationDto.html] once.
  accepted,

  /// Its arguments cannot be read: say so, with no frame.
  invalid,
}

/// A visualization the model drew with Open WebUI's `render_visualization`
/// tool, read by the core (its decoder, safe cut and validation, as Open
/// WebUI's web client reads one).
@freezed
abstract class VisualizationDto with _$VisualizationDto {
  const factory VisualizationDto({
    /// The model's title, as written; empty until it streams in. It names
    /// the region; hosts fall back to their word for a visualization.
    @Default('') String title,

    /// [VisualizationStateDto.accepted]: the whole HTML fragment to run.
    /// [VisualizationStateDto.streaming]: the part safe to show so far,
    /// never to run. Empty when [state] is [VisualizationStateDto.invalid].
    /// Untrusted: shown only in an isolated frame.
    @Default('') String html,

    /// It runs with Chart.js.
    @Default(false) bool chartjs,

    @Default(VisualizationStateDto.streaming) VisualizationStateDto state,

    /// Show the call's tool row above it: it waits on the user's approval,
    /// or it ended without running.
    @Default(false) bool showsToolRow,
  }) = _VisualizationDto;

  factory VisualizationDto.fromJson(Map<String, dynamic> json) =>
      _$VisualizationDtoFromJson(json);
}

/// The status lines core words itself (the core's `ChatStatusPhrase`).
enum StatusPhrase {
  /// "Searching Knowledge for "…"", with [MessageStatusDto.query].
  knowledgeSearch,
  searching,
  querying,

  /// "Retrieved N sources", with [MessageStatusDto.count].
  sourcesRetrieved,

  /// Hermes saved the message during a restart and runs it later: it must
  /// not be sent again.
  hermesSavedMessage,

  /// "Failed write_file", with [MessageStatusDto.tool]. The description goes on
  /// with ": " and the error, for a window that doesn't draw the details.
  hermesToolFailed,
  processing,

  /// The answer went without [MessageStatusDto.tool], which the user is not
  /// signed in to. The description is the server's own line for it.
  toolLeftOut,

  /// The same once the user has signed in to [MessageStatusDto.tool], in an answer
  /// told as [toolLeftOut] before.
  sentWithoutTool,
}

/// One line of a `status` block's timeline.
@freezed
abstract class MessageStatusDto with _$MessageStatusDto {
  const factory MessageStatusDto({
    /// What the line reads, worded as Open WebUI's client words it.
    required String description,

    /// When [description] is core's own wording rather than Open WebUI's, or
    /// core has better words than the server's: which, for the window to word in
    /// its own language.
    StatusPhrase? phrase,

    /// The tool `hermesToolFailed`, `toolLeftOut` or `sentWithoutTool` names.
    String? tool,

    /// How many sources `sourcesRetrieved` found.
    int? count,

    /// What `knowledgeSearch` searched for.
    String? query,

    /// The update's action (`web_search`, `knowledge_search`, …), if any.
    String? action,

    /// The update reported done.
    @Default(false) bool done,

    /// Search queries it ran.
    @Default(<String>[]) List<String> queries,

    /// Pages it found. [ChatSourceDto.label] is the page's title, or its
    /// domain.
    @Default(<ChatSourceDto>[]) List<ChatSourceDto> links,

    /// Items to show as a snippet under a title: [ChatSourceDto.label] and
    /// [ChatSourceDto.snippet].
    @Default(<ChatSourceDto>[]) List<ChatSourceDto> details,
  }) = _MessageStatusDto;

  factory MessageStatusDto.fromJson(Map<String, dynamic> json) =>
      _$MessageStatusDtoFromJson(json);
}
