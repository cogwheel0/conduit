import 'dart:collection';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:conduit_core/features/artifacts/made_item.dart';
import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart';
import 'package:conduit_core/features/chat/utils/openwebui_tasks.dart';
import 'package:conduit_core/features/chat/attachments/other_model_files.dart'
    show isFileOnNoServer;
import 'package:conduit_core/features/chat/utils/file_utils.dart'
    show isLibraryAttachment, libraryAttachmentOf;
import 'package:conduit_core/features/chat/views/chat_status_display.dart';
import 'package:conduit_core/features/chat/utils/server_written_messages.dart'
    as core_rows
    show
        ServerWrittenKind,
        ServerWrittenRow,
        SubAgentOutcome,
        serverWrittenChatsOf,
        serverWrittenKindOf,
        serverWrittenKindOfMessage,
        serverWrittenProcessesOf,
        serverWrittenRowsOf;
import 'package:conduit_core/features/direct_connections/services/direct_adapter_helpers.dart'
    show isDirectToolLoopNoAnswerError;
import 'package:conduit_core/features/direct_connections/services/direct_refusal_words.dart'
    show isDirectTooManyImagesError;
import 'package:conduit_core/features/hermes/models/hermes_error_surface.dart';
import 'package:conduit_core/features/hermes/models/hermes_inline_diff.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show hermesDesktopModel;
import 'package:conduit_core/features/hermes/models/hermes_shown.dart';
import 'package:conduit_core/features/mcp_apps/openwebui_mcp_app.dart';
import 'package:conduit_core/features/visualizations/visualization_call.dart';
import 'package:conduit_core/features/visualizations/visualization_recorded.dart'
    show recordedVisualizations;
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show AnswerSource;
import 'package:conduit_core/models/chat_message.dart' as core;
import 'package:conduit_core/services/chat_completion_transport.dart'
    show
        isHeldReplyUnresolvedError,
        isMessageNotSentError,
        isReplyStillRunningError,
        isSettingsUnreadError,
        isSavedServersUnreadError,
        isTailscaleNotConnectedError,
        isTailscaleNoRouteError,
        isTailscaleNotAllowedError,
        isTailscaleNotInBuildError;
import 'package:conduit_core/services/structured_output.dart'
    show
        OutputCompactionStage,
        ShownTerminalFile,
        displayedChatFiles,
        displayedTerminalFiles,
        madeArtifacts,
        madeItems,
        outputCompactions;
import 'package:conduit_core/utils/source_reference_helper.dart';
import 'package:conduit_core/utils/structured_json.dart';
import 'package:conduit_markdown/conduit_markdown.dart' as md;
import 'package:conduit_core/features/tether/tether_relay_failure.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

import 'apple_models_service.dart' show appleErrorType;
import 'block_parser_worker.dart';

/// Assistant messages as wire blocks: the core's display blocks
/// ([assistantMessageBlocks]) put into [MessageBlockDto]s, with the blocks
/// of stored messages cached.
///
/// Opening a chat parses every answer in it, and a long answer costs
/// milliseconds; opening it again, or refetching it after `chats.changed`,
/// should not cost that again. So each message's blocks are kept, keyed by
/// its id, and reused while its content and everything else the blocks are
/// made from are unchanged.
final class MessageBlocks {
  MessageBlocks({this.capacity = 4000});

  /// Messages kept, least recently used first out.
  final int capacity;

  final LinkedHashMap<String, _Cached> _cache =
      LinkedHashMap<String, _Cached>();

  /// Lookups answered from the cache, for tests and diagnostics.
  int hits = 0;

  /// Lookups that parsed.
  int misses = 0;

  /// [message]'s blocks; empty for anything but an assistant message.
  /// [carried] are the sources of earlier turns it cites
  /// (`ConversationCitations.carriedSources`).
  List<MessageBlockDto> forMessage(
    core.ChatMessage message, {
    List<core.ChatSourceReference> carried = const <core.ChatSourceReference>[],
  }) {
    if (message.role != 'assistant') return const <MessageBlockDto>[];
    return _cached(
      message.id,
      message.content,
      _withCarried(messageBlockInputsHash(message), carried),
      () => toDtos(assistantMessageBlocks(message, carriedSources: carried)),
    );
  }

  /// The blocks of [version], an earlier answer kept on [message], with the
  /// sources of earlier turns it cites, [carried].
  List<MessageBlockDto> forVersion(
    core.ChatMessage message,
    core.ChatMessageVersion version, {
    List<core.ChatSourceReference> carried = const <core.ChatSourceReference>[],
  }) => _cached(
    '${message.id}#${version.id}',
    version.content,
    _withCarried(_versionInputsHash(version), carried),
    () => toDtos(assistantVersionBlocks(version, carriedSources: carried)),
  );

