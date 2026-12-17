import 'dart:math' as math;

import '../../../models/chat_message.dart';

/// The messages Open WebUI's server writes into a chat itself, with
/// `role: user` and `meta.internal: true`: a background sub-agent's report,
/// a timer that fired, a message another chat sent, a command that outlived
/// its tool call (0.14.0). Its web client draws each as a quiet row instead
/// of the user's bubble (`isInternalMessage`, `SubagentResultRow`,
/// `TimerRow`, `ChatMessageRow`, `ProcessResultRow`).
enum ServerWrittenKind { subagent, timer, message, process }

/// How a sub-agent's run ended, by its report's `Status:` line, as the web
/// client words it: `completed` finished, `interrupted` stopped, anything
/// else failed. A command's: exit code 0 finished, any other failed; lost
/// when its stream ended with none.
enum SubAgentOutcome { finished, stopped, failed, lost }

/// The kind of a message with [role] and Open WebUI [meta], when the server
/// wrote it: the web client's `isInternalMessage` (`meta.internal` and one
/// of the four types). Null for every other message.
ServerWrittenKind? serverWrittenKindOf(String role, Object? meta) {
  if (role != 'user' || meta is! Map || meta['internal'] != true) return null;
  return switch (meta['type']) {
    'subagent' => ServerWrittenKind.subagent,
    'timer' => ServerWrittenKind.timer,
    'message' => ServerWrittenKind.message,
    'process' => ServerWrittenKind.process,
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
    this.exitCode,
  });

  final ServerWrittenKind kind;

  /// A sub-agent's or a command's: how its run ended ([SubAgentOutcome]).
  /// Null for the other kinds.
  final SubAgentOutcome? outcome;

  /// A sub-agent's title (else its task), the title of the chat a message
  /// came from, or a command as it was run. Empty for a timer.
  final String title;

  /// A sub-agent's duration, as the report writes it (`12.3s`).
  final String duration;

  /// What opens under the row: a sub-agent's result or a message, as
  /// markdown; a timer's prompt, or a command's output, as plain text.
  final String body;

  /// A sub-agent's own chat, as the report's record and the message's `meta`
  /// both name it: what its row's Thread opens. Null for the other kinds.
  final String? chatId;

  /// A failed command's exit code, when the server could read one.
  final int? exitCode;

  @override
  bool operator ==(Object other) =>
      other is ServerWrittenRow &&
      other.kind == kind &&
      other.outcome == outcome &&
      other.title == title &&
      other.duration == duration &&
      other.body == body &&
      other.chatId == chatId &&
      other.exitCode == exitCode;

  @override
  int get hashCode =>
      Object.hash(kind, outcome, title, duration, body, chatId, exitCode);

  @override
  String toString() =>
      'ServerWrittenRow($kind, $outcome, $title, $duration, $body, $chatId, '
      '$exitCode)';
}

/// The kind of [message] when Open WebUI's server wrote it, whether or not
/// its content reads as rows; null for every other message.
ServerWrittenKind? serverWrittenKindOfMessage(ChatMessage message) =>
    ServerWrittenKind.values
        .where((kind) => kind.name == message.serverWritten)
        .firstOrNull;

/// [message]'s rows, when the server wrote it and its content reads as the
/// web client reads that kind; null otherwise, and the message stays the
/// user's bubble it was.
List<ServerWrittenRow>? serverWrittenRows(ChatMessage message) {
  final kind = serverWrittenKindOfMessage(message);
  if (kind == null) return null;
  return serverWrittenRowsOf(
    kind,
    message.content,
    chats: message.serverWrittenChats ?? const <String, String>{},
    processes: message.serverWrittenProcesses ?? const <String>[],
  );
}

