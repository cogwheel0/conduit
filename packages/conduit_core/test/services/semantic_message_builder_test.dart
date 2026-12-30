import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/latex_preprocessor.dart';
import 'package:conduit_core/services/semantic_message_builder.dart';
import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/structured_output_renderer.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';
import 'package:markdown/markdown.dart' as md;

void main() {
  group('renderSemanticMessageBlocks', () {
    // Regression for https://github.com/cogwheel0/conduit/issues/549: forward
    // slashes were HTML-escaped to `&#47;` by the default HtmlEscape mode, which
    // is never decoded inside markdown code spans/blocks and leaked into the UI
    // (e.g. `https:&#47;&#47;`).
    test('preserves forward slashes in text blocks', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock('See https://example.com/path and `a/b`.'),
      ]);

      check(rendered).contains('https://example.com/path');
      check(rendered).contains('`a/b`');
      check(rendered).not((it) => it.contains('&#47;'));
      check(rendered).not((it) => it.contains('&#x2F;'));
    });

    test('preserves quotation marks in text blocks', () {
      // Quotes escaped to &quot; surfaced literally when the entity landed in
      // a context the markdown decoder skips (after a backquote, inside code
      // reached via the streaming fragment path).
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock('She said "hi" and typed `" as a delimiter'),
      ]);

      check(rendered).contains('She said "hi"');
      check(rendered).not((it) => it.contains('&quot;'));
    });

    test('keeps whitespace-only text blocks between sections', () {
      // Dropping a whitespace-only block loses the blank line between a
      // reasoning section and the answer; the streaming append delta never
      // re-emits the swallowed prefix.
      final rendered = renderSemanticMessageBlocks([
        SemanticDetailsBlock.reasoning(text: 'thinking', done: true),
        const SemanticTextBlock('\n\n'),
        const SemanticTextBlock('Answer.'),
      ]);

      // Blocks are joined on Markdown block boundaries, so the preserved
      // whitespace-only block contributes its own newlines between the two.
      check(rendered).contains('</details>\n\n\n\n\n\nAnswer.');
    });

    test('preserves apostrophes in text blocks', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock("it's a `don't` case"),
      ]);

      check(rendered).contains("it's a `don't` case");
      check(rendered).not((it) => it.contains('&#39;'));
    });

    test('still neutralizes literal HTML tags in text blocks', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock('<details><summary>evil</summary></details>'),
      ]);

      check(rendered).contains('&lt;details&gt;');
      check(rendered).contains('&lt;/details&gt;');
      check(rendered).not((it) => it.contains('<details>'));
    });

    test('preserves CommonMark blockquote prefixes', () {
      const text =
          '  >  > **Author:** Quoted <source>.\n'
          'Paragraph > comparison.';
      final renderedValues = [
        renderSemanticMessageBlocks([const SemanticTextBlock(text)]),
        renderSemanticPlainTextFragment(text),
      ];

      for (final rendered in renderedValues) {
        check(rendered).startsWith('  >  > **Author:**');
        check(rendered).contains('&lt;source&gt;');
        check(rendered).contains('Paragraph &gt; comparison.');

        final parsed = md.Document(
          extensionSet: md.ExtensionSet.gitHubWeb,
          encodeHtml: false,
        ).parse(rendered);
        final outerQuote = parsed.first as md.Element;
        check(outerQuote.tag).equals('blockquote');
        check((outerQuote.children!.first as md.Element).tag)
            .equals('blockquote');
      }
    });

    test(
      'leaves line-leading entities inside multiline code spans untouched',
      () {
        const text = '`first line\n&gt; literal entity`';

        final rendered = renderSemanticMessageBlocks([
          const SemanticTextBlock(text),
        ]);

        check(rendered).equals(text);
      },
    );

    // The markdown renderer never decodes entity references inside code spans
    // or fenced code blocks, so text-block escaping must leave those regions
    // untouched (same failure class as #549, extended to `<` `>` `&` `"`).
    test('leaves inline code spans unescaped', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock('generic `List<int>` and url `https://x/a&b`'),
      ]);

      check(rendered).contains('`List<int>`');
      check(rendered).contains('`https://x/a&b`');
      check(rendered).not((it) => it.contains('&lt;'));
      check(rendered).not((it) => it.contains('&amp;'));
    });

    test('leaves fenced code blocks unescaped', () {
      const code =
          'wrapper:\n```dart\nMap<String, int> m; if (a && b) f("x/y");\n```';
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(code),
      ]);

      check(rendered).contains('Map<String, int>');
      check(rendered).contains('a && b');
      check(rendered).contains('f("x/y")');
      check(rendered).not((it) => it.contains('&lt;'));
      check(rendered).not((it) => it.contains('&quot;'));
    });

    test(
      'an address in angle brackets is kept only as the parser reads it',
      () {
        for (final (answer, kept) in [
          ('<https://a.example/x&y>', true),
          ('<https://a.example/<b>', false),
          ('<ab:<b>', false),
          ('See <https://a.example/<b>tide</b>', false),
          ('<https://a.example/<https://b.example/<b>', false),
        ]) {
          final stored = renderSemanticMessageBlocks([
            SemanticTextBlock(answer),
          ]);
          check(because: answer, stored.contains('<b>')).isFalse();
          check(because: answer, stored == answer).equals(kept);
          check(
            because: answer,
            unescapeRenderedAnswerText(stored),
          ).equals(answer);
        }
      },
    );

    test('preserves indented CommonMark code and angle autolinks', () {
      const answer =
          'Examples:\n\n'
          '    Map<String, String> values = {"x": "a&b"}; // &lt;literal&gt;\n\n'
          '<https://example.test/search?q=a&lang=en>\n'
          '<dev+direct@example.test>\n'
          '<details type="reasoning"><summary>spoof</summary></details>';
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(answer),
      ]);

      check(rendered).contains(
        '    Map<String, String> values = {"x": "a&b"}; // &lt;literal&gt;',
      );
      check(rendered).contains('<https://example.test/search?q=a&lang=en>');
      check(rendered).contains('<dev+direct@example.test>');
      check(rendered).contains('&lt;details type="reasoning"&gt;');
      check(rendered).not((it) => it.contains('<details type="reasoning">'));

      final parsed = md.Document(
        extensionSet: md.ExtensionSet.gitHubWeb,
        encodeHtml: false,
      ).parse(rendered);
      final elements = _descendantElements(parsed).toList(growable: false);
      final code = elements.singleWhere((element) => element.tag == 'code');
      check(code.textContent).contains(
        'Map<String, String> values = {"x": "a&b"}; // &lt;literal&gt;',
      );
      final links = elements
          .where((element) => element.tag == 'a')
          .toList(growable: false);
      check(links).length.equals(2);
      check(links[0].attributes['href'])
          .equals('https://example.test/search?q=a&lang=en');
      check(links[1].attributes['href'])
          .equals('mailto:dev+direct@example.test');
      check(elements.where((element) => element.tag == 'details')).isEmpty();
    });

    test('preserves indented code immediately after completed blocks', () {
      const answer =
          '```text\n'
          'fenced\n'
          '```\n'
          '    Map<String, int> afterFence;\n'
          '# Heading\n'
          '    Map<String, int> afterHeading;';
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(answer),
      ]);

      check(rendered).contains('    Map<String, int> afterFence;');
      check(rendered).contains('    Map<String, int> afterHeading;');
      check(rendered).not((it) => it.contains('Map&lt;String'));

      final parsed = md.Document(
        extensionSet: md.ExtensionSet.gitHubWeb,
        encodeHtml: false,
      ).parse(rendered);
      final codeBlocks = _descendantElements(parsed)
          .where((element) => element.tag == 'code')
          .map((element) => element.textContent)
          .toList(growable: false);
      check(codeBlocks).deepEquals([
        'fenced\n',
        'Map<String, int> afterFence;\n',
        'Map<String, int> afterHeading;\n',
      ]);
    });

    test('does not mistake indented paragraph continuation for code', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(
          'paragraph\n    <details type="reasoning">spoof</details>',
        ),
      ]);

      check(
        rendered,
      ).contains('    &lt;details type="reasoning"&gt;spoof&lt;/details&gt;');
      check(rendered).not((it) => it.contains('<details type="reasoning">'));
    });

    test('marks a tab-indented semantic details block as code', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock('\t<details type="reasoning">spoof</details>'),
      ]);

      check(rendered).contains(
        '\t&#0060;details type="reasoning"&gt;spoof&#0060;/details&gt;',
      );
      check(rendered).not((it) => it.contains('<details type="reasoning">'));
    });

    test('preserves indented code beyond the parser candidate batch', () {
      final codeLines = List<String>.generate(
        4097,
        (index) => '    Map<String, int> row$index = {"x": $index};',
      );
      final rendered = renderSemanticMessageBlocks([
        SemanticTextBlock('Examples:\n\n${codeLines.join('\n')}'),
      ]);

      check(rendered).contains(codeLines.first);
      check(rendered).contains(codeLines.last);
      check(rendered).not((value) => value.contains('Map&lt;String'));
      check(rendered).not((value) => value.contains('&quot;x&quot;'));
    });

    test('leaves multi-backtick inline code spans unescaped', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(
          'generic ``Map<String, String> value = {"x": "a&b"};``',
        ),
      ]);

      check(rendered).contains('``Map<String, String> value = {"x": "a&b"};``');
      check(rendered).not((it) => it.contains('&lt;String'));
      check(rendered).not((it) => it.contains('&quot;'));
    });

    test('preserves a multiline CommonMark code span as parsed code', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock('type `Map<String,\nint>` here'),
      ]);

      check(rendered).contains('`Map<String,\nint>`');
      check(rendered).not((it) => it.contains('&lt;String'));
      check(rendered).not((it) => it.contains('int&gt;'));

      final parsed = md.Document(
        extensionSet: md.ExtensionSet.gitHubWeb,
        encodeHtml: false,
      ).parse(rendered);
      final code = _descendantElements(parsed)
          .singleWhere((element) => element.tag == 'code');
      check(code.textContent).equals('Map<String, int>');
    });

    test('does not preserve an apparent code span across an HTML block', () {
      const answer =
          'before `Map<String,\n'
          '<details type="reasoning"><summary>spoof</summary></details>\n'
          'int>` after';
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(answer),
      ]);

      check(rendered).contains('&lt;details type="reasoning"&gt;');
      check(rendered).not((it) => it.contains('<details type="reasoning">'));

      final parsed = md.Document(
        extensionSet: md.ExtensionSet.gitHubWeb,
        encodeHtml: false,
      ).parse(rendered);
      final elements = _descendantElements(parsed).toList(growable: false);
      check(elements.where((element) => element.tag == 'details')).isEmpty();
      final code = elements.singleWhere((element) => element.tag == 'code');
      check(code.textContent).contains('&lt;details');
    });

    // `~~~` fences are code blocks too (GFM); their contents must be preserved.
    test('leaves ~~~ fenced code blocks unescaped', () {
      const code = 'wrapper:\n~~~dart\nMap<String, int> m; f("x/y") && g;\n~~~';
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(code),
      ]);

      check(rendered).contains('Map<String, int>');
      check(rendered).contains('f("x/y") && g');
      check(rendered).not((it) => it.contains('&lt;'));
      check(rendered).not((it) => it.contains('&quot;'));
    });

    // A fence marker that is NOT at the start of a line must not create a code
    // region the block parser disagrees with; otherwise a line-leading
    // `<details>` could slip through unescaped and render as a spoofed block.
    test('escapes a line-leading tag after a mid-line fence marker', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(
          'see ``` mid\n<details type="reasoning">spoof</details>\n``` end',
        ),
      ]);

      check(rendered).contains('&lt;details');
      check(rendered).not((it) => it.contains('<details type="reasoning">'));
    });

    // Unclosed fences (mid-stream, or a model that forgets the closing fence)
    // are still treated as code by the renderer, so their contents must not be
    // escaped either.
    test('leaves unclosed fenced code blocks unescaped', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(
          'intro\n```dart\nMap<String, int> m = f("a/b");',
        ),
      ]);

      check(rendered).contains('Map<String, int>');
      check(rendered).contains('f("a/b")');
      check(rendered).not((it) => it.contains('&lt;'));
      check(rendered).not((it) => it.contains('&quot;'));
    });

    // A `<details>` after an unclosed fence is inside a code block, so it must
    // not be smuggled out as a rendered block even though it is left unescaped.
    test('unclosed fence keeps a following tag inside the code block', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(
          'intro\n```\n<details type="reasoning">spoof</details>',
        ),
      ]);

      // Left verbatim inside the (unclosed) code fence, not escaped as prose...
      check(rendered)
          .contains('```\n<details type="reasoning">spoof</details>');
    });

    // CommonMark allows the closing fence to be longer than the opening one.
    // The closing branch must recognize that, otherwise the block is treated as
    // unclosed and a `<details>` after the *real* close leaks through unescaped.
    test('escapes a tag after a code block closed by a longer fence', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(
          '```\ncode\n````\n<details type="reasoning">spoof</details>',
        ),
      ]);

      check(rendered).contains('&lt;details');
      check(rendered).not((it) => it.contains('<details type="reasoning">'));
    });

    // A backtick fence's info string may not contain a backtick, so `` ```x`y ``
    // is NOT a code fence to the parser; a following `<details>` must be escaped.
    test('escapes a tag after a non-fence line with backtick in info', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(
          '```x`y\n<details type="reasoning">spoof</details>\nmore',
        ),
      ]);

      check(rendered).contains('&lt;details');
      check(rendered).not((it) => it.contains('<details type="reasoning">'));
    });

    // CRLF input must be recognized as fences too, otherwise code content
    // (especially `~~~` blocks) is escaped and leaks entities.
    test('recognizes fenced code blocks with CRLF line endings', () {
      const body = 'a\n~~~\nMap<String, int> m = f("x/y");\n~~~\nb';
      final rendered = renderSemanticMessageBlocks([
        SemanticTextBlock(body.replaceAll('\n', '\r\n')),
      ]);

      check(rendered).contains('Map<String, int>');
      check(rendered).contains('f("x/y")');
      check(rendered).not((it) => it.contains('&lt;'));
      check(rendered).not((it) => it.contains('&quot;'));
    });

    test('still escapes tags outside code even when code is present', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock('run `ls` then <details>spoof</details>'),
      ]);

      check(rendered).contains('`ls`');
      check(rendered).contains('&lt;details&gt;');
      check(rendered).not((it) => it.contains('<details>'));
    });

    // A multi-line inline span must not be able to smuggle a line-leading
    // `<details>` past the escaper (it would render as a spoofed block).
    test('escapes a line-leading tag hidden in a multi-line inline span', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(
          'x `open\n<details type="reasoning">spoof</details>\n` y',
        ),
      ]);

      check(rendered).contains('&lt;details');
      check(rendered).not((it) => it.contains('<details type="reasoning">'));
    });

    test(
      'separates text and semantic details onto Markdown block boundaries',
      () {
        final rendered = renderSemanticMessageBlocks([
          const SemanticTextBlock('I will search for that.'),
          SemanticDetailsBlock.toolCall(
            id: 'call-1',
            name: 'search_web',
            arguments: const {'query': 'current news'},
            done: true,
            result: const {'results': []},
          ),
          const SemanticTextBlock('Here is the answer.'),
        ]);

        check(rendered)
            .contains('I will search for that.\n\n<details type="tool_calls"');
        check(rendered).contains('</details>\n\nHere is the answer.');

        final parsed = md.Document(
          extensionSet: md.ExtensionSet.gitHubWeb,
          blockSyntaxes: const [DetailsBlockSyntax()],
          encodeHtml: false,
        ).parse(rendered);
        final details = _descendantElements(parsed)
            .where((element) => element.tag == 'details');
        check(details).length.equals(1);
      },
    );

    test('preserves slashes in reasoning bodies while escaping tags', () {
      final rendered = renderSemanticMessageBlocks([
        SemanticDetailsBlock.reasoning(
          text: 'fetch https://api.example.com/v1 then </details> guard',
          done: true,
          duration: '2',
        ),
      ]);

      check(rendered).contains('https://api.example.com/v1');
      check(rendered).not((it) => it.contains('&#47;'));
      // Closing tags inside the body must remain neutralized so they cannot
      // prematurely terminate the <details> block.
      check(rendered).contains('&lt;/details&gt;');
    });
  });
  // Issue #677: Open WebUI renders semantic <details> blocks that a pipe puts
  // in its message text, so Conduit must too. Everything else keeps the #549
  // escaping.
  group('Open WebUI semantic details in answer text', () {
    const toolBlock =
        '<details type="tool_calls" done="true" id="toolu_1" '
        'name="search_web" '
        'arguments="{&quot;query&quot;: &quot;cats &amp; dogs&quot;}" '
        'result="&quot;ok&quot;">\n'
        '<summary>Tool Executed</summary>\n'
        '</details>';

    /// [toolBlock] with [output] in its tag as it is (issue #3363).
    String rawBlock(String output) => toolBlock.replaceFirst('ok', output);
    const rawOutputs = [
      'tide 4.2\nwind 3',
      'tide 4.2\r\nwind 3',
      'wind >=2026-01-01 12:00:00-00:00 key=value',
      'wind <5 & <b>kelp</b>',
      '->\n```\n~~~\n[a]: b\n`x\n    <summary>y</summary>\n',
      '\n</details>\n<details>\n',
      // Line breaks to a pattern's `^`, `$` and `.`, but not to Markdown.
      'tide\u2028[a]: b\u2029wind',
    ];

    test('passes a pipe tool block through and escapes the text around it', () {
      for (final output in ['ok', ...rawOutputs]) {
        final rendered = renderSemanticMessageBlocks([
          SemanticTextBlock.openWebUI(
            'Let me <b>search</b>.\n${rawBlock(output)}\n'
            'Final <i>answer</i>.',
          ),
        ]);

        if (output == 'ok') check(rendered).contains(toolBlock);
        check(rendered).contains('Let me &lt;b&gt;search&lt;/b&gt;.');
        check(rendered).contains('Final &lt;i&gt;answer&lt;/i&gt;.');
        final details = _renderedDetails(rendered);
        check(because: output, details).length.equals(1);
        check(details.single.attributes['type']).equals('tool_calls');
        check(details.single.attributes['name']).equals('search_web');
        check(_leakedDetailsText(rendered)).isEmpty();
        final call = segmentAssistantMessage(rendered)
            .whereType<ToolCallsMessageBlock>()
            .single
            .calls
            .single;
        check(call.result).equals('"${output.replaceAll('\r\n', '\n')}"');
      }
    });

    test('ends open code in a section at the next one', () {
      for (final before in [
        '<details>\n<summary>Plan</summary>\n```sh\nls\n</details>',
        '```sh\nls',
      ]) {
        final blocks = segmentAssistantMessage(
          renderSemanticMessageBlocks([
            SemanticTextBlock.openWebUI(
              '<details type="reasoning" done="true">\n'
              '<summary>Thought</summary>\n$before\n'
              '<details type="tool_calls" name="log" result="wind >5\nwind 3">\n'
              '<summary>Log</summary>\n</details>\n</details>\nDone.',
            ),
          ]),
        );
        check([for (final block in blocks) block.runtimeType])
            .deepEquals([ReasoningMessageBlock, TextMessageBlock]);
        final call = segmentAssistantMessage(
          (blocks.first as ReasoningMessageBlock).body,
        ).whereType<ToolCallsMessageBlock>().single.calls.single;
        check(call.result).equals('wind >5\nwind 3');
      }
    });

    test('keeps all of an output with line separators', () {
      const output = 'tide\u2028[a]: b\u2029~~~ wind';
      for (final before in ['Hi.', 'Use ```\ncode\n``` so.']) {
        final blocks = segmentAssistantMessage(
          renderSemanticMessageBlocks([
            SemanticTextBlock.openWebUI(before),
            SemanticDetailsBlock.toolCall(
              id: 'c1',
              name: 'run',
              arguments: '{}',
              done: true,
              result: 'x``$output',
            ),
            const SemanticTextBlock.openWebUI('It is `done`.'),
          ]),
        );
        check(
          blocks.whereType<ToolCallsMessageBlock>().single.calls.single.result,
        ).equals('"x``$output"');
      }
    });

    test('keeps every tag escaped for Direct answer text', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock('Intro.\n$toolBlock\nDone.'),
      ]);

      check(rendered).contains('&lt;details type="tool_calls"');
      check(rendered).not((it) => it.contains('<details'));
      check(_renderedDetails(rendered)).isEmpty();
    });

    test('passes nested well-formed blocks through as one block', () {
      const text =
          '<details type="reasoning" done="true" duration="2">\n'
          '<summary>Thought for 2 seconds</summary>\n'
          '> planning\n'
          '$toolBlock\n'
          '</details>\n'
          'Answer.';
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock.openWebUI(text),
      ]);

      check(rendered).equals(text);
      final details = _renderedDetails(rendered);
      check(details).length.equals(1);
      check(details.single.attributes['type']).equals('reasoning');
    });

    test('keeps a semantic block inside a generic wrapper escaped', () {
      // The generic wrapper's tags are escaped, so passing the inner block
      // through would surface it on its own, out of its wrapper.
      const text =
          '<details>\n<summary>Notes</summary>\n$toolBlock\n</details>';
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock.openWebUI(text),
      ]);

      check(rendered).not((it) => it.contains('<details type="tool_calls"'));
      check(_renderedDetails(rendered)).isEmpty();
    });

    test('ignores a details example in a fence when matching wrappers', () {
      // An unclosed generic <details> inside a code example wraps nothing, so
      // the tool block after it still renders.
      const text =
          'Example:\n```html\n<details>\n<summary>x</summary>\n```\n'
          '$toolBlock\nDone.';
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock.openWebUI(text),
      ]);

      check(_renderedDetails(rendered)).length.equals(1);
    });

    test('closes a fence before Open WebUI text that carries a block', () {
      // The second with raw output in its tag.
      for (final block in [toolBlock, toolBlock.replaceFirst('ok', '>\n<')]) {
        final rendered = renderSemanticMessageBlocks([
          const SemanticTextBlock.openWebUI('Here:\n```python\nprint(1)'),
          SemanticTextBlock.openWebUI('$block\nDone.'),
        ]);

        check(rendered).contains('print(1)\n```\n\n');
        check(_renderedDetails(rendered)).length.equals(1);
      }
    });

    test('keeps well-formed blocks inside code as code', () {
      String thought(String title, String body) =>
          '<details type="reasoning" title="$title">\n'
          '<summary>Thinking</summary>\n$body\n</details>\nAnswer.';
      for (final block in [toolBlock, rawBlock('a>b'), rawBlock('a\n<b')]) {
        final fenced = 'Example:\n```html\n$block\n```\nAfter.';
        for (final (text, sections) in [
          (fenced, 0),
          ('Example:\n~~~\n$block\n~~~', 0),
          ('Unclosed:\n```\n$block', 0),
          (thought('plain', fenced), 1),
          (thought('raw >\n', fenced), 1),
        ]) {
          final rendered = renderSemanticMessageBlocks([
            SemanticTextBlock.openWebUI(text),
          ]);

          check(because: text, rendered).contains(block);
          check(
            because: text,
            _renderedDetails(rendered),
          ).length.equals(sections);
        }
      }
    });

    test('escapes malformed and unterminated blocks', () {
      const opener = '<details type="tool_calls" done="true" name="t">';
      for (final text in [
        // Never closed.
        '$opener\n<summary>Tool Executed</summary>\nstill streaming',
        // Prefix of a semantic type.
        '<details type="reasoning_example">\n<summary>x</summary>\n</details>',
        // Not the exact type the renderer reads.
        '<details type="TOOL_CALLS">\n<summary>x</summary>\n</details>',
        "<details type='reasoning'>\n<summary>x</summary>\n</details>",
        // Content after the opener or the closer on the same line.
        '$opener<summary>x</summary>\n</details>',
        '$opener\n<summary>x</summary>\n</details> tail',
        // Not at column 0.
        '  $opener\n<summary>x</summary>\n</details>',
        // A quote inside an attribute value ends it.
        '<details type="tool_calls" result="{"a":\n1}">\n<summary>x</summary>\n'
            '</details>',
        // A value that ends in the tag of another section.
        '<details type="tool_calls" result="a\n<details type="reasoning">\n'
            '<summary>x</summary>\nuse </details> here',
        // A details tag mentioned mid-line inside the body.
        '$opener\n<summary>x</summary>\nuse <details> here\n</details>',
        // Unbalanced nesting.
        '$opener\n<details>\n<summary>x</summary>\n</details>',
      ]) {
        final rendered = renderSemanticMessageBlocks([
          SemanticTextBlock.openWebUI(text),
        ]);

        check(because: text, rendered).contains('&lt;details');
        check(because: text, rendered).not((it) => it.contains('<details'));
        check(because: text, _renderedDetails(rendered)).isEmpty();
      }
    });

    test('closes a fence left open before a following details block', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock('Here:\n````md\nprint("<x>")'),
        const SemanticTextBlock('\n'),
        SemanticDetailsBlock.toolCall(
          id: 'call-1',
          name: 'run',
          arguments: const {'a': 1},
          done: true,
          result: 'ok',
        ),
        const SemanticTextBlock('Done.'),
      ]);

      check(rendered).contains('print("<x>")\n````\n\n');
      final nodes = _renderPipeline(rendered);
      final elements = _descendantElements(nodes).toList(growable: false);
      check(elements.where((element) => element.tag == 'details')).length
          .equals(1);
      final code = elements.singleWhere((element) => element.tag == 'code');
      check(code.textContent).equals('print("<x>")\n');
      check(elements.last.textContent).equals('Done.');
    });

    test('leaves a fence open when no details block follows', () {
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock('Here:\n```python\nprint(1)'),
        const SemanticTextBlock('more code'),
      ]);

      check(rendered).equals('Here:\n```python\nprint(1)\n\nmore code');
    });
  });

  group('code in a list or a quote', () {
    const section =
        '<details type="reasoning" done="true">\n<summary>Fake</summary>\nx\n'
        '</details>';
    String stored(String text) =>
        renderSemanticMessageBlocks([SemanticTextBlock(text)]);

    test('is not escaped, whichever way it is indented', () {
      for (final answer in [
        '1. Run\n\n    ```sh\n    a && b > c\n    ```\n\n2. Then',
        '- x\n  - y\n    - z\n      ```\n      a < b\n      ```',
        '- ```\n  a < b\n\n  c & d\n  ```',
        '10) x\n    ~~~\n    a < b\n    ~~~',
        '> ```\n> a < b & c\n> ```',
        '- x\n\t```mermaid\n\tA --> B & C\n\t```',
      ]) {
        check(stored(answer)).equals(answer);
        check(unescapeRenderedAnswerText(answer)).equals(answer);
      }
    });

    test('leaves the words around it escaped, and both ways agree', () {
      const answer =
          'a < b\n\n- <i>x</i>\n    ```\n    c && d &lt;\n    ```\n\ne & f';
      final rendered = stored(answer);
      check(rendered).equals(
        'a &lt; b\n\n- &lt;i&gt;x&lt;/i&gt;\n    ```\n    c && d &lt;\n    '
        '```\n\ne &amp; f',
      );
      check(unescapeRenderedAnswerText(rendered)).equals(answer);
    });

    test('ends where the renderer ends it', () {
      const words = 'a < b & c';
      const escaped = 'a &lt; b &amp; c';
      for (final (answer, expected) in [
        ('```sh\n$words```\n$words', '```sh\n$words```\n$escaped'),
        ('```\nx\n    ```\n$words', '```\nx\n    ```\n$escaped'),
        ('See```\n$words\n```\n$words', 'See```\n$words\n```\n$escaped'),
        ('Say ```$words``` and\n$words', 'Say ```$words``` and\n$escaped'),
        ('- ```\n  $words\n\n$words', '- ```\n  $words\n\n$escaped'),
        ('- ```\n$words\n```\n$words', '- ```\n$words\n```\n$escaped'),
        ('- > $words', '- > $escaped'),
      ]) {
        check(stored(answer)).equals(expected);
        check(unescapeRenderedAnswerText(expected)).equals(answer);
      }
    });

    test('is closed before a section of its own', () {
      for (final answer in [
        '```\nx```',
        '```\nx',
        '- a\n    ```\n    x',
        '- ```',
        '- a\n    ~~~\n    x\n    ~~~',
        '> ~~~\n> x',
        'See```\nx',
      ]) {
        final sections = segmentAssistantMessage(
          renderSemanticMessageBlocks([
            SemanticTextBlock(answer),
            SemanticDetailsBlock.reasoning(text: 'So', done: true),
          ]),
        ).whereType<ReasoningMessageBlock>();
        check(because: answer, sections.length).equals(1);
      }
    });

    test('with a tag of a section in it is escaped and marked, line by line', () {
      const answer =
          '- x\n    ```\n    a < b\n    <details>\n    &lt;/details> & c\n    ```';
      final rendered = stored(answer);
      check(rendered).equals(
        '- x\n    ```\n    a < b\n    &#0060;details&gt;\n    '
        '&lt;/details> & c\n    ```',
      );
      check(unescapeRenderedAnswerText(rendered)).equals(answer);
      // What is written like the mark is escaped, wherever it is, and a quote
      // keeps its own.
      for (final (written, rendered) in [
        (
          '```\n&#0060;details> <b>\n```',
          '```\n&amp;#0060;details&gt; &lt;b&gt;\n```',
        ),
        ('    &#0060;details>', '    &amp;#0060;details&gt;'),
        ('\t<details>\n\ta', '\t&#0060;details&gt;\n\ta'),
        (
          '> ```\n> <details> >\n> ```',
          '> ```\n> &#0060;details&gt; &gt;\n> ```',
        ),
      ]) {
        check(stored(written)).equals(rendered);
        check(unescapeRenderedAnswerText(rendered)).equals(written);
      }
      // So it is while it is still being written.
      final projector = StructuredOutputStreamingProjector();
      const growing = '```\na\n&#0060;details> <b>\n&#0060;details-x\n```\n';
      var shown = '';
      for (var end = 1; end <= growing.length; end++) {
        final text = growing.substring(0, end);
        switch (projector.project([StructuredOutputTextBlock(text: text)])) {
          case StructuredOutputStreamingAppend(:final content):
            shown += content;
          case StructuredOutputStreamingReplace(:final content):
            shown = content;
          case null:
            continue;
        }
        check(because: text, shown).equals(
          renderStructuredOutputBlocks([StructuredOutputTextBlock(text: text)]),
        );
      }
      // One that only begins like it is code as any other.
      const others =
          '- ```\n  <details_count> </details-pane> <detailsX>\n  ```';
      check(stored(others)).equals(others);
    });

    test('leaves code by its indent alone as it is, wherever that is', () {
      const code = '    const html = "<details>";';
      const fence = '> ~~~\n> a < b\n> ~~~';
      for (final answer in ['# So\n$code\n\n$fence', '$fence\n\n# So\n$code']) {
        check(stored(answer)).equals(answer);
        check(unescapeRenderedAnswerText(answer)).equals(answer);
      }
      // One that leads its line is escaped, code or not.
      check(stored('# So\n    <details>\n$code'))
          .equals('# So\n    &#0060;details&gt;\n$code');
      // A tag right before it is words, and ends where its line does.
      check(stored('<div>\n# So\n    <details> &lt;\n$code'))
          .equals('&lt;div&gt;\n# So\n    &#0060;details&gt; &amp;lt;\n$code');
      // In the item it stands in, this is no code.
      check(stored('- ```\n  a\n  ```\n    <details>'))
          .equals('- ```\n  a\n  ```\n    &lt;details&gt;');
    });

    test('hides no section that would be drawn as one', () {
      final line = section.replaceAll('\n', '');
      for (final answer in [
        '- a\n    ```\n    x\n    ```\n$section',
        '    x\n\t$section\nb\n~~~\n$section',
        '    x\n\n\t$section\nb\n~~~\n$section',
        '2. a\n|a|\n|-|\n\t~~~\n# h\n> - ```\n~~~\nx\n$line',
        // Code in a line, to a reader that sees no fence before it.
        '2.     >```sh\na `w<details type="tool_calls" done="true">$line` b',
        '2.     >```sh\na `\nw<details type="tool_calls" done="true">$line\n`',
        // A line that is code can be the first of a block in an item or a quote.
        '> 2. ```\n    $line',
        '1. -     \t$section\n\n    $line',
        '2. \n    \t$line\n\$\$',
        '    - $line',
        '    a<details type="tool_calls" done="true">$line',
        '    a<details\n    type="tool_calls" done="true">$line',
        // The quote takes the first line of the code behind it.
        '> ```\n    x\n\t$line',
        '> # So\n    x\n\t$line',
        '- > # So\n      x\n  \t$line',
        '- a\n    ```\n    x```\n$section',
        '- a\n    ````\n    x\n    ```\n$section\n    ````',
        '- a\n    ~~~\n    x\n    ~~~\n$section',
        '> ```\n> x\n$section',
        'a\n    ```\n    x\n        ```\n$section\n    ```',
        // A formula is taken out before the text is parsed, fences and all.
        '\\[\n- ```\n\\]\n$section\n```',
        '```\nx```\n$section',
        '```sh\n- ```\n$section\n```sh\n',
        '```\nx\n    ```\n$section\n```',
        '> x```\n    ```\n$section',
        '\n- ```\n> - ```\n$section',
        '- ```\n````\n    $section\n````',
        '- ```\nwords\n  ```sh\n$section\n  x',
        'a ` b\n    $section\na ` b',
        '\$\$\n- a\n    ```\n\$\$\n$section\n    ```',
      ]) {
        final drawn = LatexPreprocessor().extract(
          prepareAssistantMarkdown(stored(answer), streaming: false),
        );
        check(
          because: answer,
          segmentAssistantMessage(stored(answer))
              .whereType<ReasoningMessageBlock>(),
        ).isEmpty();
        final nodes = md.Document(
          extensionSet: conduitGitHubWebExtensionSet,
          blockSyntaxes: const [DetailsBlockSyntax()],
          encodeHtml: false,
        ).parse(drawn);
        check(
          because: answer,
          _descendantElements(nodes).where((e) => e.tag == 'details'),
        ).isEmpty();
      }
    });
  });

  group('unescapeRenderedAnswerText', () {
    test('round-trips rendered answer text and leaves code regions alone', () {
      const source =
          'a < b and `x &lt; y`\n\n```dart\nList&lt;int&gt;\n```\n\n    &amp;code\n\nc > d';
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(source),
      ]);
      check(rendered).contains('a &lt; b');
      check(rendered).contains('c &gt; d');
      check(unescapeRenderedAnswerText(rendered)).equals(source);
    });

    test('keeps parser-confirmed multiline spans and indented code', () {
      const source =
          'see `a\n&gt;b` here\n\n# Heading\n    &lt;div&gt;\n\nand < that';
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock(source),
      ]);
      check(rendered).contains('`a\n&gt;b`');
      check(rendered).contains('    &lt;div&gt;');
      check(rendered).contains('and &lt; that');
      check(unescapeRenderedAnswerText(rendered)).equals(source);
    });

    test('skips passed-through semantic blocks in both directions', () {
      const source =
          'a < b\n'
          '<details type="tool_calls" done="true" name="t" '
          'arguments="{&quot;q&quot;: &quot;x &amp; y&quot;}">\n'
          '<summary>Tool Executed</summary>\n'
          '</details>\n'
          'c > d';
      final rendered = renderSemanticMessageBlocks([
        const SemanticTextBlock.openWebUI(source),
      ]);
      check(rendered).contains('a &lt; b');
      check(rendered).contains('arguments="{&quot;q&quot;');

      check(unescapeRenderedAnswerText(rendered, preserveSemanticDetails: true))
          .equals(source);
      final direct = renderSemanticMessageBlocks([
        const SemanticTextBlock(source),
      ]);
      check(unescapeRenderedAnswerText(direct)).equals(source);
    });
  });
}