  /// Resolves blocks and artifacts for every entry in [entries], answering
  /// cache hits synchronously and sending cache misses to [parser] in one
  /// batch.
  Future<List<ParsedBlocks>> prepare(
    List<PreparedBlockEntry> entries,
    BlockParser parser,
  ) async {
    if (entries.isEmpty) return const <ParsedBlocks>[];
    final results = List<ParsedBlocks?>.filled(entries.length, null);
    final missIndices = <int>[];
    final missItems = <BatchBlockItem>[];
    final missMeta = <({String key, String content, int inputs})>[];

    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      final cached = _cache.remove(entry.key);
      if (cached != null &&
          cached.inputs == entry.inputs &&
          cached.content == entry.content) {
        final resolvedArtifacts =
            cached.artifacts ?? MessageBlocks.artifacts(entry.content);
        final updated = cached.artifacts != null
            ? cached
            : _Cached(
                cached.content,
                cached.inputs,
                cached.blocks,
                artifacts: resolvedArtifacts,
              );
        _cache[entry.key] = updated;
        hits++;
        results[i] = ParsedBlocks(
          blocks: updated.blocks,
          artifacts: resolvedArtifacts,
        );
      } else {
        missIndices.add(i);
        missItems.add(entry.item);
        missMeta.add((
          key: entry.key,
          content: entry.content,
          inputs: entry.inputs,
        ));
      }
    }

    if (missItems.isNotEmpty) {
      final parsed = await parser.parseBatch(missItems);
      for (var j = 0; j < missIndices.length; j++) {
        final result = parsed[j];
        final meta = missMeta[j];
        misses++;
        _cache.remove(meta.key);
        _cache[meta.key] = _Cached(
          meta.content,
          meta.inputs,
          result.blocks,
          artifacts: result.artifacts,
        );
        while (_cache.length > capacity) {
          _cache.remove(_cache.keys.first);
        }
        results[missIndices[j]] = result;
      }
    }

