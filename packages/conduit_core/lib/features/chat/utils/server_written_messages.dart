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
    this.chatId,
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

  /// A sub-agent's own chat, as the report's record and the message's `meta`
  /// both name it: what its row's Thread opens. Null for the other kinds.
  final String? chatId;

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
      'ServerWrittenRow($kind, $outcome, $title, $duration, $body, $chatId)';
}

/// [message]'s rows, when the server wrote it and its content reads as the
/// web client reads that kind; null otherwise, and the message stays the
/// user's bubble it was.
List<ServerWrittenRow>? serverWrittenRows(ChatMessage message) {
  final kind = ServerWrittenKind.values
      .where((kind) => kind.name == message.serverWritten)
      .firstOrNull;
  if (kind == null) return null;
  return serverWrittenRowsOf(
    kind,
    message.content,
    chats: message.serverWrittenChats ?? const <String, String>{},
  );
}

/// The chat each report's delegation ran in, from a sub-agent message's
/// [meta] as Open WebUI writes it (`delegation_id` and `subagent_chat_id`,
/// or `delegation_ids` and `subagent_chat_ids` in the same order on a
/// merged message); null for any other message, or when they do not pair.
Map<String, String>? serverWrittenChatsOf(String role, Object? meta) {
  if (serverWrittenKindOf(role, meta) != ServerWrittenKind.subagent) {
    return null;
  }
  meta as Map;
  List<String> strings(Object? one, Object? many) => [
    if (one is String) one,
    if (many is List) ...many.whereType<String>(),
  ];
  final delegations = strings(meta['delegation_id'], meta['delegation_ids']);
  final chats = strings(meta['subagent_chat_id'], meta['subagent_chat_ids']);
  if (delegations.isEmpty || delegations.length != chats.length) return null;
  return {
    for (final (i, delegation) in delegations.indexed) delegation: chats[i],
  };
}

/// The rows [content] holds for a message of [kind]; null when it does not
/// read as one. [chats] is a sub-agent message's [serverWrittenChatsOf].
List<ServerWrittenRow>? serverWrittenRowsOf(
  ServerWrittenKind kind,
  String content, {
  Map<String, String> chats = const <String, String>{},
}) => switch (kind) {
  ServerWrittenKind.subagent => _subAgentReports(content, chats),
  ServerWrittenKind.timer => [
    ServerWrittenRow(kind: ServerWrittenKind.timer, body: content.trim()),
  ],
  ServerWrittenKind.message => _messages(content),
};

final RegExp _reportHeader = RegExp(
  r'^\[ASYNC SUBAGENT COMPLETE - (.*)\]$',
  multiLine: true,
);
// The record subagents.py writes last before the result, on 0.13.4 and
// 0.13.5 alike: `Subagent chat: <id>`, `Status: <status>   Duration: <s>`,
// `--- RESULT ---`. The task above it and the result below it are a model's
// text, and either can hold lines just like these, so a record counts only
// when it names the chat its report's delegation ran in, as the message's
// `meta` gives it ([serverWrittenChatsOf]): a task is written before that
// chat exists, so it cannot name it. (The web client's `SubagentResultRow`
// reads the first such line anywhere, and is fooled by one in the task.)
final RegExp _record = RegExp(
  r'^Subagent chat: (.*)\nStatus: (\S+)[ \t]+Duration: (\S+)[ \t]*\n'
  r'--- RESULT ---[ \t]*$',
  multiLine: true,
);

// The first `Original task:` line, and the `Title:` line right above it
// when there is one (0.13.5): both written before the task's own text.
final RegExp _task = RegExp(
  r'^(?:Title: (.*)\n)?Original task: (.*)$',
  multiLine: true,
);

/// The reports in a sub-agent message, as `SubagentResultRow.svelte` reads
/// them, one per `[ASYNC SUBAGENT COMPLETE - <delegation>]` header. Null
/// unless the message starts with a report and every report has the record
/// naming its delegation's chat in [chats]: how a run ended is read from
/// nothing else.
List<ServerWrittenRow>? _subAgentReports(
  String content,
  Map<String, String> chats,
) {
  final headers = _reportHeader.allMatches(content).toList();
  if (headers.isEmpty ||
      content.substring(0, headers.first.start).trim().isNotEmpty) {
    return null;
  }
  final reports = <ServerWrittenRow>[];
  for (final (i, header) in headers.indexed) {
    final chat = chats[header.group(1)!.trim()];
    if (chat == null) return null;
    final end = i + 1 < headers.length ? headers[i + 1].start : content.length;
    final report = content.substring(header.end, end);
    final record = _record
        .allMatches(report)
        .where((match) => match.group(1)!.trim() == chat)
        .firstOrNull;
    if (record == null) return null;
    final task = _task.firstMatch(report.substring(0, record.start));
    final status = record.group(2)!;
    reports.add(
      ServerWrittenRow(
        kind: ServerWrittenKind.subagent,
        outcome: switch (status) {
          'completed' => SubAgentOutcome.finished,
          'interrupted' => SubAgentOutcome.stopped,
          _ => SubAgentOutcome.failed,
        },
        title: (task?.group(1) ?? task?.group(2) ?? '').trim(),
        duration: record.group(3)!,
        body: report.substring(record.end).trim(),
        chatId: chat,
      ),
    );
  }
  return reports;
}

final RegExp _message = RegExp(
  r'^<message from="([^"]*)" title="([^"]*)">\n([\s\S]*?)\n</message>'
  r'(?=\n\n<message |$(?![\s\S]))',
  multiLine: true,
);

/// The messages in a `message` message, as `ChatMessageRow.svelte` reads
/// them, one per `<message from title>` block. Null unless the content is
/// those blocks and the blank lines between them alone: a block this cannot
/// read keeps the whole message the bubble it was, its text all shown.
List<ServerWrittenRow>? _messages(String content) {
  final matches = _message.allMatches(content).toList();
  if (matches.isEmpty) return null;
  var read = 0;
  for (final match in matches) {
    if (content.substring(read, match.start).trim().isNotEmpty) return null;
    read = match.end;
  }
  if (content.substring(read).trim().isNotEmpty) return null;
  return [
    for (final match in matches)
      ServerWrittenRow(
        kind: ServerWrittenKind.message,
        title: match.group(2)!,
        body: match.group(3)!,
      ),
  ];
}
