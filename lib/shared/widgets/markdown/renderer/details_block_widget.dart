import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit/l10n/app_localizations.dart';

import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../../assistant_detail_header.dart';
import '../../closes_for_chat.dart';
import '../../themed_sheets.dart';
import '../../page_message_asker.dart';
import '../../web_content_embed.dart';
import '../../web_embed_scope.dart';
import '../../../theme/theme_extensions.dart';
import '../compiled_markdown_document.dart';
import '../markdown_render_gate.dart';

import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/features/chat/widgets/mcp_app_embed.dart';
import 'package:conduit/features/chat/widgets/visualization_tool_call.dart';
import 'package:conduit_core/features/mcp_apps/openwebui_mcp_app.dart';
import 'package:conduit_core/models/interface_settings.dart'
    show ChatTextDirection;

import '../markdown_config.dart';
import 'details_group_widget.dart';
import 'markdown_style.dart';
import 'reading_direction.dart';

/// Builds markdown body content from the current [CompiledMarkdownDetailsData].
typedef DetailsMarkdownBodyBuilder = Widget Function(
  BuildContext context,
  CompiledMarkdownDetailsData detailsData,
);

/// Upstream-style collapsible renderer for markdown `<details>` blocks.
class MarkdownDetailsBlock extends StatefulWidget {
  const MarkdownDetailsBlock({
    super.key,
    required this.detailsData,
    this.bodyBuilder,
    this.mcpAppCacheId,
    this.inlineExpansionStateId,
    this.deferHeavyContent = false,
  });

  final CompiledMarkdownDetailsData detailsData;
  final DetailsMarkdownBodyBuilder? bodyBuilder;
  final String? mcpAppCacheId;
  final String? inlineExpansionStateId;
  final bool deferHeavyContent;

  @override
  State<MarkdownDetailsBlock> createState() => _MarkdownDetailsBlockState();
}

class _MarkdownDetailsBlockState extends State<MarkdownDetailsBlock> {
  static const _resultPreviewLimit = 10000;

  /// The chat's, for the sheet: it stands outside the chat.
  final _readingDirection = ValueNotifier(ChatTextDirection.auto);
  final ValueNotifier<int> _sheetRevision = ValueNotifier<int>(0);
  var _isSheetOpen = false;
  var _hasPendingSheetRefresh = false;
  var _isInlineExpanded = false;
  String? _restoredInlineExpansionStateId;

  CompiledMarkdownDetailsData get _detailsData => widget.detailsData;

  bool get _isToolCall =>
      _detailsData.kind == CompiledMarkdownDetailsKind.toolCall;

  bool get _isReasoning =>
      _detailsData.kind == CompiledMarkdownDetailsKind.reasoning ||
      _detailsData.kind == CompiledMarkdownDetailsKind.codeInterpreter;

  bool get _isCodeInterpreter =>
      _detailsData.kind == CompiledMarkdownDetailsKind.codeInterpreter;

  bool get _isPending => _detailsData.isPending;

  bool get _supportsInlineExpansion => _detailsData.supportsInlineExpansion;

  bool get _usesInlineExpansion => _supportsInlineExpansion && _isPending;

  bool get _canExpand {
    if (!_isToolCall) {
      return _detailsData.canExpand;
    }

    final data = _toolCallData;
    return data.hasExpandableContent || data.hasImages || _detailsData.hasBody;
  }

  bool get _deferHeavyContent => widget.deferHeavyContent;

  bool get _canRenderToolCallEmbeds => !_deferHeavyContent && !_isPending;

