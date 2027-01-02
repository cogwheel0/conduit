import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/message_blocks.dart';
import 'package:test/test.dart';

void main() {
  test("a plugin's drawing is a block with nothing of its source", () {
    final blocks = MessageBlocks().forMessage(
      ChatMessage(
        id: 'a1',
        role: 'assistant',
        content:
            'Before.\n\n@@@VIZ-START\n<svg></svg>\n@@@VIZ-END\n\nAfter.',
        timestamp: DateTime.utc(2026, 12, 5),
      ),
    );
    expect(blocks.map((b) => b.kind), [
      MessageBlockKind.text,
      MessageBlockKind.pluginDrawing,
      MessageBlockKind.text,
    ]);
    expect(blocks.toString(), isNot(contains('svg')));
  });
}
