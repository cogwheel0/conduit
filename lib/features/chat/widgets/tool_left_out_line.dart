import 'package:conduit_core/features/direct_connections/services/direct_left_out_attachments.dart'
    show kAttachmentsLeftOutAction, splitAttachmentsLeftOut;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/tools/tool_without_sign_in.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import 'streaming_status_widget.dart';

/// An answer's status lines, the server's line for a tool it could not reach
/// in the app's words where a sign-in was what it wanted ([ToolLinesTold]). Any
/// other line stays as it is, and what the answer's request left out
/// ([kAttachmentsLeftOutAction]) stands under them, never cut.
class AnswerStatusTimeline extends ConsumerWidget {
  const AnswerStatusTimeline({
    super.key,
    required this.answerId,
    required this.updates,
    required this.isStreaming,
  });

  final String answerId;
  final List<ChatStatusUpdate> updates;
  final bool isStreaming;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (:timeline, :leftOut) = splitAttachmentsLeftOut(updates);
    if (leftOut == null) return _timeline(context, ref, timeline);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _timeline(context, ref, timeline),
        StreamingStatusWidget(
          updates: [leftOut],
          isStreaming: isStreaming,
          whole: {leftOut},
        ),
      ],
    );
  }

  Widget _timeline(
    BuildContext context,
    WidgetRef ref,
    List<ChatStatusUpdate> updates,
  ) {
    if (!updates.any((update) => update.action == 'tool_connection')) {
      return StreamingStatusWidget(updates: updates, isStreaming: isStreaming);
    }
    final l10n = AppLocalizations.of(context)!;
    final tools = ref.watch(toolsListProvider).value ?? const <Tool>[];
    final lines = ref.watch(toolLinesToldProvider);
    final worded = {
      for (final update in updates)
        if (lines.of(answerId, update, tools) case final leftOut?)
          update: update.copyWith(
            description: leftOut.wantsSignIn
                ? l10n.toolSignInMessageSentWithout(leftOut.name)
                : l10n.toolMessageSentWithout(leftOut.name),
          ),
    };
    return StreamingStatusWidget(
      updates: [for (final update in updates) worded[update] ?? update],
      isStreaming: isStreaming,
      // Its second half says what became of the message.
      whole: worded.values.toSet(),
    );
  }
}
