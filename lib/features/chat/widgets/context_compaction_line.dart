import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart'
    show AnswerPiece;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/structured_output.dart'
    show OutputCompaction, OutputCompactionStage;
import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/assistant_detail_header.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart'
    show AdaptiveSelectionArea;
import '../../../shared/widgets/quiet_disclosure_line.dart';
import 'plugin_drawing_line.dart';

/// The [pieces] of answer [answerId]: each stretch of its text as [text] draws
/// it, with the lines for the compactions and for a plugin's drawings between
/// them. A line stays open or closed as it is while others come and go.
List<Widget> answerPieces(
  List<AnswerPiece> pieces, {
  required String answerId,
  required Widget Function(String text, int piece) text,
}) => [
  for (final (index, piece) in pieces.indexed)
    if (piece.compaction case final compaction?)
      Padding(
        key: ValueKey((answerId, compaction.index)),
        padding: const EdgeInsets.only(top: Spacing.sm, bottom: Spacing.xs),
        child: ContextCompactionLine.inAnswer(compaction),
      )
    else if (piece.text case final words?)
      RepaintBoundary(child: text(words, index))
    else
      PluginDrawingLine(key: ValueKey((answerId, 'drawing', index))),
];

/// Where Open WebUI's server put a summary in place of the chat's older
/// messages, as its web client's `ContextCompactionLabel` says it: a quiet
/// line that opens to the summary once there is one.
class ContextCompactionLine extends StatelessWidget {
  const ContextCompactionLine({
    super.key,
    this.stage = OutputCompactionStage.done,
    required this.summary,
  });

  /// One the server ran while it wrote an answer, in its place there.
  ContextCompactionLine.inAnswer(OutputCompaction compaction, {super.key})
    : stage = compaction.stage,
      summary = compaction.summary;

  final OutputCompactionStage stage;

  /// The model's own words: plain text, whatever they look like.
  final String summary;

  /// The line for [message], where the chat was compacted; null elsewhere.
  static Widget? of(ChatMessage? message) =>
      switch (message?.contextSummary?.trim()) {
        final summary? when summary.isNotEmpty => ContextCompactionLine(
          summary: summary,
        ),
        _ => null,
      };

  /// [child], [message]'s question, under the line for it.
  static Widget above(ChatMessage message, Widget child) =>
      switch (of(message)) {
        final line? => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [line, child],
        ),
        null => child,
      };

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final text = summary.trim();
    final done = stage == OutputCompactionStage.done;
    return Semantics(
      container: true,
      liveRegion: !done,
      child: QuietDisclosureLine(
        title: switch (stage) {
          OutputCompactionStage.running => l10n.compactingContext,
          OutputCompactionStage.failed => l10n.contextCompactionFailed,
          OutputCompactionStage.done => l10n.contextCompacted,
        },
        showShimmer: stage == OutputCompactionStage.running,
        body: done && text.isNotEmpty
            ? (context) => [
                const SizedBox(height: Spacing.xs),
                AdaptiveSelectionArea(
                  child: Text(
                    text,
                    style: AssistantDetailHeader.titleStyle(context),
                  ),
                ),
              ]
            : null,
      ),
    );
  }
}
