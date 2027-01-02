import 'dart:convert';

import 'package:collection/collection.dart' show ListEquality;
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:meta/meta.dart';

import '../../../models/chat_message.dart';
import '../../../utils/source_reference_helper.dart';
import '../../artifacts/made_artifact.dart';
import '../../artifacts/made_item.dart';
import '../../direct_connections/services/direct_left_out_attachments.dart'
    show splitAttachmentsLeftOut;
import '../../hermes/models/hermes_error_surface.dart';
import '../../hermes/models/hermes_inline_diff.dart';
import '../../hermes/models/hermes_shown.dart';
import '../../hermes/services/hermes_run_transport.dart'
    show hermesErrorSurfaceOf;
import '../../mcp_apps/openwebui_mcp_app.dart';
import '../../visualizations/visualization_call.dart'
    show VisualizationCall, kRenderVisualizationToolId;
import '../../visualizations/visualization_recorded.dart';
import '../../web_embed/web_embed_document.dart'
    show isRemoteWebEmbedSource, resolveRemoteWebEmbedUri;
import '../../../services/structured_output.dart'
    show
        OutputCompaction,
        OutputCompactionStage,
        ShownTerminalFile,
        displayedChatFiles,
        displayedTerminalFiles,
        madeArtifacts,
        madeItems,
        outputCompactions,
        parseOpenWebUIStructuredOutput;
import '../../../services/structured_output_renderer.dart'
    show renderStructuredOutputBlocks;
import '../../web_search/services/direct_web_search_mode.dart'
    show isDirectToolsUnsupportedError;
import '../services/answer_failure_rules.dart' show answerErrorText;
import '../utils/file_utils.dart'
    show chatFilesWithShown, isImageFile, isVideoFile;
import 'chat_status_display.dart';
import 'chat_turn_render_state.dart';

/// An assistant answer as an ordered list of blocks, for a client that
/// renders only plain markdown: everything the mobile app draws inside an
/// answer, in the order it draws it, with the parsing done here.
///
/// The order is the mobile `AssistantMessageWidget`'s, top to bottom:
///
/// 1. [AssistantFilesBlock]: the answer's files (generated images, files the
///    model showed with `display_file`);
/// 2. [AssistantEmbedsBlock]: rich content the answer carries (HTML a tool
///    returned, a page, an MCP App);
/// 3. [AssistantStatusBlock]: the status timeline (web search, knowledge,
///    Hermes tools);
/// 4. [AssistantMarkdownBlock]s, in content order: text, GitHub-style
///    alerts, reasoning, tool calls, code-interpreter runs and other
///    sections, as `segmentAssistantMessage` splits the content, normalised
///    for a plain markdown renderer;
/// 5. [AssistantArtifactsBlock]: the artifacts the answer made or changed,
///    then [AssistantMadeItemsBlock]: the notes and canvases;
/// 6. [AssistantErrorBlock]: the error banner (a Hermes failure's card);
/// 7. [AssistantCodeExecutionBlock]s, one per code execution;
/// 8. [AssistantChangedFilesBlock]: the files a Hermes reply changed;
/// 9. [AssistantSourcesBlock]: what `[n]` cites (the answer's own sources,
///    then those of earlier turns it cites), which the action row shows as a
///    sources pill once the answer is finished;
/// 10. [AssistantFollowUpsBlock]: suggested follow-ups, once finished.
///
/// Not carried: a multi-model turn's merged response, a queued send's
/// banner (hosts read the queue themselves), and the legacy `attachmentIds`
/// of old answers that stored no `files`.
@immutable
sealed class AssistantBlock {
  const AssistantBlock();
}

/// The answer's files, in the order the mobile app shows them: images,
/// then videos, then the rest.
final class AssistantFilesBlock extends AssistantBlock {
  AssistantFilesBlock(
    List<Map<String, dynamic>> files, {
    List<ShownTerminalFile> terminalFiles = const [],
    this.model,
  }) : files = List<Map<String, dynamic>>.unmodifiable(files),
       terminalFiles = List<ShownTerminalFile>.unmodifiable(terminalFiles);

  /// Open WebUI file entries as stored (`type`, `id`/`file_id`, `url`,
  /// `name`, `content_type`, …), the reply's own first.
  final List<Map<String, dynamic>> files;

  /// The files the model showed from a terminal, after [files]: each its
  /// name alone, pictures too, with nothing loaded before a tap.
  final List<ShownTerminalFile> terminalFiles;

  /// The model of the answer these are in: a terminal made per model is
  /// this one's, whatever is shown beside or after the answer.
  final String? model;
}

/// The artifacts an answer made or changed ([madeArtifacts]): each its title,
/// with nothing asked of the server before a tap.
final class AssistantArtifactsBlock extends AssistantBlock {
  AssistantArtifactsBlock(List<MadeArtifact> artifacts)
    : artifacts = List<MadeArtifact>.unmodifiable(artifacts);

  final List<MadeArtifact> artifacts;
}

/// The notes and canvases an answer made or changed ([madeItems]): each its
/// title, with nothing asked of the server before a tap.
final class AssistantMadeItemsBlock extends AssistantBlock {
  AssistantMadeItemsBlock(List<MadeItem> items)
    : items = List<MadeItem>.unmodifiable(items);

  final List<MadeItem> items;
}

/// What a Hermes agent asked to have shown beside the chat ([hermesShown]). Only
/// on the answer itself: an earlier version keeps no record of its tools.
final class AssistantHermesShownBlock extends AssistantBlock {
  AssistantHermesShownBlock(List<HermesShown> shown)
    : shown = List<HermesShown>.unmodifiable(shown);

  final List<HermesShown> shown;
}

/// What an [AssistantEmbed] shows.
enum AssistantEmbedKind {
  /// Inline HTML or SVG: [AssistantEmbed.source].
  html,

  /// A web page by its http(s) address: [AssistantEmbed.source].
  url,

  /// An MCP App: [AssistantEmbed.app].
  mcpApp,
}

/// One piece of rich content, as the mobile app shows it
/// (`WebContentEmbed`, `McpAppEmbed`): loaded only when the user opens it.
@immutable
final class AssistantEmbed {
  const AssistantEmbed.html(String this.source, {this.argsText = ''})
    : kind = AssistantEmbedKind.html,
      app = null;

  const AssistantEmbed.url(String this.source)
    : kind = AssistantEmbedKind.url,
      argsText = '',
      app = null;

  const AssistantEmbed.mcpApp(OpenWebUiMcpApp this.app)
    : kind = AssistantEmbedKind.mcpApp,
      source = null,
      argsText = '';

