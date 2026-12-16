/// A call to Open WebUI's `render_visualization` tool (0.13.4+), read for
/// showing inline in the answer as the web client's
/// `VisualizationToolCall.svelte` (Open WebUI 0.14.0) shows it.
///
/// Open WebUI only: no other backend has the tool.
library;

import 'dart:convert';

import 'package:conduit_markdown/conduit_markdown.dart' show toolResultText;
import 'package:meta/meta.dart';

import 'visualization_arguments.dart';
import 'visualization_preview.dart';

/// The server's id for its visualization tool, as Open WebUI writes it on a
/// call it marks `tool_type: builtin`.
const String kRenderVisualizationToolId = 'builtin:render_visualization';

/// Where a visualization stands.
enum VisualizationState {
  /// Its arguments may still stream, or the server has not accepted it: its
  /// HTML is shown with scripts off.
  streaming,

  /// The server accepted it: it runs once, scripts and all.
  accepted,

  /// Its arguments cannot be read, or its HTML is past the limit.
  invalid,
}

/// Statuses under which the web client shows the call's tool row above the
/// visualization (`needsToolDetails`): waiting on the user, or ended without
/// running.
const Set<String> _toolRowStatuses = {
  'pending',
  'queued',
  'requires_approval',
  'failed',
  'rejected',
  'incomplete',
};

/// One visualization, as every UI shows it.
@immutable
final class VisualizationCall {
  const VisualizationCall({
    required this.title,
    required this.html,
    required this.chartjs,
    required this.state,
    required this.showsToolRow,
  });

  /// The model's title, as written; empty until it has streamed in. The
  /// region is named by it, or by the UI's word for a visualization.
  final String title;

  /// [VisualizationState.accepted]: the whole HTML to run, repaired
  /// ([repairVisualizationHtml]). Otherwise the part of it that is safe to
  /// show so far ([visualizationPreviewHtml]), never to run; empty when
  /// [state] is [VisualizationState.invalid].
  final String html;

  /// It runs with Chart.js.
  final bool chartjs;

  final VisualizationState state;

  /// The call's tool row shows above it: it waits on the user's approval,
  /// or it ended without running.
  final bool showsToolRow;

  @override
  bool operator ==(Object other) =>
      other is VisualizationCall &&
      other.title == title &&
      other.html == html &&
      other.chartjs == chartjs &&
      other.state == state &&
      other.showsToolRow == showsToolRow;

  @override
  int get hashCode => Object.hash(title, html, chartjs, state, showsToolRow);

  @override
  String toString() =>
      'VisualizationCall($state, title: $title, chartjs: $chartjs, '
      'showsToolRow: $showsToolRow, html: ${html.length} chars)';
}

/// The visualization a tool call shows, or null when it is not a call to
/// [kRenderVisualizationToolId].
///
/// The call is read from the attributes of a `tool_calls` details block
/// that Conduit's rendering of Open WebUI's structured `output` wrote:
/// [toolId] is `tool_id`, [arguments] and [result] are as written (either
/// may be a JSON string holding the text), [resultStatus] is the status of
/// the item that holds [result], and [status] is the call's status. Read a
/// call only through `RecordedVisualization.read`, from what the answer's
/// `output` recorded; one written into the answer's text is an ordinary
/// tool call.
///
/// A [decoder] kept for the same call reads streamed arguments
/// incrementally; without one they are read from the start.
VisualizationCall? visualizationCallOf({
  required String toolId,
  required String arguments,
  required String result,
  required String resultStatus,
  required String? status,
  VisualizationArgumentDecoder? decoder,
}) {
  if (toolId != kRenderVisualizationToolId) return null;
  final raw = visualizationArgumentsText(arguments);
  final decoded = (decoder ?? VisualizationArgumentDecoder()).update(raw);
  // Only text that ends an object can parse; streamed text is not tried.
  final complete = raw.trimRight().endsWith('}')
      ? parseVisualizationArguments(raw)
      : null;
  // As the web client's `acceptedResult`, only a completed result accepts.
  final accepted =
      complete != null &&
      resultStatus == 'completed' &&
      !_toolRowStatuses.contains(status) &&
      _isAccepted(result, status);
  final state = accepted
      ? VisualizationState.accepted
      : decoded.malformed
      ? VisualizationState.invalid
      : VisualizationState.streaming;
  return VisualizationCall(
    title: complete?.title ?? decoded.title ?? '',
    html: switch (state) {
      VisualizationState.accepted => repairVisualizationHtml(complete!.html),
      VisualizationState.invalid => '',
      VisualizationState.streaming => visualizationPreviewHtml(
        complete?.html ?? decoded.html,
      ),
    },
    chartjs: complete?.chartjs ?? false,
    state: state,
    // Open WebUI's `needsToolDetails`: the call's status, or a failed result.
    showsToolRow: _toolRowStatuses.contains(status) || resultStatus == 'failed',
  );
}

/// The arguments' own text: [arguments] itself, or the text a JSON string
/// holds, as Conduit writes a call's text arguments into the answer's
/// content.
String visualizationArgumentsText(String arguments) {
  if (!arguments.trimLeft().startsWith('"')) return arguments;
  try {
    final decoded = jsonDecode(arguments);
    return decoded is String ? decoded : arguments;
  } on FormatException {
    return arguments;
  }
}

/// The server's answer is `{"status": "accepted"}`.
bool _isAccepted(String result, String? status) {
  final text = toolResultText(result, status: status);
  Object? value = text;
  for (var depth = 0; depth < 2 && value is String; depth++) {
    try {
      value = jsonDecode(value);
    } on FormatException {
      return false;
    }
  }
  return value is Map && value['status'] == 'accepted';
}
