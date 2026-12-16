import 'dart:convert';

import 'package:conduit_core/features/visualizations/visualization_call.dart';
import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/structured_output_renderer.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

const _chart =
    '<div class="chart-container"><canvas id="c"></canvas></div>'
    "<script>new Chart(document.getElementById('c'), {type: 'bar'});</script>";

final _arguments = jsonEncode({
  'title': 'Tide heights',
  'html': _chart,
  'libraries': ['chartjs'],
});

const _accepted = [
  {'type': 'input_text', 'text': '{"status": "accepted"}'},
];

/// The calls a message's content shows, as every UI reads them.
List<MessageToolCall> _calls(String content) => [
  for (final block in segmentAssistantMessage(content))
    if (block is ToolCallsMessageBlock) ...block.calls,
];

/// Open WebUI's structured `output`, as Conduit writes it into content.
String _content(List<Map<String, Object?>> output) =>
    renderStructuredOutputBlocks(parseOpenWebUIStructuredOutput(output));

VisualizationCall? _visualization(MessageToolCall call) => visualizationCallOf(
  toolId: call.toolId,
  arguments: call.arguments,
  result: call.result,
  status: call.status,
);

Map<String, Object?> _call({
  Object? arguments,
  String status = 'completed',
  String toolId = kRenderVisualizationToolId,
}) => {
  'type': 'function_call',
  'id': 'fc_1',
  'call_id': 'call_1',
  'name': 'render_visualization',
  'tool_type': 'builtin',
  'tool_id': toolId,
  'status': status,
  'arguments': arguments ?? _arguments,
};

Map<String, Object?> _result(Object? output) => {
  'type': 'function_call_output',
  'call_id': 'call_1',
  'status': 'completed',
  'output': output,
};

void main() {
  group('recognised', () {
    test('from Open WebUI\'s structured output, once accepted', () {
      final call = _calls(_content([_call(), _result(_accepted)])).single;
      expect(
        _visualization(call),
        const VisualizationCall(
          title: 'Tide heights',
          html: _chart,
          chartjs: true,
          state: VisualizationState.accepted,
          showsToolRow: false,
        ),
      );
    });

    test('from a tool call written into the content', () {
      final arguments = const HtmlEscape(HtmlEscapeMode.attribute)
          .convert(_arguments);
      final call = _calls(
        '<details type="tool_calls" done="true" id="call_1" '
        'name="render_visualization" tool_id="builtin:render_visualization" '
        'arguments="$arguments" '
        'result="{&quot;status&quot;: &quot;accepted&quot;}">\n'
        '<summary>Tool Executed</summary>\n</details>',
      ).single;
      expect(_visualization(call)?.state, VisualizationState.accepted);
      expect(_visualization(call)?.html, _chart);
    });

    test('while its arguments stream, as the part safe to show', () {
      final partial = _arguments.substring(
        0,
        _arguments.indexOf('canvas id') + 3,
      );
      final call = _calls(
        _content([_call(arguments: partial, status: 'in_progress')]),
      ).single;
      expect(
        _visualization(call),
        const VisualizationCall(
          title: 'Tide heights',
          html: '<div class="chart-container">',
          chartjs: false,
          state: VisualizationState.streaming,
          showsToolRow: false,
        ),
      );
    });

    test('while Tool Search\'s hidden dispatcher still writes it', () {
      final batch = jsonEncode({
        'calls': [
          {'tool_name': 'render_visualization', 'params': _arguments},
        ],
      });
      final dispatcher = {
        'type': 'function_call',
        'call_id': 'call_9',
        'name': 'call_tool',
        'tool_type': 'builtin',
        'tool_id': 'builtin:call_tool',
        'hidden': true,
        'status': 'in_progress',
        'tool_targets': {
          'render_visualization': {
            'tool_id': kRenderVisualizationToolId,
            'tool_type': 'builtin',
          },
        },
        'arguments': batch.substring(0, batch.indexOf('canvas')),
      };
      final call = _calls(_content([dispatcher])).single;
      expect(call.id, 'call_9');
      expect(_visualization(call)?.state, VisualizationState.streaming);
      expect(_visualization(call)?.title, 'Tide heights');
    });

    test('not for any other call, nor a tool of the same name', () {
      final otherTool = _calls(
        _content([_call(toolId: 'builtin:execute_code'), _result(_accepted)]),
      ).single;
      expect(_visualization(otherTool), isNull);
      final userTool = _calls(
        _content([
          {..._call(), 'tool_type': 'function', 'tool_id': 'my_charts'},
          _result(_accepted),
        ]),
      ).single;
      expect(_visualization(userTool), isNull);
    });
  });

  group('its state', () {
    VisualizationCall read({
      String arguments = '',
      String result = '',
      String? status = 'completed',
    }) => visualizationCallOf(
      toolId: kRenderVisualizationToolId,
      arguments: arguments.isEmpty ? _arguments : arguments,
      result: result,
      status: status,
    )!;

    test('runs only once the server accepts it', () {
      expect(read().state, VisualizationState.streaming);
      expect(
        read(result: '{"status": "accepted"}').state,
        VisualizationState.accepted,
      );
      expect(
        read(result: jsonEncode('{"status": "accepted"}')).state,
        VisualizationState.accepted,
      );
      expect(
        read(result: '{"error": "title must contain 1–160 characters"}').state,
        VisualizationState.streaming,
      );
    });

    test('is never accepted while it waits on the user or did not run', () {
      for (final status in [
        'pending',
        'queued',
        'requires_approval',
        'failed',
        'rejected',
        'incomplete',
      ]) {
        final visualization = read(
          result: '{"status": "accepted"}',
          status: status,
        );
        expect(
          visualization.state,
          VisualizationState.streaming,
          reason: status,
        );
        expect(visualization.showsToolRow, isTrue, reason: status);
      }
      expect(read(status: 'in_progress').showsToolRow, isFalse);
    });

    test('accepted arguments it cannot read do not run', () {
      final invalid = jsonEncode({'title': '', 'html': _chart});
      final visualization = read(
        arguments: invalid,
        result: '{"status": "accepted"}',
      );
      expect(visualization.state, VisualizationState.streaming);
      expect(visualization.html, _chart);
    });

    test('arguments that cannot become JSON are invalid and show nothing', () {
      final visualization = read(arguments: '{"title":"T","html":"<p>a"} x');
      expect(visualization.state, VisualizationState.invalid);
      expect(visualization.html, isEmpty);
      expect(visualization.title, 'T');
    });

    test('runs repaired HTML', () {
      final fenced = jsonEncode({
        'title': 'T',
        'html': '```html\n<p>x</p>\n```',
      });
      expect(
        read(arguments: fenced, result: '{"status": "accepted"}').html,
        '<p>x</p>',
      );
    });
  });
}