    return List<ParsedBlocks>.generate(
      results.length,
      (i) => results[i]!,
      growable: false,
    );
  }

  /// Builds a [PreparedBlockEntry] for a current assistant [message].
  static PreparedBlockEntry entryForMessage(
    core.ChatMessage message, {
    List<core.ChatSourceReference> carried = const <core.ChatSourceReference>[],
  }) => PreparedBlockEntry._(
    key: message.id,
    content: message.content,
    inputs: _withCarried(messageBlockInputsHash(message), carried),
    item: MessageBlockItem(message: message, carriedSources: carried),
  );

  /// Builds a [PreparedBlockEntry] for an earlier [version] on [message].
  static PreparedBlockEntry entryForVersion(
    core.ChatMessage message,
    core.ChatMessageVersion version, {
    List<core.ChatSourceReference> carried = const <core.ChatSourceReference>[],
  }) => PreparedBlockEntry._(
    key: '${message.id}#${version.id}',
    content: version.content,
    inputs: _withCarried(_versionInputsHash(version), carried),
    item: VersionBlockItem(version: version, carriedSources: carried),
  );

  static int _withCarried(int inputs, List<core.ChatSourceReference> carried) =>
      carried.isEmpty ? inputs : Object.hash(inputs, _deep.hash(carried));

  List<MessageBlockDto> _cached(
    String key,
    String content,
    int inputs,
    List<MessageBlockDto> Function() build,
  ) {
    final cached = _cache.remove(key);
    if (cached != null &&
        cached.inputs == inputs &&
        cached.content == content) {
      _cache[key] = cached;
      hits++;
      return cached.blocks;
    }
    misses++;
    final blocks = build();
    _cache[key] = _Cached(content, inputs, blocks);
    while (_cache.length > capacity) {
      _cache.remove(_cache.keys.first);
    }
    return blocks;
  }

  /// The artifacts of an answer whose text is [content], as the wire
  /// carries them ([md.answerArtifacts]).
  static List<ArtifactDto> artifacts(String content) =>
      List<ArtifactDto>.unmodifiable(
        md
            .answerArtifacts(content)
            .map(
              (a) => ArtifactDto(
                kind: switch (a.kind) {
                  md.ArtifactKind.html => ArtifactKindDto.html,
                  md.ArtifactKind.svg => ArtifactKindDto.svg,
                },
                content: a.content,
              ),
            ),
      );

  /// The core's blocks, as the wire carries them.
  static List<MessageBlockDto> toDtos(List<AssistantBlock> blocks) =>
      List<MessageBlockDto>.unmodifiable(blocks.map(_toDto));

  /// [blocks] with what a click on their notes and canvases does by [opening],
  /// and with what Hermes wanted to show, [shown], where that is by
  /// [hermesIsHere]: under the answer's words, those of its last message where it
  /// has several. None where the answer isn't Hermes's or goes on below; null for
  /// what [blocks] have of it. Asked as they are sent, and never kept: it changes
  /// while an answer doesn't.
  static List<MessageBlockDto> opened(
    List<MessageBlockDto> blocks,
    MadeItemOpening opening, {
    required List<HermesShown>? shown,
    required bool hermesIsHere,
  }) {
    final had = blocks.any((block) => block.hermesShown != null);
    if (!had &&
        (shown == null || shown.isEmpty) &&
        !blocks.any((block) => block.madeItems != null)) {
      return blocks;
    }
    final line = shown == null
        ? blocks.where((block) => block.hermesShown != null).firstOrNull
        : shown.isEmpty
        ? null
        : _toDto(AssistantHermesShownBlock(shown));
    final result = [
      for (final block in blocks)
        if (block.hermesShown == null)
          block.madeItems == null ? block : _openedItems(block, opening),
    ];
    if (line != null) {
      final below = result.indexWhere((block) => _underIt.contains(block.kind));
      result.insert(
        below < 0 ? result.length : below,
        _placed(line, hermesIsHere: hermesIsHere),
      );
    }
    return List<MessageBlockDto>.unmodifiable(result);
  }

  /// [blocks] of one message of an answer that has several, with the files that
  /// [tools] changed in place of its own: those of the whole answer for its last
  /// message, none for the others.
  static List<MessageBlockDto> withFilesChangedBy(
    List<core.ChatStatusUpdate> tools,
    List<MessageBlockDto> blocks,
  ) {
    final files = hermesChangedFiles(tools);
    final below = blocks.indexWhere(
      (block) =>
          block.kind == MessageBlockKind.sources ||
          block.kind == MessageBlockKind.followUps,
    );
    final end = below < 0 ? blocks.length : below;
    bool stays(MessageBlockDto block) =>
        block.kind != MessageBlockKind.changedFiles;
    return List.unmodifiable([
      ...blocks.take(end).where(stays),
      if (files.isNotEmpty) _toDto(AssistantChangedFilesBlock(files)),
      ...blocks.skip(end).where(stays),
    ]);
  }

  /// What comes after an answer's words and what it made
  /// ([AssistantBlock]'s order).
  static const _underIt = {
    MessageBlockKind.error,
    MessageBlockKind.codeExecution,
    MessageBlockKind.changedFiles,
    MessageBlockKind.sources,
    MessageBlockKind.followUps,
  };

  static MessageBlockDto _openedItems(
    MessageBlockDto block,
    MadeItemOpening opening,
  ) => block.copyWith(
    madeItems: [
      for (final item in block.madeItems!)
        switch (item.kind) {
          MadeItemKindDto.note => item.copyWith(
            opens: opening.opens(MadeItemKind.note),
          ),
          MadeItemKindDto.canvas => item.copyWith(
            opens: opening.opens(MadeItemKind.canvas),
            webAddress: opening.canvasAddress(item.id)?.toString(),
          ),
        },
    ],
  );

  static MessageBlockDto _placed(
    MessageBlockDto block, {
    required bool hermesIsHere,
  }) => block.copyWith(
    hermesShown: [
      for (final one in block.hermesShown!)
        one.copyWith(
          place: _placeDto(
            hermesShownPlace(one.target, hermesIsHere: hermesIsHere),
          ),
        ),
    ],
  );

  static HermesShownPlaceDto _placeDto(HermesShownPlace place) =>
      switch (place) {
        HermesShownPlace.web => HermesShownPlaceDto.web,
        HermesShownPlace.hermesComputer => HermesShownPlaceDto.hermesComputer,
        HermesShownPlace.other => HermesShownPlaceDto.other,
      };

  static MessageBlockDto _toDto(AssistantBlock block) => switch (block) {
    AssistantFilesBlock(:final files, :final terminalFiles, :final model) =>
      MessageBlockDto(
        kind: MessageBlockKind.files,
        files: <ChatFileDto>[
          ...chatFileDtos(files),
          for (final file in terminalFiles) _terminalFileDto(file, model),
        ],
      ),
    AssistantArtifactsBlock(:final artifacts) => MessageBlockDto(
      kind: MessageBlockKind.madeArtifacts,
      madeArtifacts: <MadeArtifactDto>[
        for (final artifact in artifacts)
          MadeArtifactDto(id: artifact.id, title: artifact.title),
      ],
    ),
    AssistantMadeItemsBlock(:final items) => MessageBlockDto(
      kind: MessageBlockKind.madeItems,
      madeItems: <MadeItemDto>[
        for (final item in items)
          MadeItemDto(
            kind: switch (item.kind) {
              MadeItemKind.note => MadeItemKindDto.note,
              MadeItemKind.canvas => MadeItemKindDto.canvas,
            },
            id: item.id,
            title: item.title,
          ),
      ],
    ),
    AssistantHermesShownBlock(:final shown) => MessageBlockDto(
      kind: MessageBlockKind.hermesShown,
      hermesShown: <HermesShownDto>[
        for (final one in shown)
          HermesShownDto(
            target: one.target,
            label: one.label.isEmpty ? null : one.label,
            place: _placeDto(one.place),
          ),
      ],
    ),
    AssistantEmbedsBlock(:final embeds) => MessageBlockDto(
      kind: MessageBlockKind.embeds,
      embeds: embedDtos(embeds),
    ),
    AssistantStatusBlock() => MessageBlockDto(
      kind: MessageBlockKind.status,
      pending: block.pending,
      summary: block.toolSummary,
      statuses: <MessageStatusDto>[
        for (final line in block.lines)
          MessageStatusDto(
            description: line.description,
            phrase: switch (line.phrase) {
              null => null,
              ChatStatusPhrase.knowledgeSearch => StatusPhrase.knowledgeSearch,
              ChatStatusPhrase.searching => StatusPhrase.searching,
              ChatStatusPhrase.querying => StatusPhrase.querying,
              ChatStatusPhrase.sourcesRetrieved =>
                StatusPhrase.sourcesRetrieved,
              ChatStatusPhrase.hermesSavedMessage =>
                StatusPhrase.hermesSavedMessage,
              ChatStatusPhrase.hermesToolFailed =>
                StatusPhrase.hermesToolFailed,
              ChatStatusPhrase.processing => StatusPhrase.processing,
            },
            tool: line.tool,
            count: line.count,
            query: line.query,
            action: line.action,
            done: line.done,
            queries: line.queries,
            links: <ChatSourceDto>[
              for (final link in line.links)
                ChatSourceDto(
                  label: (link.title?.trim().isNotEmpty ?? false)
                      ? link.title!.trim()
                      : statusLinkDomain(link.url),
                  url: _isWebAddress(link.url) ? link.url : null,
                ),
            ],
            details: <ChatSourceDto>[
              for (final item in line.details)
                ChatSourceDto(label: item.title ?? '', snippet: item.snippet),
            ],
          ),
      ],
    ),
    AssistantMarkdownBlock(:final block, :final visualizations, :final group) =>
      group == null
          ? _markdownDto(block, visualizations)
          : _markdownDto(
              block,
              visualizations,
            ).copyWith(group: _groupDto(group)),
    AssistantErrorBlock() => _errorDto(block),
    AssistantChangedFilesBlock(:final files) => MessageBlockDto(
      kind: MessageBlockKind.changedFiles,
      changedFiles: changedFileDtos(files),
    ),
    AssistantCodeExecutionBlock(:final execution) => MessageBlockDto(
      kind: MessageBlockKind.codeExecution,
      id: execution.id,
      name: (execution.name?.isNotEmpty ?? false) ? execution.name : null,
      code: execution.code ?? '',
      language: execution.language ?? '',
      output: execution.result?.output,
      error: execution.result?.error,
      done: block.done,
      pending: !block.done,
      isError: block.isError,
      files: chatFileDtos(<Map<String, dynamic>>[
        for (final file
            in execution.result?.files ?? <core.ChatExecutionFile>[])
          <String, dynamic>{'name': ?file.name, 'url': ?file.url},
      ]),
    ),
    AssistantSourcesBlock(:final sources) => MessageBlockDto(
      kind: MessageBlockKind.sources,
      sources: chatSourceDtos(sources),
    ),
    AssistantFollowUpsBlock(:final followUps) => MessageBlockDto(
      kind: MessageBlockKind.followUps,
      followUps: followUps,
    ),
    AssistantCompactionBlock(:final stage, :final summary) => MessageBlockDto(
      kind: MessageBlockKind.compaction,
      summary: summary.isEmpty ? null : summary,
      pending: stage == OutputCompactionStage.running,
      done: stage != OutputCompactionStage.running,
      isError: stage == OutputCompactionStage.failed,
    ),
    AssistantPluginDrawingBlock() => const MessageBlockDto(
      kind: MessageBlockKind.pluginDrawing,
    ),
  };

  static MessageBlockDto _markdownDto(
    md.MessageBlock block,
    Map<String, VisualizationCall> visualizations,
  ) => switch (block) {
    md.TextMessageBlock(:final markdown) => MessageBlockDto(
      kind: MessageBlockKind.text,
      markdown: markdown,
    ),
    md.AlertMessageBlock(:final type, :final markdown) => MessageBlockDto(
      kind: MessageBlockKind.alert,
      type: type,
      markdown: markdown,
    ),
    md.ReasoningMessageBlock() => _reasoningDto(block),
    md.ToolCallsMessageBlock(:final calls) => MessageBlockDto(
      kind: MessageBlockKind.toolCalls,
      calls: <ToolCallDto>[
        for (final call in calls)
          ToolCallDto(
            id: call.id,
            name: call.name,
            arguments: call.arguments,
            result: call.shownResult,
            done: call.done,
            pending: call.pending,
            status: call.status,
            isError: call.isError,
            files: call.files,
            embeds: call.embeds,
            shownEmbeds: embedDtos(
              assistantEmbeds(call.embeds, argsText: call.arguments),
            ),
            label: call.shownLabel.isEmpty ? null : call.shownLabel,
            nameIsTitle: call.nameIsTitle,
            waiting: md.toolCallWaitsOnUser(call.status, done: call.done),
            visualization: call.toolId == kRenderVisualizationToolId
                ? _visualizationDto(visualizations[call.id])
                : null,
          ),
      ],
    ),
    md.CodeInterpreterMessageBlock(:final run?) => MessageBlockDto(
      kind: MessageBlockKind.codeInterpreter,
      code: block.code,
      language: block.language,
      output: run.text,
      error: run.error.isEmpty ? null : run.error,
      isError: run.isError,
      files: chatFileDtos(<Map<String, dynamic>>[
        for (final image in run.images)
          <String, dynamic>{'type': 'image', 'url': image},
      ]),
      done: block.done,
      pending: block.pending,
    ),
    md.CodeInterpreterMessageBlock() => MessageBlockDto(
      kind: MessageBlockKind.codeInterpreter,
      code: block.code,
      language: block.language,
      output: block.output,
      done: block.done,
      pending: block.pending,
    ),
    md.DetailsMessageBlock() => MessageBlockDto(
      kind: MessageBlockKind.details,
      type: block.type,
      summary: block.summary,
      body: block.body,
      done: block.done,
      pending: block.pending,
    ),
  };

  static SectionGroupDto _groupDto(AssistantSectionGroup group) {
    final summary = group.summary;
    return SectionGroupDto(
      id: group.id,
      step: summary.step,
      tools: <ToolCountDto>[
        for (final tool in summary.tools)
          ToolCountDto(name: tool.name, count: tool.count),
      ],
      analyses: summary.analyses,
      failed: summary.failed,
      denied: summary.denied,
    );
  }

  static VisualizationDto? _visualizationDto(VisualizationCall? visualization) {
    if (visualization == null) return null;
    return VisualizationDto(
      title: visualization.title,
      html: visualization.html,
      chartjs: visualization.chartjs,
      state: switch (visualization.state) {
        VisualizationState.streaming => VisualizationStateDto.streaming,
        VisualizationState.accepted => VisualizationStateDto.accepted,
        VisualizationState.invalid => VisualizationStateDto.invalid,
      },
      showsToolRow: visualization.showsToolRow,
    );
  }

  static MessageBlockDto _reasoningDto(md.ReasoningMessageBlock block) {
    final title = block.title;
    return MessageBlockDto(
      kind: MessageBlockKind.reasoning,
      summary: block.summary,
      title: switch (title.kind) {
        md.ReasoningTitleKind.thinking => ReasoningTitle.thinking,
        md.ReasoningTitleKind.thoughtFor => ReasoningTitle.thoughtFor,
        md.ReasoningTitleKind.summary => ReasoningTitle.summary,
        md.ReasoningTitleKind.thoughts => ReasoningTitle.thoughts,
      },
      durationSeconds: title.kind == md.ReasoningTitleKind.thoughtFor
          ? title.seconds
          : block.durationSeconds,
      done: block.done,
      pending: block.pending,
      body: block.body,
    );
  }

  static bool _isWebAddress(String url) =>
      url.startsWith('https://') || url.startsWith('http://');
}

