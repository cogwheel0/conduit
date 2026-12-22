import 'package:conduit_core/services/file_refusal.dart';
import 'package:test/test.dart';

void main() {
  test('a limit in bytes is said in whole megabytes', () {
    for (final (bytes, limit) in [
      (8 * 1024 * 1024, 8),
      (8 * 1024 * 1024 + 1, 9),
    ]) {
      expect(
        FileRefusal.over(FileRefusalReason.fileTooLarge, bytes).limit,
        limit,
      );
    }
  });
}
