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

    // Pasted over a selection, ending in the text after it: the selection
    // says what was replaced, so both pasted letters that fit are kept.
    final full = 'a' * limit;
    final overSelection = formatter.formatEditUpdate(
      TextEditingValue(
        text: full,
        selection: const TextSelection(baseOffset: 0, extentOffset: 2),
      ),
      at('ZZa${full.substring(2)}', 3),
    );
    check(overSelection.text).equals('ZZ${full.substring(2)}');
  });

  test('an emoji replaced by one sharing its first surrogate is never cut '
      'in half', () {
    final before = 'a' * (limit - 1);

    final replaced = formatter.formatEditUpdate(
      TextEditingValue(
        text: '$before\u{1F600}',
        selection: TextSelection(
          baseOffset: before.length,
          extentOffset: before.length + 2,
        ),
      ),
      at('$before\u{1F601}x', before.length + 3),
    );

    check(replaced.text).equals('$before\u{1F601}');
  });

  // An insertion that joins the grapheme beside it: only what was inserted
  // is cut, never the letter or emoji it joins.
  group('an insertion joining the grapheme beside it', () {
    const accent = '\u0301';
    // Joins the woman to the boy after it: one family grapheme.
    const woman = '\u{1F469}\u200D';
    const boy = '\u{1F466}';

    test('is refused when it does not fit, keeping the letter before it', () {
      final full = 'a' * limit;

      final refused = formatter.formatEditUpdate(
        at(full, 100),
        at('${full.substring(0, 100)}$accent${full.substring(100)}', 101),
      );

      check(refused.text).equals(full);
    });

    test('is refused when it does not fit, keeping the emoji after it', () {
      final full = '${'a' * (limit - 2)}$boy';
      final before = 'a' * (limit - 2);

      final refused = formatter.formatEditUpdate(
        at(full, before.length),
        at('$before$woman$boy', before.length + woman.length),
      );

      check(refused.text).equals(full);
    });

    test('keeps what fits of it, joined to the letter before it', () {
      final before = 'a' * 99;
      final after = 'a' * (limit - 2 - 99);

      final kept = formatter.formatEditUpdate(
        at('$before$after', before.length),
        at('$before${accent}bc$after', before.length + 3),
      );

      check(kept.text).equals('$before${accent}b$after');
      check(kept.selection)
          .equals(TextSelection.collapsed(offset: before.length + 2));
    });

    test('keeps what fits of it before the emoji it would join', () {
      final before = 'a' * (limit - 3);

      final kept = formatter.formatEditUpdate(
        at('$before$boy', before.length),
        at('${before}x$woman$boy', before.length + 1 + woman.length),
      );

      check(kept.text).equals('${before}x$boy');
    });
  });
}
