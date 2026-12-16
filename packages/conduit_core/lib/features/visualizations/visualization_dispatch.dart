/// Visualizations requested through Open WebUI's Tool Search dispatcher
/// (`call_tool`), shown while the dispatcher's arguments stream, as
/// Open WebUI 0.14.0's `dispatch.ts` shows them.
library;

import 'dart:convert';

import 'visualization_arguments.dart';
import 'visualization_call.dart';

/// One visualization a dispatcher call asks for, before the server resolves
/// it into a call of its own under the same [id].
typedef DispatchedVisualization = ({
  String id,
  String name,
  String arguments,
  String? status,
});

/// The visualizations [item], an Open WebUI `output` item, asks for when it
/// is the server's `call_tool` dispatcher: each batch member (or the single
/// call of the original format) whose tool is [kRenderVisualizationToolId],
/// with its `params` text so far as arguments. The dispatcher itself is
/// hidden, so these are all that shows of it.
List<DispatchedVisualization> dispatchedVisualizations(
  Map<String, dynamic> item,
) {
  final callId = item['call_id'] ?? item['id'];
  final targets = item['tool_targets'];
  if (item['type'] != 'function_call' ||
      item['tool_type'] != 'builtin' ||
      item['tool_id'] != 'builtin:call_tool' ||
      callId is! String ||
      callId.isEmpty ||
      targets is! Map) {
    return const <DispatchedVisualization>[];
  }
  final rawArguments = item['arguments'];
  final String source;
  if (rawArguments is String) {
    source = rawArguments;
  } else {
    try {
      source = jsonEncode(rawArguments ?? const <String, Object?>{});
    } on JsonUnsupportedObjectError {
      return const <DispatchedVisualization>[];
    }
  }
  final status = item['status'];
  final previews = <DispatchedVisualization>[];
  var index = 0;
  for (final entry in _callEntries(source)) {
    final (:values, :malformed) = StringFieldDecoder(
      const ['tool_name', 'params'],
      partialNames: const ['params'],
    ).update(entry);
    final id = index == 0 ? callId : '$callId:$index';
    index++;
    final name = values['tool_name'];
    final target = name == null ? null : targets[name];
    final params = values['params'];
    if (malformed ||
        target is! Map ||
        target['tool_type'] != 'builtin' ||
        target['tool_id'] != kRenderVisualizationToolId ||
        params == null) {
      continue;
    }
    previews.add((
      id: id,
      name: name!,
      arguments: params,
      status: status == 'completed' ? 'in_progress' : status?.toString(),
    ));
  }
  return previews;
}

final RegExp _batchStart = RegExp(r'^\s*\{\s*"calls"\s*:\s*\[');
final RegExp _separator = RegExp(r'[\s,]');

/// The members of a `{"calls": [...]}` batch, complete or still streaming,
/// sliced without reading braces inside JSON strings; [source] itself in the
/// original single-call format.
Iterable<String> _callEntries(String source) sync* {
  final batch = _batchStart.firstMatch(source);
  if (batch == null) {
    yield source;
    return;
  }
  var start = -1;
  var depth = 0;
  var quoted = false;
  for (var index = batch.end; index < source.length; index++) {
    final char = source[index];
    if (quoted) {
      if (char == r'\') {
        index++;
      } else if (char == '"') {
        quoted = false;
      }
      continue;
    }
    if (char == '"') {
      quoted = true;
    } else if (char == '{') {
      if (depth++ == 0) start = index;
    } else if (char == '}') {
      if (--depth == 0) {
        yield source.substring(start, index + 1);
        start = -1;
      }
      if (depth < 0) return;
    } else if (depth == 0 && !_separator.hasMatch(char)) {
      return;
    }
  }
  if (start != -1) yield source.substring(start);
}
