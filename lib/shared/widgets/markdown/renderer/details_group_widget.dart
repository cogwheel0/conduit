import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit/l10n/app_localizations.dart';

import '../../../theme/theme_extensions.dart';
import '../../assistant_detail_header.dart';
import '../compiled_markdown_document.dart';
import '../details_grouping.dart';
import 'details_block_widget.dart';

enum MarkdownDetailsGroupRenderMode { details, previewsOnly }

class MarkdownDetailsGroupRenderScope extends InheritedWidget {
  const MarkdownDetailsGroupRenderScope({
    super.key,
    required this.mode,
    required super.child,
  });

  final MarkdownDetailsGroupRenderMode mode;

  static MarkdownDetailsGroupRenderMode? maybeOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<MarkdownDetailsGroupRenderScope>()
          ?.mode;

  @override
  bool updateShouldNotify(MarkdownDetailsGroupRenderScope oldWidget) =>
      mode != oldWidget.mode;
}

class MarkdownDetailsGroupItem {
  const MarkdownDetailsGroupItem({
    required this.data,
    required this.childBuilder,
  });

  final CompiledMarkdownDetailsData data;
  final WidgetBuilder childBuilder;
}

/// Reasoning, tool calls and code-interpreter runs with nothing between them,
/// under one header, as Open WebUI's `ConsecutiveDetailsGroup` shows them.
class MarkdownDetailsGroup extends StatefulWidget {
  const MarkdownDetailsGroup({super.key, required this.items, this.stateId});

  final List<MarkdownDetailsGroupItem> items;
  final String? stateId;

  @override
  State<MarkdownDetailsGroup> createState() => _MarkdownDetailsGroupState();
}

class _MarkdownDetailsGroupState extends State<MarkdownDetailsGroup> {
  var _isExpanded = false;
  String? _restoredStateId;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _restoreExpansionStateIfNeeded();
  }

  @override
  void didUpdateWidget(covariant MarkdownDetailsGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.stateId != widget.stateId) {
      _restoredStateId = null;
      _restoreExpansionStateIfNeeded();
    }
  }

  void _restoreExpansionStateIfNeeded() {
    final stateId = widget.stateId;
    if (stateId == null || _restoredStateId == stateId) {
      return;
    }

    final restored = PageStorage.maybeOf(context)
        ?.readState(context, identifier: stateId);
    if (restored is bool) {
      _isExpanded = restored;
    }
    _restoredStateId = stateId;
  }

  void _persistExpansionState() {
    final stateId = widget.stateId;
    if (stateId == null) {
      return;
    }
    PageStorage.maybeOf(context)
        ?.writeState(context, _isExpanded, identifier: stateId);
  }

  String _summaryTitle(AppLocalizations l10n, SectionGroupSummary summary) {
    final parts = [
      if (summary.tools.isNotEmpty)
        summary.toolsText(unnamedTool: l10n.markdownDetailsGroupUnnamedTool),
      if (summary.analyses > 0)
        l10n.markdownDetailsGroupAnalyses(summary.analyses),
      if (summary.failed > 0) l10n.markdownDetailsGroupFailed(summary.failed),
      if (summary.denied > 0) l10n.markdownDetailsGroupDenied(summary.denied),
    ];
    return parts.isEmpty
        ? l10n.thoughts
        : l10n.markdownDetailsGroupCompleteTitle(parts.join(', ')).trim();
  }

  Widget _itemsColumn(Iterable<MarkdownDetailsGroupItem> items) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (final item in items)
        MarkdownDetailsGroupRenderScope(
          mode: MarkdownDetailsGroupRenderMode.details,
          child: Builder(builder: item.childBuilder),
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final items = widget.items;
    final sections = [
      for (final item in items) groupSectionOfDetails(item.data)!,
    ];
    final summary = SectionGroupSummary.of(sections);
    final step = summary.step;
    final title = step == null
        ? _summaryTitle(l10n, summary)
        : detailsHeaderTitle(l10n, items[step].data);
    // Open WebUI keeps a call that waits on the user in sight while the
    // group is closed.
    final waiting = [
      for (var index = 0; index < items.length; index++)
        if (sections[index].waiting) items[index],
    ];

    return Padding(
      padding: const EdgeInsets.only(bottom: Spacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MergeSemantics(
            child: Semantics(
              button: true,
              expanded: _isExpanded,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  setState(() {
                    _isExpanded = !_isExpanded;
                  });
                  _persistExpansionState();
                },
                child: AssistantDetailHeader(
                  title: title,
                  showShimmer: step != null,
                  showChevron: true,
                  allowWrap: true,
                  useInlineChevron: true,
                  isExpanded: _isExpanded,
                ),
              ),
            ),
          ),
          if (_isExpanded)
            Padding(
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
                  child: _itemsColumn(items),
                ),
              ),
            )
          else if (waiting.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: Spacing.xs),
              child: _itemsColumn(waiting),
            ),
          MarkdownDetailsGroupRenderScope(
            mode: MarkdownDetailsGroupRenderMode.previewsOnly,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: items
                  .map((item) => Builder(builder: item.childBuilder))
                  .toList(growable: false),
            ),
          ),
        ],
      ),
    );
  }
}
