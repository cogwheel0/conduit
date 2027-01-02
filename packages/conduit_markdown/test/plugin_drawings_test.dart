import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

const _drawing = '@@@VIZ-START\n<style>p { color: red }</style>\n'
    '<svg></svg>\n\n<script>go();</script>\n@@@VIZ-END';

void main() {
  group('a drawing is cut out of', () {
    for (final (name, content, pieces) in <(String, String, List<String?>)>[
      ('an answer', 'Before.\n\n$_drawing\n\nAfter.', [
        'Before.\n\n',
        null,
        '\n\nAfter.',
      ]),
      ('one that is only it', _drawing, [null]),
      ('one with two', '$_drawing\n\nBetween.\n\n$_drawing', [
        null,
        '\n\nBetween.\n\n',
        null,
      ]),
      ('one with Windows line ends', 'Before.\r\n@@@VIZ-START\r\n<p>\r\n@@@VIZ-END\r\nAfter.', [
        'Before.\r\n',
        null,
        '\r\nAfter.',
      ]),
      ('one stored with its markup escaped', '@@@VIZ-START\n&lt;svg>\n@@@VIZ-END', [null]),
      ('one with its end behind the markup', '@@@VIZ-START\n<svg/>@@@VIZ-END\nAfter.', [
        null,
        '\nAfter.',
      ]),
      ('one with a fence in its script', '@@@VIZ-START\n<script>\n```\n</script>\n@@@VIZ-END\nAfter.\n\n$_drawing', [
        null,
        '\nAfter.\n\n',
        null,
      ]),
      ('one behind a closed section and code', '<details><summary>x</summary>\ny\n</details>\n```\na\n```\n$_drawing', [
        '<details><summary>x</summary>\ny\n</details>\n```\na\n```\n',
        null,
      ]),
      ('one with Windows line ends and code before it', '```\r\na\r\n```\r\n@@@VIZ-START\r\n<p>\r\n@@@VIZ-END', [
        '```\r\na\r\n```\r\n',
        null,
      ]),
      ('one that names a section in a sentence and in code', 'Use <details> or `<details>`, and </details>.\n\n$_drawing', [
        'Use <details> or `<details>`, and </details>.\n\n',
        null,
      ]),
      ('one with a start that was given up before it', '@@@VIZ-START\n<svg>\nAgain.\n$_drawing', [
        '@@@VIZ-START\n<svg>\nAgain.\n',
        null,
      ]),
      ('one behind a quote with a section that it leaves open', '> <details>\n> A quoted tag.\n\n$_drawing\nAfter.', [
        '> <details>\n> A quoted tag.\n\n',
        null,
        '\nAfter.',
      ]),
      ('one behind a list with a section that it leaves open', '1. <details>\n   A tag.\n2. Next.\n\n   $_drawing\n\nAfter.', [
        '1. <details>\n   A tag.\n2. Next.\n\n',
        null,
        '\n\nAfter.',
      ]),
      ('one behind code that ends a list with such a section', '- <details>\n  A tag.\n```\na\n```\n$_drawing', [
        '- <details>\n  A tag.\n```\na\n```\n',
        null,
      ]),
      ('one behind a list with code in such a section', '- <details>\n  A tag.\n  ```\n  a\n  ```\n$_drawing', [
        '- <details>\n  A tag.\n  ```\n  a\n  ```\n',
        null,
      ]),
      ('one behind code left open in a list, with a fence in the next one\'s script', '1. A\n   ```\n   a\n$_drawing\n\n@@@VIZ-START\n<script>\n   ```\n</script>\n@@@VIZ-END\nAfter.', [
        '1. A\n   ```\n   a\n',
        null,
        null,
        '\nAfter.',
      ]),
      ('one in a list, with its own words behind it', '1. A\n\n    @@@VIZ-START\n    <svg>\n    @@@VIZ-END\n\n    More of A.\n2. B\n\n    @@@VIZ-START\n    <p>\n    @@@VIZ-END\n3. C', [
        '1. A\n\n',
        null,
        '\n\nMore of A.\n2. B\n\n',
        null,
        '\n3. C',
      ]),
    ]) {
      test(name, () {
        expect(cutAtPluginDrawings(content), pieces);
        expect(cutAtPluginDrawings(content, streaming: true), pieces);
      });
    }
  });

  group('words stay as they are where', () {
    for (final (name, content) in [
      ('the markers are in a sentence', 'Write @@@VIZ-START, then <svg>, then @@@VIZ-END.'),
      ('the example is fenced', 'So:\n\n```\n$_drawing\n```\n\nDone.'),
      ('the example is fenced in a list', '- So:\n\n  ```\n  @@@VIZ-START\n  <svg>\n  @@@VIZ-END\n  ```\n'),
      ('the example is set out of its fence in a list', '1. Example\n   ```\n   literal\n$_drawing\n   ```\n'),
      ('the example is in a list\'s section, which goes on in a line without its indent', '- <details>\nA tag.\n\n  @@@VIZ-START\n  <svg>\n  @@@VIZ-END'),
      ('the example is in a list\'s section, behind empty lines with Windows line ends', '- <details>\r\n  A tag.\r\n\r\n\r\n  @@@VIZ-START\r\n  <svg>\r\n  @@@VIZ-END'),
      ('the example is in a list\'s section, behind code set out of it', '- <details>\n  ```\n  a\nb\n  ```\n\n  @@@VIZ-START\n  <svg>\n  @@@VIZ-END'),
      ('the example is in a list\'s section, behind code with a fence\'s signs in a line that is set out of it', '- <details>\n  ```\n  a\nlog("~~~");\n  ```\n\n  @@@VIZ-START\n  <svg>\n  @@@VIZ-END'),
      ('the example is in a quote\'s section', '> <details>\n> A quoted tag.\n>\n> @@@VIZ-START\n> <svg>\n> @@@VIZ-END'),
      ('the example is indented', 'So:\n\n${_drawing.split('\n').map((l) => '    $l').join('\n')}\n'),
      ('the example is quoted', _drawing.split('\n').map((l) => '> $l').join('\n')),
      ('the example is thought of', '<details type="reasoning">\n$_drawing\n</details>\nDone.'),
      for (final (open, close) in defaultReasoningTagPairs)
        ('the example is thought of in $open', '$open\n@@@VIZ-START\n<svg>\n$close\nThe answer is 42.'),
      ('the example is in a section of a list', '- <details>\n  <summary>So</summary>\n\n  @@@VIZ-START\n  <svg>\n  @@@VIZ-END\n  </details>\n- Done.'),
      ('no markup follows', '@@@VIZ-START\ncomes first, and\n@@@VIZ-END\ncomes last.'),
    ]) {
      test(name, () {
        expect(cutAtPluginDrawings(content), [content]);
        expect(cutAtPluginDrawings(content, streaming: true), [content]);
        expect(withoutPluginDrawings(content), content);
      });
    }
  });

  test('no frame of an answer shows its source', () {
    const answer = 'Before.\n\n$_drawing\n\nAfter.';
    for (var end = 0; end <= answer.length; end++) {
      final shown = cutAtPluginDrawings(
        answer.substring(0, end),
        streaming: true,
      ).nonNulls.join();
      expect(shown, isNot(contains('@')), reason: '$end');
      expect(shown, isNot(contains('<')), reason: '$end');
      expect(shown, isNot(contains('color')), reason: '$end');
    }
  });

  test('a finished answer keeps all after a drawing that never ends', () {
    const answer = 'Before.\n\n@@@VIZ-START\n<svg>\n\nAfter.';
    expect(cutAtPluginDrawings(answer, streaming: true), ['Before.\n\n', null]);
    expect(cutAtPluginDrawings(answer), [answer]);
  });

  test('the words are those around the drawings', () {
    expect(
      withoutPluginDrawings('Before.\n\n$_drawing\n\nAfter.\n'),
      'Before.\n\nAfter.\n',
    );
    expect(withoutPluginDrawings(_drawing), '');
    expect(
      withoutPluginDrawings('    code\n\n$_drawing\n\n    more\n\n$_drawing End.'),
      '    code\n\n    more\n\nEnd.',
    );
    expect(withoutPluginDrawings(' As is.\n'), ' As is.\n');
    expect(withoutPluginDrawings('Some @@@VI', streaming: true), 'Some @@@VI');
  });

  test('a voice says the answer behind a marker in thinking', () {
    for (final (open, close) in defaultReasoningTagPairs) {
      expect(
        spokenAroundPluginDrawings(
          '$open\n@@@VIZ-START\n<svg>\n$close\nThe answer is 42.',
        ),
        endsWith('The answer is 42.'),
        reason: open,
      );
    }
    // And a drawing behind thinking is one.
    expect(
      spokenAroundPluginDrawings('<think>\nHm.\n</think>\nSo:\n\n$_drawing'),
      endsWith('So:'),
    );
  });

  test('a voice stops where an answer was cut off within a drawing', () {
    const answer = 'Before.\n\n@@@VIZ-START\n<style>p { color: red }';
    expect(spokenAroundPluginDrawings(answer), 'Before.');
    expect(spokenAroundPluginDrawings('As is.'), 'As is.');
    // Only an answer that is still written can go on to a marker.
    expect(spokenAroundPluginDrawings('Contact:\n@'), 'Contact:\n@');
    expect(
      spokenAroundPluginDrawings('Contact:\n@', streaming: true).trim(),
      'Contact:',
    );
  });

  group('over a drawing', () {
    for (final (name, content, pieces) in <(String, String, List<String?>)>[
      ('a link finds its address', 'See [tide][t].\n\n$_drawing\n\nAlso [tide][T].\n\n[t]: https://example.org', [
        'See [tide](https://example.org).',
        null,
        'Also [tide](https://example.org).',
      ]),
      ('an address may come first', '[t]: https://example.org\n\nA.\n\n$_drawing\n\nSee [t].', [
        'A.',
        null,
        'See [t](https://example.org).',
      ]),
      ('a footnote stays as it is written', 'A[^a].\n\n$_drawing\n\n[^a]: Note.', [
        'A[^a].',
        null,
        '[^a]: Note.',
      ]),
    ]) {
      test(name, () {
        expect([
          for (final piece in drawnAroundPluginDrawings(content)) piece?.trim(),
        ], pieces);
      });
    }

    test('nothing else changes', () {
      const answer = ' A [x][y].\n\n$_drawing\n\nB';
      expect(drawnAroundPluginDrawings(answer), cutAtPluginDrawings(answer));
    });
  });

  test("the plugin's page is known from other pages", () {
    const page = '<html data-iv-build="2.2.6"><script>"@@@VIZ-START"</script>';
    expect(isPluginDrawingPage(page), isTrue);
    expect(isPluginDrawingPage({'src': page}), isTrue);
    expect(isPluginDrawingPage('<html><p>@@@VIZ-START</p></html>'), isFalse);
    expect(isPluginDrawingPage('https://example.com/page'), isFalse);
  });
}
