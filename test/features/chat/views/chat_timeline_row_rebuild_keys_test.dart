import 'package:conduit/features/chat/views/chat_timeline_row_rebuild_keys.dart';
import 'package:conduit_core/features/chat/views/chat_timeline_render_model.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('settled content changes the row rebuild key', () {
    final original = ChatMessage(
      id: 'assistant-1',
      role: 'assistant',
      content: 'Short response',
      timestamp: DateTime(2026),
    );
    final grown = original.copyWith(
      content: 'A longer response that wraps across additional lines',
    );

    expect(_rowKey(grown), isNot(equals(_rowKey(original))));
  });

  test('resolved attachments change the row rebuild key', () {
    final sent = ChatMessage(
      id: 'user-1',
      role: 'user',
      content: 'Please review this file',
      timestamp: DateTime(2026),
      attachmentIds: const ['file-1'],
    );
    final resolved = sent.copyWith(
      files: const <Map<String, dynamic>>[
        <String, dynamic>{'id': 'file-1', 'filename': 'resolved-file.pdf'},
      ],
    );

    expect(_rowKey(resolved), isNot(equals(_rowKey(sent))));
  });

  test('equal message snapshots preserve the row rebuild key', () {
    ChatMessage message() => ChatMessage(
      id: 'assistant-1',
      role: 'assistant',
      content: 'Stable response',
      timestamp: DateTime(2026),
    );

    expect(_rowKey(message()), equals(_rowKey(message())));
  });

  test('streaming content changes the row rebuild key', () {
    final streaming = ChatMessage(
      id: 'assistant-streaming',
      role: 'assistant',
      content: 'Partial response',
      timestamp: DateTime(2026),
      isStreaming: true,
    );
    final grown = streaming.copyWith(content: 'Partial response, continued');

    expect(_rowKey(grown), isNot(equals(_rowKey(streaming))));
  });
}

Object? _rowKey(ChatMessage message) {
  final timeline = ChatTimelineRenderModel.fromMessages([message]);
  return buildChatTimelineRowRebuildKeys(
    timeline: timeline,
    layoutRows: const [null],
    suppressStreamingHaptics: false,
  ).single;
}
