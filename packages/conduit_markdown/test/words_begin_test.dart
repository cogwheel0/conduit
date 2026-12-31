import 'package:checks/checks.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

const _tool = '<details type="tool_calls" done="true">\n<summary>x</summary>';

/// The words behind the last section are what is let out at a steady rate, or
/// there are none while it is open.
void main() {
  for (final (name, text, words) in [
    ('no section', 'Low water.\nThen high.', 'Low water.\nThen high.'),
    ('an open section', 'Low.\n\n$_tool\n> tide', null),
    ('a closed one', 'Low.\n\n$_tool\n</details>\n\nHigh.', '\n\nHigh.'),
    ('in a line of code', 'Use `<details>` here.', 'Use `<details>` here.'),
    ('escaped', '\\<details>\nLow.', '\\<details>\nLow.'),
    (
      'in code',
      '```html\n<details>\n<details>\n```\nLow.',
      '```html\n<details>\n<details>\n```\nLow.',
    ),
    ('open behind code', '```html\n<details>\n```\n\n$_tool\n> tide', null),
    ('behind code whose quote ends', '> ```\n> low\n$_tool\n> tide', null),
    (
      'in code behind a closed one',
      '$_tool\n</details>\n\n```\n<details>\nLow.',
      '\n\n```\n<details>\nLow.',
    ),
  ]) {
    test(name, () {
      final growing = WordsBegin();
      for (var end = 0; end <= text.length; end++) {
        final written = text.substring(0, end);
        check(
          because: written,
          growing.of(written),
        ).equals(WordsBegin().of(written));
      }
      final from = growing.of(text);
      check(from == null ? null : text.substring(from)).equals(words);
      // Another text in its place.
      check(growing.of('```\n<details>\nLow.')).equals(0);
      check(growing.of('Low.\n\n$_tool')).isNull();
    });
  }
}
