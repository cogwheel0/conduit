import 'package:conduit_markdown/conduit_markdown.dart'
    show comparableAssistantBody;

import '../models/chat_message.dart';
import '../utils/persisted_message_content.dart';
import 'openwebui_response_stream.dart';
import 'structured_output.dart';
import 'structured_output_renderer.dart';

/// Applies the body fields returned by an Open WebUI outlet filter.
/// The output array stays authoritative, including when a filter shortens it.
ChatMessage applyOpenWebUiOutletMessage(
  ChatMessage current,
  Map<dynamic, dynamic> patch,
) {
  final rawOutput = patch['output'];
  final output = rawOutput is List
      ? mergeOpenWebUIReasoningTiming(current.output ?? const [], [
          for (final item in rawOutput)
            if (item is Map)
              <String, dynamic>{
                for (final entry in item.entries)
                  entry.key.toString(): entry.value,
              },
        ])
      : current.output;
  final rawContent = patch['content'];
  final content = output?.isNotEmpty == true
      ? renderStructuredOutputBlocks(parseOpenWebUIStructuredOutput(output!))
      : rawContent is String
      ? rawContent
      : rawOutput is List && current.output?.isNotEmpty == true
      ? outputItemsMessageText(current.output!)
      : current.content;
  final updated = current.copyWith(content: content, output: output);
  if (updated == current) return current;
  return content == current.content
      ? updated
      : updated.copyWith(
          metadata: {...?current.metadata, 'originalContent': current.content},
        );
}

/// What a server's outlet filters left of an answer: its text [before] and the
/// one [left].
typedef TextLeftByOutlet = ({String before, String left});

/// The answers that a server's outlet filters changed, by message id: those of
/// [returned], the messages `/api/chat/completed` answers with, that differ from
/// what was [sent] there. What it gives back unchanged says nothing.
Map<String, TextLeftByOutlet> textsLeftByOutlet(
  List<Map<String, dynamic>> sent,
  Object? returned,
) {
  final before = {
    for (final message in sent)
      if (message['role'] == 'assistant') message['id']: message['content'],
  };
  return {
    if (returned is List)
      for (final message in returned)
        if (message case {'id': final String id, 'content': final String left})
          if (before[id] case final String text when text != left)
            id: (before: text, left: left),
  };
}

/// Whether an answer that shows [shown] still has the text [before] that a filter
/// was given: it can have been edited or gone on since, here or elsewhere, and what
/// the filter left is not of that. Asked alike for the page and the store.
bool hasStillTextGiven(String before, String shown) =>
    comparableAssistantBody(shown) == comparableAssistantBody(before);

extension OutletLeft on TextLeftByOutlet {
  /// [message] with the text that was left, where it still has the one from
  /// before. A server that is asked for its filters (before 0.9) shows that text
  /// alone, so the blocks it came with, which hold the text from before, go.
  ChatMessage appliedTo(ChatMessage message) =>
      !hasStillTextGiven(before, message.content) || message.content == left
      ? message
      : shownIn(message);

  /// [message] with the text that was left, whatever it has: a copy from while the
  /// answer was still being written has less than the text from before.
  ChatMessage shownIn(ChatMessage message) => message.copyWith(
    content: left,
    output: null,
    metadata: {...?message.metadata, 'originalContent': before},
  );
}
