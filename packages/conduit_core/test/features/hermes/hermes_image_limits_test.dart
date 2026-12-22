import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/services/hermes_image_limits.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:test/test.dart';

void main() {
  for (final (what, payload, others, refusal) in const [
    (
      'a length no bytes encode to',
      'AAAAA',
      0,
      FileRefusal(FileRefusalReason.fileUnreadable, name: 'tides.png'),
    ),
    (
      'more than it may hold',
      'AAAAAAAAAAAA',
      0,
      FileRefusal(FileRefusalReason.fileTooLarge, name: 'tides.png', limit: 1),
    ),
    // Alone it is over too, so less beside it would not help.
    (
      'more than it may hold, beside others',
      'AAAAAAAAAAAA',
      4,
      FileRefusal(FileRefusalReason.fileTooLarge, name: 'tides.png', limit: 1),
    ),
    (
      'more than the others leave',
      'AAAAAAAA',
      4,
      FileRefusal(FileRefusalReason.tooLargeTogether, limit: 1),
    ),
  ]) {
    test('an image of $what is refused for that', () {
      expect(
        () => hermesImageByteLength(
          'data:image/png;base64,$payload',
          name: 'tides.png',
          maxBytes: 6,
          otherBytes: others,
        ),
        throwsA(
          isA<HermesChatInputException>().having(
            (error) => error.refusal,
            'refusal',
            refusal,
          ),
        ),
      );
    });
  }
}
