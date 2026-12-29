import 'dart:math';

import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:test/test.dart';

/// [content]'s parts, in short: a kind's first letter and the stretch.
List<(String, String)> _cut(String content) => [
  for (final part in answerParts(content))
    (part.kind.name.substring(0, 2), part.source),
];

void main() {
  const reasoning =
      '<details type="reasoning" done="true">\n'
      '<summary>Thought</summary>\n&gt; Hm.\n</details>';

  for (final (name, content, without) in [
    ('thinking first', '<think>a ` b</think>\nAt `noon`.', 'At `noon`.'),
    (
      'thinking cut off after words',
      'Low water.\n\n<think>so it is\n\nand then',
      'Low water.',
    ),
    ('the same within a line', 'Low water. <think>so it is', 'Low water.'),
    (
      'the same with a tag of its own shape',
      'Low water.\n\n◁think▷so it is',
      'Low water.',
    ),
    (
      'a section cut off, its type written otherwise',
      'Checking. <details type="Reasoning">still thinking',
      'Checking.',
    ),
    (
      'a section, tag and type written otherwise',
      'Checking.\n\n<DETAILS TYPE="REASONING">\n&gt; Hm.\n</DETAILS>\n\nNoon.',
      'Checking.\n\nNoon.',
    ),
    (
      'a section with quotes of the other kind',
      "Checking.\n\n<details done=\"true\" type='reasoning'>\nHm.\n</details>\nNoon.",
      'Checking.\n\nNoon.',
    ),
    (
      'a section cut off within its tag',
      'Checking.\n<details type="reasoning" done="fal',
      'Checking.',
    ),
    (
      'a section with one inside it',
      '<details type="reasoning">\n<details>\nx\n</details>\nso\n</details>\nNoon.',
      'Noon.',
    ),
    (
      'one section left open in another goes to the last end',
      '<details type="reasoning">\n<details>\nso\n</details>\nNoon.',
      'Noon.',
    ),
    (
      'a section with a stray backtick before it and in it',
      'Use ` here\n<details type="reasoning">\n&gt; a ` b\n</details>\nNoon.',
      'Use ` here\n\nNoon.',
    ),
    ('thinking between words', 'One <think>hm</think> two.', 'One two.'),
    (
      'thinking between paragraphs',
      'One.\n\n\n$reasoning\n\n\nTwo.',
      'One.\n\nTwo.',
    ),
    (
      'the lines of code beside it',
      '<think>x</think>\n\n~~~text\nfirst\n\n\nsecond\n~~~',
      '~~~text\nfirst\n\n\nsecond\n~~~',
    ),
    (
      'code that is indented after it',
      '<think>x</think>\n\n    first\n\n\n    second',
      '    first\n\n\n    second',
    ),
  ]) {
    test('taken out: $name', () => expect(withoutThinking(content), without));
  }

  for (final (name, content) in [
    ('an indented block', '    <think>literal</think>'),
    ('an indented block after words', 'Write:\n\n    <think>\n    so\n\nDone.'),
    ('a fence', '```html\n<think>so</think>\n```\nDone.'),
    (
      'a fence with a line that only looks like its end',
      '```text\n```not-a-close\n<think>literal</think>\n```',
    ),
    ('a longer fence', '````\n```\n<think>\n```\n````\nDone.'),
    ('a fence of tildes', '~~~\n<think>\n~~~'),
    ('a fence that was cut off', 'Write:\n```\n<think>'),
    ('a fence in a list', '- Write:\n  ```\n  <think>so</think>\n  ```'),
    (
      'a section in a fence in a list',
      '- Write:\n  ```\n  <details type="reasoning">\n  ```',
    ),
    ('a fence in a quote', '> ```\n> <think>so</think>\n> ```'),
    ('a code span', 'Write `<think>so</think>` there.'),
    ('a code span with two backticks', 'Write ``a ` <think>`` there.'),
    ('a code span over two lines', 'Write `a\n<think>` there.'),
    ('a section in a code span', 'Write `<details type="reasoning">`.'),
  ]) {
    test('shown in code stays: $name', () {
      expect(_cut(content), [('te', content)]);
      expect(withoutThinking(content), content);
    });
  }

  test('a stray tag in the thinking ends where the chat has it end', () {
    // Stored thinking is escaped, so it takes a server that does not.
    for (final (body, tools) in [
      ('so &lt;details&gt; it', 1),
      ('so <details> it', 0),
      ('so `<details>` it', 0),
    ]) {
      final content =
          '<details type="reasoning" done="true">\n$body\n</details>\n\n'
          '<details type="tool_calls" done="true" name="clock">\n</details>\n'
          'Noon.';
      expect(
        [
          segmentAssistantMessage(content)
              .whereType<ToolCallsMessageBlock>()
              .length,
          answerParts(content)
              .where((part) => part.kind == AnswerPartKind.tool)
              .length,
        ],
        [tools, tools],
        reason: body,
      );
    }
  });

  test('thinking is what can be read of it', () {
    for (final (stored, holds) in [
      ('$reasoning\nOne.', true),
      ('One.\n<think>Hm.', true),
      ('One.', false),
      ('<think> </think>One.', false),
      ('<details type="reasoning">\n<summary>Hm</summary>\n</details>', false),
      ('Write `<think>` and `</think>`.', false),
      ('<details type="tool_calls" name="clock">\n</details>\nOne.', false),
    ]) {
      expect(hasThinking(stored), holds, reason: stored);
    }
  });

  test('each section says what it is and holds', () {
    final parts = answerParts(
      '$reasoning\nOne.\n'
      '<details type="Tool_Calls" name="clock" result="<think>">\n'
      '<summary>Done</summary>\n</details>\n'
      '<details type="openai_builtin_tool" done="true">\n'
      '<summary>Searched the web</summary>\nthree results\n</details>\n'
      '<thought>low &lt; high</thought>',
    );
    expect(
      [for (final part in parts) (part.kind, part.title, part.body)],
      [
        (AnswerPartKind.thinking, 'Thought', 'Hm.'),
        (AnswerPartKind.text, '', ''),
        (AnswerPartKind.tool, 'clock', ''),
        (AnswerPartKind.text, '', ''),
        (AnswerPartKind.tool, '', ''),
        (AnswerPartKind.text, '', ''),
        (AnswerPartKind.thinking, '', 'low < high'),
      ],
    );
  });

  const pieces = [
    'Low water.',
    ' ',
    '\n',
    '\n\n',
    '\n\n\n',
    '`',
    '``',
    '```\n',
    '```html\n',
    '~~~\n',
    '    ',
    '- ',
    '> ',
    '<think>',
    '</think>',
    '<Think a="1">',
    '<thought>',
    '</thought>',
    '◁think▷',
    '◁/think▷',
    '<|begin_of_thought|>',
    '<details type="reasoning">',
    '<details TYPE="Reasoning" done="true">\n',
    '<details type="tool_calls" name="clock">\n',
    '<details>',
    '</details>',
    '</details>\n',
    '<details type="reaso',
    '<summary>S</summary>',
    '&gt; Hm.',
    '![map](https://files.example/a.png)',
    r'\',
    '![',
    '](',
    ')',
    '[1]',
    '\n[1]: https://files.example/b.png\n',
    '<img src="https://files.example/c">',
    '<img src=',
    '"',
    "'",
    '<picture>',
    '</picture>',
    '|',
    '*',
  ];

  test(
    'any mix is cut without a loss, and without thinking stays as it is',
    () {
      final random = Random(2856);
      for (var round = 0; round < 40000; round++) {
        final content = [
          for (var i = random.nextInt(14); i >= 0; i--)
            pieces[random.nextInt(pieces.length)],
        ].join();
        final parts = answerParts(content);
        expect(parts.map((part) => part.source).join(), content);
        final without = withoutThinking(content);
        if (!parts.any((part) => part.kind == AnswerPartKind.thinking)) {
          expect(without, content);
        }
        expect(
          _pictures(picturesByName(content, hidesUnused: true)),
          isEmpty,
          reason: content,
        );
        final named = picturesByName(content);
        expect(_pictures(named), isEmpty, reason: 'of: $content\nis: $named');
      }
    },
  );

  test('a footnote of one word stays, an address nothing uses goes', () {
    const written =
        'Open.[^1]\n\n[^1]: Mostly\n\n[t]: https://a.example/t\n\nBye.';
    const left = 'Open.[^1]\n\n[^1]: Mostly\n\nBye.';
    expect(picturesByName(written, hidesUnused: true), left);
    final thinking = answerParts('<think>$written</think>Noon.').first;
    expect(readableThinking(thinking), left);
  });

  test('line ends of Windows change nothing', () {
    for (final text in [
      'Log\n===\n[a]: https://a.example\n\nEnd.',
      '<think>Hm.</think>\n[a]: https://a.example\n\nEnd.',
      'Log:\n[10:30]: started\n\n![map][m]\n\n[m]: https://a.example/1.png',
    ]) {
      expect(
        picturesByName(text.replaceAll('\n', '\r\n'), hidesUnused: true),
        picturesByName(text, hidesUnused: true),
      );
    }
  });

  for (final (name, content, named) in [
    ('its description', '![a map](https://files.example/1.png)', '*a map*'),
    (
      'its file',
      'See ![](https://files.example/a/map.png?key=1).',
      'See *map.png*.',
    ),
    (
      'neither',
      '![](https://files.example/1) ![](data:image/png;base64,AQ)',
      '*Image* *Image*',
    ),
    ('a title', '![map](https://files.example/1.png "By (me)")', '*map*'),
    ('brackets', '![map [1]](<https://files.example/a b(1).png>)', '*map 1*'),
    (
      'a reference',
      '![map][m] ![][m] ![M]\n\n[m]: https://files.example/low.png',
      '*map* *low.png* *M*\n\n',
    ),
    (
      'a picture that is a link',
      '[![map](https://files.example/1.png)](https://tides.example)',
      '[*map*](https://tides.example)',
    ),
    (
      'a tag',
      'A <img alt="map" src="https://files.example/1.png"/> b',
      'A *map* b',
    ),
    (
      'a tag without a description',
      "<IMG width=3 src='https://files.example/map.png'>",
      '*map.png*',
    ),
    (
      'a picture of many sizes',
      '<picture><source srcset="https://files.example/2.png">'
          '<img src="https://files.example/1.png" alt="map"></picture>',
      '*map*',
    ),
    ('one cut off', 'See ![map](https://files.exam', 'See *map*'),
    ('a tag cut off', 'See <img src="https://files.exam', 'See *Image*'),
  ]) {
    test(
      'a picture goes by $name',
      () => expect(picturesByName(content), named),
    );
  }

  for (final content in [
    '[map](https://files.example/1.png)',
    r'\![map](https://files.example/1.png)',
    '`![map](https://files.example/1.png)`',
    '```\n<img src="https://files.example/1.png">\n```',
    'Wow![1]',
    'An <image-set> of <images>',
    'See ![map](https://files.example "so\n\nand on.',
    'See ![map](<https://files.example\n\nand on.',
    'See ![map\n\nand on](https://tides.example).',
    'Use <img here\n\nand on, 2 > 1.',
    'Use <img here\n\nand on.',
  ]) {
    test('stays as it is: $content', () {
      expect(picturesByName(content), content);
    });
  }
}

/// The addresses of the pictures a reader of [markdown] would load.
List<String> _pictures(String markdown) {
  final found = <String>[];
  void visit(md.Node node, bool code) {
    if (node is md.Element) {
      if (node.tag == 'img') found.add('${node.attributes['src']}');
      for (final child in node.children ?? const <md.Node>[]) {
        visit(child, code || node.tag == 'code' || node.tag == 'pre');
      }
    } else if (!code &&
        RegExp('<img src="[^"]*">').hasMatch(node.textContent)) {
      found.add(node.textContent);
    }
  }

  final List<md.Node> nodes;
  try {
    nodes = md.Document(
      extensionSet: conduitGitHubWebExtensionSet,
      encodeHtml: false,
    ).parse(markdown);
  } on RangeError {
    // The package fails on some broken links, and so would a reader with it.
    return found;
  }
  for (final node in nodes) {
    visit(node, false);
  }
  return found;
}
