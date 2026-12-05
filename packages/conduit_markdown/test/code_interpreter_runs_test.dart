import 'dart:convert';

import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

/// A code-interpreter run Open WebUI's server kept, as Conduit writes it
/// into an answer: a legacy run's `{stdout, stderr, result}` after the code,
/// or its `execute_code` tool's call with the result.
void main() {
  String attribute(String value) =>
      const HtmlEscape(HtmlEscapeMode.attribute).convert(value);

  String legacy(Object? output) =>
      '<details type="code_interpreter" done="true" duration="0">\n'
      '<summary>Analyzed</summary>\n'
      '${attribute('```python\nprint(3.4)\n```\n\n'
      '${output is String ? output : const JsonEncoder.withIndent('  ').convert(output)}')}\n'
      '</details>';

  String tool(
    Object? result, {
    String toolId = 'builtin:execute_code',
    String arguments = '{"code": "print(3.4)"}',
    String status = 'completed',
    bool done = true,
  }) =>
      '<details type="tool_calls" done="$done" id="c1" name="execute_code" '
      'status="$status" tool_id="$toolId" '
      'arguments="${attribute(arguments)}"'
      '${result == null ? '' : ' result="${attribute(jsonEncode(result))}"'}>\n'
      '<summary>Tool Executed</summary>\n</details>';

  List<Map<String, String>> parts(Map<String, Object?> value) => [
    {'type': 'input_text', 'text': jsonEncode(value)},
  ];

  // The traceback of capture 03: CSI colour sequences around every token.
  const traceback =
      '\u001b[0;31m----\u001b[0m\n'
      '\u001b[0;31mValueError\u001b[0m Traceback (most recent call last)\n'
      'Cell \u001b[0;32mIn[1], line 1\u001b[0m\n'
      '\u001b[0;32m----> 1\u001b[0m \u001b[38;5;28;01mraise\u001b[39;00m '
      '\u001b[38;5;167;01mValueError\u001b[39;00m(\u001b[38;5;124m"\u001b[39m'
      '\u001b[38;5;124mno synthetic data\u001b[39m\u001b[38;5;124m"\u001b[39m)\n'
      '\u001b[0;31mValueError\u001b[0m: no synthetic data';
  const plainTraceback =
      '----\n'
      'ValueError Traceback (most recent call last)\n'
      'Cell In[1], line 1\n'
      '----> 1 raise ValueError("no synthetic data")\n'
      'ValueError: no synthetic data';

  const picture = '![Output Image](/api/v1/files/e3daa72d-fd14/content)';

  // (content, the run read: text, error, images, failed; null when not one)
  final cases = <String, (String, (String, String, List<String>, bool)?)>{
    'legacy: printed, then the result': (
      legacy({'stdout': 'High water 4.1 m\n', 'stderr': '', 'result': '3.4'}),
      ('High water 4.1 m\n3.4', '', [], false),
    ),
    'legacy: a picture line becomes a picture': (
      legacy({'stdout': 'Plotting\n', 'stderr': '', 'result': picture}),
      ('Plotting', '', ['/api/v1/files/e3daa72d-fd14/content'], false),
    ),
    'legacy: a traceback loses its escapes and is not marked failed '
        '(the web marks no legacy run)': (
      legacy({'stdout': '', 'stderr': traceback, 'result': ''}),
      (plainTraceback, '', [], false),
    ),
    'legacy: printed text, then the error on its own line': (
      legacy({'stdout': 'Printed\n', 'stderr': 'Traceback: x', 'result': ''}),
      ('Printed\nTraceback: x', '', [], false),
    ),
    'legacy: a picture last in stdout leaves its line break': (
      legacy({'stdout': 'Printed\n$picture', 'stderr': 'Err', 'result': ''}),
      ('Printed\nErr', '', ['/api/v1/files/e3daa72d-fd14/content'], false),
    ),
    'legacy: no stdout, then the error': (
      legacy({'stdout': '', 'stderr': 'Err', 'result': ''}),
      ('Err', '', [], false),
    ),
    'legacy: a picture line with its break, between two lines': (
      legacy({'stdout': 'a\n$picture\nb', 'stderr': '', 'result': ''}),
      ('a\nb', '', ['/api/v1/files/e3daa72d-fd14/content'], false),
    ),
    'legacy: a data URL picture': (
      legacy({'stdout': 'data:image/png;base64,AAAA', 'result': ''}),
      ('', '', ['data:image/png;base64,AAAA'], false),
    ),
    'legacy: a picture from anywhere else stays text': (
      legacy({'result': '![x](https://example.org/a.png)'}),
      ('![x](https://example.org/a.png)', '', [], false),
    ),
    'legacy: plain output stays markdown': (legacy('12.0'), null),
    'legacy: JSON that is no run stays markdown': (
      legacy({'answer': 42}),
      null,
    ),
    'legacy: a non-text field stays markdown': (
      legacy({
        'stdout': ['a'],
        'result': '',
      }),
      null,
    ),
    'legacy: JSON that does not parse stays markdown': (
      legacy('{"stdout": "cut'),
      null,
    ),
    'tool: 0.13 parts': (
      tool(
        parts({
          'status': 'success',
          'stdout': 'ok',
          'stderr': '',
          'result': '3.4',
        }),
      ),
      ('ok\n3.4', '', [], false),
    ),
    'tool: a traceback is not marked failed (nor by the web)': (
      tool(
        parts({
          'status': 'success',
          'stdout': '',
          'stderr': traceback,
          'result': '',
        }),
      ),
      (plainTraceback, '', [], false),
    ),
    'tool: the server could not run it': (
      tool(parts({'error': 'Unknown code interpreter engine: x'})),
      ('', 'Unknown code interpreter engine: x', [], true),
    ),
    'tool: a failed status': (
      tool(parts({'status': 'failed', 'stdout': 'half'})),
      ('half', '', [], true),
    ),
    'tool: a picture': (
      tool(
        parts({
          'status': 'success',
          'stdout': '',
          'stderr': '',
          'result': picture,
        }),
      ),
      ('', '', ['/api/v1/files/e3daa72d-fd14/content'], false),
    ),
    'tool: running, no result yet': (
      tool(null, done: false, status: 'in_progress'),
      null,
    ),
  };

  for (final MapEntry(key: name, value: (content, expected)) in cases.entries) {
    test(name, () {
      final blocks = segmentAssistantMessage(content, streaming: false);
      final block = blocks
          .whereType<CodeInterpreterMessageBlock>()
          .singleOrNull;
      if (name.startsWith('tool: running')) {
        expect(block, isNotNull);
        expect(
          (block!.code, block.pending, block.run),
          ('print(3.4)', true, null),
        );
        return;
      }
      expect(block, isNotNull, reason: 'blocks: $blocks');
      expect(block!.code, 'print(3.4)');
      final run = block.run;
      if (expected == null) {
        expect(run, isNull);
        return;
      }
      expect(run, isNotNull);
      expect(
        [run!.text, run.error, run.images, run.isError],
        [expected.$1, expected.$2, expected.$3, expected.$4],
      );
    });
  }

  test('an execute_code call that is not the server\'s own, without code, or '
      'with a result that is no run stays a tool row', () {
    for (final content in [
      tool(parts({'stdout': 'x'}), toolId: ''),
      tool(parts({'stdout': 'x'}), arguments: '{"source": "x"}'),
      tool('Error: refused'),
      tool([
        {'type': 'input_text', 'text': 'not json'},
      ]),
    ]) {
      final blocks = segmentAssistantMessage(content, streaming: false);
      expect(blocks.single, isA<ToolCallsMessageBlock>(), reason: content);
    }
  });

  test('an execute_code call without a result is a run only while it runs; '
      'waiting, refused, failed or cut off, it stays a tool row', () {
    for (final (status, done, card) in [
      ('in_progress', false, true),
      ('completed', false, true),
      ('pending', false, false),
      ('rejected', true, false),
      ('failed', true, false),
      ('incomplete', true, false),
    ]) {
      final block = segmentAssistantMessage(
        tool(null, status: status, done: done),
        streaming: false,
      ).single;
      expect(block is CodeInterpreterMessageBlock, card, reason: status);
      if (block case final ToolCallsMessageBlock row) {
        expect(row.calls.single.status, status);
      }
    }
    // With its result, it is a run.
    final done = segmentAssistantMessage(
      tool(parts({'status': 'success', 'stdout': 'ok'})),
      streaming: false,
    ).single;
    expect(done, isA<CodeInterpreterMessageBlock>());
  });

  test('every kind of terminal escape goes', () {
    expect(
      stripTerminalEscapes(
        'a\u001b[1;31mb\u001b[0mc\u001b[2Kd\u001b[?25he'
        '\u001b]0;title\u0007f\u001b]8;;x\u001b\\g\u001bMh\u009b31mi',
      ),
      'abcdefghi',
    );
  });
}
