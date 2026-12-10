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

    test('leaves incomplete image URLs unclosed', () {
      expect(
        completeStreamingMarkdown('look ![chart](https://example.com/img'),
        'look ![chart](https://example.com/img',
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
