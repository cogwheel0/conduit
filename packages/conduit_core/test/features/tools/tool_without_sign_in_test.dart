import 'package:checks/checks.dart';
import 'package:conduit_core/features/tools/tool_without_sign_in.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

// As Open WebUI 0.13.5 and 0.14.3 write it.
const _line = ChatStatusUpdate(
  action: 'tool_connection',
  description: "Failed to connect to MCP server 'ferry'",
  done: true,
);

ChatMessage _answer({
  String id = 'a1',
  bool streaming = false,
  List<ChatStatusUpdate> statuses = const [],
}) => ChatMessage(
  id: id,
  role: 'assistant',
  content: 'Hello',
  timestamp: DateTime.utc(2026),
  isStreaming: streaming,
  statusHistory: statuses,
);

final _question = ChatMessage(
  id: 'q',
  role: 'user',
  content: 'Hi',
  timestamp: DateTime.utc(2026),
);

void main() {
  test('only a finished answer to the last question that names a tool out of '
      'reach counts', () {
    final ended = _answer(statuses: [_line]);
    for (final (why, messages, ids) in [
      ('ended', [_answer(id: 'a0'), _question, ended], {'a1'}),
      (
        'goes on',
        [
          _answer(streaming: true, statuses: [_line]),
        ],
        <String>{},
      ),
      ('had its tools', [_answer()], <String>{}),
      (
        'another in the comparison goes on',
        [_question, ended, _answer(id: 'a2', streaming: true)],
        {'a1'},
      ),
      (
        'to an earlier question',
        [ended, _question, _answer(id: 'a2')],
        <String>{},
      ),
      ('no chat', <ChatMessage>[], <String>{}),
    ]) {
      check(because: why, answersWithoutTool(messages)).deepEquals(ids);
    }
  });
}