  final AssistantEmbedKind kind;

  /// [AssistantEmbedKind.html]: the markup. [AssistantEmbedKind.url]: the
  /// address, `//` resolved to https.
  final String? source;

  /// The tool call's arguments as written, for an HTML embed a tool
  /// returned (its `window.args`); empty otherwise.
  final String argsText;

  /// [AssistantEmbedKind.mcpApp]: the app.
  final OpenWebUiMcpApp? app;

  @override
  bool operator ==(Object other) =>
      other is AssistantEmbed &&
      other.kind == kind &&
      other.source == source &&
      other.argsText == argsText &&
      other.app == app;

  @override
  int get hashCode => Object.hash(kind, source, argsText, app);
}

/// [raw] (Open WebUI's `embeds`: a list of sources and MCP App objects, or
/// that list as JSON text, as a tool call's `embeds` attribute holds it)
/// read into what the mobile app shows, in order. An address that names no
/// host, an entry with nothing to show and [isPluginDrawingPage] are left out.
/// [argsText] goes with each HTML embed.
List<AssistantEmbed> assistantEmbeds(Object? raw, {String argsText = ''}) {
  var value = raw;
  for (var depth = 0; depth < 2 && value is String; depth++) {
    final text = value.trim();
    if (text.isEmpty) return const <AssistantEmbed>[];
    try {
      value = jsonDecode(text);
    } on FormatException {
      return const <AssistantEmbed>[];
    }
  }
  final embeds = <AssistantEmbed>[];
  for (final embed in normalizeEmbedList(value)) {
    if (isPluginDrawingPage(embed)) continue;
    if (isMcpAppEmbed(embed)) {
      if (OpenWebUiMcpApp.tryParse(embed) case final app?) {
        embeds.add(AssistantEmbed.mcpApp(app));
      }
      continue;
    }
    final source = extractEmbedSource(embed);
    if (source == null || source.isEmpty) continue;
    if (isRemoteWebEmbedSource(source)) {
      if (resolveRemoteWebEmbedUri(source) case final uri?) {
        embeds.add(AssistantEmbed.url(uri.toString()));
      }
    } else {
      embeds.add(AssistantEmbed.html(source, argsText: argsText));
    }
  }
  return List<AssistantEmbed>.unmodifiable(embeds);
}

/// The rich content the answer itself carries, above its status and text.
final class AssistantEmbedsBlock extends AssistantBlock {
  AssistantEmbedsBlock(List<AssistantEmbed> embeds)
    : embeds = List<AssistantEmbed>.unmodifiable(embeds);

  final List<AssistantEmbed> embeds;
}

/// One line of a status timeline, as the mobile app shows it.
@immutable
final class AssistantStatusLine {
  const AssistantStatusLine({
    required this.description,
    required this.action,
    required this.done,
    required this.queries,
    required this.links,
    required this.details,
    this.phrase,
    this.tool,
    this.count,
    this.query,
  });

  factory AssistantStatusLine.of(ChatStatusUpdate update) =>
      AssistantStatusLine(
        description: resolveStatusDescription(update),
        phrase: resolveStatusPhrase(update),
        tool: failedHermesTool(update),
        count: update.count,
        query: update.query,
        action: update.action,
        done: update.done == true,
        queries: collectStatusQueries(update),
        links: collectStatusLinks(update),
        details: collectStatusDetailItems(update),
      );

  /// What the line reads ([resolveStatusDescription]).
  final String description;

  /// The update's action (`web_search`, `knowledge_search`, …), if any.
  final String? action;

  /// Whether the update reported done.
  final bool done;

  /// Search queries it ran.
  final List<String> queries;

  /// Pages it found.
  final List<StatusLink> links;

  /// Items shown as a snippet under a title.
  final List<ChatStatusItem> details;

  /// When [description] is core's own wording, which ([resolveStatusPhrase]),
  /// for a host that words it in its own language.
  final ChatStatusPhrase? phrase;

  /// The tool that failed ([failedHermesTool]).
  final String? tool;

  /// The update's count (sources found).
  final int? count;

  /// The update's query (what a knowledge search searched for).
  final String? query;
}

/// The status timeline: the row shows the last line (or [toolSummary]),
/// and opens to all of them.
final class AssistantStatusBlock extends AssistantBlock {
  AssistantStatusBlock({
    required List<AssistantStatusLine> lines,
    required this.pending,
    this.toolSummary,
  }) : lines = List<AssistantStatusLine>.unmodifiable(lines);

  final List<AssistantStatusLine> lines;

  /// The row shimmers: the turn is running and what it shows is not done.
  final bool pending;

  /// Set when more than one Hermes tool update shows: the tools, for the
  /// row's "Exploring …" / "Explored …" ([hermesToolGroupSummary]).
  final String? toolSummary;
}

/// A piece of the content: text, reasoning, tool calls, a code-interpreter
/// run or another section, normalised for a plain markdown renderer.
final class AssistantMarkdownBlock extends AssistantBlock {
  const AssistantMarkdownBlock(
    this.block, {
    this.group,
    this.visualizations = const <String, VisualizationCall>{},
  });

  final MessageBlock block;

  /// The group the block shows in, under one header with the blocks next to
  /// it; null when it shows on its own.
  final AssistantSectionGroup? group;

  /// The visualization a call in [block] draws, by the call's id, for each
  /// call whose `toolId` is [kRenderVisualizationToolId]: read from what the
  /// answer's `output` recorded for it ([recordedVisualizations]).
  final Map<String, VisualizationCall> visualizations;
}

/// Reasoning, tool calls and code-interpreter runs with nothing between
/// them, shown as one group under one header, as Open WebUI 0.14 shows them
/// (`groupSectionsOf` and `sectionsFormGroup` in conduit_markdown).
@immutable
final class AssistantSectionGroup {
  const AssistantSectionGroup({required this.id, required this.summary});

  /// The same on every block of the group and while the answer grows: the
  /// place of its first section among the answer's content, as it was
  /// before a call that draws a visualization took a block of its own.
  final String id;

  final SectionGroupSummary summary;
}

/// A compaction Open WebUI's server ran while it wrote the answer, in its
/// place among the content: running ("Compacting context"), failed, or done
/// with the summary it made (empty without one), as the web client's
/// `ContextCompactionLabel` shows it.
final class AssistantCompactionBlock extends AssistantBlock {
  const AssistantCompactionBlock({required this.stage, required this.summary});

  final OutputCompactionStage stage;
  final String summary;
}