/// One cache-keyed assistant message or version queued for
/// [MessageBlocks.prepare].
final class PreparedBlockEntry {
  const PreparedBlockEntry._({
    required this.key,
    required this.content,
    required this.inputs,
    required this.item,
  });

  final String key;
  final String content;
  final int inputs;
  final BatchBlockItem item;
}

final class _Cached {
  _Cached(this.content, this.inputs, this.blocks, {this.artifacts});

  final String content;
  final int inputs;
  final List<MessageBlockDto> blocks;
  final List<ArtifactDto>? artifacts;
}

const DeepCollectionEquality _deep = DeepCollectionEquality();

// Unsafe inputs must also survive the cache lookup before DTO conversion.
int _structuredHash(Object? value) =>
    isBoundedJson(value) ? _deep.hash(value) : identityHashCode(value);

/// A hash of everything besides the content that [message]'s blocks are
/// made from: whether it is still streaming, its model, files, the artifacts it
/// made, status timeline, error, code executions, sources, follow-ups and the visualizations its
/// output records. Two messages with the same content and the same hash
/// have the same blocks.
int messageBlockInputsHash(core.ChatMessage message) => Object.hash(
  message.isStreaming,
  message.metadata?['responseDone'],
  message.metadata?['openwebuiRecoverableError'],
  _deep.hash(message.files),
  _structuredHash(message.embeds),
  _deep.hash(displayedChatFiles(message.output)),
  _deep.hash(displayedTerminalFiles(message.output)),
  _deep.hash(madeArtifacts(message.output)),
  _deep.hash(madeItems(message.output)),
  message.model,
  _compactionInputsHash(message.output),
  _deep.hash(recordedVisualizations(message.output)),
  _deep.hash(message.attachmentIds),
  _deep.hash(message.statusHistory),
  message.error,
  _deep.hash(message.codeExecutions),
  _deep.hash(message.sources),
  _deep.hash(message.followUps),
  // A Hermes failure's card.
  _deep.hash(message.metadata?[kHermesErrorSurfaceMeta]),
);

