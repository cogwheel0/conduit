import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

void main() {
  group('completeStreamingMarkdown', () {
    test('closes unfinished emphasis, strikethrough, code, and links', () {
      expect(completeStreamingMarkdown('the **key ide'), 'the **key ide**');
      expect(completeStreamingMarkdown('some *ital'), 'some *ital*');
      expect(completeStreamingMarkdown('old ~~val'), 'old ~~val~~');
      expect(
        completeStreamingMarkdown('nested **bold and *ital'),
        'nested **bold and *ital***',
      );
      expect(completeStreamingMarkdown('call `foo('), 'call `foo(`');
      expect(completeStreamingMarkdown('call ``a ` b'), 'call ``a ` b``');
      expect(completeStreamingMarkdown('call ``a`'), 'call ``a` ``');
      expect(
        completeStreamingMarkdown('see [docs](https://example.com/guide'),
        'see [docs](https://example.com/guide)',
      );
    });

    test('preserves trailing whitespace outside injected closers', () {
      expect(completeStreamingMarkdown('the **key '), 'the **key** ');
      expect(completeStreamingMarkdown('the **key\n'), 'the **key**\n');
    });

    test('drops bare trailing openers with no content yet', () {
      expect(completeStreamingMarkdown('the **'), 'the ');
      expect(completeStreamingMarkdown('the ***'), 'the ');
      expect(completeStreamingMarkdown('the **bold *'), 'the **bold** ');
      expect(completeStreamingMarkdown('run `'), 'run ');
      expect(completeStreamingMarkdown('run `` '), 'run  ');
    });

    test('ignores list bullets, spaced stars, escapes, and star rules', () {
      expect(completeStreamingMarkdown('* item one\n* item two'), '* item one\n* item two');
      expect(completeStreamingMarkdown('> * quoted item'), '> * quoted item');
      expect(completeStreamingMarkdown('a * b * c'), 'a * b * c');
      expect(completeStreamingMarkdown(r'escaped \*not italic'), r'escaped \*not italic');
      expect(completeStreamingMarkdown('***'), '***');
      expect(completeStreamingMarkdown('* * *'), '* * *');
    });

    test('does not pair marks across a break or a heading', () {
      for (final source in [
        '**previous\n***\nplain',
        '**previous\n---\nplain',
        '**previous\n# Heading',
      ]) {
        expect(completeStreamingMarkdown(source), source, reason: source);
      }
      expect(
        completeStreamingMarkdown('**a\n# The *head'),
        '**a\n# The *head*',
      );
    });

    test('never closes a mark inside a word', () {
      for (final source in ['2*3 = 6', 'x**2 + y**2', 'foo*bar*', 'a~~b']) {
        expect(completeStreamingMarkdown(source), source, reason: source);
      }
      expect(completeStreamingMarkdown('**sum of 2*3'), '**sum of 2*3**');
    });

    test('leaves incomplete image URLs unclosed', () {
      expect(
        completeStreamingMarkdown('look ![chart](https://example.com/img'),
        'look ![chart](https://example.com/img',
      );
      for (final source in [
        '![**alt](https://example.com/img',
        '[see ![img](https://example.com/img',
      ]) {
        expect(completeStreamingMarkdown(source), source, reason: source);
      }
      expect(
        completeStreamingMarkdown('**see ![alt](https://example.com/img'),
        '**see** ![alt](https://example.com/img',
      );
    });

    test('only repairs the trailing block after the last blank line', () {
      expect(
        completeStreamingMarkdown('First **unclosed\n\nSecond **bol'),
        'First **unclosed\n\nSecond **bol**',
      );
      expect(
        completeStreamingMarkdown('First **unclosed\n\n'),
        'First **unclosed\n\n',
      );
    });

    test('leaves open and closed code fences untouched even with blank lines', () {
      const openBacktick = '```dart\nfinal a = 1;\n\nfinal b = a ** c;';
      expect(completeStreamingMarkdown(openBacktick), openBacktick);

      const closedBacktick = '```dart\nfinal a = 1;\n\nfinal b = a ** c;\n```';
      expect(completeStreamingMarkdown(closedBacktick), closedBacktick);

      const openTilde = '~~~\nline 1\n\n**not bold';
      expect(completeStreamingMarkdown(openTilde), openTilde);

      const closedTilde = '~~~\nline 1\n\n**not bold\n~~~';
      expect(completeStreamingMarkdown(closedTilde), closedTilde);
    });

    test('leaves math spans, HTML blocks, and details sections untouched', () {
      expect(
        completeStreamingMarkdown(r'Formula $a * b$ and **bol'),
        r'Formula $a * b$ and **bol**',
      );
      expect(
        completeStreamingMarkdown(r'Costs $5 for **bol'),
        r'Costs $5 for **bol**',
      );
      expect(
        completeStreamingMarkdown(r'Prices $5/kg for **apples and 10$/kg'),
        r'Prices $5/kg for **apples and 10$/kg**',
      );
      // A quote start closes only before a space or punctuation, as the
      // renderer reads it: this is prose, so its bold is open.
      expect(
        completeStreamingMarkdown(r"Run $'a **b$-x"),
        r"Run $'a **b$-x**",
      );
      expect(completeStreamingMarkdown(r'Run $a **b$-x'), r'Run $a **b$-x');
      expect(
        completeStreamingMarkdown('\$\$\n~~~\n\$\$\n\n**tail'),
        '\$\$\n~~~\n\$\$\n\n**tail**',
      );
      expect(
        completeStreamingMarkdown(r'Math \(a * b'),
        r'Math \(a * b',
      );
      const displayMath = '\$\$\na * b\n\nc ** d\n\$\$';
      expect(completeStreamingMarkdown(displayMath), displayMath);

      const htmlComment = '<!--\n\n**not bold\n-->';
      expect(completeStreamingMarkdown(htmlComment), htmlComment);

      const unclosedHtmlTag = 'text <span data-x="a*b';
      expect(completeStreamingMarkdown(unclosedHtmlTag), unclosedHtmlTag);

      const details =
          '<details type="reasoning">\n<summary>Thought</summary>\n\n**half\n</details>';
      expect(completeStreamingMarkdown(details), details);
    });

    test('leaves code blocks that do not open the block untouched', () {
      for (final source in [
        '    result = x**2',
        'Example:\n~~~text\n**literal\n~~~',
        'Some **bold\n```\ncode\n```',
        '> ~~~\n> **literal',
        '- ~~~\n  **literal',
        '1. Step\n    ```\n    **literal',
        'a `b\n```\nc` **d',
        '> a\n>\n>     **literal',
        // After a blank line, an indented line may continue a list item or
        // be code; it is left as it arrived.
        '- a\n\n    **b',
        '- ~~~\n\n  **literal',
        '- ```\n\n  **literal',
        '- ~~~\n  a\n- ~~~\n\n  **literal',
        '> ~~~\n>\n> **literal',
      ]) {
        expect(completeStreamingMarkdown(source), source, reason: source);
      }
      expect(
        completeStreamingMarkdown('Example:\n~~~text\n**literal\n~~~\nNow *it'),
        'Example:\n~~~text\n**literal\n~~~\nNow *it*',
      );
      expect(
        completeStreamingMarkdown('- ~~~\n\n  **x\n  ~~~\n\nNow *it'),
        '- ~~~\n\n  **x\n  ~~~\n\nNow *it*',
      );
      expect(
        completeStreamingMarkdown('~~~\n**x\n~~~\nNow *it'),
        '~~~\n**x\n~~~\nNow *it*',
      );
      // An indented line that continues a paragraph is not code.
      expect(
        completeStreamingMarkdown('Lead in\n    and **more'),
        'Lead in\n    and **more**',
      );
    });

    test('completes a link only outside code spans and escapes', () {
      for (final source in [
        'see `[x](url`',
        r'see \[x](url',
        r'see [x\](url',
        'see [docs](<https://example.com/a',
      ]) {
        expect(completeStreamingMarkdown(source), source, reason: source);
      }
      expect(
        completeStreamingMarkdown(r'see \*a [b](url'),
        r'see \*a [b](url)',
      );
      expect(completeStreamingMarkdown('see [`a`](url'), 'see [`a`](url)');
      expect(
        completeStreamingMarkdown('see [docs](<https://example.com/a>'),
        'see [docs](<https://example.com/a>)',
      );
    });

    test('reads no marks in a link destination', () {
      for (final source in [
        '[docs](https://example.com/a*b)',
        '[docs](https://example.com/*a) and [b](u "t*")',
        "**See [docs](https://example.com/it's) now**",
        '**See [docs](<https://example.com/(>) now**',
      ]) {
        expect(completeStreamingMarkdown(source), source, reason: source);
      }
      expect(
        completeStreamingMarkdown('**see [docs](https://example.com/*a'),
        '**see [docs](https://example.com/*a)**',
      );
    });

    test('leaves ordinary HTML blocks untouched', () {
      for (final source in [
        '<div>\n**literal\n</div>',
        'Text\n<table>\n<tr><td>**cell',
        '<?php\n\n**x',
        '<![CDATA[\n\n**x',
        '# Title\n<span>\n**x',
        'Text\n<pre>\n**x',
      ]) {
        expect(completeStreamingMarkdown(source), source, reason: source);
      }
    });

    test('block boundaries skip display maths and HTML containers', () {
      expect(streamingMarkdownBlockBoundaries('a\n\nb\n\nc'), [3, 6]);
      expect(streamingMarkdownBlockBoundaries('\$\$\na * b\n\nc'), isEmpty);
      expect(streamingMarkdownBlockBoundaries('\\[\na\n\nx'), isEmpty);
      expect(streamingMarkdownBlockBoundaries('<!--\n\nx\n-->\n\ny'), [13]);
    });

    test('prepareAssistantMarkdown repairs only while streaming', () {
      expect(
        prepareAssistantMarkdown('the **key ide', streaming: true),
        'the **key ide**',
      );
      expect(
        prepareAssistantMarkdown('the **key ide', streaming: false),
        'the **key ide',
      );
      expect(
        prepareAssistantMarkdown(
          'Visible **raw\n\n<details type="tool_calls" name="search">',
          streaming: true,
        ),
        'Visible **raw',
      );
    });
  });
}
