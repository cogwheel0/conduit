import 'package:checks/checks.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

/// A pipe's answer with a tool's raw output in its text, as Open WebUI stores it:
/// the text is in an output item, and in `content` or not (issue #3363).
void main() {
  const output = 'wind >=2026-01-01 12:00 <low>\n/logs/tide_1.png 12345';
  const text =
      'Here is the log.\n'
      '<details type="tool_calls" done="true" id="c1" name="read_log" '
      'arguments="{}" result="[{&quot;stdout&quot;: &quot;$output&quot;}]">\n'
      '<summary>Tool Executed</summary>\n'
      '</details>\n'
      'The tide was low.';

  for (final (stored, content, items) in [
    ('an output item', '', true),
    ('an output item and as content', text, true),
    ('content alone', text, false),
  ]) {
    test('raw tool output stored as $stored is a tool call', () {
      final answer = <String, dynamic>{
        'id': 'a1',
        'role': 'assistant',
        'parentId': 'u1',
        'childrenIds': <String>[],
        'timestamp': 2,
        'done': true,
        'content': content,
        if (items)
          'output': [
            {
              'type': 'message',
              'id': 'msg_1',
              'status': 'completed',
              'role': 'assistant',
              'content': [
                {'type': 'output_text', 'text': text},
              ],
            },
          ],
      };
      final question = <String, dynamic>{
        'id': 'u1',
        'role': 'user',
        'content': 'Read the log',
        'timestamp': 1,
        'childrenIds': ['a1'],
      };
      final chat = parseFullConversationModel({
        'id': 'chat-1',
        'title': 'Tides',
        'created_at': 1,
        'updated_at': 2,
        'chat': {
          'title': 'Tides',
          'history': {
            'currentId': 'a1',
            'messages': {'u1': question, 'a1': answer},
          },
          'messages': [question, answer],
        },
      });

      final blocks = segmentAssistantMessage(chat.messages.last.content);
      check(
        [for (final block in blocks) block.runtimeType],
      ).deepEquals([TextMessageBlock, ToolCallsMessageBlock, TextMessageBlock]);
      final call = (blocks[1] as ToolCallsMessageBlock).calls.single;
      check(call.name).equals('read_log');
      check(call.result).contains('wind >=2026-01-01 12:00 <low>');
      check(call.result).contains('/logs/tide_1.png 12345');
    });
  }
}
