import '../../../models/chat_message.dart';

/// The messages Open WebUI's server writes into a chat itself, with
/// `role: user` and `meta.internal: true`: a background sub-agent's report,
/// a timer that fired, a message another chat sent. Its web client draws
/// each as a quiet row instead of the user's bubble (`isInternalMessage`,
/// `SubagentResultRow`, `TimerRow`, `ChatMessageRow`).
enum ServerWrittenKind { subagent, timer, message }

/// How a sub-agent's run ended, by its report's `Status:` line, as the web
/// client words it: `completed` finished, `interrupted` stopped, anything
/// else failed.
enum SubAgentOutcome { finished, stopped, failed }

/// The kind of a message with [role] and Open WebUI [meta], when the server
/// wrote it: the web client's `isInternalMessage` (`meta.internal` and one
/// of the three types). Null for every other message.
ServerWrittenKind? serverWrittenKindOf(String role, Object? meta) {
  if (role != 'user' || meta is! Map || meta['internal'] != true) return null;
  return switch (meta['type']) {
    'subagent' => ServerWrittenKind.subagent,
    'timer' => ServerWrittenKind.timer,
    'message' => ServerWrittenKind.message,
    _ => null,
  };
}

/// One row of a server-written message: one report, timer or message (a
/// message the server merged from several holds a row each).
final class ServerWrittenRow {
  const ServerWrittenRow({
    required this.kind,
    this.outcome,
    this.title = '',
    this.duration = '',
    this.body = '',
    this.chatId = '',
  });

  final ServerWrittenKind kind;

  /// A sub-agent's: how its run ended. Null for the other kinds.
  final SubAgentOutcome? outcome;

  /// A sub-agent's title (else its task), or the title of the chat a message
  /// came from. Empty for a timer.
  final String title;

  /// A sub-agent's duration, as the report writes it (`12.3s`).
  final String duration;

  /// What opens under the row: a sub-agent's result or a message, as
  /// markdown; a timer's prompt, as plain text.
  final String body;

  /// The chat Open Thread opens: the sub-agent's, or the one a message came
  /// from. Empty when the report names none.
  final String chatId;

  @override
  bool operator ==(Object other) =>
      other is ServerWrittenRow &&
      other.kind == kind &&
      other.outcome == outcome &&
      other.title == title &&
      other.duration == duration &&
      other.body == body &&
      other.chatId == chatId;

  @override
  int get hashCode => Object.hash(kind, outcome, title, duration, body, chatId);

  @override
  String toString() =>
      'ServerWrittenRow($kind, $outcome, $title, $duration, $chatId, $body)';
}

/// [message]'s rows, when the server wrote it and its content reads as the
/// web client reads that kind; null otherwise, and the message stays the
/// user's bubble it was.
List<ServerWrittenRow>? serverWrittenRows(ChatMessage message) {
  final kind = ServerWrittenKind.values
      .where((kind) => kind.name == message.serverWritten)
      .firstOrNull;
  if (kind == null) return null;
  return serverWrittenRowsOf(kind, message.content);
}

/// The rows [content] holds for a message of [kind]; null when it does not
/// read as one.
List<ServerWrittenRow>? serverWrittenRowsOf(
  ServerWrittenKind kind,
  String content,
) => switch (kind) {
  ServerWrittenKind.subagent => _subAgentReports(content),
  ServerWrittenKind.timer => [
    ServerWrittenRow(kind: ServerWrittenKind.timer, body: content.trim()),
  ],
  ServerWrittenKind.message => _messages(content),
};

final RegExp _reportHeader = RegExp(
  r'^\[ASYNC SUBAGENT COMPLETE - .*\]$',
  multiLine: true,
);
final RegExp _title = RegExp(r'^Title: (.*)\nOriginal task: ', multiLine: true);
final RegExp _task = RegExp(r'^Original task: (.*)$', multiLine: true);
final RegExp _chat = RegExp(r'^Subagent chat: (.*)$', multiLine: true);
final RegExp _status = RegExp(r'^Status: (\S+)', multiLine: true);
final RegExp _duration = RegExp(r'Duration: (\S+)');
const String _resultMarker = '--- RESULT ---';

/// The reports in a sub-agent message, as `SubagentResultRow.svelte` reads
/// them, one per `[ASYNC SUBAGENT COMPLETE - …]` header. Null unless every
/// report has its `Status:` line: how a run ended is read from nothing else.
List<ServerWrittenRow>? _subAgentReports(String content) {
  if (!_reportHeader.hasMatch(content)) return null;
  final reports = <ServerWrittenRow>[];
  for (final report in content.split(_reportHeader)) {
    if (report.trim().isEmpty) continue;
    final cut = report.indexOf(_resultMarker);
    final head = cut < 0 ? report : report.substring(0, cut);
    String field(RegExp pattern) =>
        pattern.firstMatch(head)?.group(1)?.trim() ?? '';
    final status = field(_status);
    if (status.isEmpty) return null;
    final title = field(_title);
    reports.add(
      ServerWrittenRow(
        kind: ServerWrittenKind.subagent,
        outcome: switch (status) {
          'completed' => SubAgentOutcome.finished,
          'interrupted' => SubAgentOutcome.stopped,
          _ => SubAgentOutcome.failed,
        },
        title: title.isNotEmpty ? title : field(_task),
        duration: field(_duration),
        body: (cut < 0 ? head : report.substring(cut + _resultMarker.length))
            .trim(),
        chatId: field(_chat),
      ),
    );
  }
  return reports.isEmpty ? null : reports;
}

final RegExp _message = RegExp(
  r'^<message from="([^"]*)" title="([^"]*)">\n([\s\S]*?)\n</message>'
  r'(?=\n\n<message |$(?![\s\S]))',
  multiLine: true,
);

/// The messages in a `message` message, as `ChatMessageRow.svelte` reads
/// them, one per `<message from title>` block. Null without one.
List<ServerWrittenRow>? _messages(String content) {
  final rows = [
    for (final match in _message.allMatches(content))
      ServerWrittenRow(
        kind: ServerWrittenKind.message,
        title: match.group(2)!,
        body: match.group(3)!,
        chatId: match.group(1)!,
      ),
  ];
  return rows.isEmpty ? null : rows;
}
