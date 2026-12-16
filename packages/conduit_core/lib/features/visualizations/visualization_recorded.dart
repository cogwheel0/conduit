/// Which visualizations may run, and what they run: only the calls Open
/// WebUI's server recorded in the answer's structured `output`, read from
/// there.
library;

import 'dart:convert';

import 'package:meta/meta.dart';

import '../../utils/structured_json.dart' show encodeStructuredJson;
import 'visualization_arguments.dart';
import 'visualization_call.dart';
import 'visualization_dispatch.dart';

/// A visualization call as an answer's `output` records it.
@immutable
final class RecordedVisualization {
  RecordedVisualization({
    required this.arguments,
    required this.result,
    required this.resultStatus,
    required this.status,
  });

  /// The call's arguments so far.
  final String arguments;

  /// The server's answer to the call, as Conduit writes a result into the
  /// answer's content; empty before one.
  final String result;

  /// The status of the item that holds [result]; empty before one.
  final String resultStatus;

  final String status;

  late final bool _argumentsComplete = _isObject(arguments);

  /// The arguments to read for the call whose content carries
  /// [shownArguments]: [shownArguments] while the recorded ones are not yet
  /// a whole object, the server has not answered, and [shownArguments]
  /// extend them; otherwise the recorded ones. On Open WebUI's Responses
  /// stream `output` takes a call's arguments only at the stream's
  /// structural events, so the content written from the stream runs ahead
  /// of it; the content is shown on a cadence of its own, so it can also
  /// fall behind. Without a result nothing reads as accepted, so arguments
  /// from the content are only ever previewed, never run.
  String argumentsFor(String shownArguments) =>
      result.isEmpty &&
          !_argumentsComplete &&
          visualizationArgumentsText(shownArguments).startsWith(arguments)
      ? shownArguments
      : arguments;

  /// The visualization the call whose content carries [shownArguments]
  /// draws.
  VisualizationCall read(
    String shownArguments, {
    VisualizationArgumentDecoder? decoder,
  }) => visualizationCallOf(
    toolId: kRenderVisualizationToolId,
    arguments: argumentsFor(shownArguments),
    result: result,
    resultStatus: resultStatus,
    status: status,
    decoder: decoder,
  )!;

  @override
  bool operator ==(Object other) =>
      other is RecordedVisualization &&
      other.arguments == arguments &&
      other.result == result &&
      other.resultStatus == resultStatus &&
      other.status == status;

  @override
  int get hashCode => Object.hash(arguments, result, resultStatus, status);
}

/// The visualizations [output], an answer's Open WebUI `output`, records,
/// by call id: each builtin [kRenderVisualizationToolId] call under its
/// `call_id` (or `id`) with the result answering it, and each one Tool
/// Search's dispatcher asks for under its preview's id
/// ([dispatchedVisualizations]).
///
/// Only these run, and only as recorded here. A `tool_calls` section with
/// the same `tool_id` that a model wrote into its text is an ordinary tool
/// call, even under a recorded id: Open WebUI's web client reads
/// visualizations only from `output`, whose tool ids the server sets
/// itself.
Map<String, RecordedVisualization> recordedVisualizations(
  List<Map<String, dynamic>>? output,
) {
  if (output == null || output.isEmpty) {
    return const <String, RecordedVisualization>{};
  }
  final recorded = <String, RecordedVisualization>{};
  Map<String, Map<String, dynamic>>? answers;
  for (final item in output) {
    if (item['type'] != 'function_call') continue;
    for (final preview in dispatchedVisualizations(item)) {
      recorded.putIfAbsent(
        preview.id,
        () => RecordedVisualization(
          arguments: preview.arguments,
          result: '',
          resultStatus: '',
          status: preview.status ?? '',
        ),
      );
    }
    final id = item['call_id']?.toString() ?? item['id']?.toString();
    if (item['tool_type'] != 'builtin' ||
        item['tool_id'] != kRenderVisualizationToolId ||
        id == null ||
        id.isEmpty) {
      continue;
    }
    final answer = (answers ??= _answers(output))[id];
    recorded[id] = RecordedVisualization(
      arguments: switch (item['arguments'] ?? '') {
        final String text => text,
        final other => encodeStructuredJson(other) ?? '',
      },
      result: answer == null
          ? ''
          : encodeStructuredJson(answer['output'] ?? answer['content']) ?? '',
      resultStatus: answer?['status']?.toString() ?? '',
      status: item['status']?.toString() ?? '',
    );
  }
  return recorded;
}

Map<String, Map<String, dynamic>> _answers(List<Map<String, dynamic>> output) =>
    {
      for (final item in output)
        if (item['type'] == 'function_call_output')
          ?(item['call_id'] ?? item['id'])?.toString(): item,
    };

bool _isObject(String text) {
  if (!text.trimRight().endsWith('}')) return false;
  try {
    return jsonDecode(text) is Map;
  } on FormatException {
    return false;
  }
}