/// A drawing Open WebUI's plugin "Inline Visualizer" has in the answer's text, in
/// its place there ([drawnAroundPluginDrawings]). Only the web client can draw it.
final class AssistantPluginDrawingBlock extends AssistantBlock {
  const AssistantPluginDrawingBlock();
}

/// The error banner under the content.
final class AssistantErrorBlock extends AssistantBlock {
  const AssistantErrorBlock({
    required this.text,
    required this.toolsUnsupported,
    this.relayFailure,
    this.failure,
    this.hermes,
  });

  /// Why the answer failed, where that was stored: hosts say its code's
  /// sentence instead of [text], and [text] for a code they do not know.
  final AnswerFailure? failure;

  /// A Hermes turn's failure as Hermes classified it: hosts draw its card
  /// (what broke, a reset time, one action) instead of the banner. Only on
  /// the answer itself, never on an earlier version.
  final HermesErrorSurface? hermes;

  /// The server's or provider's words; empty when it gave none (hosts then
  /// say that an error occurred).
  final String text;

  /// The model refused tool definitions ([isDirectToolsUnsupportedError]):
  /// hosts show their advice to turn web search off instead of [text].
  final bool toolsUnsupported;

  /// A failed relay to one of the user's Tether devices: hosts say what it
  /// means for the turn instead of [text].
  final TetherRelayFailure? relayFailure;
}

/// One code execution, as a header that opens to the code and its result.
final class AssistantCodeExecutionBlock extends AssistantBlock {
  const AssistantCodeExecutionBlock(this.execution);

  final ChatCodeExecution execution;

  /// It has a result: output or an error. Until then it reads "Running …".
  bool get done =>
      execution.result?.error != null || execution.result?.output != null;

  /// It failed.
  bool get isError => execution.result?.error != null;
}

/// The files a Hermes reply's tools changed ([hermesChangedFiles]), with
/// their added and removed lines: a card that opens each file's coloured
/// diff. Only on the answer itself: an earlier version keeps no record of
/// what its tools did.
final class AssistantChangedFilesBlock extends AssistantBlock {
  AssistantChangedFilesBlock(List<HermesDiffFile> files)
    : files = List<HermesDiffFile>.unmodifiable(files);

  final List<HermesDiffFile> files;
}

/// What the answer's `[n]` markers cite, in the order `conduit-cite:` links
/// count them.
final class AssistantSourcesBlock extends AssistantBlock {
  AssistantSourcesBlock(List<ChatSourceReference> sources)
    : sources = List<ChatSourceReference>.unmodifiable(sources);

  final List<ChatSourceReference> sources;
}

/// Suggested follow-ups, at most three ([visibleFollowUps]).
final class AssistantFollowUpsBlock extends AssistantBlock {
  AssistantFollowUpsBlock(List<String> followUps)
    : followUps = List<String>.unmodifiable(followUps);

  final List<String> followUps;
}

/// The follow-ups an answer offers: trimmed, non-empty, at most three.
List<String> visibleFollowUps(List<String> followUps) => followUps
    .map((s) => s.trim())
    .where((s) => s.isNotEmpty)
    .take(3)
    .toList(growable: false);

const String _typingIndicator = '[TYPING_INDICATOR]';
const String _searchBanner = '🔍 Searching the web...';

/// [raw] without the placeholders older streams left at its start.
String stripAssistantContentPlaceholders(String raw) {
  var text = raw;
  if (text.startsWith(_typingIndicator)) {
    text = text.substring(_typingIndicator.length);
  }
  if (text.startsWith(_searchBanner)) {
    text = text.substring(_searchBanner.length);
  }
  return text;
}

final RegExp _standaloneBase64Image = RegExp(
  r'(^|\n)([ \t]*)(data:image/[^;\s]+;base64,[A-Za-z0-9+/=]+)(?=(?:[ \t]*\n|$))',
  multiLine: true,
);

/// [content] with each base64 image that stands alone on its line turned
/// into a markdown image, as image generators sometimes answer.
String markStandaloneBase64Images(String content) {
  if (!content.contains('data:image/')) return content;
  return content.replaceAllMapped(_standaloneBase64Image, (match) {
    final linePrefix = match.group(1) ?? '';
    final indentation = match.group(2) ?? '';
    final imageData = match.group(3)!;
    return '$linePrefix$indentation![Generated Image]($imageData)';
  });
}

/// The answer text the content blocks are made from: [raw] with
/// [stripAssistantContentPlaceholders] and [markStandaloneBase64Images].
String assistantDisplayContent(String raw) =>
    markStandaloneBase64Images(stripAssistantContentPlaceholders(raw));

/// [message]'s blocks (see [AssistantBlock] for the order).
///
/// [content] replaces the message's text: a live turn's newest text, which
/// can be ahead of the transcript's copy. [streaming] says whether the
/// answer is still being written; by default it is whatever the mobile app
/// would decide ([chatTurnPhaseForMessage] is running). While streaming, an
/// unfinished section is held back, follow-ups wait, and the status
/// timeline keeps every update.
///
/// [live] parses a streaming answer incrementally, re-reading only what can
/// still change since the last call; give the same one for every frame of
/// one answer. The result is the same as without it.
///
/// [unnamedTool] names a Hermes tool that reports no name in the status
/// summary; a host passes the word in its user's language, as the mobile app
/// passes its own.
///
/// [carriedSources] are the sources of earlier turns the answer cites
/// (`ConversationCitations.carriedSources`), listed after its own.
///
/// Empty for anything but an assistant message.
List<AssistantBlock> assistantMessageBlocks(
  ChatMessage message, {
  String? content,
  bool? streaming,
  StreamingContentBlocks? live,
  String unnamedTool = 'tool',
  List<ChatSourceReference> carriedSources = const <ChatSourceReference>[],
}) {
  if (message.role != 'assistant') return const <AssistantBlock>[];
  final isStreaming =
      streaming ?? chatTurnPhaseForMessage(message) == ChatTurnPhase.running;
  return _assemble(
    content: content ?? message.content,
    streaming: isStreaming,
    live: live,
    model: message.model,
    files: message.files,
    embeds: message.embeds,
    output: message.output,
    attachmentIds: message.attachmentIds,
    statusHistory: message.statusHistory,
    error: message.error,
    relayFailure: message.error?.relay,
    hermesError: hermesErrorSurfaceOf(message),
    changedFiles: hermesChangedFiles(message.statusHistory),
    shown: hermesShown(message.statusHistory),
    codeExecutions: message.codeExecutions,
    sources: [...message.sources, ...carriedSources],
    followUps: message.followUps,
    unnamedTool: unnamedTool,
  );
}