  CompiledMarkdownToolCallData get _toolCallData {
    final data = _detailsData.toolCallData;
    if (data != null) {
      return data;
    }
    return CompiledMarkdownToolCallData(
      argumentsText: '',
      resultText: '',
      argumentEntries: const <CompiledMarkdownToolCallArgumentEntry>[],
      embedSources: const <String>[],
      imageUrls: const <String>[],
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final direction = ReadingDirectionScope.of(context);
    if (!_isSheetOpen) {
      _readingDirection.value = direction;
    } else {
      // An open sheet can't be told while widgets build.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _readingDirection.value = direction;
      });
    }
    _restoreInlineExpansionStateIfNeeded();
  }

  @override
  void didUpdateWidget(covariant MarkdownDetailsBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.inlineExpansionStateId != widget.inlineExpansionStateId) {
      _restoredInlineExpansionStateId = null;
      _restoreInlineExpansionStateIfNeeded();
    }
    if (_isInlineExpanded && !_usesInlineExpansion) {
      _isInlineExpanded = false;
      _persistInlineExpansionState();
    }
    if (_isSheetOpen &&
        (_sheetContentNeedsRefresh(oldWidget.detailsData) ||
            oldWidget.deferHeavyContent != widget.deferHeavyContent)) {
      _scheduleSheetRefresh();
    }
  }

  bool _sheetContentNeedsRefresh(CompiledMarkdownDetailsData previous) {
    return previous != _detailsData;
  }

  @override
  void dispose() {
    _sheetRevision.dispose();
    _readingDirection.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final recorded = _detailsData.isVisualization
        ? VisualizationMessageScope.recorded(context, _toolCallData.callId)
        : null;
    if (recorded case (:final record, :final shared)?) {
      return VisualizationToolCall(
        arguments: record.argumentsFor(
          _toolCallData.argumentsText,
          shared: shared,
        ),
        result: record.result,
        resultStatus: record.resultStatus,
        status: record.status,
        callDone: _detailsData.isDone,
        heightKey: widget.mcpAppCacheId,
        toolRow: _buildDetails,
      );
    }
    return _buildDetails(context);
  }

  Widget _buildDetails(BuildContext context) {
    final groupRenderMode = MarkdownDetailsGroupRenderScope.maybeOf(context);
    if (groupRenderMode == MarkdownDetailsGroupRenderMode.previewsOnly) {
      if (!_canRenderToolCallEmbeds) {
        return const SizedBox.shrink();
      }
      final embeds = _buildToolCallEmbeds(context);
      return embeds.isEmpty
          ? const SizedBox.shrink()
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: embeds,
            );
    }

    if (isEmptyFinishedReasoning(_detailsData)) {
      // Nothing to open and no honest duration to report: providers that
      // keep their reasoning private still emit a block, timed from its
      // first to its last chunk rather than from the wait the reader saw.
      return const SizedBox.shrink();
    }

    final title = _headerTitle(context);
    final showInlineChevron = _usesInlineExpansion && _canExpand;
    final inlineBody = showInlineChevron && _isInlineExpanded
        ? _buildBody(context)
        : null;

    return Padding(
      padding: const EdgeInsets.only(bottom: Spacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _canExpand ? () => _handleHeaderTap(context) : null,
            child: AssistantDetailHeader(
              title: title,
              showShimmer: _isPending,
              showChevron: _canExpand,
              useInlineChevron: showInlineChevron,
              isExpanded: showInlineChevron && _isInlineExpanded,
            ),
          ),
          if (inlineBody != null) _buildInlineBody(context, inlineBody),
          if (groupRenderMode == null && _canRenderToolCallEmbeds)
            ..._buildToolCallEmbeds(context),
        ],
      ),
    );
  }

  void _handleHeaderTap(BuildContext context) {
    if (!_canExpand) {
      return;
    }

    if (_usesInlineExpansion) {
      setState(() {
        _isInlineExpanded = !_isInlineExpanded;
      });
      _persistInlineExpansionState();
      return;
    }

    _showDetailsBottomSheet(context);
  }

  void _restoreInlineExpansionStateIfNeeded() {
    final stateId = widget.inlineExpansionStateId;
    if (stateId == null || _restoredInlineExpansionStateId == stateId) {
      return;
    }

    final restored = PageStorage.maybeOf(context)
        ?.readState(context, identifier: stateId);
    if (_usesInlineExpansion && restored is bool) {
      _isInlineExpanded = restored;
    } else if (!_usesInlineExpansion) {
      _isInlineExpanded = false;
    }
    _restoredInlineExpansionStateId = stateId;
  }

  void _persistInlineExpansionState() {
    final stateId = widget.inlineExpansionStateId;
    if (stateId == null) {
      return;
    }

    PageStorage.maybeOf(context)
        ?.writeState(context, _isInlineExpanded, identifier: stateId);
  }

  Widget _buildInlineBody(BuildContext context, Widget body) {
    final theme = context.conduitTheme;
    // Its line stands where the thought's own words begin.
    return Directionality(
      textDirection: ReadingDirectionScope.textDirectionOf(
        context,
        wordsAtTheStartOf(_detailsData.bodyMarkdown),
      ),
      // As wide as the chat, so that a short thought is on its own side.
      child: Container(
        alignment: AlignmentDirectional.topStart,
        padding: const EdgeInsetsDirectional.only(
          top: Spacing.xs,
          start: Spacing.sm,
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(
                color: theme.dividerColor.withValues(alpha: 0.28),
              ),
            ),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.only(start: Spacing.sm),
            child: body,
          ),
        ),
      ),
    );
  }

  void _scheduleSheetRefresh() {
    if (!_isSheetOpen || _hasPendingSheetRefresh) {
      return;
    }

    _hasPendingSheetRefresh = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _hasPendingSheetRefresh = false;
      if (!mounted || !_isSheetOpen) {
        return;
      }
      _sheetRevision.value++;
    });
  }

  void _showDetailsBottomSheet(BuildContext context) {
    if (!_canExpand) {
      return;
    }

    _isSheetOpen = true;

    ThemedSheets.showCustom<void>(
      context: context,
      isScrollControlled: true,
      routeSettings: const ClosesForChat(),
      constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width),
      // The sheet's embeds came from the same chat as the block's.
      builder: (sheetContext) => WebEmbedServerScope.carry(
        context,
        _buildDetailsBottomSheet(sheetContext),
      ),
    ).whenComplete(() {
      _isSheetOpen = false;
    });
  }

  Widget _buildDetailsBottomSheet(BuildContext sheetContext) {
    final liveTheme = sheetContext.conduitTheme;
    final sheetSurface = liveTheme.surfaceBackground;
    final bottomSafePadding = MediaQuery.paddingOf(sheetContext).bottom;

    return SizedBox(
      width: MediaQuery.sizeOf(sheetContext).width,
      child: DraggableScrollableSheet(
        initialChildSize: sheetOpenSize(
          sheetContext,
          DraggableModalSheetSizes.initialChildSize,
          full: DraggableModalSheetSizes.maxChildSize,
        ),
        minChildSize: DraggableModalSheetSizes.minChildSize,
        maxChildSize: DraggableModalSheetSizes.maxChildSize,
        expand: false,
        builder: (_, controller) {
          return SizedBox.expand(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: sheetSurface,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(AppBorderRadius.bottomSheet),
                ),
              ),
              child: ValueListenableBuilder<int>(
                valueListenable: _sheetRevision,
                builder: (context, value, child) {
                  final markdownStyle = ConduitMarkdownStyle.fromTheme(
                    sheetContext,
                  );
                  final liveBody = _buildBody(sheetContext);
                  if (liveBody == null) {
                    return const SizedBox.shrink();
                  }
                  final copyableText = _isReasoning
                      ? _detailsData.bodyMarkdown.trim()
                      : '';
                  final l10n = AppLocalizations.of(sheetContext)!;

                  return Column(
                    children: [
                      KeyedSubtree(
                        key: _isReasoning
                            ? const ValueKey<String>(
                                'reasoning-details-sheet-header',
                              )
                            : null,
                        child: ConduitModalSheetHeader(
                          leading: _buildLeadingIcon(
                            liveTheme,
                            iconSize: IconSize.md,
                            spinnerSize: IconSize.md,
                          ),
                          title: _modalTitle(sheetContext),
                          titleStyle: markdownStyle.sheetTitle,
                          trailing: copyableText.isNotEmpty
                              ? _SheetCopyButton(
                                  text: copyableText,
                                  copyLabel: l10n.copy,
                                  copiedLabel: l10n.copiedToClipboard,
                                )
                              : null,
                          onClose: () => Navigator.of(sheetContext).pop(),
                        ),
                      ),
                      Expanded(
                        child: _DetailsSheetSelectionGate(
                          isSelectionAllowed:
                              !_isPending && !_deferHeavyContent,
                          child: CustomScrollView(
                            key: _isReasoning
                                ? const ValueKey<String>(
                                    'reasoning-details-sheet-body',
                                  )
                                : null,
                            controller: controller,
                            slivers: [
                              SliverPadding(
                                padding: EdgeInsets.fromLTRB(
                                  Spacing.lg,
                                  Spacing.sm,
                                  Spacing.lg,
                                  Spacing.lg + bottomSafePadding,
                                ),
                                sliver: SliverToBoxAdapter(
                                  child: KeyedSubtree(
                                    key: ValueKey<int>(value),
                                    child: liveBody,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }

  Widget? _buildBody(BuildContext context) {
    final builder = widget.bodyBuilder;
    final Widget? body;
    if (_isToolCall) {
      body = _buildToolCallBody(context, _toolCallData);
    } else if (builder != null && _detailsData.hasBody) {
      body = Builder(builder: (context) => builder(context, _detailsData));
    } else {
      body = null;
    }
    return body == null
        ? null
        : ValueListenableBuilder(
            valueListenable: _readingDirection,
            builder: (_, direction, body) =>
                ReadingDirectionScope(direction: direction, child: body!),
            child: body,
          );
  }

  Widget _buildLeadingIcon(
    ConduitThemeExtension theme, {
    double iconSize = 16,
    double spinnerSize = 16,
  }) {
    if (_isPending) {
      return SizedBox(
        width: spinnerSize,
        height: spinnerSize,
        child: AdaptiveProgressIndicator(
          strokeWidth: 1.8,
          color: theme.textSecondary,
        ),
      );
    }

    if (_isToolCall) {
      final failed =
          _toolCallData.isError ||
          _detailsData.status == 'rejected' ||
          _detailsData.status == 'incomplete';
      return Icon(
        failed ? Icons.cancel_outlined : Icons.check_circle_outline_rounded,
        size: iconSize,
        color: failed ? theme.error : theme.statusPalette.success.base,
      );
    }

    if (_isReasoning) {
      return Icon(
        _isCodeInterpreter ? Icons.terminal_rounded : Icons.psychology_outlined,
        size: iconSize,
        color: theme.textSecondary,
      );
    }

    return Icon(
      Icons.unfold_more_rounded,
      size: iconSize,
      color: theme.textSecondary,
    );
  }

  String _toolName(AppLocalizations l10n) {
    final name = _detailsData.name.trim();
    return name.isEmpty ? l10n.markdownDetailsGroupUnnamedTool : name;
  }

  String _headerTitle(BuildContext context) =>
      detailsHeaderTitle(AppLocalizations.of(context)!, _detailsData);

  String _modalTitle(BuildContext context) {
    if (_isToolCall) {
      if (_isPending && _detailsData.status != null) {
        return _headerTitle(context);
      }
      final l10n = AppLocalizations.of(context)!;
      final safeName = _toolName(l10n);
      final status = _detailsData.status;
      if (status == 'rejected') return l10n.toolCallDenied(safeName);
      if (status == 'incomplete') return l10n.toolCallIncomplete(safeName);
      if (!_isPending && _toolCallData.isError) {
        return l10n.toolCallFailed(safeName);
      }
      return _isPending
          ? l10n.toolCallRunning(safeName)
          : l10n.toolCallUsed(safeName);
    }

    return _headerTitle(context);
  }

  Widget? _buildToolCallBody(
    BuildContext context,
    CompiledMarkdownToolCallData data,
  ) {
    final builder = widget.bodyBuilder;
    final hasExtraBody = builder != null && _detailsData.hasBody;
    final isHeavyPreviewDeferred = _deferHeavyContent && data.hasImages;
    final hasDeferredPreviewContent = !_deferHeavyContent && data.hasImages;
    if (!data.hasExpandableContent &&
        !hasExtraBody &&
        !hasDeferredPreviewContent &&
        !isHeavyPreviewDeferred) {
      return null;
    }

    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final markdownStyle = ConduitMarkdownStyle.fromTheme(context);
    var expandedResult = false;

    return StatefulBuilder(
      builder: (context, setModalState) {
        final children = <Widget>[];

        if (data.argumentEntries.isNotEmpty) {
          children.add(_buildSectionTitle(l10n.toolCallInput, markdownStyle));
          children.add(const SizedBox(height: 6));
          children.add(
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: data.argumentEntries
                  .map((entry) {
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${entry.label}: ',
                            style: markdownStyle.detailLabel,
                          ),
                          Expanded(
                            child: SelectableText(
                              entry.value,
                              textDirection:
                                  ReadingDirectionScope.textDirectionOf(
                                    context,
                                    entry.value,
                                  ),
                              magnifierConfiguration:
                                  nativeIosTextMagnifierConfiguration,
                              style: markdownStyle.detailValue,
                              contextMenuBuilder:
                                  AdaptiveTextSelectionMenu.editableText,
                            ),
                          ),
                        ],
                      ),
                    );
                  })
                  .toList(growable: false),
            ),
          );
        } else if (data.argumentsCode.isNotEmpty) {
          children.add(_buildSectionTitle(l10n.toolCallInput, markdownStyle));
          children.add(const SizedBox(height: 6));
          children.add(
            ConduitMarkdown.buildCodeBlock(
              context: context,
              code: data.argumentsCode,
              language: 'json',
              theme: theme,
            ),
          );
        }

        if (data.resultText.isNotEmpty) {
          if (children.isNotEmpty) {
            children.add(const SizedBox(height: Spacing.sm));
          }
          children.add(_buildSectionTitle(l10n.output, markdownStyle));
          children.add(const SizedBox(height: 6));

          if (data.resultCode.isNotEmpty) {
            children.add(
              ConduitMarkdown.buildCodeBlock(
                context: context,
                code: data.resultCode,
                language: 'json',
                theme: theme,
              ),
            );
          } else {
            final resultText = data.resultDisplayText;
            final isTruncated =
                resultText.length > _resultPreviewLimit && !expandedResult;
            children.add(
              SelectableText(
                isTruncated
                    ? resultText.substring(0, _resultPreviewLimit)
                    : resultText,
                textDirection: ReadingDirectionScope.textDirectionOf(
                  context,
                  resultText,
                ),
                magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                style: markdownStyle.detailCode,
                contextMenuBuilder: AdaptiveTextSelectionMenu.editableText,
              ),
            );
            if (isTruncated) {
              children.add(const SizedBox(height: 6));
              children.add(
                TextButton(
                  onPressed: () => setModalState(() {
                    expandedResult = true;
                  }),
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    alignment: Alignment.centerLeft,
                  ),
                  child: Text(
                    l10n.toolCallShowAllResult(resultText.length),
                    style: markdownStyle.detailAction,
                  ),
                ),
              );
            }
          }
        }

        if (hasExtraBody) {
          if (children.isNotEmpty) {
            children.add(const SizedBox(height: Spacing.sm));
          }
          children.add(builder(context, _detailsData));
        }

        if (isHeavyPreviewDeferred) {
          if (children.isNotEmpty) {
            children.add(const SizedBox(height: Spacing.sm));
          }
          children.add(
            Text(
              l10n.toolCallPreviewAfterStreaming,
              style: markdownStyle.detailValue,
            ),
          );
        }

        if (!_deferHeavyContent) {
          final imageWidgets = _buildToolCallImages(context);
          if (imageWidgets.isNotEmpty) {
            if (children.isNotEmpty) {
              children.add(const SizedBox(height: Spacing.sm));
            }
            children.addAll(imageWidgets);
          }
        }

        if (children.isEmpty) {
          return const SizedBox.shrink();
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        );
      },
    );
  }

  Widget _buildSectionTitle(String title, ConduitMarkdownStyle markdownStyle) {
    return Text(title, style: markdownStyle.detailLabel);
  }

  List<Widget> _buildToolCallImages(BuildContext context) {
    final data = _toolCallData;
    if (data.imageUrls.isEmpty) {
      return const [];
    }

    final imageUris = data.imageUrls
        .map(Uri.tryParse)
        .whereType<Uri>()
        .toList(growable: false);
    if (imageUris.isEmpty) {
      return const [];
    }

    final theme = context.conduitTheme;
    return [
      const SizedBox(height: Spacing.xs),
      Wrap(
        spacing: Spacing.sm,
        runSpacing: Spacing.sm,
        children: imageUris
            .map((uri) {
              return ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 220,
                  maxHeight: 220,
                ),
                child: ConduitMarkdown.buildImage(context, uri, theme),
              );
            })
            .toList(growable: false),
      ),
    ];
  }

  List<Widget> _buildToolCallEmbeds(BuildContext context) {
    final data = _toolCallData;
    if (!data.hasEmbeds) {
      return const [];
    }
    final l10n = AppLocalizations.of(context)!;

    return [
      const SizedBox(height: Spacing.xs),
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var index = 0; index < data.embedSources.length; index++) ...[
            if (index > 0) const SizedBox(height: Spacing.sm),
            KeyedSubtree(
              key: ValueKey('tool-call-embed-$index'),
              child: PageMessageAsker(
                page: (
                  '${widget.mcpAppCacheId ?? identityHashCode(this)}|embed:$index',
                  data.argumentsText,
                  data.embedSources[index],
                ),
                sender: () =>
                    mounted ? VisualizationMessageScope.of(context) : null,
                child: WebContentEmbed(
                  source: data.embedSources[index],
                  argsText: data.argumentsText,
                  previewTitle: l10n.toolCallEmbeddedOutput,
                  previewDescription: l10n.toolCallEmbeddedOutputDescription,
                  opensItself: true,
                  onResize: ChatTimelineViewport.preserveMcpAppScrollPosition,
                  placeId: widget.mcpAppCacheId == null
                      ? null
                      : '${widget.mcpAppCacheId}|embed:$index',
                ),
              ),
            ),
          ],
          for (final (index, embed) in data.mcpApps.indexed)
            if (OpenWebUiMcpApp.tryParse(embed) case final app?) ...[
              if (index > 0 || data.embedSources.isNotEmpty)
                const SizedBox(height: Spacing.sm),
              KeyedSubtree(
                key: ValueKey('tool-call-mcp-app-$index-${app.binding}'),
                child: McpAppEmbed(
                  app: app,
                  cacheId: widget.mcpAppCacheId == null
                      ? null
                      : '${widget.mcpAppCacheId}|embed:$index',
                ),
              ),
            ],
        ],
      ),
    ];
  }
}

/// Header state for a reasoning details block.
sealed class ReasoningHeader {
  const ReasoningHeader();
}

final class ReasoningHeaderThinking extends ReasoningHeader {
  const ReasoningHeaderThinking();
}

final class ReasoningHeaderThoughtFor extends ReasoningHeader {
  const ReasoningHeaderThoughtFor(this.seconds);
  final int seconds;
}

final class ReasoningHeaderSummary extends ReasoningHeader {
  const ReasoningHeaderSummary(this.summary);
  final String summary;
}

final class ReasoningHeaderThoughts extends ReasoningHeader {
  const ReasoningHeaderThoughts();
}

/// What a details row's header reads. A group's header reads the same for
/// the section still running in it.
String detailsHeaderTitle(
  AppLocalizations l10n,
  CompiledMarkdownDetailsData data,
) {
  switch (data.kind) {
    case CompiledMarkdownDetailsKind.toolCall:
      final name = data.name.trim();
      final safeName = name.isEmpty
          ? l10n.markdownDetailsGroupUnnamedTool
          : name;
      if (data.toolCallData?.hasEmbeds ?? false) return safeName;
      final label = _toolCallLabel(data);
      if (label != null) return label;
      final status = data.status;
      if (status == 'pending') return l10n.toolCallApprovalNeeded(safeName);
      if (status == 'rejected') return l10n.toolCallDenied(safeName);
      if (!data.isPending) return l10n.toolCallViewResult(safeName);
      return status != null && status != 'completed'
          ? l10n.toolCallPreparing(safeName)
          : l10n.toolCallExecuting(safeName);
    case CompiledMarkdownDetailsKind.codeInterpreter:
      return data.isDone ? l10n.analyzed : l10n.analyzing;
    case CompiledMarkdownDetailsKind.reasoning:
      return switch (resolveReasoningHeader(data)) {
        ReasoningHeaderThinking() => l10n.thinking,
        ReasoningHeaderThoughtFor(:final seconds) => l10n.thoughtForDuration(
          ReasoningParser.formatDuration(seconds),
        ),
        ReasoningHeaderSummary(:final summary) => summary,
        ReasoningHeaderThoughts() => l10n.thoughts,
      };
    case CompiledMarkdownDetailsKind.generic:
      final summary = data.summaryText.trim();
      return summary.isEmpty ? l10n.markdownDetailsUntitled : summary;
  }
}

/// Mirrors ToolCallDisplay.svelte's `displayLabel`: the model's label for
/// what the call is doing or did, only while it runs or once it succeeded.
String? _toolCallLabel(CompiledMarkdownDetailsData data) {
  final tool = data.toolCallData;
  if (tool == null ||
      tool.isError ||
      const {
        'pending',
        'queued',
        'requires_approval',
        'incomplete',
        'rejected',
      }.contains(data.status)) {
    return null;
  }
  final label = data.isPending ? tool.runningLabel : tool.completedLabel;
  return label.isEmpty ? null : label;
}

/// Whether [data] is a finished reasoning block with no text to show: some
/// providers keep their reasoning private and send only an opaque marker, so
/// the header would open onto nothing.
bool isEmptyFinishedReasoning(CompiledMarkdownDetailsData data) =>
    data.kind == CompiledMarkdownDetailsKind.reasoning &&
    data.isDone &&
    !data.hasBody;

/// Mirrors upstream `Collapsible.svelte`: a reasoning block reads
/// "Thought for…" only once it is done AND carries a duration. A pending
/// block always reads "Thinking…"; a finished block with no timing at all
/// reads "Thoughts" rather than inventing a duration.
ReasoningHeader resolveReasoningHeader(CompiledMarkdownDetailsData data) {
  final summary = data.summaryText.trim();
  final summaryLower = summary.toLowerCase();
  final isThinkingSummary =
      summaryLower == 'thinking…' ||
      summaryLower == 'thinking...' ||
      summaryLower.startsWith('thinking');
  final summaryDuration = RegExp(
    r'\((\d+)s\)|\bfor (\d+) seconds?\b',
    caseSensitive: false,
  ).firstMatch(summary);

  if (!data.isDone) {
    return summary.isNotEmpty && !isThinkingSummary
        ? ReasoningHeaderSummary(summary)
        : const ReasoningHeaderThinking();
  }

  // The server times a reasoning block from its first chunk to its last, not
  // from the request. A block that arrives in one burst after a long silent
  // wait therefore reads "0", which would claim "less than a second" right
  // after the reader waited several. Under a second says nothing reliable,
  // so it falls through to the neutral label.
  if (data.hasDuration && data.durationSeconds >= 1) {
    return ReasoningHeaderThoughtFor(data.durationSeconds);
  }
  if (summaryDuration != null) {
    // Legacy content carried the timing only in its summary text.
    final seconds = int.tryParse(
      summaryDuration.group(1) ?? summaryDuration.group(2) ?? '',
    );
    if (seconds != null && seconds >= 1) {
      return ReasoningHeaderThoughtFor(seconds);
    }
  }
  if (summaryDuration != null || data.hasDuration) {
    return const ReasoningHeaderThoughts();
  }

  // Done without any timing: upstream would keep reading "Thinking…", which
  // misreads a finished block. Fall back to the neutral "Thoughts" label.
  if (summary.isNotEmpty && !isThinkingSummary) {
    return ReasoningHeaderSummary(summary);
  }

  return const ReasoningHeaderThoughts();
}

/// Defers [SelectionArea] in a details sheet until the first frame has allowed
/// any nested [ChunkedBlockColumn] to register on [_renderGate], all chunked
/// inflation has finished, and the block is no longer receiving live updates.
class _DetailsSheetSelectionGate extends StatefulWidget {
  const _DetailsSheetSelectionGate({
    required this.isSelectionAllowed,
    required this.child,
  });

  final bool isSelectionAllowed;
  final Widget child;

  @override
  State<_DetailsSheetSelectionGate> createState() =>
      _DetailsSheetSelectionGateState();
}

class _DetailsSheetSelectionGateState
    extends State<_DetailsSheetSelectionGate> {
  final MarkdownRenderGate _renderGate = MarkdownRenderGate();
  final GlobalKey _contentKey = GlobalKey();
  var _initialFrameSettled = false;
  var _rebuildScheduled = false;

  @override
  void initState() {
    super.initState();
    _renderGate.addListener(_scheduleRebuild);
    _scheduleRebuild(markInitialSettled: true);
  }

  @override
  void dispose() {
    _renderGate
      ..removeListener(_scheduleRebuild)
      ..dispose();
    super.dispose();
  }

  void _scheduleRebuild({bool markInitialSettled = false}) {
    if (markInitialSettled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() => _initialFrameSettled = true);
      });
      return;
    }
    if (!mounted || _rebuildScheduled) return;
    _rebuildScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _rebuildScheduled = false;
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    final scoped = KeyedSubtree(
      key: _contentKey,
      child: MarkdownRenderGateScope(gate: _renderGate, child: widget.child),
    );
    if (!widget.isSelectionAllowed ||
        !_initialFrameSettled ||
        !_renderGate.isComplete) {
      return scoped;
    }
    return SelectionArea(child: scoped);
  }
}

class _SheetCopyButton extends StatefulWidget {
  const _SheetCopyButton({
    required this.text,
    required this.copyLabel,
    required this.copiedLabel,
  });

  final String text;
  final String copyLabel;
  final String copiedLabel;

  @override
  State<_SheetCopyButton> createState() => _SheetCopyButtonState();
}

class _SheetCopyButtonState extends State<_SheetCopyButton> {
  Timer? _resetTimer;
  var _copied = false;

  @override
  void dispose() {
    _resetTimer?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    _resetTimer?.cancel();
    setState(() => _copied = true);
    _resetTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) {
        setState(() => _copied = false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return AdaptiveButton.icon(
      key: const ValueKey<String>('reasoning-details-sheet-copy'),
      onPressed: () => unawaited(_copy()),
      icon: _copied ? Icons.check_rounded : Icons.copy_rounded,
      iconColor: _copied
          ? theme.statusPalette.success.base
          : theme.textSecondary,
      semanticLabel: _copied ? widget.copiedLabel : widget.copyLabel,
      style: AdaptiveButtonStyle.plain,
      size: AdaptiveButtonSize.small,
    );
  }
}
