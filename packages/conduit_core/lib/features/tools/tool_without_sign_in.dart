import 'package:conduit_core/models/chat_message.dart';

const _action = 'tool_connection';

/// The id of the answer [messages] end with, when it is finished and names a
/// tool Open WebUI could not reach: the user's sign-in to the tool may be
/// over, which the server knows from then on. Null otherwise.
String? answerWithoutTool(List<ChatMessage>? messages) {
  final last = messages?.lastOrNull;
  return last != null &&
          !last.isStreaming &&
          last.statusHistory.any((status) => status.action == _action)
      ? last.id
      : null;
}
