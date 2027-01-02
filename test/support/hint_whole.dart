import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// That [field] shows [hint] on more than one line, none of it cut, and that what is
/// typed in it stays one line. The hint has to wrap in real letters as well, which are
/// narrower than the test font's: another test of the run can have loaded them.
Future<void> expectHintWhole(
  WidgetTester tester,
  Finder field,
  String hint, {
  String types = 'Garden\nplans',
  String typed = 'Gardenplans',
}) async {
  final words = find.descendant(of: field, matching: find.textContaining(hint));
  final shown = tester.renderObject<RenderParagraph>(
    find.descendant(of: words, matching: find.byType(RichText)),
  );
  final size = shown.textScaler.scale(shown.text.style!.fontSize!);
  expect(shown.didExceedMaxLines, isFalse);
  expect(shown.size.height, greaterThan(1.9 * size));
  final (box, inside) = (tester.getRect(field), tester.getRect(words));
  expect(inside.top, greaterThanOrEqualTo(box.top));
  expect(inside.bottom, lessThanOrEqualTo(box.bottom));
  await tester.enterText(
    find.descendant(of: field, matching: find.byType(EditableText)),
    types,
  );
  await tester.pump();
  final input = find.descendant(of: field, matching: find.byType(EditableText));
  final text = tester.widget<EditableText>(input).controller.text;
  expect(text, typed);
}
