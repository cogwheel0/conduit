import 'dart:convert';

import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:test/test.dart';

void main() {
  String dataUrl(List<int> bytes) =>
      'data:image/png;base64,${base64Encode(bytes)}';
  Iterable<DirectImagePart> images(DirectChatMessage message) =>
      message.parts.whereType<DirectImagePart>();

  for (final (label, url) in [
    ('inline', dataUrl([1, 2, 3, 4])),
    ('on the server', 'server-image'),
  ]) {
    test('an image too large by itself is said so when sent, and left out '
        'when older ($label)', () async {
      final small = {
        'type': 'image',
        'url': dataUrl([1, 2]),
      };
      final large = {'type': 'image', 'url': url};
      const refusal = FileRefusal(FileRefusalReason.fileTooLarge, limit: 1);
      final asked = <int>[];
      Future<List<DirectChatMessage>> build(
        List<List<Map<String, dynamic>>> turns,
      ) => buildDirectChatMessages(
        messages: [
          for (final (index, files) in turns.indexed)
            ChatMessage(
              id: 'u$index',
              role: 'user',
              content: 'Q',
              timestamp: DateTime.utc(2026),
              files: files,
            ),
        ],
        resolveImage: (id, maxBytes) async {
          asked.add(maxBytes);
          throw const DirectFileRefusedException(refusal);
        },
        maxDecodedImageBytes: 3,
      );

      await expectLater(
        build([
          [small, large],
        ]),
        throwsA(
          isA<DirectFileRefusedException>().having(
            (error) => error.refusal,
            'refusal',
            refusal,
          ),
        ),
      );
      final replayed = await build([
        [large],
        [small],
      ]);
      expect(images(replayed.first), isEmpty);
      expect(images(replayed.last), hasLength(1));
      // Never against what the other images had left.
      expect(asked, everyElement(3));
    });
  }
}
