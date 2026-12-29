import 'package:checks/checks.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('clipboard eligibility matches cleaned text at special prefixes', () {
    const inputs = [
      '',
      ' \t\r\n\u0085',
      'A blue square.',
      '🟦',
      '\u0085blue',
      '<think>Compare shapes.</think>',
      '<think>Compare shapes.</think> Blue square.',
      '<think>Compare shapes.</think>\nBlue square.\n\n',
      '<think>\nBlue square.</think>',
      '<think>\nBlue square.\n</think>',
      '<think>\n`</think>`\nBlue square.\n</think>',
      '<think>Compare shapes.</think>\n&nbsp;',
      '<think>Compare shapes.</think>\n[shape]: https://example.com',
      '[shape]: https://example.com\nBlue square.',
      '<details type="tool_calls">Count shapes.</details>\nBlue square.',
      '<details type="tool_calls">\nBlue square.</details>',
      '◁think▷Compare shapes.◁/think▷',
      '◁think▷Compare shapes.◁/think▷\nBlue square.',
      '◁think▷\nBlue square.◁/think▷',
      '<details type="tool_calls">Count shapes.</details>',
      '`<think>literal</think>`',
      '[shape]: https://example.com',
      '    [shape]: https://example.com',
      '[shape](https://example.com)',
      '[shape]: https://example.com (Blue\nsquare)',
      '[shape]: https://example.com (Blue\r\nsquare)',
      '[shape]: https://example.com (Blue\n\nsquare)',
      '<think>Compare shapes.</think>\n[shape]: https://example.com (Blue\nsquare)',
      '[shape]: https://example.com (Blue\nsquare) and circle',
      '[shape]: https://example.com\nBlue square (and circle)',
      '&nbsp;',
      '&#32;',
      '&amp;',
      '&lt;think&gt;',
      '\u0000conduit-code-span-0\u0000',
    ];
    for (final input in inputs) {
      check(
        because: input,
        ConduitMarkdownPreprocessor.hasClipboardText(input),
      ).equals(
        ConduitMarkdownPreprocessor.sanitizeForClipboard(input).isNotEmpty,
      );
    }
  });

  test('clipboard sanitization reuses unchanged code-rich text', () {
    final content = List.generate(
      200,
      (index) =>
          'Use `sample[$index]` for the blue square.\n\n'
          '```text\nsample[$index] = blue\n```',
    ).join('\n\n');

    check(
      identical(
        ConduitMarkdownPreprocessor.sanitizeForClipboard(content),
        content,
      ),
    ).isTrue();
  });

  test('clipboard sanitization preserves repeated literal openers in code', () {
    final content = '```html\n${'<think>\n' * 2048}```';
    check(ConduitMarkdownPreprocessor.sanitizeForClipboard(content))
        .equals(content);
  });

  group('ConduitMarkdownPreprocessor.normalize', () {
    test('empty string returns empty', () {
      check(ConduitMarkdownPreprocessor.normalize('')).equals('');
    });

    test('CRLF is converted to LF', () {
      final result = ConduitMarkdownPreprocessor.normalize('hello\r\nworld');
      check(result).not((s) => s.contains('\r'));
      check(result).contains('hello\nworld');
    });

    test('auto-closes unmatched fence (odd count)', () {
      final result = ConduitMarkdownPreprocessor.normalize('```python\ncode');
      check(result).endsWith('```');
      // Should have exactly 2 fences now (even)
      final fenceCount = RegExp(r'```').allMatches(result).length;
      check(fenceCount.isEven).isTrue();
    });

    test('dedents indented opening fence', () {
      final result = ConduitMarkdownPreprocessor.normalize(
        '    ```python\ncode\n```',
      );
      check(result).contains('```python');
      check(result).not((s) => s.contains('    ```python'));
    });

    test('dedents indented closing fence', () {
      final result = ConduitMarkdownPreprocessor.normalize(
        '```python\ncode\n    ```',
      );
      // The closing fence should not be indented.
      check(result).not((s) => s.contains('    ```'));
    });

    test('leaves alone what CommonMark reads as a fence', () {
      for (final text in [
        '1. Fill it:\n    - Run this:\n\n      ```sh\n      make tide\n      ```\n\n'
            '    - Draw it:\n\n      ```mermaid\n      A --> B\n      ```\n\nEnd.',
        '> So:\n>\n> ```sh\n> cat a\n>\n>     ls\n> ```\n\nEnd.',
        '- > ```\n  > a\n  > ```\n\n  b\n- c',
        '- ```\n  x\n  ```\n- ~~~\n  y\n  ~~~',
        '-\t```\n\tx\n\t```\n',
        '```md\n- x\n\n    ```sh\n    y\n    ```\n```\n\nEnd.',
        '````\n```\nx```\n````',
        '```\n- ```\n```',
      ]) {
        check(ConduitMarkdownPreprocessor.normalize(text)).equals(text);
      }
    });

    test('code goes with the bullet of a step, and no further', () {
      for (final (text, nested) in [
        (
          '1. One\n- a\n  ```\n  x\n  ```\n2. ~~~sh\n   y\n   ~~~\n3. Three',
          '1. One\n   - a\n     ```\n     x\n     ```\n2. ~~~sh\n   y\n   ~~~\n'
              '3. Three',
        ),
        (
          '1. One\n- ```\n  x\n  ```\n- ~~~\n  y\n\n  z\n  ~~~\n- b\n```\nc\n```\n- d',
          '1. One\n   - ```\n     x\n     ```\n   - ~~~\n     y\n\n     z\n     ~~~\n'
              '   - b\n```\nc\n```\n- d',
        ),
        ('1. ```\n   x\n   ```\n- a', '1. ```\n   x\n   ```\n- a'),
      ]) {
        check(ConduitMarkdownPreprocessor.normalize(text)).equals(nested);
      }
    });

    test('mends a fence where it stands', () {
      for (final (text, mended) in [
        // Behind words.
        ('- See:```\n  a\n  ```', '- See:\n  ```\n  a\n  ```'),
        ('> ```\n> a```\n\nb', '> ```\n> a\n> ```\n\nb'),
        // Too far in, its code with it.
        (
          'So:\n        ```sh\n        a\n          b\n        ```\nc',
          'So:\n```sh\na\n  b\n```\nc',
        ),
        (
          '- So\n\n          ```\n          a\n          ```',
          '- So\n\n  ```\n  a\n  ```',
        ),
        // Code at the margin.
        (
          '1. Run:\n   ```sh\nmake\n\nls\n   ```\n2. End',
          '1. Run:\n   ```sh\n   make\n\n   ls\n   ```\n2. End',
        ),
        ('- ```js\n  a\n```\nb', '- ```js\n  a\n  ```\n\nb'),
        // Never closed.
        ('- ```\n  a\n\nb', '- ```\n  a\n  ```\n\nb'),
        ('> ```\n> a\n\nb', '> ```\n> a\n> ```\n\nb'),
        ('- ```\n  a', '- ```\n  a\n  ```'),
      ]) {
        check(
          because: text,
          ConduitMarkdownPreprocessor.normalize(text),
        ).equals(mended);
        check(ConduitMarkdownPreprocessor.normalize(mended)).equals(mended);
      }
    });

    test('fence, heading and label rules keep each match on its line', () {
      const cases = {
        '- ```\n  x\n  ```\n\nfoo **a**': '- ```\n  x\n  ```\n\nfoo **a**',
        '*\n\n```': '*\n\n```\n```',
        '- ```\n\n  x\n  ```': '- ```\n\n  x\n  ```',
        '**a**\n\n---': '**a**\n\n---',
        '#\n\n1.x': '#\n\n1.x',
        '# 1.\n\n  1. word': '# 1.\n\n  1. word',
      };
      for (final MapEntry(key: input, value: expected) in cases.entries) {
        check(
          because: input,
          ConduitMarkdownPreprocessor.normalize(input),
        ).equals(expected);
      }
    });

    test('ensures closing fence on own line', () {
      final result = ConduitMarkdownPreprocessor.normalize(
        '```\nsome code```\n',
      );
      // "code```" at EOL should become "code\n```"
      check(result).contains('some code\n```');
    });

    test('a line ending in an inline triple-backtick span keeps it inline', () {
      const cases = {
        'Run the tests with ```npm test```':
            'Run the tests with ```npm test```',
        'Run ```npm test```\n\nThen deploy.\n\n```sh\nnpm run deploy\n```':
            'Run ```npm test```\n\nThen deploy.\n\n```sh\nnpm run deploy\n```',
        '- Run ```npm test```\n- Next': '- Run ```npm test```\n- Next',
        '> Run ```npm test```\n\nAfter.': '> Run ```npm test```\n\nAfter.',
        'Run ```npm test```   \n\nAfter.': 'Run ```npm test```   \n\nAfter.',
        'Use ```a``` and ```b```': 'Use ```a``` and ```b```',
        '```md\nRun ```npm test```\n```': '```md\nRun ```npm test```\n```',
        // An unpaired run before the last one leaves it a glued fence.
        'Use ```a``` then b```\nx\n```': 'Use ```a``` then b\n```\nx\n```',
        'Use ````a```\nx\n```': 'Use ````a\n```\nx\n```',
        'Run this:```\nnpm test\n```': 'Run this:\n```\nnpm test\n```',
        '```a```': '```a\n```',
      };
      for (final MapEntry(key: input, value: expected) in cases.entries) {
        check(
          because: input,
          ConduitMarkdownPreprocessor.normalize(input),
        ).equals(expected);
      }
    });

    test('fixes numeric heading by inserting ZWNJ after dot', () {
      final result = ConduitMarkdownPreprocessor.normalize('### 1. First');
      // Should insert \u200C between the dot and space.
      check(result).contains('1.\u200C');
    });

    test('fixes Setext heading false positive', () {
      final result = ConduitMarkdownPreprocessor.normalize('**Bold**\n---');
      // Should add a blank line between the bold text and the dashes.
      check(result).contains('**Bold**\n\n');
    });

    test('separates attached tool-call details outside code', () {
      const details = '<details type="tool_calls" done="true"></details>';
      final result = ConduitMarkdownPreprocessor.normalize(
        'Answer$details\n\n`Example$details`',
      );

      check(result).contains('Answer\n\n$details');
      check(result).contains('`Example$details`');
    });

    test(
      'joins details open tag spanning lines from newlines in attribute values',
      () {
        const raw =
            '<details type="tool_calls" done="true" id="x" name="fetch_url" '
            'arguments="&quot;{\\&quot;url\\&quot;: \\&quot;https://example.com\\&quot;}&quot;" '
            'result="[{&quot;type&quot;:&quot;input_text&quot;,&quot;text&quot;:&quot;line one\nline two\nline three&quot;}]">\n'
            '<summary>Tool Executed</summary>\n'
            '</details>\nTrailing answer.';
        final result = ConduitMarkdownPreprocessor.normalize(raw);

        // The opening tag must now start a line as a complete tag.
        final firstLine = result.split('\n').first;
        check(firstLine).startsWith('<details');
        check(firstLine).endsWith('>');
        // Newlines inside the attribute value are folded to spaces.
        check(firstLine.contains('line one')).isTrue();
        check(firstLine.contains('line three&quot;}]">')).isTrue();
      },
    );

    test('escapes raw angle brackets inside details attribute values', () {
      const raw =
          '<details type="tool_calls" done="true" id="x" name="fetch_url" '
          'result="[{&quot;text&quot;:&quot;2026-07-14<br> (123)&quot;}]">'
          '</details>';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      // The raw < > inside the quoted value must not truncate tag parsing.
      check(result).contains('&lt;br&gt;');
      // The tag must remain a single line and keep its raw-<br> escaped,
      // i.e. no bare < or > left inside the attribute value.
      final firstLine = result.split('\n').first;
      check(firstLine.contains('<br>')).isFalse();
      check(firstLine.startsWith('<details')).isTrue();
    });

    test('well-formed single-line tag is unchanged', () {
      const raw =
          'text before\n'
          '<details type="tool_calls" done="true" id="x" name="t" '
          'result="[{&quot;a&quot;:&quot;ok&quot;}]">\n'
          '<summary>Tool Executed</summary>\n'
          '</details>\nafter';
      final result = ConduitMarkdownPreprocessor.normalize(raw);
      check(result).contains(
        '<details type="tool_calls" done="true" id="x" name="t" '
        'result="[{&quot;a&quot;:&quot;ok&quot;}]">',
      );
    });

    test('joins spanning tag with raw <br> inside a quoted value', () {
      // Combined case: the tag spans lines AND the value contains a raw <br>.
      // The join must use the quote-balanced > (the real tag end), not the >
      // inside <br>; the escaper must then neutralize it.
      const raw =
          '<details type="tool_calls" done="true" id="x" name="fetch_url" '
          'result="[{&quot;text&quot;:&quot;line one\nline two <br> (123)\nline three&quot;}]">\n'
          '<summary>Tool Executed</summary>\n'
          '</details>\nTrailing answer.';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      final firstLine = result.split('\n').first;
      // The full tag (through the real >) must be joined onto one line.
      check(firstLine.contains('line three&quot;}]">')).isTrue();
      check(firstLine.contains('&lt;br&gt;')).isTrue();
      // No raw <br> remains inside the attribute value.
      check(firstLine.contains('<br>')).isFalse();
    });

    test(
      'escapes every raw angle bracket in quoted values, not just the first',
      () {
        // Greptile P1: _detailsOpenTagSingleLine matches stop at the first raw
        // >, so only the first <br> was previously escaped; the second stayed
        // raw and the parser truncated the attribute list after it.
        const raw =
            '<details type="tool_calls" result="a<br>b<br>c" other="x">\n'
            '<summary>Tool Executed</summary>\n'
            '</details>';
        final result = ConduitMarkdownPreprocessor.normalize(raw);

        final firstLine = result.split('\n').first;
        // The full original tag, with every raw < > escaped.
        check(firstLine.contains('other="x">')).isTrue();
        check('&lt;br&gt;'.allMatches(firstLine).length).equals(2);
        check(firstLine.contains('<br>')).isFalse();
      },
    );

    test('mixed-case spanning tag is joined too', () {
      const raw =
          '<DETAILS type="tool_calls" done="true" id="x" name="fetch_url" '
          'result="[{&quot;text&quot;:&quot;line one\nline two\nline three&quot;}]">\n'
          '<summary>Tool Executed</summary>\n'
          '</DETAILS>\nTrailing answer.';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      final firstLine = result.split('\n').first;
      check(firstLine.startsWith('<DETAILS')).isTrue();
      check(firstLine.endsWith('>')).isTrue();
      check(firstLine.contains('line three&quot;}]">')).isTrue();
    });

    test('escapes raw angle brackets in single-quoted attribute values', () {
      // CodeRabbit + Greptile P1: the quote-aware scan only tracked `"`, so a
      // single-quoted value's raw `<br>` acted as a false tag terminator.
      const raw =
          "<details type='tool_calls' result='before <br> after'>\n"
          '<summary>Tool Executed</summary>\n'
          '</details>';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      final firstLine = result.split('\n').first;
      check(firstLine.contains("result='before &lt;br&gt; after'")).isTrue();
      check(firstLine.contains('<br>')).isFalse();
    });

    test('joins single-quoted spanning tag too', () {
      const raw =
          "<details type='tool_calls' result='line one\nline two'>\n"
          '<summary>Tool Executed</summary>\n'
          '</details>\nTrailing answer.';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      final firstLine = result.split('\n').first;
      check(firstLine.startsWith('<details')).isTrue();
      check(firstLine.endsWith('>')).isTrue();
      check(firstLine.contains("line two'>")).isTrue();
    });

    test('double quotes inside a single-quoted value do not end the tag', () {
      const raw =
          '<details type="tool_calls" data-x=\'{"a":"x>y"}\' result="ok">\n'
          '<summary>Tool Executed</summary>\n'
          '</details>';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      final firstLine = result.split('\n').first;
      check(firstLine.contains('result="ok">')).isTrue();
    });

    test('prose apostrophe before a tag does not corrupt quote state', () {
      // A quote only opens a value immediately after `=`; "It's" in prose
      // must not flip the scanner into quote mode.
      const raw =
          "It's a nice day\n"
          '<details type="tool_calls" result="a>b" other="y">\n'
          '<summary>Tool Executed</summary>\n'
          '</details>';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      final tagLine = result
          .split('\n')
          .firstWhere((l) => l.startsWith('<details'));
      check(tagLine.contains('other="y">')).isTrue();
    });

    test('tilde-fenced code block content is left untouched', () {
      // CodeRabbit: _codeSpanOrFence did not mask ~~~ fences, so literal
      // <details> examples inside them were escaped before parsing.
      const raw = '~~~\n<details result="a<br>b">\n~~~';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      check(result.contains('a<br>b')).isTrue();
      check(result.contains('a&lt;br&gt;b')).isFalse();
    });

    test('tilde fence with info string and indentation is masked', () {
      const raw = '  ~~~html\n<details result="a<br>b">\n  ~~~\nafter';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      check(result.contains('a<br>b')).isTrue();
      check(result.contains('a&lt;br&gt;b')).isFalse();
    });

    test('real details tag after a tilde fence is still normalized', () {
      const raw =
          '~~~\nliteral <details result="a<br>b">\n~~~\n\n'
          '<details type="tool_calls" result="x<br>y">\n'
          '<summary>Tool Executed</summary>\n'
          '</details>';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      check(result.contains('literal <details result="a<br>b">')).isTrue();
      final tagLine = result
          .split('\n')
          .firstWhere((l) => l.startsWith('<details'));
      check(tagLine.contains('&lt;br&gt;')).isTrue();
      check(tagLine.contains('<br>')).isFalse();
    });

    test('whitespace after = still enters quote mode (double-quoted)', () {
      // CodeRabbit round 4 / Greptile P1: HTML permits whitespace between
      // `=` and the opening quote; the scan must not treat a `<br>` inside
      // such a value as the tag end.
      const raw =
          '<details type="tool_calls" result = "a<br>b" other="x">\n'
          '<summary>Tool Executed</summary>\n'
          '</details>';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      final firstLine = result.split('\n').first;
      check(firstLine.contains('other="x">')).isTrue();
      check('&lt;br&gt;'.allMatches(firstLine).length).equals(1);
      check(firstLine.contains('<br>')).isFalse();
    });

    test('whitespace after = still enters quote mode (single-quoted)', () {
      const raw =
          "<details type='tool_calls' result= 'a<br>b' other='x'>\n"
          '<summary>Tool Executed</summary>\n'
          '</details>';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      final firstLine = result.split('\n').first;
      check(firstLine.contains("other='x'>")).isTrue();
      check(firstLine.contains('&lt;br&gt;')).isTrue();
      check(firstLine.contains('<br>')).isFalse();
    });

    test('whitespace-spanning value across newline is joined', () {
      const raw =
          '<details type="tool_calls" result =\n"a<br>\nb" other="x">\n'
          '<summary>Tool Executed</summary>\n'
          '</details>';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      final firstLine = result.split('\n').first;
      check(firstLine.startsWith('<details')).isTrue();
      check(firstLine.contains('other="x">')).isTrue();
      check(firstLine.contains('&lt;br&gt;')).isTrue();
      check(firstLine.contains('<br>')).isFalse();
    });

    // Salvaged from PR #743 (issue #677): a stream interrupted inside a
    // semantic opening tag can never render as a block, so drop the stub.
    test('drops a trailing semantic opener cut off before its >', () {
      const raw =
          'Answer text.\n\n'
          '<details type="tool_calls" done="false" id="call_1" '
          'arguments="{&quot;query&quot;: &quot;ca';
      check(ConduitMarkdownPreprocessor.normalize(raw)).equals('Answer text.');
    });

    test('keeps truncated openers that are not a trailing semantic tag', () {
      for (final raw in [
        // Prefix of a semantic type.
        'Answer.\n\n<details type="reasoning_example" done="false',
        // Not at the start of a line.
        'Use <details type="tool_calls" to mark calls',
        // More lines follow the opener.
        '<details type="tool_calls" x="1\nstill text after',
        // Inside code.
        'Example:\n\n```html\n<details type="tool_calls" done="true"',
        'Inline `<details type="tool_calls" done="true"`',
      ]) {
        check(
          because: raw,
          ConduitMarkdownPreprocessor.normalize(raw),
        ).contains('<details type=');
      }
    });

    test('many unterminated markers finish quickly (bounded work)', () {
      // CodeRabbit round 4: without an aggregate scan budget, input with
      // many unterminated `<details` markers and one newline makes every
      // marker scan to end-of-buffer — quadratic work that freezes
      // streaming renders.
      final payload = List.generate(
        4000,
        (i) => 'text $i <details type="x"',
      ).join('\n');
      final sw = Stopwatch()..start();
      final result = ConduitMarkdownPreprocessor.normalize('$payload\n');
      sw.stop();

      check(result.contains('text 0')).isTrue();
      check(result.contains('text 3999')).isTrue();
      check(
        sw.elapsed.inMilliseconds < 2000,
        because: 'normalize stays linear (${sw.elapsedMilliseconds}ms)',
      ).isTrue();
    });

    test('tilde fence with longer closing run is not closed early', () {
      // CommonMark: closing run must be at least as long as the opening
      // one. ~~~~ must not close at ~~~; content after it stays masked.
      const raw =
          '~~~~\n<details result="a<br>b">\n~~~\nstill inside\n~~~~\nafter';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      check(result.contains('a<br>b')).isTrue();
      check(result.contains('a&lt;br&gt;b')).isFalse();
      check(result.contains('still inside')).isTrue();
    });

    test('many code spans are restored in order around a details tag', () {
      final spans = List.generate(600, (i) => '`<details x=$i>`');
      final raw =
          '${spans.join(' ')}\n<details result="a<br>b">\nbody\n</details>';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      // Spans must come back in their original order, not merely exist.
      check(result).startsWith(spans.join(' '));
      check(result.contains('a&lt;br&gt;b')).isTrue();
      check(result.contains('conduit-code-span')).isFalse();
    });

    test('custom elements and data-type attributes are left alone', () {
      const raw =
          'Intro<details-panel data-type="tool_calls" result="a<br>b">\n'
          'body\n</details-panel>';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      check(result).equals(raw);
    });

    test('tilde fence closed by a longer run still masks its body', () {
      // CommonMark accepts a closing run at least as long as the opener.
      const raw =
          '~~~\n<details result="a<br>b">\n~~~~\n<details result="c<br>d">';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      check(result.contains('a<br>b')).isTrue();
      check(result.contains('c&lt;br&gt;d')).isTrue();
    });

    test('tilde fence of four tildes masks details examples', () {
      const raw = '~~~~\n<details result="a<br>b">\n~~~~';
      final result = ConduitMarkdownPreprocessor.normalize(raw);

      check(result.contains('a<br>b')).isTrue();
      check(result.contains('a&lt;br&gt;b')).isFalse();
    });
  });

  group('ConduitMarkdownPreprocessor.sanitize', () {
    test('empty string returns empty', () {
      check(ConduitMarkdownPreprocessor.sanitize('')).equals('');
    });

    test('removes <think>...</think> blocks', () {
      final result = ConduitMarkdownPreprocessor.sanitize(
        'before<think>internal reasoning</think>after',
      );
      check(result).not((s) => s.contains('think'));
      check(result).not((s) => s.contains('internal'));
      check(result).contains('before');
      check(result).contains('after');
    });

    test('removes <details type="reasoning">...</details> blocks', () {
      final result = ConduitMarkdownPreprocessor.sanitize(
        'before<details type="reasoning">hidden</details>after',
      );
      check(result).not((s) => s.contains('hidden'));
      check(result).contains('before');
      check(result).contains('after');
    });

    test('preserves literal reasoning blocks inside code spans and fences', () {
      const input = '''before <think>remove me</think>

``<think>`inline example`</think>``

````
<details type="reasoning">fenced example</details>
````

after''';

      final result = ConduitMarkdownPreprocessor.sanitize(input);
      check(result).not((value) => value.contains('remove me'));
      check(result).contains('``<think>`inline example`</think>``');
      check(result).contains(
        '````\n<details type="reasoning">fenced example</details>\n````',
      );
    });

    test('collapses 3+ newlines to double newline', () {
      final result = ConduitMarkdownPreprocessor.sanitize('a\n\n\n\nb');
      check(result).equals('a\n\nb');
    });
  });

  group('ConduitMarkdownPreprocessor.stripLinkReferenceDefinitions', () {
    test('preserves definitions inside variable-length code delimiters', () {
      const input = '''[remove]: https://example.com/remove

``[inline]: `literal` ``

````
[fenced]: https://example.com/keep
````''';

      final result = ConduitMarkdownPreprocessor.stripLinkReferenceDefinitions(
        input,
      );
      check(result).not((value) => value.contains('[remove]'));
      check(result).contains('``[inline]: `literal` ``');
      check(result).contains('````\n[fenced]: https://example.com/keep\n````');
    });
  });

  test('a line shaped like a definition right under text is shown, copied and '
      'read aloud, and one on its own is not', () {
    for (final (content, shown, spoken) in [
      (
        'Log:\n[10:30]: started\n[10:31]: failed',
        'Log:\n[10:30]: started\n[10:31]: failed',
        'Log: [10:30]: started [10:31]: failed',
      ),
      (
        'Log:\n\n[10:30]: started\n[10:31]: failed\n\nEnd.',
        'Log:\n\nEnd.',
        'Log: End.',
      ),
      (
        '- One\n[10:30]: started',
        '- One\n[10:30]: started',
        'One [10:30]: started',
      ),
      ('# Log\n[10:30]: started\nEnd.', '# Log\n\nEnd.', 'Log End.'),
      ('Log\n===\n[10:30]: started\nEnd.', 'Log\n===\n\nEnd.', null),
      ('```\nx\n```\n[10:30]: started\nEnd.', '```\nx\n```\n\nEnd.', 'End.'),
      ('`x`\n[10:30]: started', '`x`\n[10:30]: started', 'x [10:30]: started'),
      // The line ends the thinking too, which is not copied.
      ('<think>At:\n[10:30]: started</think>\nEnd.', null, 'End.'),
      ('<think>Hm.</think>\n[a]: https://a.example\nEnd.', null, 'End.'),
      // What a pipe of Open WebUI writes on the next line of an answer.
      (
        'Hello.\n[openai_responses:v2:reasoning:01]: #\nEnd.\n[10:30]: started',
        'Hello.\n\nEnd.\n[10:30]: started',
        'Hello. End. [10:30]: started',
      ),
    ]) {
      if (shown != null) {
        check(
          because: content,
          ConduitMarkdownPreprocessor.normalize(content),
        ).equals(shown);
        check(
          because: content,
          ConduitMarkdownPreprocessor.sanitizeForClipboard(content),
        ).equals(shown);
      }
      if (spoken != null) {
        check(
          because: content,
          ConduitMarkdownPreprocessor.toPlainText(content),
        ).equals(spoken);
      }
    }
  });

  test(
    'a definition right under a fence in a list or a quote is not shown',
    () {
      for (final fence in ['- ```\n  x\n  ```', '> ```\n> x\n> ```']) {
        check(
          because: fence,
          ConduitMarkdownPreprocessor.sanitize('$fence\n[a]: b\nEnd.'),
        ).equals('$fence\n\nEnd.');
      }
      // Without a space after it, no list begins, and the text goes on.
      const text = '--```\nx\n```\n[a]: b\nEnd.';
      check(ConduitMarkdownPreprocessor.sanitize(text)).equals(text);
    },
  );

  test('a link by reference takes the address of its definition along', () {
    const table = '\n\n[t]: https://a.example/table';
    for (final (content, shown, spoken) in [
      (
        'See [the *table*][t], [T][] or [ t ].$table',
        'See [the *table*](https://a.example/table), '
            '[T](https://a.example/table) or [ t ](https://a.example/table).',
        'See the *table*, T or t .',
      ),
      // The first one counts, and names are compared as Markdown does.
      (
        '[a][the  TIDE\n table]\n\n[The tide table]: /1\n[the tide table]: /2',
        '[a](/1)',
        'a',
      ),
      (
        '[`f()`] and [g][`f()`]\n\n[`f()`]: /f',
        '[`f()`](/f) and [g](/f)',
        null,
      ),
      // None of these names one.
      (
        '[a][b] [a](t) ![a][t] ![t] \\[t] [^t] `[t]`$table',
        '[a][b] [a](t) ![a][t] ![t] \\[t] [^t] `[t]`',
        null,
      ),
      (
        r'$x[t]$ and \(y[t]\)'
            '$table',
        r'$x[t]$ and \(y[t]\)',
        null,
      ),
      ('- [x] Done\n\n[x]: /x', '- [x] Done', null),
      ('```\n[t]\n```$table', '```\n[t]\n```', ''),
      ('[t\n\n]$table', '[t\n\n]', null),
      // A link holds no other, and a picture can be one.
      (
        '[a [t] b][t]$table',
        '[a [t](https://a.example/table) b][t](https://a.example/table)',
        null,
      ),
      (
        '[![a](/i.png)][t]$table',
        '[![a](/i.png)](https://a.example/table)',
        null,
      ),
      // What stays is no definition, and a pipe's marker leads nowhere.
      ('Log:\n[t]: started\n[t] ended', 'Log:\n[t]: started\n[t] ended', null),
      ('[r:1]\n\n[r:1]: #', '[r:1]', '[r:1]'),
      // A number is only known to be a source's where it is drawn.
      (
        'So [1][2].\n\n[1]: /1\n[2]: /2',
        'So [[1]](/1)[[2]](/2).',
        'So [1][2].',
      ),
      (
        'So [1][] and [the table][1].\n\n[1]: /1',
        'So [[1]](/1) and [the table](/1).',
        'So [1] and the table.',
      ),
      // Indented code stays as written, wherever it stands.
      ('a\n\n    x = y[t]$table', 'a\n\n    x = y[t]', null),
      ('a\n\n\tx [t]\n\n    [t][t]$table', 'a\n\n\tx [t]\n\n    [t][t]', null),
      ('- a\n\n      [t]$table', '- a\n\n      [t]', null),
      ('> a\n>\n>     [t]$table', '> a\n>\n>     [t]', null),
      ('```\nx\n```\n    [t]$table', '```\nx\n```\n    [t]', null),
      // Set in as far, but text.
      ('a\n    [t]$table', 'a\n    [t](https://a.example/table)', null),
      ('- a\n    - [t]$table', '- a\n    - [t](https://a.example/table)', null),
      ('[the table][1]\n\n[1]: /1', '[the table](/1)', 'the table'),
      // Addresses and titles, as the same link has them inline.
      ('[a][t]\n\n[t]: javascript:go()', '[a](javascript:go%28%29)', 'a'),
      ('[a][t]\n\n[t]: file:///etc/hosts', '[a](file:///etc/hosts)', 'a'),
      (
        '[a][t]\n\n[t]: <https://a.example/b c>',
        '[a](https://a.example/b%20c)',
        'a',
      ),
      // No definition to the parser, so words like others.
      ('[a][t]\n\n[t]: <', '[a][t]\n\n[t]: <', '[a][t] [t]: <'),
      ('[a][t]\n\n[t]: /b_(c', '[a][t]\n\n[t]: /b_(c', '[a][t] [t]: /b_(c'),
      (
        '[a][t]\n\n[t]: /b (one (two)',
        '[a][t]\n\n[t]: /b (one (two)',
        '[a][t] [t]: /b (one (two)',
      ),
      ('[a][t]\n\n[t]: <https://a.example/<b>', '[a][t]', '[a][t]'),
      ('[a][t]\n\n[t]: /b_(c)_\\(d "x"', '[a](/b_%28c%29_%28d "x")', 'a'),
      ("[a][t]\n\n[t]: /b 'say \"hi\"'", "[a](/b 'say \"hi\"')", 'a'),
      ('[a][t]\n\n[t]: /b (one \\(two)', r'[a](/b (one \(two))', 'a'),
      (
        '| [a][t] |\n|---|\n\n[t]: /b?c|d "e|f"',
        '| [a](/b?c%7Cd "e\\|f") |\n|---|',
        null,
      ),
    ]) {
      check(
        because: content,
        ConduitMarkdownPreprocessor.normalize(content),
      ).equals(shown);
      check(
        because: content,
        ConduitMarkdownPreprocessor.sanitizeForClipboard(content),
      ).equals(shown);
      if (spoken != null) {
        check(
          because: content,
          ConduitMarkdownPreprocessor.toPlainText(content),
        ).equals(spoken);
      }
    }
  });

  group('ConduitMarkdownPreprocessor.toPlainText', () {
    test('whitespace-only returns empty', () {
      check(ConduitMarkdownPreprocessor.toPlainText('   ')).equals('');
    });

    test('removes code blocks, keeps inline code text', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        '```dart\nvoid main() {}\n```\nUse `print` here',
      );
      check(result).not((s) => s.contains('void main'));
      check(result).contains('print');
    });

    test('removes images ![alt](url)', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        'See ![photo](http://img.png) here',
      );
      check(result).not((s) => s.contains('photo'));
      check(result).not((s) => s.contains('http'));
    });

    test('keeps link text [text](url)', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        'Click [here](http://example.com) now',
      );
      check(result).contains('here');
      check(result).not((s) => s.contains('http'));
    });

    test('strips **bold** markers', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        'This is **bold** text',
      );
      check(result).contains('bold');
      check(result).not((s) => s.contains('**'));
    });

    test('strips ***bold italic*** markers', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        'This is ***important*** text',
      );
      check(result).contains('important');
      check(result).not((s) => s.contains('***'));
    });

    test('strips ~~strikethrough~~ markers', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        'This is ~~deleted~~ text',
      );
      check(result).contains('deleted');
      check(result).not((s) => s.contains('~~'));
    });

    test('strips # heading markers', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        '## My Heading\nParagraph',
      );
      check(result).contains('My Heading');
      check(result).not((s) => s.contains('##'));
    });

    test('strips list markers (-, *, 1.)', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        '- item one\n* item two\n1. item three',
      );
      check(result).contains('item one');
      check(result).contains('item two');
      check(result).contains('item three');
    });

    test('strips > blockquote markers', () {
      final result = ConduitMarkdownPreprocessor.toPlainText('> quoted text');
      check(result).contains('quoted text');
      check(result).not((s) => s.startsWith('>'));
    });

    test('removes HTML tags', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        'Hello <b>world</b>',
      );
      check(result).contains('world');
      check(result).not((s) => s.contains('<b>'));
    });

    test('removes tool call details from spoken text', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        'Before <details type="tool_calls" done="true" '
        'name="search"><summary>Tool Executed</summary></details> after',
      );
      check(result).contains('Before');
      check(result).contains('after');
      check(result).not((s) => s.contains('Tool Executed'));
    });

    test('removes extended reasoning blocks from spoken text', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        'Start <reason>internal chain of thought</reason> '
        '<details><summary>Thinking</summary>private notes</details> end',
      );
      check(result).contains('Start');
      check(result).contains('end');
      check(result).not((s) => s.contains('chain of thought'));
      check(result).not((s) => s.contains('Thinking'));
      check(result).not((s) => s.contains('private notes'));
    });

    test('preserves generic details content in sanitize', () {
      final result = ConduitMarkdownPreprocessor.sanitize(
        'before <details><summary>Thinking about dinner</summary>menu</details> after',
      );
      check(result).contains('Thinking about dinner');
      check(result).contains('menu');
    });

    test('normalizes whitespace', () {
      final result = ConduitMarkdownPreprocessor.toPlainText(
        'hello   world\n\nnew  paragraph',
      );
      check(result).not((s) => s.contains('  '));
    });

    test('keeps link text and drops images and tags', () {
      const cases = {
        'See [the plan](a) ![red kite](b)now': 'See the plan now',
        '[](a) [b]() ![](c)d': '[](a) [b]() d',
        '![a] (b) [c](d': '![a] (b) [c](d',
        '[open [the plan](a)': 'open [the plan',
        'a <> b <i>c</i> 2 < 3': 'a <> b c 2 < 3',
      };
      for (final MapEntry(key: input, value: plain) in cases.entries) {
        check(ConduitMarkdownPreprocessor.toPlainText(input)).equals(plain);
      }
    });

    test('leaves a long text of markup that nothing closes as it is', () {
      for (final opening in ['[', '![', '[a](', '<a', '<details', '<think']) {
        final text = opening * (24000 ~/ opening.length);
        check(ConduitMarkdownPreprocessor.toPlainText(text)).equals(text);
      }
    });
  });

  group('ConduitMarkdownPreprocessor.cleanText', () {
    test('whitespace-only returns empty', () {
      check(ConduitMarkdownPreprocessor.cleanText('   ')).equals('');
    });

    test('preserves details until caller strips them like OpenWebUI', () {
      final result = ConduitMarkdownPreprocessor.cleanText(
        'Before <details><summary>Hidden</summary>tool output</details> after',
      );
      check(result).contains('Before');
      check(result).contains('after');
      check(result)
          .contains('<details><summary>Hidden</summary>tool output</details>');
    });

    test('preserves generic html content to mirror OpenWebUI', () {
      final result = ConduitMarkdownPreprocessor.cleanText(
        'Hello <b>world</b>',
      );
      check(result).contains('<b>world</b>');
    });

    test('strips markdown formatting and emojis', () {
      final result = ConduitMarkdownPreprocessor.cleanText(
        '## **Hello** 😄\n- item\n`code`',
      );
      check(result).contains('Hello');
      check(result).contains('item');
      check(result).contains('code');
      check(result).not((s) => s.contains('##'));
      check(result).not((s) => s.contains('**'));
      check(result).not((s) => s.contains('😄'));
    });

    test('preserves newline boundaries for downstream splitting', () {
      final result = ConduitMarkdownPreprocessor.cleanText(
        'First paragraph\n\nSecond paragraph',
      );
      check(result).equals('First paragraph\nSecond paragraph');
      check(result).contains('\n');
    });

    test('says links and images as their text', () {
      const cases = {
        'See [the plan](https://example.com/a) now': 'See the plan now',
        'A ![red kite](kite.png), then [a][1] and [b][]':
            'A red kite, then a and b',
        'Wow![x](y)![](z)!': 'Wowx!',
        '[a]() [b] (c) [d](e': '[a]() [b] (c) [d](e',
        '[open [the plan](a)': 'open [the plan',
        '[a] [b](c)': '[a] b',
      };
      for (final MapEntry(key: input, value: said) in cases.entries) {
        check(ConduitMarkdownPreprocessor.cleanText(input)).equals(said);
      }
    });

    test('leaves a long text of brackets that nothing closes as it is', () {
      for (final opening in ['[', '![', '[a](']) {
        final text = opening * (24000 ~/ opening.length);
        check(ConduitMarkdownPreprocessor.cleanText(text)).equals(text);
      }
    });
  });

  group('ConduitMarkdownPreprocessor.removeAllDetails', () {
    test('removes details outside code spans', () {
      final result = ConduitMarkdownPreprocessor.removeAllDetails(
        'keep ```<details>code</details>``` hide <details>x</details>',
      );
      check(result).contains('```<details>code</details>```');
      check(result).not((s) => s.contains(' hide <details>x</details>'));
    });

    test('removes details containing code without splitting the block', () {
      const input = '''before
<details><summary>Hidden</summary>
``inline `secret` ``
````
fenced secret
````
</details>
after''';

      final result = ConduitMarkdownPreprocessor.removeAllDetails(input);
      check(result).not((value) => value.contains('Hidden'));
      check(result).not((value) => value.contains('secret'));
      check(result).contains('before');
      check(result).contains('after');
    });
  });

  group('ConduitMarkdownPreprocessor.normalize list nesting', () {
    String normalize(String input) =>
        ConduitMarkdownPreprocessor.normalize(input);

    test('nests unindented bullets under the numbered step above them', () {
      const input =
          '1) Prepare the soil\n'
          '- Loosen the top layer.\n'
          '- Mix in compost.\n'
          '\n'
          '2) Sow the seeds\n'
          '- Keep rows short.';
      check(normalize(input)).equals(
        '1) Prepare the soil\n'
        '   - Loosen the top layer.\n'
        '   - Mix in compost.\n'
        '\n'
        '2) Sow the seeds\n'
        '   - Keep rows short.',
      );
    });

    test('indents to the content column of wider markers', () {
      check(normalize('10. Water the bed\n* Early morning is best.'))
          .equals('10. Water the bed\n    * Early morning is best.');
    });

    test('keeps deeper bullets nested inside the moved run', () {
      check(normalize('1. Plan\n- Beds\n  - Raised\n- Paths'))
          .equals('1. Plan\n   - Beds\n     - Raised\n   - Paths');
    });

    test('leaves already nested and blank-line separated lists alone', () {
      const nested = '1. Plan\n   - Beds\n   - Paths';
      check(normalize(nested)).equals(nested);
      const separate = '1. Plan\n\n- Beds\n- Paths';
      check(normalize(separate)).equals(separate);
    });

    test('a heading or quote between them ends the run', () {
      const heading = '1. Plan\n## Notes\n- Beds';
      check(normalize(heading)).equals(heading);
      const quote = '1. Plan\n- Beds\n> Aside\n- Paths';
      check(normalize(quote)).equals('1. Plan\n   - Beds\n> Aside\n- Paths');
    });

    test('leaves fenced code untouched', () {
      const input = '```\n1) step\n- detail\n```';
      check(normalize(input)).equals(input);
    });
  });

  group('ConduitMarkdownPreprocessor.softenInlineCode', () {
    test('short input returned unchanged', () {
      final result = ConduitMarkdownPreprocessor.softenInlineCode('short');
      check(result).equals('short');
    });

    test('inserts ZWSP every chunkSize chars for long input', () {
      // Default chunkSize is 24.
      final input = 'a' * 48;
      final result = ConduitMarkdownPreprocessor.softenInlineCode(input);
      // Should have ZWSP at positions 24 and 48.
      check(result).contains('\u200B');
      check(result.length).equals(48 + 2);
    });

    test('custom chunkSize works', () {
      final input = 'abcdefghij'; // length 10
      final result = ConduitMarkdownPreprocessor.softenInlineCode(
        input,
        chunkSize: 5,
      );
      // ZWSP inserted after position 5 and position 10.
      check(result).equals('abcde\u200Bfghij\u200B');
    });
  });
}
