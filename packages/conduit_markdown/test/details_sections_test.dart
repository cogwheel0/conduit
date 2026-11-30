import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

void main() {
  const reasoning =
      '<details type="reasoning" done="true">\n<summary>Thought</summary>\n'
      'Weighing it.\n</details>';

  test('a section at the top level is found, as written', () {
    expect(assistantDetailsSections('$reasoning\nTuesday works.'), <String>[
      reasoning,
    ]);
  });

  test('a <details> in code or in running text is not a section', () {
    const examples = <String>[
      '```html\n<details><summary>A</summary>B</details>\n```',
      '~~~html\n<details><summary>A</summary>B</details>\n~~~',
      '````md\n```\n<details><summary>A</summary>B</details>\n```\n````',
      'Indented:\n\n    <details><summary>A</summary>B</details>',
      'Inline ``<details>x</details>`` and `<details></details>` spans.',
      'Mid-line <details><summary>A</summary>B</details> text.',
    ];
    for (final example in examples) {
      expect(assistantDetailsSections('$reasoning\n$example'), <String>[
        reasoning,
      ], reason: example);
    }
  });

  test('a section with a section inside is found whole', () {
    const nested =
        '<details type="reasoning" done="true">\n<summary>Outer</summary>\n'
        'Before.\n<details>\n<summary>Inner</summary>\nIn.\n</details>\n'
        'After.\n</details>';
    expect(assistantDetailsSections('$nested\nThe answer.'), <String>[nested]);
  });
}