/// The blocks of an earlier answer to the same prompt, as the mobile app
/// shows it when paged to: its own content, files, error, code executions,
/// sources (then [carriedSources], as [assistantMessageBlocks] takes them)
/// and follow-ups. A version keeps no status timeline.
List<AssistantBlock> assistantVersionBlocks(
  ChatMessageVersion version, {
  List<ChatSourceReference> carriedSources = const <ChatSourceReference>[],
}) => _assemble(
  content: version.content,
  streaming: false,
  live: null,
  model: version.model,
  files: version.files,
  embeds: version.embeds,
  output: version.output,
  attachmentIds: null,
  statusHistory: const <ChatStatusUpdate>[],
  error: version.error,
  relayFailure: version.error?.relay,
  codeExecutions: version.codeExecutions,
  sources: [...version.sources, ...carriedSources],
  followUps: version.followUps,
  // A version keeps no status timeline, so names no tool.
  unnamedTool: 'tool',
);

List<AssistantBlock> _assemble({
  required String content,
  required bool streaming,
  required StreamingContentBlocks? live,
  required String? model,
  required List<Map<String, dynamic>>? files,
  required List<Map<String, dynamic>>? embeds,
  required List<Map<String, dynamic>>? output,
  required List<String>? attachmentIds,
  required List<ChatStatusUpdate> statusHistory,
  required ChatMessageError? error,
  required TetherRelayFailure? relayFailure,
  HermesErrorSurface? hermesError,
  List<HermesDiffFile> changedFiles = const <HermesDiffFile>[],
  List<HermesShown> shown = const <HermesShown>[],
  required List<ChatCodeExecution> codeExecutions,
  required List<ChatSourceReference> sources,
  required List<String> followUps,
  required String unnamedTool,
}) {
  final blocks = <AssistantBlock>[];

  final shownFiles = chatFilesWithShown(
    files,
    displayedChatFiles(output),
    attachmentIds: attachmentIds,
  ).whereType<Map<String, dynamic>>().toList(growable: false);
  final terminalFiles = displayedTerminalFiles(output);
  if (shownFiles.isNotEmpty || terminalFiles.isNotEmpty) {
    // Images first, then videos, then the rest, each in their own order,
    // as the mobile app draws them.
    blocks.add(
      AssistantFilesBlock(
        [
          ...shownFiles.where(isImageFile),
          ...shownFiles.where(
            (file) => !isImageFile(file) && isVideoFile(file),
          ),
          ...shownFiles.where(
            (file) => !isImageFile(file) && !isVideoFile(file),
          ),
        ],
        terminalFiles: terminalFiles,
        model: model,
      ),
    );
  }

  final shownEmbeds = assistantEmbeds(embeds);
  if (shownEmbeds.isNotEmpty) blocks.add(AssistantEmbedsBlock(shownEmbeds));

  final (:timeline, :leftOut) = splitAttachmentsLeftOut(statusHistory);
  final statuses = filterVisibleStatusUpdates(timeline, isStreaming: streaming);
  if (statuses.isNotEmpty) {
    final hermesTools = statuses.where(isHermesToolStatus).toList();
    final grouped = hermesTools.length > 1;
    blocks.add(
      AssistantStatusBlock(
        lines: [for (final update in statuses) AssistantStatusLine.of(update)],
        pending:
            streaming &&
            (grouped
                ? hermesTools.any((update) => update.done != true)
                : statuses.last.done != true),
        toolSummary: grouped
            ? hermesToolGroupSummary(hermesTools, unnamedTool: unnamedTool)
            : null,
      ),
    );
  }
  if (leftOut != null) {
    blocks.add(
      AssistantStatusBlock(
        lines: [AssistantStatusLine.of(leftOut)],
        pending: false,
      ),
    );
  }

  final sourceNumbers = SourceReferenceHelper.citationNumbers(sources);
  final split = output == null
      ? null
      : live?._compactionSplit(output) ?? _CompactionSplit.of(output);
  final tail = split?.tailFor(content, streaming: streaming);
  if (split != null && tail != null) {
    blocks.addAll(
      live?._headBlocks(split, sourceNumbers, streaming: streaming) ??
          split.headBlocks(streaming: streaming, sourceNumbers: sourceNumbers),
    );
    final text = assistantDisplayContent(tail);
    if (text.trim().isNotEmpty) {
      blocks.addAll(
        _textBlocks(
          text,
          live: live,
          streaming: streaming,
          sourceNumbers: sourceNumbers,
        ),
      );
    }
  } else {
    final text = assistantDisplayContent(content);
    if (text.trim().isNotEmpty) {
      blocks.addAll(
        _textBlocks(
          text,
          live: live,
          streaming: streaming,
          sourceNumbers: sourceNumbers,
        ),
      );
    }
  }
  final pieces = _keepOnlyRecordedVisualizations(blocks, output);

  final artifacts = madeArtifacts(output);
  if (artifacts.isNotEmpty) blocks.add(AssistantArtifactsBlock(artifacts));
  final items = madeItems(output);
  if (items.isNotEmpty) blocks.add(AssistantMadeItemsBlock(items));
  if (shown.isNotEmpty) blocks.add(AssistantHermesShownBlock(shown));

  if (error != null) {
    blocks.add(
      AssistantErrorBlock(
        text: answerErrorText(error),
        toolsUnsupported:
            error.failure?.known == AnswerErrorCode.toolsUnsupported ||
            (error.failure == null &&
                isDirectToolsUnsupportedError(error.content)),
        failure: error.failure,
        relayFailure: relayFailure,
        hermes: hermesError,
      ),
    );
  }

  blocks.addAll(codeExecutions.map(AssistantCodeExecutionBlock.new));

  if (changedFiles.isNotEmpty) {
    blocks.add(AssistantChangedFilesBlock(changedFiles));
  }

  if (sources.isNotEmpty) blocks.add(AssistantSourcesBlock(sources));

  if (!streaming) {
    final offered = visibleFollowUps(followUps);
    if (offered.isNotEmpty) blocks.add(AssistantFollowUpsBlock(offered));
  }

  return List<AssistantBlock>.unmodifiable(_withSectionGroups(blocks, pieces));
}

