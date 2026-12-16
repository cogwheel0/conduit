/// Which visualizations may run: only those Open WebUI's server recorded in
/// the answer's structured `output`.
library;

import 'visualization_call.dart';
import 'visualization_dispatch.dart';

/// The ids of the visualizations [output], an answer's Open WebUI `output`,
/// records: each builtin [kRenderVisualizationToolId] call under its
/// `call_id` (or `id`), and each one Tool Search's dispatcher asks for under
/// its preview's id ([dispatchedVisualizations]).
///
/// Only these run. A `tool_calls` section with the same `tool_id` that a
/// model wrote into its text is an ordinary tool call: Open WebUI's web
/// client reads visualizations only from `output`, whose tool ids the server
/// sets itself.
Set<String> recordedVisualizationCallIds(List<Map<String, dynamic>>? output) {
  if (output == null || output.isEmpty) return const <String>{};
  final ids = <String>{};
  for (final item in output) {
    if (item['type'] != 'function_call') continue;
    final id = item['call_id']?.toString() ?? item['id']?.toString();
    if (item['tool_type'] == 'builtin' &&
        item['tool_id'] == kRenderVisualizationToolId &&
        id != null &&
        id.isNotEmpty) {
      ids.add(id);
    }
    for (final preview in dispatchedVisualizations(item)) {
      ids.add(preview.id);
    }
  }
  return ids;
}
