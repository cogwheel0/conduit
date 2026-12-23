import 'package:conduit_core/models/chat_message.dart';

const _action = 'tool_connection';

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