/// What the cut at an answer's compactions reads besides its content: the
/// whole output, whose render the content is checked against and whose
/// compactions can change state while the text stays the same. An answer
/// without a compaction is not cut, so its output is not hashed.
int _compactionInputsHash(List<Map<String, dynamic>>? output) =>
    outputCompactions(output).isEmpty ? 0 : _structuredHash(output);

int _versionInputsHash(core.ChatMessageVersion version) => Object.hash(
  _deep.hash(version.files),
  _structuredHash(version.embeds),
  _deep.hash(displayedChatFiles(version.output)),
  _deep.hash(displayedTerminalFiles(version.output)),
  _deep.hash(madeArtifacts(version.output)),
  _deep.hash(madeItems(version.output)),
  version.model,
  _compactionInputsHash(version.output),
  _deep.hash(recordedVisualizations(version.output)),
  version.error,
  _deep.hash(version.codeExecutions),
  _deep.hash(version.sources),
  _deep.hash(version.followUps),
);

/// Labels and links as the mobile app shows them, from the helper both
/// apps share: Open WebUI nests a source's name differently for web
/// results, files and knowledge bases.
///
/// An inline citation reads as the mobile app's badge does: the source's
/// site ([ChatSourceDto.inlineLabel]), or with "show citation titles" its
/// own title ([ChatSourceDto.inlineTitle]), shortened the same way.
List<ChatSourceDto> chatSourceDtos(List<core.ChatSourceReference> sources) =>
    <ChatSourceDto>[
      for (var i = 0; i < sources.length; i++)
        ChatSourceDto(
          label: SourceReferenceHelper.getSourceLabel(sources[i], i),
          url: SourceReferenceHelper.getSourceUrl(sources[i]),
          snippet: sources[i].snippet,
          inlineLabel: SourceReferenceHelper.formatDisplayTitle(
            SourceReferenceHelper.getInlineSourceLabel(sources[i], i),
          ),
          inlineTitle: SourceReferenceHelper.formatDisplayTitle(
            SourceReferenceHelper.getInlineSourceLabel(
              sources[i],
              i,
              preferTitle: true,
            ),
          ),
          type: (sources[i].type?.trim().isNotEmpty ?? false)
              ? sources[i].type!.trim()
              : null,
        ),
    ];