/// [blocks], with each content block of a run of sections that shows as one
/// group carrying that group.
///
/// [pieces] are the blocks [_keepOnlyRecordedVisualizations] cut from a
/// later part of a tool-call block, with the place of their first call in
/// it. A group is named by where its first section was before that cut, so
/// a call that starts drawing a visualization renames no group after it.
List<AssistantBlock> _withSectionGroups(
  List<AssistantBlock> blocks,
  Map<AssistantBlock, int> pieces,
) {
  // A block that draws a visualization stands alone, as Open WebUI draws
  // one outside any group.
  List<GroupSection>? sectionsAt(int index) => switch (blocks[index]) {
    AssistantMarkdownBlock(:final block, :final visualizations)
        when visualizations.isEmpty =>
      groupSectionsOf(block),
    _ => null,
  };
  var content = -1;
  final places = [
    for (final block in blocks)
      if (pieces[block] case final place?)
        '$content.$place'
      else if (block is AssistantMarkdownBlock ||
          block is AssistantCompactionBlock ||
          block is AssistantPluginDrawingBlock)
        '${++content}'
      else
        '',
  ];
  final result = <AssistantBlock>[];
  var index = 0;
  while (index < blocks.length) {
    final first = sectionsAt(index);
    if (first == null) {
      result.add(blocks[index++]);
      continue;
    }
    final sections = [...first];
    var end = index + 1;
    for (; end < blocks.length; end++) {
      final next = sectionsAt(end);
      if (next == null) break;
      sections.addAll(next);
    }
    if (sectionsFormGroup(sections)) {
      final group = AssistantSectionGroup(
        id: places[index],
        summary: SectionGroupSummary.of(sections),
      );
      for (final block in blocks.sublist(index, end)) {
        result.add(
          AssistantMarkdownBlock(
            (block as AssistantMarkdownBlock).block,
            group: group,
            visualizations: block.visualizations,
          ),
        );
      }
    } else {
      result.addAll(blocks.sublist(index, end));
    }
    index = end;
  }
  return result;
}

/// Reads the visualization calls in [blocks] from what [output] records
/// ([recordedVisualizations]): the first call with a recorded id and the
/// arguments recorded for it ([RecordedVisualization.matches]) draws what
/// was recorded, in a block of its own, so the calls before and after it
/// can still group as Open WebUI groups them around one (`flushDetails`);
/// any other is an ordinary tool call.
///
/// While two rows carry one id, only the recorded arguments are read
/// (`shared` in [RecordedVisualization.argumentsFor]).
///
/// Returns each block cut from a later part of a tool-call block, with the
/// place of its first call there.
Map<AssistantBlock, int> _keepOnlyRecordedVisualizations(
  List<AssistantBlock> blocks,
  List<Map<String, dynamic>>? output,
) {
  final pieces = Map<AssistantBlock, int>.identity();
  Map<String, RecordedVisualization>? recorded;
  Map<String, int>? rows;
  final drawn = <String>{};
  for (var index = 0; index < blocks.length; index++) {
    if (blocks[index]
        case AssistantMarkdownBlock(
          block: ToolCallsMessageBlock(:final calls, :final standalone),
        )
        when calls.any((call) => call.toolId == kRenderVisualizationToolId)) {
      recorded ??= recordedVisualizations(output);
      rows ??= _visualizationRows(blocks.skip(index));
      final cut = <AssistantMarkdownBlock>[];
      void add(AssistantMarkdownBlock piece, int place) {
        if (place > 0) pieces[piece] = place;
        cut.add(piece);
      }

      var ordinary = <MessageToolCall>[];
      var ordinaryFrom = 0;
      void endOrdinary() {
        if (ordinary.isEmpty) return;
        add(
          AssistantMarkdownBlock(
            ToolCallsMessageBlock(ordinary, standalone: standalone),
          ),
          ordinaryFrom,
        );
        ordinary = <MessageToolCall>[];
      }

      for (final (place, call) in calls.indexed) {
        final record = call.toolId == kRenderVisualizationToolId
            ? recorded[call.id]
            : null;
        if (record != null &&
            record.matches(call.arguments) &&
            drawn.add(call.id)) {
          endOrdinary();
          add(
            AssistantMarkdownBlock(
              ToolCallsMessageBlock([call], standalone: standalone),
              visualizations: {
                call.id: record.read(
                  call.arguments,
                  shared: rows[call.id]! > 1,
                ),
              },
            ),
            place,
          );
        } else {
          if (ordinary.isEmpty) ordinaryFrom = place;
          ordinary.add(
            call.toolId == kRenderVisualizationToolId
                ? call.withToolId('')
                : call,
          );
        }
      }
      endOrdinary();
      blocks.replaceRange(index, index + 1, cut);
      index += cut.length - 1;
    }
  }
  return pieces;
}

/// How many rows in [blocks] carry each id of a
/// [kRenderVisualizationToolId] call.
Map<String, int> _visualizationRows(Iterable<AssistantBlock> blocks) {
  final rows = <String, int>{};
  for (final block in blocks) {
    if (block case AssistantMarkdownBlock(
      block: ToolCallsMessageBlock(:final calls),
    )) {
      for (final call in calls) {
        if (call.toolId == kRenderVisualizationToolId) {
          rows.update(call.id, (count) => count + 1, ifAbsent: () => 1);
        }
      }
    }
  }
  return rows;
}

/// An answer's [output] cut at its compactions, rendered once for that
/// output: the stretches of items before the last compaction with the
/// compactions between them ([head], which no later text changes), and the
/// stretch after it ([lastRun]).
final class _CompactionSplit {
  _CompactionSplit._(this.output, this.render, this.head, this.lastRun);

  /// The split of [output]; null when it holds no compaction.
  static _CompactionSplit? of(List<Map<String, dynamic>> output) {
    final compactions = outputCompactions(output);
    if (compactions.isEmpty) return null;
    String render(List<Map<String, dynamic>> items) =>
        renderStructuredOutputBlocks(parseOpenWebUIStructuredOutput(items));
    final head = <Object>[];
    var start = 0;
    for (final compaction in compactions) {
      head
        ..add(render(output.sublist(start, compaction.index)))
        ..add(compaction);
      start = compaction.index + 1;
    }
    return _CompactionSplit._(
      output,
      render(output),
      List<Object>.unmodifiable(head),
      render(output.sublist(start)),
    );
  }

  final List<Map<String, dynamic>> output;

  /// What the whole output renders.
  final String render;

  final List<Object> head;
  final String lastRun;

  /// The content of the stretch after the last compaction, or null to leave
  /// [content] as it is.
  ///
  /// The content is cut only where it is what the output renders: exactly,
  /// or, while the answer is being written ([streaming]), followed by text
  /// the output has not caught up with yet, which belongs to that last
  /// stretch.
  String? tailFor(String content, {required bool streaming}) {
    if (content == render) return lastRun;
    if (streaming && content.startsWith(render)) {
      return '$lastRun${content.substring(render.length)}';
    }
    return null;
  }

