import 'package:checks/checks.dart';
import 'package:conduit_core/utils/text_pieces.dart';
import 'package:test/test.dart';

void main() {
  test('pieces are short, end with a line where they can, and make the text '
      'again', () {
    for (final (text, cuts) in [
      ('', <String>[]),
      ('High', ['High']),
      ('High\nwater', ['High\n', 'water']),
      ('\n\n\n\n\n\n\n\n\n', ['\n\n\n\n\n\n\n', '\n\n']),
      ('\nHighwater', ['\nHighw', 'ater']),
      ('Highwaterboard\nat', ['Highwa', 'terboa', 'rd\nat']),
      ('Highw\u{1F30A}tide', ['Highw', '\u{1F30A}tide']),
      ('Highwa\nat\n', ['Highwa\n', 'at\n']),
    ]) {
      final pieces = textPieces(text, most: 6);
      final shown = [
        for (final piece in pieces)
          text.substring(piece.start, piece.end) + (piece.breaks ? '\n' : ''),
      ];
      check(because: text, shown.join()).equals(text);
      check(because: text, shown).deepEquals(cuts);
    }
  });
}
