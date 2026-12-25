import 'package:conduit_core/features/direct_connections/services/direct_left_out_attachments.dart'
    show kAttachmentsLeftOutAction;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/tools/tool_without_sign_in.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import 'streaming_status_widget.dart';

/// An answer's status lines, the server's line for a tool it could not reach
/// in the app's words while the user is not signed in to that tool. Any
/// other line stays as it is, and what the answer's request left out
/// ([kAttachmentsLeftOutAction]) is never cut.
class AnswerStatusTimeline extends ConsumerWidget {
  const AnswerStatusTimeline({
    super.key,
    required this.updates,
    required this.isStreaming,
  });

  final List<ChatStatusUpdate> updates;
  final bool isStreaming;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final leftOut = {
      for (final update in updates)
        if (update.action == kAttachmentsLeftOutAction) update,
    };
    if (!updates.any((update) => update.action == 'tool_connection')) {
      return StreamingStatusWidget(
        updates: updates,
        isStreaming: isStreaming,
        whole: leftOut,
      );
    }
    final l10n = AppLocalizations.of(context)!;
    final tools = ref.watch(toolsListProvider).value ?? const <Tool>[];
    final worded = {
      for (final update in updates)
        if (toolLeftOutForSignIn(update, tools) case final tool?)
          update: update.copyWith(
            description: l10n.toolSignInMessageSentWithout(tool.name),
          ),
    };
    return StreamingStatusWidget(
      updates: [for (final update in updates) worded[update] ?? update],
      isStreaming: isStreaming,
      // Its second half says what became of the message.
      whole: {...worded.values, ...leftOut},
    );
  }
}