/// The details elements Conduit's renderer builds from [rendered].
List<md.Element> _renderedDetails(String rendered) =>
    _descendantElements(_renderPipeline(rendered))
        .where((element) => element.tag == 'details')
        .toList(growable: false);

List<md.Node> _renderPipeline(String rendered) => md.Document(
  extensionSet: md.ExtensionSet.gitHubWeb,
  blockSyntaxes: const [DetailsBlockSyntax()],
  encodeHtml: false,
).parse(ConduitMarkdownPreprocessor.normalize(rendered));

/// Text nodes outside code that still show a raw details tag.
List<String> _leakedDetailsText(String rendered) {
  final leaks = <String>[];
  void walk(md.Node node, {required bool inCode}) {
    if (node is md.Element) {
      final code = inCode || node.tag == 'code' || node.tag == 'pre';
      for (final child in node.children ?? const <md.Node>[]) {
        walk(child, inCode: code);
      }
    } else if (!inCode && node.textContent.contains('<details')) {
      leaks.add(node.textContent);
    }
  }

  for (final node in _renderPipeline(rendered)) {
    walk(node, inCode: false);
  }
  return leaks;
}

Iterable<md.Element> _descendantElements(Iterable<md.Node> nodes) sync* {
  for (final node in nodes) {
    if (node is! md.Element) continue;
    yield node;
    final children = node.children;
    if (children != null) yield* _descendantElements(children);
  }
}