  /// [head] as it shows. A compaction still running shows only while the
  /// answer is written, as the web client hides one on a finished answer.
  Iterable<Object> shownHead({required bool streaming}) => head.where(
    (piece) =>
        streaming ||
        piece is! OutputCompaction ||
        piece.stage != OutputCompactionStage.running,
  );

  /// [shownHead] as blocks.
  List<AssistantBlock> headBlocks({
    required bool streaming,
    required List<int> sourceNumbers,
  }) => [
    for (final piece in shownHead(streaming: streaming))
      ...switch (piece) {
        final String part => _textBlocks(
          assistantDisplayContent(part),
          streaming: streaming,
          sourceNumbers: sourceNumbers,
        ),
        final OutputCompaction compaction => [
          AssistantCompactionBlock(
            stage: compaction.stage,
            summary: compaction.summary,
          ),
        ],
        _ => const <AssistantBlock>[],
      },
  ];
}

/// [text] (already through [assistantDisplayContent]) as blocks, with one for
/// each drawing of a plugin. Only the last stretch can still grow; [live] keeps
/// those before it.
List<AssistantBlock> _textBlocks(
  String text, {
  StreamingContentBlocks? live,
  required bool streaming,
  required List<int> sourceNumbers,
}) {
  final pieces = drawnAroundPluginDrawings(text, streaming: streaming);
  List<AssistantBlock> closed(List<String?> pieces) => [
    for (final piece in pieces)
      if (piece == null)
        const AssistantPluginDrawingBlock()
      else
        for (final block in plainMarkdownContentBlocks(
          piece,
          streaming: false,
          sourceNumbers: sourceNumbers,
        ))
          AssistantMarkdownBlock(block),
  ];
  final last = pieces.lastOrNull;
  final before = pieces.sublist(0, pieces.length - (last == null ? 0 : 1));
  return [
    ...live?._closedPieces(before, sourceNumbers, closed) ?? closed(before),
    if (last != null)
      for (final block
          in live?.blocks(
                last,
                sourceNumbers: sourceNumbers,
                streaming: streaming,
              ) ??
              plainMarkdownContentBlocks(
                last,
                streaming: streaming,
                sourceNumbers: sourceNumbers,
              ))
        AssistantMarkdownBlock(block),
  ];
}

/// A stretch of an answer's text, or a compaction between two of them. One with
/// neither is a plugin's drawing ([AssistantPluginDrawingBlock]).
typedef AnswerPiece = ({String? text, OutputCompaction? compaction});

/// An answer's text cut at the compactions the server ran while it wrote it, and
/// at a plugin's drawings in it, for a host that draws the text itself: the same
/// cut as [assistantMessageBlocks] makes. One for each answer shown, frame after
/// frame.
final class AnswerCompactions {
  _CompactionSplit? _split;
  List<Map<String, dynamic>>? _output;

  /// The split [content] was last cut at.
  _CompactionSplit? _shown;

  /// [content]'s pieces in order, without the blank ones: all of it as one
  /// where it is not cut.
  ///
  /// While the answer is being written the page's text can be a frame behind
  /// [output]. It is then cut where it was, so the line does not blink.
  List<AnswerPiece> piecesOf(
    String content,
    List<Map<String, dynamic>>? output, {
    required bool streaming,
  }) {
    if (output == null) {
      _split = _shown = null;
    } else if (_output case final kept? when _sameItems(kept, output)) {
      // The same split.
    } else {
      _split = _CompactionSplit.of(output);
    }
    _output = output;
    for (final split in [_split, if (streaming) _shown]) {
      final tail = split?.tailFor(content, streaming: streaming);
      if (split == null || tail == null) continue;
      _shown = split;
      return [
        for (final piece in split.shownHead(streaming: streaming))
          if (piece is OutputCompaction)
            (text: null, compaction: piece)
          else if (piece is String)
            ..._textPieces(piece, streaming: false),
        ..._textPieces(tail, streaming: streaming),
      ];
    }
    return _textPieces(content, streaming: streaming);
  }

  static List<AnswerPiece> _textPieces(
    String text, {
    required bool streaming,
  }) => [
    for (final piece in drawnAroundPluginDrawings(text, streaming: streaming))
      if (piece == null || piece.trim().isNotEmpty)
        (text: piece, compaction: null),
  ];
}

/// [content] (already through [assistantDisplayContent]) as content blocks
/// for a plain markdown renderer: `segmentAssistantMessage`, then
/// `normalizeBlocksForPlainMarkdown`, where `[n]` becomes a `conduit-cite:`
/// link to the place of the source [sourceNumbers] numbers n
/// (`SourceReferenceHelper.citationNumbers`), then
/// `liftMarkdownAlerts`, which gives each GitHub-style alert a block of its
/// own, as the mobile renderer draws them.
List<MessageBlock> plainMarkdownContentBlocks(
  String content, {
  required bool streaming,
  required List<int> sourceNumbers,
}) => liftMarkdownAlerts(
  normalizeBlocksForPlainMarkdown(
    segmentAssistantMessage(content, streaming: streaming),
    hasSources: sourceNumbers.isNotEmpty,
    sourceNumbers: sourceNumbers,
    growing: streaming,
  ),
);

/// Content blocks for one streaming answer, frame after frame, without
/// re-reading what can no longer change.
///
/// A streaming answer only grows at its end. Once a stretch of it is closed
/// -- it ends at a blank line outside code, math, HTML blocks and
/// `<details>` sections, and the line after it has arrived -- nothing that
/// arrives later can change how that stretch parses. So that stretch is
/// parsed once and kept, and each frame parses only the open tail after it.
/// Joined, the two are what [plainMarkdownContentBlocks] gives for the whole
/// answer.
///
/// Falls back to a whole parse each frame when the text was replaced rather
/// than extended, when the sources' numbers changed, and when it holds a
/// link reference definition (whose removal reflows the whole message).
/// Immutable snapshot of [StreamingContentBlocks]'s closed prefix, so a final
/// synchronous parse on another isolate can reuse the closed stretch without
/// re-parsing it.
final class StreamingContentPrefix {
  const StreamingContentPrefix({
    required this.prefix,
    required this.blocks,
    required this.sourceNumbers,
  });

  final String prefix;
  final List<MessageBlock> blocks;
  final List<int> sourceNumbers;