/// A server-written message's rows ([serverWrittenRows]), as the wire
/// carries them; empty for null.
List<ServerWrittenRowDto> serverRowDtos(
  List<core_rows.ServerWrittenRow>? rows,
) => <ServerWrittenRowDto>[
  for (final row in rows ?? const <core_rows.ServerWrittenRow>[])
    ServerWrittenRowDto(
      kind: serverWrittenKindDto(row.kind),
      outcome: switch (row.outcome) {
        null => null,
        core_rows.SubAgentOutcome.finished => SubAgentOutcome.finished,
        core_rows.SubAgentOutcome.stopped => SubAgentOutcome.stopped,
        core_rows.SubAgentOutcome.failed => SubAgentOutcome.failed,
        core_rows.SubAgentOutcome.lost => SubAgentOutcome.lost,
      },
      title: row.title,
      duration: row.duration,
      body: row.body,
      exitCode: row.exitCode,
      chatId: row.chatId,
    ),
];

/// What a stored message's `meta` says Open WebUI's server wrote: its kind
/// and rows; no kind and no rows for any other message.
({ServerWrittenKind? kind, List<ServerWrittenRowDto> rows}) storedServerWritten(
  String role,
  String content,
  String payload,
) {
  const none = (kind: null, rows: <ServerWrittenRowDto>[]);
  // Most rows have no `meta`; skip decoding those.
  if (role != 'user' || !payload.contains('"internal"')) return none;
  final Object? decoded;
  try {
    decoded = jsonDecode(payload);
  } on FormatException {
    return none;
  }
  final meta = decoded is Map ? decoded['meta'] : null;
  final kind = core_rows.serverWrittenKindOf(role, meta);
  if (kind == null) return none;
  final rows = core_rows.serverWrittenRowsOf(
    kind,
    content,
    chats: core_rows.serverWrittenChatsOf(role, meta) ?? const {},
    processes: core_rows.serverWrittenProcessesOf(role, meta) ?? const [],
  );
  return (kind: serverWrittenKindDto(kind), rows: serverRowDtos(rows));
}

/// The kind of [message] when Open WebUI's server wrote it, rows or none,
/// as the wire carries it.
ServerWrittenKind? serverWrittenDto(core.ChatMessage message) =>
    switch (core_rows.serverWrittenKindOfMessage(message)) {
      final kind? => serverWrittenKindDto(kind),
      null => null,
    };

/// The core's [core_rows.ServerWrittenKind], as the wire carries it.
ServerWrittenKind serverWrittenKindDto(core_rows.ServerWrittenKind kind) =>
    switch (kind) {
      core_rows.ServerWrittenKind.subagent => ServerWrittenKind.subagent,
      core_rows.ServerWrittenKind.timer => ServerWrittenKind.timer,
      core_rows.ServerWrittenKind.message => ServerWrittenKind.message,
      core_rows.ServerWrittenKind.process => ServerWrittenKind.process,
    };

