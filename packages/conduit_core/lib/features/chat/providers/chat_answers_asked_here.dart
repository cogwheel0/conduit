part of 'chat_providers.dart';

/// The answers of the open chat whose writing began in this app: by a question,
/// typed or said, or by asking for one again or to go on. One that a copy of the chat or a
/// followed turn shows running isn't among them.
final class AnswersAskedHere {
  final Set<String> _ids = {};
  final Set<String> _followed = {};

  /// Answer [id] was begun elsewhere, and is only shown here as it is written.
  void follow(String id) => _followed.add(id);

  void add(ChatMessage message) {
    if (message.role == 'assistant' &&
        message.isStreaming &&
        !_followed.contains(message.id)) {
      _ids.add(message.id);
    }
  }

  /// [message] was changed to [now], which can have it written on.
  void changed(ChatMessage message, ChatMessage now) {
    if (!message.isStreaming) add(now);
  }
}

extension AnswerAskedHere on ChatMessagesNotifier {
  /// Whether answer [id], under any id it had, is one of [answersAskedHere].
  bool wasAskedHere(String id) =>
      answersAskedHere._ids.contains(id) ||
      answersAskedHere._ids.any((asked) => currentMessageId(asked) == id);
}
