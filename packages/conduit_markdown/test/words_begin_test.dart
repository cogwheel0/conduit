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
    (
      'behind code whose quote ends in its line',
      '> ```\n> low\n$_tool\n</details>\nHigh.',
      '\nHigh.',
    ),
    (
      'behind code whose item ends in its line',
      '- ```\n  low\n$_tool\n</details>\nHigh.',
      '\nHigh.',
    ),
    (
      'in code of an item',
      '- ```\n  <details>\n  ```\nLow.',
      '- ```\n  <details>\n  ```\nLow.',
    ),
    (
      'behind code, with a carriage return at each end',
      '```\r\nlow\r\n```\r\n$_tool\r\n</details>\r\nHigh.',
      '\r\nHigh.',
    ),
    ('in capitals', 'Low.\n\n<DETAILS>\nx\n</Details>\nHigh.', '\nHigh.'),
    ('another tag', '<detailsview>\nLow.', '<detailsview>\nLow.'),
    (
      'indented as code',
      'So:\n\n    <details>\nLow.',
      'So:\n\n    <details>\nLow.',
    ),
    (
      'an end in a line of code',
      'End it by `</details>`.',
      'End it by `</details>`.',
    ),
    (
      'an end in code',
      '```html\n<details>\n</details>\n```\nLow.',
      '```html\n<details>\n</details>\n```\nLow.',
    ),
    (
      'an end in the words of an open one',
      '$_tool\n> `<details>`\n</details>\nx',
      null,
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

  test('another indent before a tag is read anew', () {
    final growing = WordsBegin();
    for (final text in [
      '```\nx\n```\n    <details>',
      '```\nx\n```\n <details>',
    ]) {
      check(growing.of(text)).equals(WordsBegin().of(text));
    }
    check(growing.of('```\nx\n```\n <details>')).isNull();
  });

  test('a thought that grows before its end is read on from there', () {
    final growing = WordsBegin();
    const words = 'Low water comes at six.\nThen it turns.\n';
    for (var end = 0; end <= words.length; end++) {
      final text = '$_tool\n${words.substring(0, end)}\n</details>\n\nHigh.';
      check(
        because: text,
        text.substring(growing.of(text)!),
      ).equals('\n\nHigh.');
    }
  });
}
