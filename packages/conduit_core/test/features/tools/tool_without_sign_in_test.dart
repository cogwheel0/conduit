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

void main() {
  test('an answer without a tool is noticed as it ends, each time', () {
    final streaming = _answer(streaming: true, statuses: [_line]);
    final ended = _answer(statuses: [_line]);
    for (final (why, before, after, noticed) in [
      ('ends', [streaming], [ended], true),
      (
        'the line comes with its end',
        [_answer(streaming: true)],
        [ended],
        true,
      ),
      ('the line comes after it', [_answer()], [ended], true),
      ('goes on', [ended], [streaming], false),
      (
        'is read again',
        [ended],
        [
          _answer(statuses: [_line]),
        ],
        false,
      ),
      ('was never seen going', <ChatMessage>[], [ended], false),
      ('ends with its tools', [_answer(streaming: true)], [_answer()], false),
    ]) {
      check(
        because: why,
        answerEndedWithoutTool(before, after),
      ).equals(noticed);
    }
    check(answerEndedWithoutTool(null, [ended])).isFalse();
  });
}
