import 'package:conduit_core/models/chat_message.dart';

const _action = 'tool_connection';

/// Whether an answer that names a tool out of reach ended between [previous]
/// and [next], or got that line after it had: the user's sign-in to the tool
/// may be over, which the server knows from then on.
bool answerEndedWithoutTool(
  List<ChatMessage>? previous,
  List<ChatMessage> next,
) {
  bool told(ChatMessage message) =>
      message.statusHistory.any((status) => status.action == _action);
  for (var i = 0; i < next.length; i++) {
    final message = next[i];
    if (previous == null ||
        i < previous.length && identical(previous[i], message) ||
        message.isStreaming ||
        !told(message)) {
      continue;
    }
    final before = previous.where((m) => m.id == message.id).firstOrNull;
    if (before != null && (before.isStreaming || !told(before))) return true;
  }
  return false;
}
