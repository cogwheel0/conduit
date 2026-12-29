// Blocks of markup in an answer, found by where their parts come next rather
// than by one pattern that runs to the end of the text at every opening.
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

String _twice(String text) => '$text$text';

void main() {
  const openings = [
    '<details>',
    '<details ',
    '<details type="tool_calls" ',
    '<details type="tool_calls">',
    '<think>',
    '<think ',
  ];

  test('a long text of openings that nothing closes keeps its words', () {
    for (final opening in openings) {
      final text = 'Tide ${opening * (24000 ~/ opening.length)}'.trimRight();
      expect(ConduitMarkdownPreprocessor.sanitize(text), text);
      expect(ConduitMarkdownPreprocessor.removeAllDetails(text), text);
      expect(
        prepareAssistantMarkdown(text, streaming: false),
        // An attached tool call goes on a line of its own.
        opening.contains('tool_calls')
            ? text.replaceAll('<details', '\n\n<details')
            : text,
      );
      expect(answerArtifacts(text), isEmpty);
      expect(stripRenderedSemanticDetails(text), text);
    }
  });

  test('one that closes at the end is still taken out', () {
    for (final (opening, closing) in [
      ('<details ', '></details>'),
      ('<think ', '></think>'),
    ]) {
      final text = 'Tide ${opening * 2000}$closing table';
      final cleaned = opening == '<think '
          ? ConduitMarkdownPreprocessor.sanitize(text)
          : ConduitMarkdownPreprocessor.removeAllDetails(text);
      expect(cleaned, 'Tide  table');
    }
  });

  test('a thinking block ends at the first closing tag of any name', () {
    const cases = {
      'a <think>x</thought>b</think> c': 'a b</think> c',
      'a <think b="<details>">x</think>c': 'a c',
      'a <thinker>x</think> c': 'a <thinker>x</think> c',
      '<think <|begin_of_thought|>x<|end_of_thought|> c': '<think  c',
      '◁think▷<think>x</think>◁/think▷y': 'y',
      '<details type="reasoning"><think>x</details>y</think>z': 'y</think>z',
      '<think>x <details type="reasoning">y</details> z': '<think>x  z',
    };
    for (final MapEntry(key: text, value: cleaned) in cases.entries) {
      expect(ConduitMarkdownPreprocessor.sanitize(text), cleaned, reason: text);
    }
  });

  test('a tool call attached to words gets its own line, also when its tag '
      'runs on', () {
    const tag = '<details type="tool_calls" done="true">';
    expect(ConduitMarkdownPreprocessor.normalize('Done.$tag'), 'Done.\n\n$tag');
    expect(
      ConduitMarkdownPreprocessor.normalize('Done.<details open>$tag'),
      'Done.<details open>\n\n$tag',
    );
    const other = 'Done.<details open> type="tool_calls"';
    expect(ConduitMarkdownPreprocessor.normalize(other), other);
  });

  test('a streaming answer is cut at its last open tool call', () {
    const open = '<details type="tool_calls" id="a">';
    expect(stripTrailingIncompleteToolCallDetails('x <details $open y'), 'x');
    expect(
      stripTrailingIncompleteToolCallDetails('x $open</details> $open y'),
      'x $open</details>',
    );
    expect(
      stripTrailingIncompleteToolCallDetails('x <details> $open'),
      'x <details>',
    );
  });

  test('of two kinds at one place the first one that fits is taken', () {
    const text = '<a><b>1</b>2</a>';
    const inner = MarkupBlock('<a>', hasAttributes: false, closing: '</b>');
    const outer = MarkupBlock('<a>', hasAttributes: false, closing: '</a>');
    const never = MarkupBlock('<a>', hasAttributes: false, closing: '</c>');
    expect(withoutBlocks(text, const [inner, outer]), '2</a>');
    expect(withoutBlocks(text, const [never, outer]), '');
    expect(withoutBlocks(_twice(text), const [outer]), '');
  });

  test('the closing tag is looked for once, however many openings', () {
    final closing = _CountingPattern('</details>');
    final text = '<details>' * 2000;
    expect(
      withoutBlocks(text, [MarkupBlock('<details', closing: closing)]),
      text,
    );
    expect(closing.placesTried, lessThanOrEqualTo(text.length + 1));
  });

  test('so is what an opening must hold, before any `>`', () {
    final holding = _CountingPattern('type="a"');
    final kinds = [
      MarkupBlock(
        '<details',
        hasAttributes: false,
        holding: holding,
        closing: '</details>',
      ),
    ];
    for (final (text, left) in [
      ('<details type="a">1</details>2', '2'),
      ('<details open type="a" </details>2', '2'),
      ('<details>type="a"</details>', '<details>type="a"</details>'),
      ('<details <details type="a">1</details>2', '2'),
      ('<details type="b">1</details>', '<details type="b">1</details>'),
    ]) {
      expect(withoutBlocks(text, kinds), left, reason: text);
    }
    holding.placesTried = 0;
    final text = '<details ' * 2000;
    expect(withoutBlocks(text, kinds), text);
    expect(holding.placesTried, lessThanOrEqualTo(text.length + 1));
  });

  test('no list of sections makes a search go over a text again', () {
    for (final (name, kinds) in [
      ('every section', detailsBlocks),
      ('any `<details`', anyDetailsBlocks),
      ('tool calls', toolCallBlocks),
      ("around a streaming answer's words", wrapperDetailsBlocks),
    ]) {
      final counted = <_CountingPattern>[];
      Pattern? count(Pattern? pattern) {
        if (pattern == null) return null;
        counted.add(_CountingPattern(pattern));
        return counted.last;
      }

      final counting = [
        for (final kind in kinds)
          MarkupBlock(
            count(kind.opening)!,
            hasAttributes: kind.hasAttributes,
            holding: count(kind.holding),
            heading: count(kind.heading),
            closing: count(kind.closing),
          ),
      ];
      for (final opening in openings.where((o) => o.startsWith('<details'))) {
        for (final pattern in counted) {
          pattern.placesTried = 0;
        }
        final text = opening * 1000;
        expect(withoutBlocks(text, counting), text, reason: name);
        for (final pattern in counted) {
          expect(
            pattern.placesTried,
            // Each place and the end once, and an opening once more to see
            // where it ends.
            lessThanOrEqualTo(text.length + 1 + 1000),
            reason: '$name: ${pattern.pattern} in $opening',
          );
        }
      }
    }
  });

  test('the tag of a tool is read for its own type, and no part of it twice', () {
    for (final (text, left) in [
      ('<details type="tool_calls">1</details>2', '2'),
      ('<DETAILS done TYPE=\'openai_builtin_tool\'>1</DETAILS>2', '2'),
      ('<details type="reasoning" name="tool_calls">1</details>', null),
      ('<details title=\' type="tool_calls"\'>1</details>', null),
      ('<details-panel type="tool_calls">1</details>', null),
      ('<details <details type="tool_calls">1</details>2', '<details 2'),
      ('<details type="tool_calls" title="<details">1</details>2', '2'),
      ('<details type="tool_calls" title="a > b">1</details>2', '2'),
      ('<details type="tool_calls>1</details>', null),
    ]) {
      expect(withoutBlocks(text, toolCallBlocks), left ?? text);
    }
    final kind = toolCallBlocks.single;
    for (final tag in [
      '<details title=\' type="tool_calls"\' ',
      '<details type="ordinary" title="tool_calls>',
      '<details title="tool_calls>',
      '<details type="ordinary" title="tool_calls">x',
    ]) {
      var read = 0;
      final counting = MarkupBlock(
        kind.opening,
        holding: kind.holding,
        closing: kind.closing,
        isOne: (tag) {
          read += tag.length;
          return kind.isOne!(tag);
        },
      );
      final text = '${tag * 1000}></details>';
      expect(withoutBlocks(text, [counting]), text);
      expect(read, inInclusiveRange(1, text.length), reason: tag);
    }
  });

  test('any `<details` goes up to the first closing tag, for what stands in '
      'its place', () {
    for (final (text, left) in const [
      ('One<details type="a">x</details>two', 'One two'),
      ('One<details x</details>two</details>', 'One two</details>'),
      ('<details><details>x</details></details>', ' </details>'),
      ('<details>1</details><details>2</details>', '  '),
      ('One <details>two', 'One <details>two'),
      ('<DETAILS>x</DETAILS>', '<DETAILS>x</DETAILS>'),
    ]) {
      expect(
        withoutBlocks(text, anyDetailsBlocks, replacement: ' '),
        left,
        reason: text,
      );
    }
  });
}

/// [pattern], counting the places it is tried at.
final class _CountingPattern implements Pattern {
  _CountingPattern(this.pattern);

  final Pattern pattern;
  int placesTried = 0;

  @override
  Iterable<Match> allMatches(String string, [int start = 0]) =>
      throw UnsupportedError('Only tried at a place.');

  @override
  Match? matchAsPrefix(String string, [int start = 0]) {
    placesTried++;
    return pattern.matchAsPrefix(string, start);
  }
}
