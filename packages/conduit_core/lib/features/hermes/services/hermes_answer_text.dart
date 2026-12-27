import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show kHermesModelIdPrefix;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show readableHermesLines;

/// [text] of an answer by [model] in chat [chatId], as the chat shows, copies
/// and speaks it: Hermes's lines for its own app's widgets readable
/// ([readableHermesLines]) in its session, or in an answer of its in another
/// chat. The message keeps what Hermes wrote, which is how a copy of it from
/// the server is known again.
String shownAnswerText(
  String text, {
  required String? chatId,
  required String? model,
  bool streaming = false,
}) =>
    (chatId?.startsWith(kHermesSessionConversationIdPrefix) ?? false) ||
        (model?.startsWith(kHermesModelIdPrefix) ?? false)
    ? readableHermesLines(text, streaming: streaming)
    : text;

/// [message] of chat [chatId], its text and its versions' as [shownAnswerText]
/// gives them; itself where that changes nothing.
ChatMessage withShownText(ChatMessage message, String? chatId) {
  if (message.role != 'assistant') return message;
  final text = shownAnswerText(
    message.content,
    chatId: chatId,
    model: message.model,
    streaming: message.isStreaming,
  );
  var changed = text != message.content;
  final versions = [
    for (final version in message.versions)
      if (shownAnswerText(
            version.content,
            chatId: chatId,
            model: version.model ?? message.model,
          )
          case final text when text != version.content)
        version.copyWith(content: text)
      else
        version,
  ];
  changed |= versions.indexed.any(
    (it) => !identical(it.$2, message.versions[it.$1]),
  );
  return changed
      ? message.copyWith(content: text, versions: versions)
      : message;
}
