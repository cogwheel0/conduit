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

/// [output] for [answer] to hold, without the summaries that tell of a message
/// deleted while it runs.
List<Map<String, dynamic>> outputKeptBy(
  ChatMessage answer,
  List<Map<String, dynamic>> output,
) => summaryTellsOfDeleted(answer) ? _withoutSummaries(output) : output;

/// [sent], [message] as any server is sent it, for one that shortens chats: as
/// the web client sends it. A question says its place and the summary made at
/// it, which the server takes out again before the model sees them. An answer
/// goes as its `output` alone. The server adds up `content` and `output` to tell
/// how long a chat is, so with both every answer counts twice, and it makes a
/// summary far too often; the model gets the `output` either way.
///
/// The `content` stays where the `output` doesn't say the same words: the server
/// falls back on it for one it can't read.
///
/// The summaries are those of [now], the message as the chat has it by now, and
/// none where it is gone: a delete takes the ones that tell of what it deletes.
Map<String, dynamic> asServerThatShortensTakes(
  ChatMessage message,
  Map<String, dynamic> sent, {
  required ChatMessage? now,
}) {
  if (message.role == 'user') {
    return {
      ...sent,
      'id': message.id,
      'contextSummary': ?now?.contextSummary,
    };
  }
  final answer = {
    ...sent,
    if (message.output case final output? when sent.containsKey('output'))
      'output': now?.output ?? _withoutSummaries(output),
  };
  if (message.role == 'assistant' &&
      _says(answer['output'], answer['content'])) {
    answer.remove('content');
  }
  return answer;
}

/// Whether the text the server reads out of [output] is [content].
bool _says(Object? output, Object? content) {
  if (output is! List || content is! String) return false;
  final said = [
    for (final item in output)
      if (item case {'type': 'message', 'content': final List<dynamic> parts})
        for (final part in parts)
          if (part case {'type': 'output_text', 'text': final String text})
            text,
  ];
  final words = _bare(said.join());
  return words.isNotEmpty && words == _bare(content);
}

String _bare(String text) => text.replaceAll(RegExp(r'\s+'), '');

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
          output: switch (message.output) {
            final output? => _withoutSummaries(output),
            null => null,
          },
          metadata: message.isStreaming
              ? {...?message.metadata, _tellsOfDeletedKey: true}
              : message.metadata,
        ),
  ];
}

List<Map<String, dynamic>> _withoutSummaries(
  List<Map<String, dynamic>> output,
) => output
    .where(
      (item) =>
          item['type'] != 'open_webui:context_compaction' ||
          item['summary'] == null,
    )
    .toList();
