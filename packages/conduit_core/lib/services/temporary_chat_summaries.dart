/// The summaries Open WebUI makes of a long temporary chat.
///
/// It keeps nothing of such a chat. It tells the client the summary and the
/// question it was made at, and goes on from there only when the next request
/// brings both back, as its web client's does. Otherwise every turn has the
/// whole chat summarized again, until that is too long for the model as well.
library;

import 'package:conduit_core/models/chat_message.dart';

/// On an answer still running when a message before it was deleted: a summary
/// the server makes for it tells of that message.
const _tellsOfDeletedKey = 'summaryTellsOfDeleted';

bool summaryTellsOfDeleted(ChatMessage? answer) =>
    answer?.metadata?[_tellsOfDeletedKey] == true;

/// What [message] goes to a server that shortens chats with, beside its words.
/// The server takes it out again before the model sees them.
Map<String, dynamic> summaryPlaceOf(ChatMessage message) => {
  if (message.role == 'user') ...{
    'id': message.id,
    'contextSummary': ?message.contextSummary,
  } else if (summaryTellsOfDeleted(message))
    'output': ?_withoutSummaries(message.output),
};

/// [left], what a delete left of [before], without the summaries that tell of
/// a message it took: those made at or in any later one, or still being made.
List<ChatMessage> withoutSummariesOfDeleted(
  List<ChatMessage> before,
  List<ChatMessage> left,
) {
  final kept = {for (final message in left) message.id};
  final later = {
    for (final message in before.skipWhile((m) => kept.contains(m.id)))
      message.id,
  };
  return [
    for (final message in left)
      if (!later.contains(message.id))
        message
      else
        message.copyWith(
          contextSummary: null,
          output: _withoutSummaries(message.output),
          metadata: message.isStreaming
              ? {...?message.metadata, _tellsOfDeletedKey: true}
              : message.metadata,
        ),
  ];
}

List<Map<String, dynamic>>? _withoutSummaries(
  List<Map<String, dynamic>>? output,
) => output
    ?.where(
      (item) =>
          item['type'] != 'open_webui:context_compaction' ||
          item['summary'] == null,
    )
    .toList();