/// The core's embeds, as the wire carries them.
List<EmbedDto> embedDtos(List<AssistantEmbed> embeds) => <EmbedDto>[
  for (final embed in embeds)
    switch (embed.kind) {
      AssistantEmbedKind.html => EmbedDto(
        kind: EmbedKind.html,
        source: embed.source,
        argsText: embed.argsText,
      ),
      AssistantEmbedKind.url => EmbedDto(
        kind: EmbedKind.url,
        source: embed.source,
      ),
      AssistantEmbedKind.mcpApp => EmbedDto(
        kind: EmbedKind.mcpApp,
        app: mcpAppDto(embed.app!),
      ),
    },
];

/// [app] as the wire carries it: its input and result as JSON text.
McpAppDto mcpAppDto(OpenWebUiMcpApp app) => McpAppDto(
  serverId: app.serverId,
  toolName: app.toolName,
  binding: app.binding,
  arguments: encodeStructuredJson(app.arguments) ?? '{}',
  result: encodeStructuredJson(app.result) ?? '{}',
);

/// Open WebUI's file descriptors, reduced to what the window draws.
///
/// The id is found wherever this server version put it: `file_id`, `id`,
/// a `/api/v1/files/{id}/content` URL, or a bare id in `url`. A remote
/// http(s) URL is dropped rather than passed on -- the window would load
/// it straight from the internet, which is what a tracking pixel is.
List<ChatFileDto> chatFileDtos(List<Map<String, dynamic>>? files) =>
    <ChatFileDto>[
      for (final file in files ?? const <Map<String, dynamic>>[])
        ?chatFileDto(file),
    ];

ChatFileDto _terminalFileDto(ShownTerminalFile file, String? model) =>
    ChatFileDto(
      name: file.name,
      contentType: file.contentType,
      terminal: ChatFileTerminalDto(
        serverId: file.serverId,
        path: file.path,
        page: file.page,
        // An answer that names none: its chat's own is used.
        modelId: (model ?? '').trim().isEmpty ? null : model,
      ),
    );

/// One file of [chatFileDtos], or null when there is nothing to load it by.
/// A file sent to a Hermes agent, or a Direct model's document kept on the
/// device, is held by no server (its `url` is the device's own id), and one
/// sent to LibreChat by a server the window does not load from: it is its
/// name alone, a chip with nothing to load.
ChatFileDto? chatFileDto(Map<String, dynamic> file) {
  if (isLibraryAttachment(file)) {
    final item = libraryAttachmentOf(file);
    return item == null
        ? null
        : ChatFileDto(name: item.name, libraryKind: item.kind.name);
  }
  if (file.containsKey('libreChatFileId') || isFileOnNoServer(file)) {
    final name = (file['name'] ?? file['filename'])?.toString() ?? '';
    return ChatFileDto(
      name: name.isEmpty ? 'file' : name,
      contentType: file['content_type']?.toString(),
    );
  }
  final url = file['url']?.toString() ?? '';
  final nested = file['file'] is Map
      ? Map<String, dynamic>.from(file['file'] as Map)
      : const <String, dynamic>{};
  final meta = nested['meta'] is Map
      ? Map<String, dynamic>.from(nested['meta'] as Map)
      : const <String, dynamic>{};
  String? id = file['file_id']?.toString() ?? nested['id']?.toString();
  // Matched on the path: a query (`?attachment=false`) is not the id's.
  final fromUrl = RegExp(r'/api/v1/files/([^/]+)(?:/content)?$')
      .firstMatch(Uri.tryParse(url)?.path ?? url);
  if (id == null && fromUrl != null) id = fromUrl.group(1);
  if (id == null &&
      url.isNotEmpty &&
      !url.startsWith('data:') &&
      !url.startsWith('http') &&
      !url.startsWith('/')) {
    id = url;
  }
  id ??= file['id']?.toString();
  final dataUrl = url.startsWith('data:') ? url : null;
  if (id == null && dataUrl == null) return null;
  final contentType = (file['content_type'] ?? meta['content_type'])
      ?.toString();
  final image =
      file['type'] == 'image' || (contentType?.startsWith('image/') ?? false);
  String? named(Object? value) {
    final text = value?.toString();
    return text == null || text.isEmpty ? null : text;
  }

  final name =
      named(file['name']) ??
      named(file['filename']) ??
      named(meta['name']) ??
      named(nested['filename']) ??
      (image ? 'image' : 'file');
  return ChatFileDto(
    id: dataUrl == null ? id : null,
    name: name,
    image: image,
    contentType: contentType,
    dataUrl: dataUrl,
  );
}

/// Open WebUI's task checklist in a conversation's [metadata], as the wire
/// carries it.
List<ChatTaskDto> chatTaskDtos(Map<String, dynamic>? metadata) => <ChatTaskDto>[
  for (final task in openWebUiTasksOf(metadata))
    ChatTaskDto(id: task.id, content: task.content, status: task.status),
];