  StreamingContentBlocks toStreamingBlocks() =>
      StreamingContentBlocks.fromClosedPrefix(this);
}

final class StreamingContentBlocks {
  StreamingContentBlocks();

  /// Restores a previously closed prefix snapshot (used for finalizing a turn
  /// with `streaming: false` without re-parsing what is already closed).
  StreamingContentBlocks.fromClosedPrefix(StreamingContentPrefix snapshot)
    : _prefix = snapshot.prefix,
      _prefixBlocks = snapshot.blocks,
      _sourceNumbers = snapshot.sourceNumbers;

  /// The closed stretch: the answer's first [_prefix.length] characters.
  String _prefix = '';
  List<MessageBlock> _prefixBlocks = const <MessageBlock>[];
  List<int> _sourceNumbers = const <int>[];
  _CutScanner _scanner = _CutScanner();

  /// Characters of the answer kept from the last frame, for tests and
  /// diagnostics.
  @visibleForTesting
  int get closedLength => _prefix.length;

  /// Snapshot of the closed prefix, or null while nothing is closed yet.
  StreamingContentPrefix? get closedPrefix => _prefix.isEmpty
      ? null
      : StreamingContentPrefix(
          prefix: _prefix,
          blocks: _prefixBlocks,
          sourceNumbers: _sourceNumbers,
        );

  /// The answer's output cut at its compactions, and the blocks of the
  /// stretch before its last one: kept while the output stays the same, so
  /// a frame re-reads only the text after that compaction.
  _CompactionSplit? _split;
  List<AssistantBlock>? _head;
  List<int> _headNumbers = const <int>[];
  bool _headStreaming = true;

  _CompactionSplit? _compactionSplit(List<Map<String, dynamic>> output) {
    final kept = _split;
    if (kept != null && _sameItems(kept.output, output)) return kept;
    _head = null;
    return _split = _CompactionSplit.of(output);
  }

  List<AssistantBlock> _headBlocks(
    _CompactionSplit split,
    List<int> sourceNumbers, {
    required bool streaming,
  }) {
    final kept = _head;
    if (kept != null &&
        _headStreaming == streaming &&
        const ListEquality<int>().equals(sourceNumbers, _headNumbers)) {
      return kept;
    }
    _headNumbers = sourceNumbers;
    _headStreaming = streaming;
    return _head = split.headBlocks(
      streaming: streaming,
      sourceNumbers: sourceNumbers,
    );
  }

  /// The stretches before the one that grows, and their blocks.
  List<String?> _pieces = const [];
  List<AssistantBlock> _pieceBlocks = const [];
  List<int> _pieceNumbers = const [];

  List<AssistantBlock> _closedPieces(
    List<String?> pieces,
    List<int> sourceNumbers,
    List<AssistantBlock> Function(List<String?> pieces) read,
  ) {
    if (!const ListEquality<String?>().equals(pieces, _pieces) ||
        !const ListEquality<int>().equals(sourceNumbers, _pieceNumbers)) {
      _pieceBlocks = read(pieces);
      _pieces = pieces;
      _pieceNumbers = sourceNumbers;
    }
    return _pieceBlocks;
  }

  /// [content]'s blocks, as [plainMarkdownContentBlocks] gives them.
  ///
  /// The closed prefix has no open fences, math, HTML or `<details>` sections,
  /// so its blocks match both streaming and final parses; when [streaming] is
  /// false (the final snapshot of a turn), only the unclosed tail re-parses.
  List<MessageBlock> blocks(
    String content, {
    required List<int> sourceNumbers,
    bool streaming = true,
  }) {
    final references =
        ConduitMarkdownPreprocessor.hasLinkReferenceDefinitionLine(content);
    if (!const ListEquality<int>().equals(sourceNumbers, _sourceNumbers) ||
        references ||
        !content.startsWith(_prefix) ||
        !_scanner.goesOn(content)) {
      _reset(sourceNumbers);
      if (references) return _parse(content, streaming: streaming);
    }

    if (streaming) {
      final cut = _scanner.advance(content);
      if (cut > _prefix.length) {
        // No end is still being written there.
        final closed = _parse(
          content.substring(_prefix.length, cut),
          streaming: false,
        );
        _prefixBlocks = _join(_prefixBlocks, closed);
        _prefix = content.substring(0, cut);
      }
    }
    final tail = content.substring(_prefix.length);
    return List<MessageBlock>.unmodifiable(
      _join(_prefixBlocks, _parse(tail, streaming: streaming)),
    );
  }

  void _reset(List<int> sourceNumbers) {
    _prefix = '';
    _prefixBlocks = const <MessageBlock>[];
    _sourceNumbers = sourceNumbers;
    _scanner = _CutScanner();
  }

  List<MessageBlock> _parse(String content, {required bool streaming}) =>
      plainMarkdownContentBlocks(
        content,
        streaming: streaming,
        sourceNumbers: _sourceNumbers,
      );

  /// [before] then [after], as one parse of both would give them: text on
  /// either side of a cut is one block. (A cut never falls right before a
  /// section, so two tool-call groups never meet there.)
  static List<MessageBlock> _join(
    List<MessageBlock> before,
    List<MessageBlock> after,
  ) {
    if (before.isEmpty) return after;
    if (after.isEmpty) return before;
    final last = before.last;
    final first = after.first;
    if (last is TextMessageBlock && first is TextMessageBlock) {
      return <MessageBlock>[
        ...before.take(before.length - 1),
        TextMessageBlock('${last.markdown}\n\n${first.markdown}'),
        ...after.skip(1),
      ];
    }
    return <MessageBlock>[...before, ...after];
  }
}

/// Whether [a] and [b] hold the same item objects, in order: an output that
/// did not change, though a message's copy may wrap its list anew. Items are
/// replaced, never changed in place, when the output changes.
bool _sameItems(List<Map<String, dynamic>> a, List<Map<String, dynamic>> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var index = 0; index < a.length; index++) {
    if (!identical(a[index], b[index])) return false;
  }
  return true;
}

final RegExp _detailsOpen = RegExp(r'<details\b', caseSensitive: false);
final RegExp _detailsClose = RegExp(r'</details>', caseSensitive: false);
final RegExp _htmlBlockOpen = RegExp(
  r'^[ ]{0,3}<(pre|script|style|textarea)(?=[\s>]|$)|^[ ]{0,3}<!--',
  caseSensitive: false,
);

