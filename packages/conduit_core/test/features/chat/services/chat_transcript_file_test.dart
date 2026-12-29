import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/chat_transcript_file.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/semantic_message_builder.dart';
import 'package:test/test.dart';

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/transcript/readable_file.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final models = fixture['models'] as Map<String, dynamic>;

  for (final c in (fixture['cases'] as List).cast<Map<String, dynamic>>()) {
    test(c['name'], () {
      final written = writeChatTranscript(
        title: c['title'] as String,
        messages: [
          for (final message in c['messages'] as List)
            ChatMessage.fromJson(message as Map<String, dynamic>),
        ],
        thinking: c['thinking'] as bool,
        modelName: (model, stored) => stored ?? models[model] as String?,
      );
      check(written.split('\n')).deepEquals([...c['expected'] as List, '']);
    });
  }

  test('a tag that begins a line of indented code is written as it was', () {
    const text = 'So:\n\n    <details>\n    a && b\n    </details>\n\nEnd.';
    final written = writeChatTranscript(
      title: 'Tides',
      messages: [
        ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: renderSemanticMessageBlocks([const SemanticTextBlock(text)]),
          timestamp: DateTime.utc(2026, 12),
        ),
      ],
      thinking: false,
      modelName: (_, _) => null,
    );
    check(written).endsWith('$text\n');
  });
}
