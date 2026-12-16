import 'package:checks/checks.dart';
import 'package:conduit/features/hermes/widgets/hermes_room_create_sheet.dart'
    show HermesCodePointLengthFormatter;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// A Hermes room field's limit, counted in code points as the gateway's
/// Python `len()` counts, cut only on grapheme boundaries.
void main() {
  const limit = 200;
  const formatter = HermesCodePointLengthFormatter(limit);
  // One grapheme of two code points.
  const heart = '❤️';

  TextEditingValue at(String text, int caret) => TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: caret),
  );

  test('an IME composition past the limit is kept until it is committed, '
      'then only what fits of it stays', () {
    final base = 'a' * (limit - 1);
    final composing = TextEditingValue(
      text: '${base}ni',
      selection: TextSelection.collapsed(offset: base.length + 2),
      composing: TextRange(start: base.length, end: base.length + 2),
    );

    final kept = formatter.formatEditUpdate(at(base, base.length), composing);
    check(kept).equals(composing);

    final committed = formatter.formatEditUpdate(
      kept,
      at('${base}ni', base.length + 2),
    );
    check(committed.text).equals('${base}n');
  });

  test('a letter composed before existing text at the limit is what is '
      'dropped, not the text after it', () {
    final before = 'a' * (limit - 2);
    final full = at('$before$heart', before.length);
    final composing = TextEditingValue(
      text: '${before}b$heart',
      selection: TextSelection.collapsed(offset: before.length + 1),
      composing: TextRange(start: before.length, end: before.length + 1),
    );

    final kept = formatter.formatEditUpdate(full, composing);
    final committed = formatter.formatEditUpdate(
      kept,
      at('${before}b$heart', before.length + 1),
    );

    check(committed.text).equals('$before$heart');
    check(committed.selection)
        .equals(TextSelection.collapsed(offset: before.length));
  });

  test('a paste keeps the text around it and as much of itself as fits, '
      'whole graphemes only', () {
    final text = 'a' * (limit - 3);

    final pasted = formatter.formatEditUpdate(
      at(text, 0),
      at('$heart$heart$text', heart.length * 2),
    );
    check(pasted.text).equals('$heart$text');
    check(pasted.selection)
        .equals(TextSelection.collapsed(offset: heart.length));

    final oneLeft = '${text}bc';
    final unchanged = formatter.formatEditUpdate(
      at(oneLeft, 1),
      at('a$heart${oneLeft.substring(1)}', 1 + heart.length),
    );
    check(unchanged.text).equals(oneLeft);
  });
}
