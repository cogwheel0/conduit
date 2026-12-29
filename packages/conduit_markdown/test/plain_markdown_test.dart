import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:test/test.dart';

String plain(String markdown, {bool hasSources = false}) =>
    normalizeTextForPlainMarkdown(markdown, hasSources: hasSources);

/// Every line break of a paragraph or a heading as a hard one.
class _EveryBreak extends md.InlineSyntax {
  _EveryBreak() : super(r'(?:\\|[ \t]*)\n[ \t]*');

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(md.Element.empty('br'));
    return true;
  }
}

/// The examples of CommonMark, but those with a tag or a formula: tags are
/// shown as text, and dollars and formulas have rules of their own.
Future<List<String>> _commonMark() async {
  final package = await Isolate.resolvePackageUri(
    Uri.parse('package:markdown/markdown.dart'),
  );
  final examples = File.fromUri(
    package!.resolve('../tool/common_mark_tests.json'),
  ).readAsStringSync();
  return [
    for (final example in jsonDecode(examples) as List)
      if ((example as Map)['markdown'] case final String text
          when !text.contains(RegExp(r'[<$]|\\[([]')))
        text,
  ];
}

void main() {
  group('math', () {
    test(r'keeps $…$ inline math as it is', () {
      expect(plain(r'Let $x^2$ be.'), r'Let $x^2$ be.');
    });

    test(r'turns \(…\) into $…$', () {
      expect(plain(r'Then \(a+b\) holds.'), r'Then $a+b$ holds.');
    });

    test(r'turns \[…\] and $$…$$ into a $$ block on its own lines', () {
      expect(plain(r'\[a+b\]'), '\n\n\$\$\na+b\n\$\$\n\n');
      expect(
        plain(r'Area: $$\pi r^2$$ units'),
        'Area: \n\n\$\$\n\\pi r^2\n\$\$\n\n units',
      );
      expect(
        plain('Before\n\n\$\$\n\\int_0^1 x\\,dx\n\$\$\n\nAfter'),
        'Before\n\n\n\n\$\$\n\\int_0^1 x\\,dx\n\$\$\n\n\n\nAfter',
      );
    });

    test('decodes entities inside math once (stored text is escaped)', () {
      expect(plain(r'If $a &lt; b$ then'), r'If $a < b$ then');
      expect(plain(r'$a &amp;lt; b$'), r'$a &lt; b$');
      expect(
        plain('> So\n> \$\$\n> a &lt; b\n> \$\$'),
        endsWith('> \$\$\n> a < b\n> \$\$'),
      );
      expect(plain(r'\(x &gt; 0\)'), r'$x > 0$');
      expect(plain(r'$f&#x27;(x)$ or $f&#39;(x)$'), r"$f'(x)$ or $f'(x)$");
    });

    test('a formula stays in its step, its quote and its row', () {
      expect(
        plain(
          '1. a\n   \$\$\n   x\n   y\n   \$\$\n   b\n2. c\n   d\n\n'
          '> e\n> \$\$z\$\$\n> f\n> g',
        ),
        '1. a  \n   \n   \$\$\n   x\n   y\n   \$\$\n\n   b\n2. c  \n   d\n\n'
        '> e  \n> \n> \$\$\n> z\n> \$\$\n>\n> f  \n> g',
      );
      expect(
        plain('1. a\n\n   ```\n   x\n   ```\n\n   \$\$y\$\$\n2. b'),
        '1. a\n\n   ```\n   x\n   ```\n\n   \$\$\n   y\n   \$\$\n\n2. b',
      );
      expect(plain('| a |\n|---|\n| \$\$x\$\$ |'), '| a |\n|---|\n| \$x\$ |');
    });

    test('leaves an address as it is', () {
      const link = r'[the $h$ page](https://a.example/Tide_\(chart\))';
      expect(plain('$link \\(h\\)'), '$link \$h\$');
      // Whatever else the answer has.
      for (final address in [
        r'https://a.example/$p$',
        r'https://a.example/$$p$$',
        r'[it](https://a.example/$$p$$)',
        r'- https://a.example/\[p\]',
      ]) {
        expect(plain(address), address);
        expect(plain('$address\n\n\$\$x\$\$'), startsWith('$address\n'));
      }
    });

    test('leaves a raw < inside math alone', () {
      expect(plain(r'If $a<b$ then'), r'If $a<b$ then');
    });

    test('folds line breaks inside inline math', () {
      expect(plain('\\(a +\n  b\\)'), r'$a + b$');
    });

    test("leaves a placeholder's own text as it is", () {
      const words =
          '${MathTokenizer.inlineTokenPrefix}0${MathTokenizer.tokenSuffix}';
      expect(plain('$words and \\(x\\)'), '$words and \$x\$');
    });

    test('uses a longer delimiter when the TeX holds a dollar', () {
      expect(plain(r'\(\$5\)'), r'$$\$5$$');
      expect(plain(r'\(5\$\)'), r'$$ 5\$ $$');
    });

    test('a lone backslash before math does not escape the delimiter', () {
      expect(plain(r'\\(x\)'), r'\\$x$');
    });

    test('a span that would swallow code stays prose', () {
      expect(plain(r'$a `b$c` d$'), r'\$a `b$c` d\$');
    });
  });

  group('line breaks', () {
    test('a line of its own stays one', () {
      expect(
        plain('The log of the pier\n[10:30]: started\n[11:05]: the kite is up'),
        'The log of the pier  \n[10:30]: started  \n[11:05]: the kite is up',
      );
      expect(plain('- one\n  two\n- three'), '- one  \n  two\n- three');
      expect(plain('- High\n  - Low\n- Slack'), '- High\n  - Low\n- Slack');
      expect(
        plain('1. one\n\n      a\n      b'),
        '1. one\n\n      a  \n      b',
      );
      const numbered = '1. one\n2. ~~~\n   a\n   ~~~';
      expect(plain(numbered), numbered);
      expect(plain('> one\n> two'), '> one  \n> two');
      expect(plain('`a`\n**b** \nc\t\nd'), '`a`  \n**b**  \nc\t  \nd');
      expect(plain('one\r\ntwo'), 'one  \ntwo');
    });

    test('a paragraph, a break as written and an unfinished line stay', () {
      for (final text in [
        'one\n\ntwo',
        'one  \ntwo',
        'one\\\ntwo',
        'one\n\n',
        'one\n  \ntwo',
        '\none',
      ]) {
        expect(plain(text), text, reason: text);
      }
      expect(plain('one\\\\\ntwo'), 'one\\\\  \ntwo');
    });

    test('a second run changes nothing', () {
      for (final text in [
        'one\ntwo \nthree  \nfour\\\nfive',
        '- one\n  two\n\n> a\n> b\n\n```\nc\nd\n```\ne\nf',
        '# One\ntwo\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n<b>\nx\n</b>',
        'It is \$5\nor `a\nb`\nor \\(x\ny\\)\nthen',
      ]) {
        final once = plain(text);
        expect(once, isNot(text));
        expect(plain(once), once, reason: text);
      }
    });

    // The Mac app shows text that isn't an extension of what it drew all at
    // once, instead of at the pace it arrives.
    test('an answer being written only grows', () async {
      String growing(String text) =>
          normalizeTextForPlainMarkdown(text, hasSources: false, growing: true);
      for (final answer in [
        'The log of the pier\n[10:30]: started \n**The kite** is up\n\n'
            '- one\n  more\n- two\n\n> quoted\n> on\n\n'
            '- code\n\n  ~~~\n  a\n  b\n  ~~~\n\n      c\n      d\n\nlast\nline\n',
        'one `a\nb` two\nthree `c\nd',
        'Low\n-5 degrees\n- one\n  - two\n10 boats\n1. three\n\nHigh\n12:30',
        'Tides:\n| a | b |\n|---|---|\n| 1 | 2 |\n\nPier\n| no table\nend',
        'Log\n```\n}\n- a\n```\nafter\nit',
        'One\ntwo\n===\nthree\n# four\nfive\n***\nsix',
        // What defines a link is only known at its end.
        ...(await _commonMark()).where((text) => !text.contains(']:')),
      ]) {
        var before = '';
        for (var end = 1; end <= answer.length; end++) {
          final now = growing(answer.substring(0, end));
          expect(now, startsWith(before), reason: answer.substring(0, end));
          before = now;
        }
        expect(plain(answer), startsWith(before));
      }
      // Until it is certain what comes.
      expect(growing('Low\n-'), 'Low');
      expect(plain('Low\n-'), 'Low\n-');
      expect(growing('```\n}\n-'), '```\n}\n-');
    });

    test('code and formulas stay as they are', () {
      for (final text in [
        '```dart\nfinal a = 1;\nfinal b = 2;\n```',
        '```\n`a`\n`b`\n```',
        '~~~\na\nb\n~~~',
        '    a\n    b',
        '\ta\n\tb',
        'one `a\nb` two',
        '- one\n\n  ```\n  a\n  b\n  ```',
        '- one\n\n    ```\n    a\n    b\n    ```',
        '- one\n\n      a\n      b',
        '1. one\n\n    ~~~\n    a\n    b\n    ~~~',
        '> ```\n> a\n> b\n> ```',
        '> ~~~\n>     ~~~\n> a\n> b\n> ~~~',
        '>     a\n>     b',
        '```\na\nb',
      ]) {
        expect(plain(text), text, reason: text);
      }
      expect(plain('\\(a\nb\\)'), r'$a b$');
      const formula = '\$\$\nv = \\frac{a}{b} \n+ c\\\\\nd % note\n\$\$';
      expect(plain(formula).trim(), formula);
      expect(
        plain('Speed:\n$formula\nis high\ntoday'),
        allOf(contains(formula), endsWith('is high  \ntoday')),
      );
    });

    test('breaks go on after code', () {
      expect(plain('```\na\nb\n```\none\ntwo'), '```\na\nb\n```\none  \ntwo');
      expect(
        plain('> ```\n> a\n> ```\n> one\n> two'),
        '> ```\n> a\n> ```\n> one  \n> two',
      );
      // The end of a quote or an item closes its fence.
      for (final block in [
        '> ```\n> a\n\n',
        '- ```\n  a\n\n',
        '- ~~~\n  a\n\n',
      ]) {
        expect(plain('${block}one\ntwo'), '${block}one  \ntwo');
      }
    });

    test('each break of a paragraph becomes a hard one, and nothing else '
        'changes, in the examples of CommonMark', () async {
      final examples = await _commonMark();
      String html(String source, {bool everyBreak = false}) => md
          .markdownToHtml(
            source,
            extensionSet: md.ExtensionSet.gitHubFlavored,
            inlineSyntaxes: [if (everyBreak) _EveryBreak()],
          )
          .replaceAll(RegExp(r'\s*<br />\s*'), '<br />')
          .trim();
      final texts = [
        ...examples,
        '| a | b |\n|---|:-:|\n| 1 | 2 |\n| 3 | 4 |\n\none\ntwo',
        'Tides:\n| a | b |\n|---|---|\n| 1 | 2 |',
      ];
      var read = 0;
      for (final text in texts) {
        read++;
        expect(html(plain(text)), html(text, everyBreak: true), reason: text);
      }
      expect(read, greaterThan(400));
    });

    test('a break that a code span may still reach over stays', () {
      expect(plain('one `a\nb'), 'one `a\nb');
      expect(plain('one ``a` b\nc'), 'one ``a` b\nc');
      expect(
        plain(
          r'one \`a'
          '\nb',
        ),
        r'one \`a'
        '  \nb',
      );
      expect(plain('one `a\nb` c\nd'), 'one `a\nb` c  \nd');
    });
  });

  group('dollars', () {
    test('escapes prices', () {
      expect(
        plain(r'I paid $5 and $10 for it.'),
        r'I paid \$5 and \$10 for it.',
      );
      expect(
        plain(r'Plain currency text like $65,539 USD is about ~$42.6 million.'),
        r'Plain currency text like \$65,539 USD is about ~\$42.6 million.',
      );
    });

    test('keeps math against emphasis, hyphens and CJK', () {
      expect(plain(r'the $n$-th term'), r'the $n$-th term');
      expect(plain(r'**$E=mc^2$**'), r'**$E=mc^2$**');
      expect(plain(r'数学$x$是'), r'数学$x$是');
    });

    test('escapes what the shared rule keeps as prose', () {
      expect(
        plain(r'Use "$@" instead of "$*".'),
        r'Use "\$@" instead of "\$*".',
      );
      expect(plain(r'$f$(x)'), r'\$f\$(x)');
    });

    test('leaves an escaped dollar alone and escapes one after \\\\', () {
      expect(plain(r'costs \$5'), r'costs \$5');
      expect(plain(r'a \\$5'), r'a \\\$5');
    });
  });

  group('raw HTML', () {
    test('escapes < outside code so tags show as text', () {
      expect(
        plain('a <b>bold</b> & c <script>x</script>'),
        'a &lt;b>bold&lt;/b> & c &lt;script>x&lt;/script>',
      );
    });

    test('does not escape again what is already escaped (#728)', () {
      expect(
        plain('see https://e.org/?a=1&amp;b=2&amp;amp;c R&amp;D'),
        'see https://e.org/?a=1&b=2&amp;c R&amp;D',
      );
      expect(
        plain('[a](https://e.org/?a=1&amp;b=2) `https://e.org/?a&amp;b`'),
        '[a](https://e.org/?a=1&amp;b=2) `https://e.org/?a&amp;b`',
      );
      // Decoded with their link, or no link at all.
      for (final text in [
        '[x]( https://e.org/?q=&amp;copy;)',
        '![x](\thttps://e.org/?q=&amp;copy; "see https://e.org/&amp;copy;")',
        'http://localhost/?q=&amp;copy;',
        'xhttps://e.org/?q=&amp;copy;',
      ]) {
        expect(plain(text), text);
      }
      expect(
        plain('(www.e.org/?a=1&amp;b=2) https://e.org/?a&amp;lt;'),
        '(www.e.org/?a=1&b=2) https://e.org/?a&lt;',
      );
      expect(
        plain('&lt;think&gt;plan&lt;/think&gt; AT&amp;T'),
        '&lt;think&gt;plan&lt;/think&gt; AT&amp;T',
      );
    });

    test('leaves a < already escaped by a backslash alone', () {
      expect(plain(r'\<tag> but \\<b>'), r'\<tag> but \\&lt;b>');
    });

    test('keeps blockquotes', () {
      expect(plain('> quoted <i>'), '> quoted &lt;i>');
    });

    test('a details tag in text shows as text, its dollars as prose', () {
      expect(
        plain(r'<details type="reasoning" summary="$5">'),
        r'&lt;details type="reasoning" summary="\$5">',
      );
    });
  });

  group('code is never touched', () {
    test("#754's cases: a shell variable in a code span is code", () {
      expect(plain(r'Run `echo $PATH` first.'), r'Run `echo $PATH` first.');
    });

    test("#754's cases: a fenced block is never math", () {
      const fence = '```sh\necho \$HOME\nexport \$X=1\n```';
      expect(plain(fence), fence);
    });

    test('code spans keep dollars, tags and brackets', () {
      const text = r'Use `$x$ <b> [1]` or ``a ` $b$``.';
      expect(plain(text, hasSources: true), text);
    });

    test('an escaped backtick opens no code span; the next one can', () {
      expect(plain(r'\`cost $5 <i>`'), r'\`cost \$5 &lt;i>`');
      expect(plain(r'\`a `b $5` c $6'), r'\`a `b $5` c \$6');
      expect(plain(r'\\`b $5`'), r'\\`b $5`');
    });

    test('fences keep everything, unclosed ones to the end', () {
      const closed = '~~~\n\$x\$ <i> [1] \\(y\\)\n~~~\n\nafter \$5';
      expect(
        plain(closed, hasSources: true),
        '~~~\n\$x\$ <i> [1] \\(y\\)\n~~~\n\nafter \\\$5',
      );
      const open = 'Text \$5\n\n```\n\$x\$ <i>';
      expect(plain(open), 'Text \\\$5\n\n```\n\$x\$ <i>');
    });

    test('indented code keeps everything; a lazy indented line is prose', () {
      for (final code in [
        '\t<details>\n\t\$5 <b>\n\t</details>',
        // It opens nothing that a tag in the next code could end.
        '\t<details>\n\n```\n</details>\n\$5 <b>\n```',
      ]) {
        expect(plain(code), code);
      }
      expect(plain('Para\n\n    \$x\$ <i>\n'), 'Para\n\n    \$x\$ <i>\n');
      expect(plain('Para\n    \$5 <i>'), 'Para  \n    \\\$5 &lt;i>');
    });

    test('multi-line code spans keep everything', () {
      expect(plain('A `two\nline \$x\$` span'), 'A `two\nline \$x\$` span');
    });

    test('a backtick across a paragraph break does not hide a later span', () {
      expect(
        plain('`orphan \$4\n\nA `two\nline \$5` end'),
        '`orphan \\\$4\n\nA `two\nline \$5` end',
      );
    });

    test('a span inside a single-line span is not confirmed by it', () {
      expect(plain('``a `b`` \$4\nc` \$5'), '``a `b`` \\\$4  \nc` \\\$5');
    });

    test(
      'a triple-backtick span mid-line is a span; at line start, a fence',
      () {
        const span = 'Use ```a \$x\$\nb <i>``` inline, then \$5';
        expect(plain(span), 'Use ```a \$x\$\nb <i>``` inline, then \\\$5');
        const fence = '```\n`a \$x\$\nb` <i>\n```\nthen \$5';
        expect(plain(fence), '```\n`a \$x\$\nb` <i>\n```\nthen \\\$5');
      },
    );

    test('autolinks keep their dollars', () {
      expect(
        plain(r'See <https://example.invalid/a$b> or mail <a@example.invalid>'),
        r'See <https://example.invalid/a$b> or mail <a@example.invalid>',
      );
      // With a `<` in it the parser reads no address.
      expect(
        plain('See <https://example.invalid/<b>'),
        'See &lt;https://example.invalid/&lt;b>',
      );
    });
  });

  group('citations', () {
    test('become links only when the message has sources', () {
      const text = 'See [1] and [2,3].';
      expect(plain(text), text);
      expect(
        plain(text, hasSources: true),
        'See [1](conduit-cite:1) and [2,3](conduit-cite:2,3).',
      );
    });

    test('adjacent brackets merge, as CitationParser merges them', () {
      expect(
        plain('Both[1][2].', hasSources: true),
        'Both[1,2](conduit-cite:1,2).',
      );
      expect(
        plain('Tagged [1#p2, 3].', hasSources: true),
        'Tagged [1,3](conduit-cite:1,3).',
      );
    });

    test('skip footnotes, links, definitions and zero', () {
      for (final text in [
        'A note[^1].',
        'A note^[1].',
        'A [1](https://example.invalid) link.',
        '[1]: https://example.invalid',
        'Index [0].',
      ]) {
        expect(plain(text, hasSources: true), text, reason: text);
      }
    });

    test('a number that starts a line of text is cited, as on mobile', () {
      expect(
        plain('Sources:\n[1]: started\n[2]: two words', hasSources: true),
        'Sources:  \n[1](conduit-cite:1): started  \n'
        '[2](conduit-cite:2): two words',
      );
    });

    test('skip link and image destinations and reference definitions', () {
      for (final text in [
        '[download](https://example.invalid/files/[1].pdf)',
        '![chart](https://example.invalid/plots/[2].png "Figure [2]")',
        '[guide]: https://example.invalid/pages/[3].html',
      ]) {
        expect(plain(text, hasSources: true), text, reason: text);
      }
      expect(
        plain('[a](https://example.invalid/[1]) per [1].', hasSources: true),
        '[a](https://example.invalid/[1]) per [1](conduit-cite:1).',
      );
      // Words, in a footnote as anywhere.
      expect(
        plain('[^1]: Tides[2]', hasSources: true),
        '[^1]: Tides[2](conduit-cite:2)',
      );
      // Not a link (a space ends the destination), so the brackets show.
      expect(
        plain('[a](b [1] c)', hasSources: true),
        '[a](b [1](conduit-cite:1) c)',
      );
    });

    test('a label with a definition left in the text is a link', () {
      // The preprocessor strips one-line definitions, so `[download][1]`
      // with none left reads `[download]` and a chip, as on mobile.
      expect(
        plain('[download][1] is ready.', hasSources: true),
        '[download][1](conduit-cite:1) is ready.',
      );
      // A definition whose destination is on the next line is not stripped,
      // and markdown links the labels that name it.
      const defined =
          '[download][1] or [1] is ready, as [2] says.\n'
          '\n'
          '[1]:\n'
          '  https://example.invalid/harbour-tides';
      expect(
        plain(defined, hasSources: true),
        defined.replaceFirst('[2]', '[2](conduit-cite:2)'),
      );
    });

    test("a link's text is not a citation, the brackets before it are", () {
      expect(
        plain('[1][2](https://example.invalid)', hasSources: true),
        '[1](conduit-cite:1)[2](https://example.invalid)',
      );
    });

    test('a number that a definition has too is the source\'s, where there is '
        'one', () {
      String shown(String text, List<int> numbers) =>
          normalizeTextForPlainMarkdown(
            ConduitMarkdownPreprocessor.normalize(text),
            hasSources: numbers.isNotEmpty,
            sourceNumbers: numbers,
          );
      const text = 'So [1][2].\n\n[1]: https://a.example/1\n[2]: /2';
      expect(shown(text, [1, 2]), 'So [1,2](conduit-cite:1,2).');
      expect(
        shown(text, [2]),
        'So [[1]](https://a.example/1)[2](conduit-cite:1).',
      );
      expect(shown(text, []), 'So [[1]](https://a.example/1)[[2]](/2).');
    });

    test('an escaped bracket still cites, as on mobile', () {
      expect(
        plain(r'Fact \[1].', hasSources: true),
        'Fact [1](conduit-cite:1).',
      );
    });

    test('a number no source has stays text, as on mobile', () {
      String counted(String text) => normalizeTextForPlainMarkdown(
        text,
        hasSources: true,
        sourceNumbers: [1, 2],
      );
      expect(counted('In range [2].'), 'In range [2](conduit-cite:2).');
      expect(counted('Past it [3].'), 'Past it [3].');
      // The chip needs every number it names.
      expect(counted('Mixed [1,3].'), 'Mixed [1,3].');
      expect(counted('Both[1][2].'), 'Both[1,2](conduit-cite:1,2).');
    });

    test('a citation links the place of the source numbered so', () {
      // Open WebUI numbers sources across a chat, so a later answer's first
      // source can be 4.
      String numbered(String text) => normalizeTextForPlainMarkdown(
        text,
        hasSources: true,
        sourceNumbers: [4, 5, 2],
      );
      expect(numbered('Tides [5].'), 'Tides [5](conduit-cite:2).');
      expect(numbered('Both [4][2].'), 'Both [4,2](conduit-cite:1,3).');
      expect(numbered('Earlier [1].'), 'Earlier [1].');
    });
  });

  group('normalizeBlocksForPlainMarkdown', () {
    test('normalizes markdown fields and leaves data alone', () {
      final call = MessageToolCall(
        id: 'c1',
        name: 'price',
        arguments: r'{"q": "$5 <b>"}',
        result: r'"$6"',
        done: true,
        pending: false,
        isError: false,
      );
      final blocks = normalizeBlocksForPlainMarkdown([
        const ReasoningMessageBlock(
          summary: r'Costs $5',
          durationSeconds: 1,
          done: true,
          pending: false,
          body: r'Maybe $5 [1]',
        ),
        ToolCallsMessageBlock([call]),
        const CodeInterpreterMessageBlock(
          code: r'print("$5")',
          language: 'python',
          output: r'$5 <out>',
          done: true,
          pending: false,
        ),
        const DetailsMessageBlock(
          type: '',
          summary: 'Notes',
          body: r'$5',
          done: false,
          pending: false,
        ),
        const TextMessageBlock(r'It costs $5 [1].'),
      ], hasSources: true);

      expect(blocks, [
        const ReasoningMessageBlock(
          summary: r'Costs $5',
          durationSeconds: 1,
          done: true,
          pending: false,
          body: r'Maybe \$5 [1]',
        ),
        ToolCallsMessageBlock([call]),
        const CodeInterpreterMessageBlock(
          code: r'print("$5")',
          language: 'python',
          output: r'\$5 &lt;out>',
          done: true,
          pending: false,
        ),
        const DetailsMessageBlock(
          type: '',
          summary: 'Notes',
          body: r'\$5',
          done: false,
          pending: false,
        ),
        const TextMessageBlock(r'It costs \$5 [1](conduit-cite:1).'),
      ]);
    });

    test('code-region fast paths match full parsing across tricky constructs', () {
      // Fenced code with 4-space indented lines + paired single-line spans
      // across lines + a real indented code block outside the fence.
      const fencedAndIndented =
          'First `a` costs \$1.\n'
          'Second `b` costs \$2.\n\n'
          '```dart\n'
          '    final x = "\$3 <tag>";\n'
          '```\n\n'
          '    indented \$4 <raw>\n\n'
          'After \$5 <end>.';
      expect(
        normalizeTextForPlainMarkdown(fencedAndIndented, hasSources: false),
        'First `a` costs \\\$1.  \n'
        'Second `b` costs \\\$2.\n\n'
        '```dart\n'
        '    final x = "\$3 <tag>";\n'
        '```\n\n'
        '    indented \$4 <raw>\n\n'
        'After \\\$5 &lt;end>.',
      );

      // The sections in a block's code are as the model wrote them. No code span
      // or link has the mark.
      const tag = '&#0060;details&gt;';
      expect(
        plain('1. a\n   ```html\n   $tag\n   ```\n\n# b\n    $tag\n\n`$tag`'),
        '1. a\n   ```html\n   <details>\n   ```\n\n'
        '# b\n    <details>\n\n`$tag`',
      );
      expect(
        plain('`$tag\nb` <https://a.example/&#0060;details>'),
        '`$tag\nb` <https://a.example/&#0060;details>',
      );

      // Escaped backtick on the same line as an opening backtick that spans a
      // newline.
      const escapedBeforeMultiline =
          'Show \\` literal and `a \$1\nb <x>` end \$2';
      expect(
        normalizeTextForPlainMarkdown(
          escapedBeforeMultiline,
          hasSources: false,
        ),
        'Show \\` literal and `a \$1\nb <x>` end \\\$2',
      );

      // Backticks inside inline link destinations must not fool the line-local
      // scan into skipping multi-line code-span confirmation.
      const linkUrlBacktick = '[a](url`) `one\n\$5` [b](url`)';
      expect(
        normalizeTextForPlainMarkdown(linkUrlBacktick, hasSources: false),
        linkUrlBacktick,
      );

      // Mid-sentence `[1]:` cites `[1]`, while a multi-line reference
      // definition in a blockquote (even beside an alert) keeps `[1]` as a
      // reference link.
      const midSentenceColon = 'Details [1]: see \$5.';
      expect(
        normalizeTextForPlainMarkdown(midSentenceColon, hasSources: true),
        r'Details [1](conduit-cite:1): see \$5.',
      );

      const quotedMultiLineRef =
          '> [!NOTE]\n> Heads up.\n\n'
          '> [1\n> ]:\n> https://example.com\n\n'
          'See [1] and [2]: done.';
      expect(
        normalizeTextForPlainMarkdown(quotedMultiLineRef, hasSources: true),
        '> [!NOTE]  \n> Heads up.\n\n'
        '> [1\n> ]:\n> https://example.com\n\n'
        'See [1] and [2](conduit-cite:2): done.',
      );
    });
  });
}
