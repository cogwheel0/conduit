import 'dart:convert';

import 'message_blocks.dart';
import 'tool_results.dart';

/// A terminal's escape sequences: CSI (`ESC [ … final`, and its one-byte
/// form), OSC (`ESC ] … BEL` or `ESC ] … ESC \`), and the other two-byte
/// escapes. A Jupyter traceback colours its lines with them.
final RegExp _terminalEscape = RegExp(
  '(?:\x1B\\[|\x9B)[0-?]*[ -/]*[@-~]'
  '|\x1B\\][^\x07\x1B]*(?:\x07|\x1B\\\\)'
  '|\x1B[@-Z\\\\-_]',
);

/// [text] without terminal escape sequences.
String stripTerminalEscapes(String text) =>
    text.contains('\x1B') || text.contains('\x9B')
    ? text.replaceAll(_terminalEscape, '')
    : text;

/// A picture Open WebUI's server put in a run's output in place of the
/// image data: a line that is exactly `![alt](/api/v1/files/{id}/content)`,
/// a file on the chat's own server. No other address is taken from it.
final RegExp _serverPicture = RegExp(
  r'^!\[[^\]\n]*\]\((/api/v1/files/[A-Za-z0-9_-]+/content)\)$',
);

/// The run a legacy code-interpreter block's [output] holds: Open WebUI's
/// `{stdout, stderr, result}`. Null for any other output (Conduit's own
/// older markdown output, text, a value that does not parse). Open WebUI's
/// web client never marks such a run as failed, so neither does this.
CodeInterpreterRun? codeInterpreterRunOf(String output) {
  final value = _jsonObject(output);
  return value == null ? null : _runOf(value, tool: false, failed: false);
}

/// The run Open WebUI's `execute_code` tool returned as [call]'s result:
/// `{status, stdout, stderr, result}`, or `{error}` when the server could
/// not run it. Failed as the web's tool row decides ([MessageToolCall.isError]).
/// Null for any other result.
CodeInterpreterRun? executeCodeRunOf(MessageToolCall call) {
  final value = _jsonObject(call.shownResult);
  return value == null ? null : _runOf(value, tool: true, failed: call.isError);
}

Map<String, Object?>? _jsonObject(String text) {
  final trimmed = text.trim();
  if (!trimmed.startsWith('{') && !trimmed.startsWith('"')) return null;
  final value = parseToolResultJson(trimmed);
  return value is Map ? value.cast<String, Object?>() : null;
}

CodeInterpreterRun? _runOf(
  Map<String, Object?> value, {
  required bool tool,
  required bool failed,
}) {
  const runKeys = {'stdout', 'stderr', 'result'};
  if (!value.keys.any(
    (key) => runKeys.contains(key) || (tool && key == 'error'),
  )) {
    return null;
  }
  String? field(String key) => switch (value[key]) {
    null => '',
    final String text => text,
    final num number => '$number',
    final bool flag => '$flag',
    _ => null,
  };
  final stdout = field('stdout');
  final stderr = field('stderr');
  final result = field('result');
  if (stdout == null || stderr == null || result == null) return null;

  final images = <String>[];
  // Open WebUI's CodeBlock.svelte takes pictures out of stdout, then out of
  // the result, a line at a time: a picture line goes with the line break
  // after it, and every other line break stays.
  String withoutPictures(String text) {
    final lines = text.split('\n');
    final kept = <String>[];
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index];
      if (!_takePicture(line.trim(), images)) {
        kept.add(line);
      } else if (index == lines.length - 1) {
        kept.add('');
      }
    }
    return kept.join('\n');
  }

  final printed = stripTerminalEscapes('${withoutPictures(stdout)}$stderr')
      .trimRight();
  final shownResult = stripTerminalEscapes(withoutPictures(result)).trim();

  final error = switch (tool ? value['error'] : null) {
    final String text => stripTerminalEscapes(text).trim(),
    final Object other => jsonEncode(other),
    null => '',
  };
  return CodeInterpreterRun(
    text: [printed, shownResult].where((part) => part.isNotEmpty).join('\n'),
    error: error,
    images: images,
    isError: failed,
  );
}

bool _takePicture(String line, List<String> images) {
  final file = _serverPicture.firstMatch(line);
  if (file != null) {
    images.add(file[1]!);
    return true;
  }
  if (line.startsWith('data:image/png;base64,')) {
    images.add(line);
    return true;
  }
  return false;
}