/// Finds the last place a streaming answer can be cut: the start of a line
/// that follows exactly one empty line, where everything before is closed.
///
/// It reads each line once, as the answer grows, keeping what is open at
/// the end of the last line it read. Conservative: an unusual line only
/// keeps the stretch open for longer, which costs time, never correctness.
final class _CutScanner {
  /// Where the next unread line starts.
  int _offset = 0;

  /// The last cut found.
  int _cut = 0;

  // What is open after the last line read.
  /// The backtick run that opened a code span, or 0.
  int _ticks = 0;

  /// Where fenced code is, in list items and quotes too.
  final _fences = FenceReader();

  /// What was read.
  String _seen = '';

  /// `<details>` sections open outside code. Inside code a tag is text, to
  /// the segmenter as to the mobile renderer.
  int _details = 0;

  /// Whether the last tool-call section opened, in code or not, has no
  /// `</details>` after it. While an answer streams, such a call is dropped
  /// with everything after it, wherever it stands, so nothing after it may
  /// be parsed on its own. An opening tag that does not end on its line
  /// may be one.
  bool _toolCallOpen = false;
  int _doubleDollars = 0;
  int _brackets = 0;
  int _parens = 0;
  String? _htmlEnd;

  // The two lines before the next one.
  String? _previous;
  String? _beforePrevious;

  /// The last safe cut in [content], reading only lines not read before.
  /// Only a line that has its newline counts; the one being written does
  /// not.
  int advance(String content) {
    final from = _offset;
    while (true) {
      final newline = content.indexOf('\n', _offset);
      if (newline < 0) break;
      final line = content.substring(_offset, newline);
      if (_closedBefore(line)) _cut = _offset;
      _read(line);
      _offset = newline + 1;
    }
    if (_offset > from) _seen = content.substring(0, _offset);
    return _cut;
  }

  /// Whether [content] goes on from what was read. The end of an answer is
  /// written anew as more of it comes, and can be shorter then.
  bool goesOn(String content) => content.startsWith(_seen);

  /// Whether the answer can be cut right before [line]: it follows exactly
  /// one empty line, after a line with no trailing whitespace, with nothing
  /// open; and [line] starts fresh (not indented, not a section).
  bool _closedBefore(String line) {
    final previous = _previous;
    final beforePrevious = _beforePrevious;
    if (previous == null || previous.isNotEmpty) return false;
    if (beforePrevious == null ||
        beforePrevious.trim().isEmpty ||
        beforePrevious.trimRight().length != beforePrevious.length) {
      return false;
    }
    if (_ticks != 0 ||
        !_fences.settled ||
        _details != 0 ||
        _toolCallOpen ||
        _doubleDollars.isOdd ||
        _brackets != 0 ||
        _parens != 0 ||
        _htmlEnd != null) {
      return false;
    }
    if (line.trim().isEmpty) return false;
    final first = line.codeUnitAt(0);
    if (first == 0x20 || first == 0x09) return false;
    // Display math is padded with blank lines of its own; next to a cut
    // they would be lost.
    if (line.startsWith(r'$$') ||
        line.startsWith(r'\[') ||
        beforePrevious.endsWith(r'$$') ||
        beforePrevious.endsWith(r'\]')) {
      return false;
    }
    return !_detailsOpen.hasMatch(line);
  }

  void _read(String line) {
    _beforePrevious = _previous;
    _previous = line;
    _followToolCalls(line);

    for (final (line, fence) in _fences.add(line)) {
      _readSettled(line, fence);
    }
  }

  void _readSettled(String line, FencedLine fence) {
    // A blank line and a fence end a paragraph, and a code span with it. Code
    // is code, sections and all.
    if (line.trim().isEmpty ||
        fence == FencedLine.code ||
        fence == FencedLine.nested) {
      _ticks = 0;
      return;
    }
    if (fence == FencedLine.words) {
      _readWords(line.substring(0, line.lastIndexOf('```')));
      _ticks = 0;
    } else {
      _readWords(line);
    }
  }

  void _readWords(String line) {
    final htmlEnd = _htmlEnd;
    if (htmlEnd != null) {
      if (line.toLowerCase().contains(htmlEnd)) _htmlEnd = null;
    } else if (_ticks == 0) {
      final open = _htmlBlockOpen.firstMatch(line);
      if (open != null) {
        final tag = open.group(1)?.toLowerCase();
        final end = tag == null ? '-->' : '</$tag>';
        if (!line.toLowerCase().substring(open.end).contains(end)) {
          _htmlEnd = end;
        }
      }
    }

    // Backtick runs open and close code spans; math
    // delimiters and sections count only outside them.
    final outside = StringBuffer();
    var index = 0;
    while (index < line.length) {
      final unit = line.codeUnitAt(index);
      if (unit == 0x60) {
        outside.write(' ');
        var end = index + 1;
        while (end < line.length && line.codeUnitAt(end) == 0x60) {
          end++;
        }
        final run = end - index;
        if (_ticks == 0) {
          _ticks = run;
        } else if (run == _ticks) {
          _ticks = 0;
        }
        index = end;
        continue;
      }
      if (_ticks == 0) {
        outside.writeCharCode(unit);
        if (unit == 0x24 &&
            index + 1 < line.length &&
            line.codeUnitAt(index + 1) == 0x24) {
          _doubleDollars++;
          index += 2;
          continue;
        }
        if (unit == 0x5C && index + 1 < line.length) {
          final next = line.codeUnitAt(index + 1);
          if (next == 0x5B) _brackets++; // \[
          if (next == 0x5D && _brackets > 0) _brackets--; // \]
          if (next == 0x28) _parens++; // \(
          if (next == 0x29 && _parens > 0) _parens--; // \)
          outside.writeCharCode(next);
          index += 2;
          continue;
        }
      }
      index++;
    }

    final text = outside.toString();
    _details += _detailsOpen.allMatches(text).length;
    _details -= _detailsClose.allMatches(text).length;
    if (_details < 0) _details = 0;
  }

  /// Follows tool-call sections as the streaming strip sees them: the last
  /// opener counts, code or not, until a `</details>` follows it.
  void _followToolCalls(String line) {
    final opens = _detailsOpen.allMatches(line).toList(growable: false);
    for (final open in opens.reversed) {
      final end = line.indexOf('>', open.end);
      if (end >= 0 &&
          !line
              .substring(open.start, end)
              .toLowerCase()
              .contains('tool_calls')) {
        continue;
      }
      _toolCallOpen = !_detailsClose.hasMatch(line.substring(open.end));
      return;
    }
    if (_toolCallOpen && _detailsClose.hasMatch(line)) _toolCallOpen = false;
  }
}
