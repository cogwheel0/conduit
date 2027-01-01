import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:riverpod/riverpod.dart';

import 'tool_sign_in.dart';

/// A tool the user has to sign in to, or to sign in to again, in what the
/// app shows. What a turn asks for is no concern of this: Open WebUI answers
/// without a tool it can't reach, and says so in the answer.

/// Whether tool [id] reads as on: [selected], and not waiting for a sign-in.
bool toolIsOn(String id, Iterable<String> selected, Iterable<Tool> tools) =>
    selected.contains(id) &&
    !tools.any((tool) => tool.id == id && tool.needsSignIn);

const _action = 'tool_connection';

/// The tool of [tools] that [update] says Open WebUI could not reach, when a
/// sign-in is what it wants. Null for any other line, which stays as the
/// server wrote it: a tool can be out of reach for another reason, and the
/// server can come to word it otherwise.
Tool? toolLeftOutForSignIn(ChatStatusUpdate update, Iterable<Tool> tools) {
  if (update.action != _action) return null;
  final line = update.description?.trim();
  return tools
      .where(
        (tool) =>
            tool.needsSignIn &&
            line ==
                "Failed to connect to MCP server "
                    "'${toolSignInServerId(tool.id)}'",
      )
      .firstOrNull;
}

/// What the app says in place of the server's line about a tool an answer went
/// without: the tool's [name], and whether it still [wantsSignIn].
typedef ToolLeftOut = ({String name, bool wantsSignIn});

/// The lines told as [toolLeftOutForSignIn] has them, kept until the app ends or
/// another account is in use. Once the user has signed in, such a line says only
/// that the answer went without the tool: the server's words would read as if the
/// tool couldn't be reached now. Its event gives no reason, so a line that was
/// never told that way stays as the server wrote it.
final class ToolLinesTold {
  final _names = <(String, String?), String>{};

  /// What to say for [update] in the answer [answerId]; null for the server's words.
  ToolLeftOut? of(String answerId, ChatStatusUpdate update, Iterable<Tool> tools) {
    final line = (answerId, update.description);
    if (toolLeftOutForSignIn(update, tools) case final tool?) {
      return (name: _names[line] = tool.name, wantsSignIn: true);
    }
    if (update.action != _action) return null;
    return switch (_names[line]) {
      final name? => (name: name, wantsSignIn: false),
      null => null,
    };
  }
}

final toolLinesToldProvider = Provider<ToolLinesTold>((ref) {
  ref.watch(openWebUiAuthSessionEpochProvider);
  return ToolLinesTold();
});

/// The ids of the answers to the last question of [messages], several in a
/// comparison, that are finished and name a tool Open WebUI could not reach:
/// the user's sign-in to the tool may be over, which the server knows from
/// then on.
Set<String> answersWithoutTool(List<ChatMessage>? messages) => {
  for (final message
      in messages?.reversed.takeWhile((m) => m.role == 'assistant') ??
          const <ChatMessage>[])
    if (!message.isStreaming &&
        message.statusHistory.any((status) => status.action == _action))
      message.id,
};
