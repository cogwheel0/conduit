import 'package:conduit_core/models/chat_message.dart';

/// Finds the answers for which Open WebUI could not reach a tool's MCP
/// server. That is how the server finds out that the user's sign-in to the
/// tool has ended, so its tool list may say something else from then on.
///
/// It goes by a chat's messages, where the status ends up however it came:
/// as the answer streams, with a finished copy, or in a chat opened later.
final class ToolConnectionFailures {
  final _found = <String>{};

  /// Whether [next] holds such an answer not found before.
  bool newIn(List<ChatMessage>? previous, List<ChatMessage> next) {
    var any = false;
    for (var i = 0; i < next.length; i++) {
      final message = next[i];
      if (previous != null &&
          i < previous.length &&
          identical(previous[i], message)) {
        continue;
      }
      if (message.statusHistory.any(
        (status) => status.action == 'tool_connection',
      )) {
        any = _found.add(message.id) || any;
      }
    }
    return any;
  }
}
