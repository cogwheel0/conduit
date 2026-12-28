import 'dart:convert';

/// Why a finished tool failed, or null when it succeeded.
///
/// `tool.complete` has no `error` field: a failure sits in its `result` (a
/// decoded object, or text). This follows the checks Hermes itself uses to
/// mark a failed call: a refusal's `user_summary`, a terminal's non-zero
/// `exit_code`, an `error` key or `success: false`, a failed `status`, or a
/// batch whose every item failed.
String? hermesToolFailure(String toolName, Object? result) {
  String text(Object? value) => value?.toString().trim() ?? '';
  var data = result;
  if (result is String) {
    try {
      data = jsonDecode(result.trim());
    } on FormatException {
      data = null;
    }
  }
  if (data is! Map) {
    if (result is! String) return null;
    // Last resort for plain text, as Hermes does: a non-empty "error" or
    // "failed" near the start, or a body that starts with "Error".
    final head = result.length > 600 ? result.substring(0, 600) : result;
    final marker = _failureMarker.firstMatch(head);
    if ((marker != null && marker.start < 500) || result.startsWith('Error')) {
      final line = result.trim().split('\n').first;
      return line.length > 200 ? '${line.substring(0, 200)}…' : line;
    }
    return null;
  }
  // The harness refused a repeated call: nothing failed.
  if (data['guardrail_refusal'] == true) return null;
  if (_fileWriteLanded(toolName, data)) return null;
  final summary = text(data['user_summary']);
  if (summary.isNotEmpty) return summary;
  if (toolName == 'terminal') {
    final exitCode = data['exit_code'];
    if (exitCode == null || exitCode == 0) return null;
    final error = text(data['error']);
    return error.isNotEmpty ? error : 'exit $exitCode';
  }
  // Hermes reads `error or message` with Python truthiness, so a `false` or
  // `0` error falls through to the message instead of naming a failure.
  final reason = _truthy(data['error']) ? data['error'] : data['message'];
  final error = _truthy(reason) ? text(reason) : '';
  if (error.isNotEmpty &&
      (data['success'] == false || data.containsKey('error'))) {
    return error;
  }
  final status = text(data['status']).toLowerCase();
  if (status == 'failed' || status == 'error') return status;
  final items = data['results'];
  if (items is List &&
      items.isNotEmpty &&
      items.every((item) => item is Map && _truthy(item['error']))) {
    final first = (items.first as Map)['error'];
    return first is Map ? text(first['message'] ?? first) : text(first);
  }
  return null;
}

/// A quoted "error" or "failed" key whose value is not empty.
final RegExp _failureMarker = RegExp(
  r'"(?:error|failed)"'
  r'(?!\s*:\s*(?:null|false|0|""|\[\]|\{\})\s*(?:[,}\]]|$))',
  caseSensitive: false,
);

bool _truthy(Object? value) =>
    value != null &&
    value != false &&
    value != 0 &&
    !(value is String && value.isEmpty) &&
    !(value is Iterable && value.isEmpty) &&
    !(value is Map && value.isEmpty);

/// Whether a file write's result proves it landed, so text it reports is
/// not a failure.
bool _fileWriteLanded(String toolName, Map data) {
  if (_truthy(data['error'])) return false;
  return switch (toolName) {
    'write_file' => data.containsKey('bytes_written'),
    'patch' => data['success'] == true,
    _ => false,
  };
}