/// The process of each command a `process` message reports, in order, from
/// its [meta] as Open WebUI writes it (`process_id`, or `process_ids` on a
/// merged message); null for any other message, or with none.
List<String>? serverWrittenProcessesOf(String role, Object? meta) {
  if (serverWrittenKindOf(role, meta) != ServerWrittenKind.process) {
    return null;
  }
  meta as Map;
  final ids = [
    if (meta['process_id'] case final String id) id,
    if (meta['process_ids'] case final List<Object?> ids)
      ...ids.whereType<String>(),
  ];
  return ids.isEmpty ? null : ids;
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
/// read as one. [chats] is a sub-agent message's [serverWrittenChatsOf],
/// [processes] a command message's [serverWrittenProcessesOf].
List<ServerWrittenRow>? serverWrittenRowsOf(
  ServerWrittenKind kind,
  String content, {
  Map<String, String> chats = const <String, String>{},
  List<String> processes = const <String>[],
}) => switch (kind) {
  ServerWrittenKind.subagent => _subAgentReports(content, chats),
  ServerWrittenKind.timer => [
    ServerWrittenRow(kind: ServerWrittenKind.timer, body: content.trim()),
  ],
  ServerWrittenKind.message => _messages(content),
  ServerWrittenKind.process => _commands(content, processes),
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

final RegExp _commandHeader = RegExp(
  r'^\[BACKGROUND PROCESS COMPLETE - (.*)\]$',
  multiLine: true,
);

// What insert_process_message (0.14.0) writes under a command's header: a
// sentence and `Command: <command>`, then the record, `Status: <status>   Exit
// code: <code>` (or `Status: unknown` when the stream was lost), `Log: <path>`
// and `--- OUTPUT ---`, then the output. The command (which may run over
// several lines) and the output are written verbatim on either side of the
// record, so either may hold lines just like it: a report is read only when
// it holds one record-like block, which must then be the server's. With two,
// which one is the server's can't be told from the text. A block leaves the
// line break after its marker unread, so one right after it (sharing that
// line break) is counted too. Lines the writer never makes (a `\r`, a space
// after the marker) are no block.
final RegExp _commandHead = RegExp(r'\n[^\n]*\nCommand: ');
final RegExp _exitCode = RegExp(r'^-?\d+$');
final RegExp _commandRecord = RegExp(
  r'\nStatus: (\S+)(?:[ \t]+Exit code: (\S*))?[ \t]*\n'
  r'Log: [^\n]*\n--- OUTPUT ---(?=\n|$)',
);

/// The commands in a `process` message, as `ProcessResultRow.svelte` reads
/// them, one per `[BACKGROUND PROCESS COMPLETE - <process>]` header. Only a
/// header naming one of [processes], the message's own, starts a command:
/// the output under one is a program's, and may print lines just like it
/// (the web splits at any). Null unless the message is those commands, one
/// for each of [processes] in order, each with its record.
List<ServerWrittenRow>? _commands(String content, List<String> processes) {
  final headers = [
    for (final header in _commandHeader.allMatches(content))
      if (processes.contains(header.group(1)!.trim())) header,
  ];
  if (headers.length != processes.length ||
      headers.isEmpty ||
      content.substring(0, headers.first.start).trim().isNotEmpty) {
    return null;
  }
  final commands = <ServerWrittenRow>[];
  for (final (i, header) in headers.indexed) {
    if (header.group(1)!.trim() != processes[i]) return null;
    final end = i + 1 < headers.length ? headers[i + 1].start : content.length;
    final report = content.substring(header.end, end);
    final head = _commandHead.matchAsPrefix(report);
    if (head == null) return null;
    final records = _commandRecord.allMatches(report, head.end).toList();
    if (records.length != 1) return null;
    final record = records.single;
    final exitCode = record.group(2) ?? '';
    final outcome = record.group(1) == 'unknown'
        ? SubAgentOutcome.lost
        : exitCode == '0'
        ? SubAgentOutcome.finished
        : SubAgentOutcome.failed;
    commands.add(
      ServerWrittenRow(
        kind: ServerWrittenKind.process,
        outcome: outcome,
        title: report.substring(head.end, record.start).trim(),
        // A code it could not read (`None`) is not shown.
        exitCode:
            outcome == SubAgentOutcome.failed && _exitCode.hasMatch(exitCode)
            ? int.tryParse(exitCode)
            : null,
        // Past the line break after the marker, when there is one.
        body: report
            .substring(math.min(record.end + 1, report.length))
            .trimRight(),
      ),
    );
  }
  return commands;
}
