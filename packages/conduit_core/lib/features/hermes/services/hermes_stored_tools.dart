part of 'hermes_message_mapper.dart';

List<ChatStatusUpdate> _persistedHermesToolStarts(
  Map<String, dynamic> item, {
  required int messageIndex,
  required Map<String, ({int messageIndex, int statusIndex})> pendingTools,
  required Iterable<String> sensitiveValues,
}) {
  final rawCalls = item['tool_calls'] ?? item['toolCalls'];
  if (rawCalls is! List) return const <ChatStatusUpdate>[];
  final occurredAt = parseHermesTimestamp(
    item['created_at'] ?? item['timestamp'],
  );
  final statuses = <ChatStatusUpdate>[];
  for (final rawCall in rawCalls.take(64)) {
    if (rawCall is! Map) continue;
    final function = rawCall['function'];
    final rawName = function is Map
        ? function['name']
        : rawCall['name'] ?? rawCall['tool_name'];
    if (rawName is! String || rawName.isEmpty) continue;
    final safeName = _persistedHermesToolName(rawName);
    final arguments = function is Map
        ? function['arguments']
        : rawCall['arguments'] ?? rawCall['args'];
    final statusIndex = statuses.length;
    statuses.add(
      ChatStatusUpdate(
        action: _persistedHermesToolAction(rawName, safeName),
        description: safeName,
        done: false,
        occurredAt: occurredAt,
        items: [
          ?hermesToolArgumentsItem(arguments, sensitiveValues: sensitiveValues),
        ],
      ),
    );
    final callId = validateHermesOpaqueIdentifier(
      rawCall['id'] ?? rawCall['tool_call_id'],
    );
    if (callId != null) {
      pendingTools[callId] = (
        messageIndex: messageIndex,
        statusIndex: statusIndex,
      );
    }
  }
  return List.unmodifiable(statuses);
}

String _persistedHermesToolName(String raw) {
  if (raw.length > 80) return 'Hermes tool';
  final trimmed = raw.trim();
  if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.:-]*$').hasMatch(trimmed)) {
    return 'Hermes tool';
  }
  return trimmed;
}

String _persistedHermesToolAction(String raw, String safeName) {
  if (safeName != 'Hermes tool' && raw.trim() == safeName) {
    return 'hermes_tool_$safeName';
  }
  return 'hermes_tool_opaque';
}

void _completePersistedHermesTool(
  Map<String, dynamic> item, {
  required List<ChatMessage> messages,
  required Map<String, ({int messageIndex, int statusIndex})> pendingTools,
  required Iterable<String> sensitiveValues,
}) {
  final callId = validateHermesOpaqueIdentifier(
    item['tool_call_id'] ?? item['toolCallId'],
  );
  if (callId == null) return;
  final pending = pendingTools.remove(callId);
  if (pending == null || pending.messageIndex >= messages.length) return;
  final message = messages[pending.messageIndex];
  if (pending.statusIndex >= message.statusHistory.length) return;
  final statuses = List<ChatStatusUpdate>.from(message.statusHistory);
  // Hermes 0.23 stores the diff with the row's display metadata; earlier
  // rows carried it at the top level.
  final rawDiff =
      item['inline_diff'] ?? _storedToolResultMetadata(item)['inline_diff'];
  final result =
      item['error'] ?? item['result_text'] ?? item['result'] ?? item['content'];
  final started = statuses[pending.statusIndex];
  final asked = (started.action ?? '').replaceFirst('hermes_tool_', '');
  final tool = _toolReached(asked, item['tool_name']) ?? asked;
  final failed =
      item['error'] != null || storedHermesToolFailed(tool, result);
  final details = <ChatStatusItem>[
    ...started.items,
    ?hermesStoredToolResultItem(
      failed ? HermesToolDetail.error : HermesToolDetail.result,
      result,
      sensitiveValues: sensitiveValues,
    ),
    ?(rawDiff is String
        ? _diffItem(rawDiff, sensitiveValues)
        : _storedEditItem(tool, result, sensitiveValues)),
  ];
  statuses[pending.statusIndex] = started.copyWith(
    action: tool == asked ? started.action : 'hermes_tool_$tool',
    description: tool == asked ? started.description : tool,
    done: true,
    items: details,
    occurredAt:
        parseHermesTimestamp(item['created_at'] ?? item['timestamp']) ??
        started.occurredAt,
  );
  messages[pending.messageIndex] = message.copyWith(
    statusHistory: List.unmodifiable(statuses),
  );
}

/// The tool that Hermes reached when it was [asked] for `tool_call`, by which the
/// model calls one that is kept out of its list: [stored] with the result, and
/// named by the stream. Null where Hermes keeps to `tool_call`, as for several
/// at once.
String? _toolReached(String asked, Object? stored) {
  if (asked != 'tool_call' || stored is! String) return null;
  final name = _persistedHermesToolName(stored);
  return _persistedHermesToolAction(stored, name) == 'hermes_tool_$name'
      ? name
      : null;
}

ChatStatusItem? _diffItem(String diff, Iterable<String> sensitiveValues) {
  final safe = sanitizeHermesInlineDiff(diff, sensitiveValues: sensitiveValues);
  return safe == null ? null : hermesInlineDiffItem(safe);
}

/// What an edit's own [result] tells of its files. Only the Desktop gateway
/// stores the diff it showed (Hermes 1.0.4); elsewhere a `patch` has its diff
/// in the result, and a `write_file` only the names.
ChatStatusItem? _storedEditItem(
  String tool,
  Object? result,
  Iterable<String> sensitiveValues,
) {
  if (tool != 'patch' && tool != 'write_file') return null;
  final data = _leadingObject(result);
  if (data == null) return null;
  final diff = data['diff'];
  if (tool == 'patch' && diff is String && diff.trim().isNotEmpty) {
    return _diffItem(diff, sensitiveValues);
  }
  final error = data['error'];
  if (error != null && error != '' ||
      data['success'] == false ||
      data['no_change'] == true) {
    return null;
  }
  final modified = data['files_modified'];
  final paths = [
    for (final path in modified is List ? modified : [data['resolved_path']])
      if (path is String && path.trim().isNotEmpty && !path.contains('\n'))
        path,
  ];
  final safe = sanitizeHermesInlineDiff(
    paths.take(kMaxHermesInlineDiffFiles).join('\n'),
    sensitiveValues: sensitiveValues,
  );
  return safe == null ? null : hermesChangedPathsItem(safe.split('\n'));
}

/// The object that [result] is or starts with: Hermes can add notes for the
/// model behind a tool's JSON.
Map<Object?, Object?>? _leadingObject(Object? result) {
  if (result is Map) return result;
  if (result is! String) return null;
  final text = result.trimLeft();
  if (!text.startsWith('{')) return null;
  var depth = 0;
  var quoted = false;
  for (var i = 0; i < text.length; i++) {
    final char = text[i];
    if (quoted) {
      if (char == r'\') i++;
      if (char == '"') quoted = false;
    } else if (char == '"') {
      quoted = true;
    } else if (char == '{') {
      depth++;
    } else if (char == '}' && --depth == 0) {
      try {
        final decoded = jsonDecode(text.substring(0, i + 1));
        return decoded is Map ? decoded : null;
      } on FormatException {
        return null;
      }
    }
  }
  return null;
}