/// A Hermes failure's card, as [now] sees it: the fixes the desktop can
/// perform, best first (Use Credits is left to a phone or the web, so the next
/// fix shows instead, as mobile does where it cannot perform one).
HermesErrorDto hermesErrorDto(HermesErrorSurface surface, {DateTime? now}) {
  final at = now ?? DateTime.now();
  final suggestion = surface.suggestions.firstOrNull;
  return HermesErrorDto(
    kind: surface.kind.name,
    blocking: surface.severityAt(at) == HermesErrorSeverity.blocking,
    message: surface.message,
    provider: surface.providerName,
    model: surface.model,
    resetsAtMs: surface.resetsAt?.millisecondsSinceEpoch,
    partial: surface.partial,
    actions: <String>[
      for (final action in surface.actionsAt(at))
        if (action != HermesErrorAction.useCredits) action.name,
    ],
    switchTo: suggestion == null
        ? null
        : HermesModelChoiceDto(
            modelId: hermesDesktopModel(
              modelId: suggestion.model,
              name: suggestion.label,
              provider: suggestion.provider,
            ).id,
            label: suggestion.label,
          ),
    billingUrl: surface.billingPageUrl,
    providerSettingsUrl: surface.providerSettingsUrl,
  );
}

/// The files a Hermes reply changed, each with its lines, under the full
/// path Hermes sent (the window shortens it against the chat's working
/// directory, `HermesWork.workingDirectory`).
List<ChangedFileDto> changedFileDtos(List<HermesDiffFile> files) =>
    <ChangedFileDto>[
      for (final file in files)
        ChangedFileDto(
          path: file.path,
          added: file.added,
          removed: file.removed,
          lines: <DiffLineDto>[
            for (final line in file.lines)
              DiffLineDto(
                kind: switch (line.kind) {
                  HermesDiffLineKind.context => DiffLineKind.context,
                  HermesDiffLineKind.added => DiffLineKind.added,
                  HermesDiffLineKind.removed => DiffLineKind.removed,
                  HermesDiffLineKind.hunk => DiffLineKind.hunk,
                  HermesDiffLineKind.note => DiffLineKind.note,
                },
                text: line.text,
                oldNumber: line.oldNumber,
                newNumber: line.newNumber,
              ),
          ],
        ),
    ];

/// The windows' type for a reply refused because its server is set to
/// Always use Tailscale (#1860), or the saved servers were unread, told by the
/// core's English text; null for any other error.
String? tailscaleAlwaysErrorType(String? text) {
  if (isTailscaleNotConnectedError(text)) return 'tailscaleAlwaysNotConnected';
  if (isTailscaleNotInBuildError(text)) return 'tailscaleAlwaysNotInBuild';
  if (isTailscaleNoRouteError(text)) return 'tailscaleAlwaysNoRoute';
  if (isTailscaleNotAllowedError(text)) return 'tailscaleNotAllowed';
  if (isSavedServersUnreadError(text)) return 'savedServersUnread';
  return null;
}

/// What a UI calls the connection [failure] is about; null where it has a word
/// of its own for it.
String? shownFailureName(core.AnswerFailure failure) =>
    // None when read from a server's copy, its account not at hand.
    switch (failure.name ?? 'Open WebUI') {
      AnswerSource.genericKind => null,
      final name => name,
    };

/// An answer's error, with what the app says for it.
MessageBlockDto _errorDto(AssistantErrorBlock block) {
  final refusal = block.failure == null
      ? fileRefusalOfStoredText(block.text)
      : null;
  return MessageBlockDto(
    kind: MessageBlockKind.error,
    error: block.text,
    errorName: switch (block.failure) {
      null => refusal?.name,
      final failure => shownFailureName(failure),
    },
    errorLimit: refusal?.limit,
    serverWords: block.failure?.words,
    type: block.toolsUnsupported
        ? 'directToolsUnsupported'
        : block.failure?.known == core.AnswerErrorCode.tooManyImages ||
              (block.failure == null && isDirectTooManyImagesError(block.text))
        ? 'directTooManyImages'
        : block.failure != null
        ? 'failure.${block.failure!.code}'
        : isDirectToolLoopNoAnswerError(block.text)
        ? 'directToolLoopNoAnswer'
        : isReplyStillRunningError(block.text)
        ? 'replyStillRunning'
        : isHeldReplyUnresolvedError(block.text)
        // A polling-only server's reply Conduit stopped waiting for: the
        // core keeps its words in English; the window says it its way.
        ? 'heldReplyStillRunning'
        // A message its send refused while preparing it.
        : isMessageNotSentError(block.text)
        ? 'messageNotSent'
        : isSettingsUnreadError(block.text)
        ? 'settingsUnread'
        // A file not taken.
        : refusal?.reason.name ??
              // A server set to Always that Tailscale could not reach (#1860).
              tailscaleAlwaysErrorType(block.text) ??
              switch (block.relayFailure) {
                TetherRelayFailure.interrupted => 'tetherInterrupted',
                TetherRelayFailure.unavailable => 'tetherUnavailable',
                TetherRelayFailure.busy => 'tetherBusy',
                null => appleErrorType(block.text),
              },
    hermesError: switch (block.hermes) {
      final surface? => hermesErrorDto(surface),
      null => null,
    },
  );
}
