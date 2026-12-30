import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

/// [blocks] without their text, tool-call groups opened into their calls:
/// what a section is, whichever group the renderer put it in.
List<Object> _sectionsOf(List<MessageBlock> blocks) => <Object>[
  for (final block in blocks)
    if (block is ToolCallsMessageBlock)
      ...block.calls
    else if (block is! TextMessageBlock && block is! AlertMessageBlock)
      // Standing alone comes from the words after a section on its line.
      block.toJson()..remove('standalone'),
];

const _reasoning =
    '<details type="reasoning" done="true" duration="2">\n'
    '<summary>Thought for 2 seconds</summary>\n'
    '&gt; Weighing it.\n'
    '</details>';

const _toolCall =
    '<details type="tool_calls" done="true" id="call_1" name="kiln_status" '
    'arguments="{&quot;kiln&quot;:&quot;A&quot;}" result="&quot;cool&quot;">\n'
    '<summary>Tool Executed</summary>\n'
    '</details>';

const _plain = '<details>\n<summary>More</summary>\nBody.\n</details>';

/// What the renderer treats as a section, and what as text. Each case is
/// checked against [segmentAssistantMessage], never against a list kept
/// here, so the two cannot drift apart.
const _cases = <String, String>{
  'a section on its own': '$_reasoning\nTuesday works.',
  'a section after running text': 'Let me check.\n$_toolCall\nIt is cool.',
  'a section right after text on its line':
      'Let me check. $_toolCall\nIt is cool.',
  'text after the closing tag on its line':
      '<details>\n<summary>A</summary>\nB\n</details> and then words.\nMore.',
  'a one-line section with words after it':
      '<details type="reasoning">Thinking.</details>Old answer',
  'an unclosed section':
      'Before.\n<details>\n<summary>A</summary>\nNever closed.',
  'a nested section':
      '<details type="reasoning" done="true">\n<summary>Outer</summary>\n'
      'Before.\n<details>\n<summary>Inner</summary>\nIn.\n</details>\n'
      'After.\n</details>\nThe answer.',
  'sections side by side': '$_reasoning\n$_toolCall\n$_toolCall\nDone.',
  'sections split by text': '$_toolCall\nThen.\n$_toolCall\nDone.',
  'attributes and upper case':
      '<DETAILS open type="note">\n<SUMMARY>Note</SUMMARY>\n'
      'Body.\n</DETAILS>\nText.',
  'in a backtick fence': 'Use:\n```html\n$_plain\n```\nDone.',
  'in a longer backtick fence': 'Use:\n````md\n```\n$_plain\n```\n````\nDone.',
  'in a tilde fence': 'Use:\n~~~\n$_plain\n~~~\nDone.',
  'in indented code':
      'Use:\n\n    <details><summary>A</summary>B</details>\n\nDone.',
  'in code spans': 'Inline `<details>x</details>` and ``<details></details>``.',
  'mid-line in running text':
      'Words <details><summary>A</summary>B</details> words.',
  'escaped': 'Shown as &lt;details&gt; text.',
  'its only end in a value':
      '<details type="tool_calls" result="</details>\nlow>\nDone.',
  'in a list item': '- item\n\n  $_plain\n\nDone.',
};

/// How many pieces of each case are sections: a cut that found none would
/// pass every other check below.
const _sections = <String, int>{
  'a section on its own': 1,
  'a section after running text': 1,
  'a section right after text on its line': 0,
  'text after the closing tag on its line': 1,
  'a one-line section with words after it': 1,
  'an unclosed section': 0,
  'a nested section': 1,
  'sections side by side': 3,
  'sections split by text': 2,
  'attributes and upper case': 1,
  'in a backtick fence': 0,
  'in a longer backtick fence': 0,
  'in a tilde fence': 0,
  'in indented code': 0,
  'in code spans': 0,
  'mid-line in running text': 0,
  'escaped': 0,
  'its only end in a value': 0,
  'in a list item': 0,
};

void main() {
  group('assistantContentPieces cuts content as stored, as the renderer reads '
      'it', () {
    for (final MapEntry(key: name, value: content) in _cases.entries) {
      test(name, () {
        final pieces = assistantContentPieces(content);
        // Lossless: the pieces are the content, byte for byte.
        expect(pieces.map((p) => p.source).join(), content);
        expect(
          pieces.where((p) => p.section).length,
          _sections[name],
          reason: 'sections cut',
        );
        // Only what the renderer draws as a section is kept as one.
        for (final piece in pieces.where((p) => p.section)) {
          expect(
            segmentAssistantMessage(piece.source).whereType<TextMessageBlock>(),
            isEmpty,
            reason: piece.source,
          );
          expect(
            _sectionsOf(segmentAssistantMessage(piece.source)),
            isNotEmpty,
          );
        }
        // And cutting never changes which sections the renderer finds.
        expect(<Object>[
          for (final piece in pieces)
            ..._sectionsOf(segmentAssistantMessage(piece.source)),
        ], _sectionsOf(segmentAssistantMessage(content)));
      });
    }
  });
}
