import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/services/hermes_image_limits.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:test/test.dart';

void main() {
  for (final (what, payload, refusal) in const [
    (
      'a length no bytes encode to',
      'AAAAA',
      FileRefusal(FileRefusalReason.fileUnreadable, name: 'tides.png'),
    ),
    (
      'more than it may hold',
      'AAAAAAAAAAAA',
      FileRefusal(FileRefusalReason.fileTooLarge, name: 'tides.png', limit: 1),
    ),
  ]) {
    test('an image of $what is refused for that', () {
      expect(
        () => hermesImageByteLength(
          'data:image/png;base64,$payload',
          name: 'tides.png',
          maxBytes: 6,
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
