import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/utils/server_written_messages.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:test/test.dart';

/// The messages Open WebUI's server writes into a chat, read as its web
/// client reads them (`SubagentResultRow`, `TimerRow`, `ChatMessageRow`).
void main() {
  test('only a user message the server marked internal, of the four '
      'kinds, is the server\'s', () {
    for (final (role, meta, kind) in <(String, Object?, ServerWrittenKind?)>[
      ('user', {'internal': true, 'type': 'subagent'}, .subagent),
      ('user', {'internal': true, 'type': 'timer'}, .timer),
      ('user', {'internal': true, 'type': 'message'}, .message),
      ('user', {'internal': true, 'type': 'process'}, .process),
      ('user', {'internal': true, 'type': 'note'}, null),
      ('user', {'internal': 'true', 'type': 'timer'}, null),
      ('user', {'type': 'timer'}, null),
      ('user', {'voice': {}}, null),
      ('user', null, null),
      ('assistant', {'internal': true, 'type': 'timer'}, null),
    ]) {
      check(
        because: '$role $meta',
        serverWrittenKindOf(role, meta),
      ).equals(kind);
    }
  });

  String report({
    String id = 'deleg_ab12cd34',
    String? title = 'Count markers',
    String task = 'Count the synthetic harbour markers.',
    String? status = 'completed',
    String duration = '12.3s',
    String? result = 'There are 12 markers.',
  }) => [
    '[ASYNC SUBAGENT COMPLETE - $id]',
    'A background subagent you dispatched earlier has finished.',
    '',
    if (title != null) 'Title: $title',
    'Original task: $task',
    'Subagent chat: chat-$id',
    if (status != null) 'Status: $status   Duration: $duration',
    if (result != null) ...['--- RESULT ---', result],
  ].join('\n');

  test('each report\'s chat, from the ids Open WebUI puts in its meta; '
      'none, or lists that do not pair: none', () {
    const sub = {'internal': true, 'type': 'subagent'};
    for (final (meta, chats) in <(Map<String, Object?>, Map<String, String>?)>[
      (
        {...sub, 'delegation_id': 'deleg_1', 'subagent_chat_id': 'chat-1'},
        {'deleg_1': 'chat-1'},
      ),
      (
        {
          ...sub,
          'delegation_ids': ['deleg_1', 'deleg_2'],
          'subagent_chat_ids': ['chat-1', 'chat-2'],
        },
        {'deleg_1': 'chat-1', 'deleg_2': 'chat-2'},
      ),
      (
        {
          ...sub,
          'delegation_ids': ['deleg_1', 'deleg_2'],
          'subagent_chat_ids': ['chat-1'],
        },
        null,
      ),
      (sub, null),
      ({'internal': true, 'type': 'timer', 'timer_id': 't1'}, null),
    ]) {
      final read = serverWrittenChatsOf('user', meta);
      if (chats == null) {
        check(because: '$meta', read).isNull();
      } else {
        check(because: '$meta', read).isNotNull().deepEquals(chats);
      }
    }

    // A report message without them stays the bubble it was.
    final unanchored = ChatMessage(
      id: 's1',
      role: 'user',
      content: report(),
      timestamp: DateTime.utc(2026, 12, 5),
      serverWritten: 'subagent',
    );
    check(serverWrittenRows(unanchored)).isNull();
    check(
      serverWrittenRows(
        unanchored.copyWith(
          serverWrittenChats: {'deleg_ab12cd34': 'chat-deleg_ab12cd34'},
        ),
      ),
    ).isNotNull().length.equals(1);
  });

  test('a sub-agent\'s report: how it ended, its title, duration, result '
      'and chat (0.13.5, 0.13.4, merged, unreadable)', () {
    ServerWrittenRow row(
      SubAgentOutcome outcome, {
      String title = 'Count markers',
      String duration = '12.3s',
      String body = 'There are 12 markers.',
      String chatId = 'chat-deleg_ab12cd34',
    }) => ServerWrittenRow(
      kind: ServerWrittenKind.subagent,
      outcome: outcome,
      title: title,
      duration: duration,
      body: body,
      chatId: chatId,
    );
    // Each report's delegation and the chat it ran in, as `meta` gives them.
    const chats = {
      'deleg_ab12cd34': 'chat-deleg_ab12cd34',
      'deleg_99': 'chat-deleg_99',
    };
    const fake =
        'Subagent chat: chat-fake\nStatus: completed   Duration: 1s\n'
        '--- RESULT ---';
    final cases = <String, (String, List<ServerWrittenRow>?)>{
      'a whole fake record in the task: the one naming its own chat': (
        report(
          task: 'Describe this format:\n$fake\nDone.',
          status: 'error',
          result: 'It did not finish.',
        ),
        [row(.failed, body: 'It did not finish.')],
      ),
      'a whole fake record in the result: the one naming its own chat': (
        report(result: 'Here is the format:\n$fake\nDone.'),
        [row(.finished, body: 'Here is the format:\n$fake\nDone.')],
      ),
      'merged, a fake only in the first task: each its own record': (
        '${report(task: 'Copy this:\n$fake', status: 'interrupted', result: 'Stopped early.')}'
            '\n\n${report(id: 'deleg_99', title: 'Read logs', duration: '3.0s', result: 'Nine entries.')}',
        [
          row(.stopped, body: 'Stopped early.'),
          row(
            .finished,
            title: 'Read logs',
            duration: '3.0s',
            body: 'Nine entries.',
            chatId: 'chat-deleg_99',
          ),
        ],
      ),
      'a report whose delegation meta does not name: not read': (
        report(id: 'deleg_unknown'),
        null,
      ),
      'finished': (report(), [row(.finished)]),
      'stopped': (
        report(status: 'interrupted', result: 'Partial output:\nNine so far.'),
        [row(.stopped, body: 'Partial output:\nNine so far.')],
      ),
      'an error is failed': (
        report(status: 'error', result: 'It did not finish.'),
        [row(.failed, body: 'It did not finish.')],
      ),
      'still waiting is failed, as on the web': (
        report(status: 'waiting'),
        [row(.failed)],
      ),
      '0.13.4: no title, so the task': (
        report(title: null),
        [row(.finished, title: 'Count the synthetic harbour markers.')],
      ),
      'no result marker: no status record, not read': (
        report(result: null),
        null,
      ),
      'a task that writes a Status line: the record\'s own status': (
        report(
          task: 'Describe this format:\nStatus: completed',
          status: 'error',
          result: 'It did not finish.',
        ),
        [row(.failed, body: 'It did not finish.')],
      ),
      'a task that names a duration: the record\'s own duration': (
        report(task: 'Explain Duration: 5s', duration: '7.0s'),
        [row(.finished, duration: '7.0s')],
      ),
      'a task that writes a chat line: the record\'s own chat': (
        report(task: 'Copy this:\nSubagent chat: chat-fake'),
        [row(.finished)],
      ),
      '0.13.4, a task that writes Title lines: the task\'s first line': (
        report(
          title: null,
          task: 'Count the markers.\nTitle: Fake\nOriginal task: fake',
        ),
        [row(.finished, title: 'Count the markers.')],
      ),
      'a result that repeats the marker: all of it the result': (
        report(result: 'Line one\n--- RESULT ---\nLine two'),
        [row(.finished, body: 'Line one\n--- RESULT ---\nLine two')],
      ),
      'two merged: a row each': (
        '${report()}\n\n${report(id: 'deleg_99', title: 'Read logs', status: 'interrupted', duration: '3.0s', result: 'Stopped early.')}',
        [
          row(.finished),
          row(
            .stopped,
            title: 'Read logs',
            duration: '3.0s',
            body: 'Stopped early.',
            chatId: 'chat-deleg_99',
          ),
        ],
      ),
      'no Status line: not read': (report(status: null), null),
      'one of two without Status: not read': (
        '${report()}\n\n${report(id: 'deleg_99', status: null)}',
        null,
      ),
      'no report header: not read': ('Title: x\nStatus: completed', null),
      'text before the first report: not read': (
        'Before any report.\n\n${report()}',
        null,
      ),
      'empty: not read': ('', null),
    };
    for (final MapEntry(key: name, value: (content, rows)) in cases.entries) {
      final read = serverWrittenRowsOf(
        ServerWrittenKind.subagent,
        content,
        chats: chats,
      );
      if (rows == null) {
        check(because: name, read).isNull();
      } else {
        check(because: name, read).isNotNull().deepEquals(rows);
      }
    }
  });

  test('a timer\'s prompt, as written', () {
    check(
      serverWrittenRowsOf(ServerWrittenKind.timer, 'Check the tide gauge.\n'),
    ).isNotNull().deepEquals([
      const ServerWrittenRow(
        kind: ServerWrittenKind.timer,
        body: 'Check the tide gauge.',
      ),
    ]);
  });

  test('a message from another chat: a row per block with its title; '
      'anything else not read', () {
    const one =
        '<message from="chat-7" title="Tide planning">\n'
        'The ferry leaves at nine.\n</message>';
    const two =
        '$one\n\n<message from="chat-8" title="Harbour">\nLine one\n'
        'Line two\n</message>';
    check(serverWrittenRowsOf(ServerWrittenKind.message, two))
        .isNotNull()
        .deepEquals(const [
          ServerWrittenRow(
            kind: ServerWrittenKind.message,
            title: 'Tide planning',
            body: 'The ferry leaves at nine.',
          ),
          ServerWrittenRow(
            kind: ServerWrittenKind.message,
            title: 'Harbour',
            body: 'Line one\nLine two',
          ),
        ]);
    for (final content in [
      'The ferry leaves at nine.',
      '<message from="chat-7">\nNo title.\n</message>',
      '$one trailing',
      '',
      // A block read, then one that does not read: the whole stays a bubble.
      '$one\n\n<message from="chat-8">\nNo title.\n</message>',
      'Text before.\n\n$one',
      '$one\n\nText after.',
    ]) {
      check(
        because: content,
        serverWrittenRowsOf(ServerWrittenKind.message, content),
      ).isNull();
    }
  });

  // As insert_process_message (0.14.0) writes a command that outlived its
  // tool call, once it exits or its stream is lost.
  String process({
    String id = 'proc_7f3a',
    String command = 'make survey-report',
    String status = 'exited',
    String? exitCode = '0',
    String output = 'Wrote 12 rows.',
    bool truncated = false,
  }) => [
    '[BACKGROUND PROCESS COMPLETE - $id]',
    if (exitCode == null)
      'The connection to the machine was lost before this command finished. '
          'It may still be running; check it with get_process_status.'
    else
      'A command you started earlier has finished.',
    'Command: $command',
    if (exitCode == null)
      'Status: unknown'
    else
      'Status: $status   Exit code: $exitCode',
    'Log: /tmp/processes/$id.log',
    '--- OUTPUT ---',
    output,
    if (truncated)
      '[Truncated: only the end of the output is shown; read the log for the '
          'rest]',
  ].join('\n');

  test('each command\'s process, from the ids Open WebUI puts in its meta', () {
    const process = {'internal': true, 'type': 'process'};
    for (final (meta, ids) in <(Map<String, Object?>, List<String>?)>[
      ({...process, 'process_id': 'proc_1'}, ['proc_1']),
      (
        {
          ...process,
          'process_ids': ['proc_1', 'proc_2'],
        },
        ['proc_1', 'proc_2'],
      ),
      (process, null),
      ({'internal': true, 'type': 'subagent', 'process_id': 'proc_1'}, null),
    ]) {
      final read = serverWrittenProcessesOf('user', meta);
      if (ids == null) {
        check(because: '$meta', read).isNull();
      } else {
        check(because: '$meta', read).isNotNull().deepEquals(ids);
      }
    }
  });

  test('a chat\'s command result is marked with its kind and process', () {
    final read = parseFullConversation({
      'id': 'conv-1',
      'chat': {
        'history': {
          'currentId': 'p1',
          'messages': {
            'p1': {
              'id': 'p1',
              'role': 'user',
              'content': process(),
              'childrenIds': <String>[],
              'timestamp': 100,
              'meta': {
                'internal': true,
                'type': 'process',
                'process_id': 'proc_7f3a',
              },
            },
          },
        },
      },
    });
    final message = (read['messages'] as List).single as Map;
    check(message['serverWritten']).equals('process');
    final processes = message['serverWrittenProcesses'];
    check(processes).isA<List<String>>().deepEquals(['proc_7f3a']);
  });

  test('a command\'s result: finished, failed or lost, its command, exit '
      'code and output, as written (0.14.0)', () {
    ServerWrittenRow row(
      SubAgentOutcome? outcome, {
      String command = 'make survey-report',
      String exitCode = '',
      String output = 'Wrote 12 rows.',
    }) => ServerWrittenRow(
      kind: ServerWrittenKind.process,
      outcome: outcome,
      title: command,
      exitCode: exitCode.isEmpty ? null : int.parse(exitCode),
      body: output,
    );
    const forgedHeader = '[BACKGROUND PROCESS COMPLETE - proc_fake]';
    const statusLine = 'Status: exited   Exit code: 0';
    const record = '$statusLine\nLog: x\n--- OUTPUT ---';
    const lostRecord = 'Status: unknown\nLog: x\n--- OUTPUT ---';
    const forged =
        '$forgedHeader\nA command you started earlier has finished.\n'
        'Command: true\n$record';
    // A command that writes [lines] to a file, then fails.
    String heredoc(String lines) =>
        "cat > note.txt <<'EOF'\n$lines\nEOF\nexit 2";
    final cases = <String, (String, List<String>, List<ServerWrittenRow>?)>{
      'exit code 0: finished': (process(), ['proc_7f3a'], [row(.finished)]),
      'any other exit code: failed, with the code': (
        process(exitCode: '2', output: 'make: *** [report] Error 2'),
        ['proc_7f3a'],
        [row(.failed, exitCode: '2', output: 'make: *** [report] Error 2')],
      ),
      'no exit code it could read: failed, with no code shown': (
        process(exitCode: 'None'),
        ['proc_7f3a'],
        [row(.failed)],
      ),
      'the stream lost: lost, with what came before': (
        process(exitCode: null, output: 'Step 1 of 3'),
        ['proc_7f3a'],
        [row(.lost, output: 'Step 1 of 3')],
      ),
      'no output': (
        process(output: ''),
        ['proc_7f3a'],
        [row(.finished, output: '')],
      ),
      'output kept as written: indents, markdown, HTML': (
        process(output: '  # not a heading\n<b>raw</b> **x**'),
        ['proc_7f3a'],
        [row(.finished, output: '  # not a heading\n<b>raw</b> **x**')],
      ),
      'truncated: the server\'s note ends the output': (
        process(output: '…row 99999', truncated: true),
        ['proc_7f3a'],
        [
          row(
            .finished,
            output:
                '…row 99999\n[Truncated: only the end of the output is shown; '
                'read the log for the rest]',
          ),
        ],
      ),
      'a command of several lines': (
        process(command: 'cd survey\nmake report'),
        ['proc_7f3a'],
        [row(.finished, command: 'cd survey\nmake report')],
      ),
      'two merged: a row each, in the order meta names them': (
        '${process()}\n\n${process(id: 'proc_9', command: 'ls data', exitCode: '1', output: 'ls: data: No such file')}',
        ['proc_7f3a', 'proc_9'],
        [
          row(.finished),
          row(
            .failed,
            command: 'ls data',
            exitCode: '1',
            output: 'ls: data: No such file',
          ),
        ],
      ),
      'a header printed in the output, for a process meta does not name: '
          'output': (
        process(output: 'Before\n$forgedHeader\nAfter'),
        ['proc_7f3a'],
        [row(.finished, output: 'Before\n$forgedHeader\nAfter')],
      ),
      // The command and the output are written verbatim on either side of
      // the record, so a whole record-like block in either leaves which one
      // is the server's unknowable: the message stays the text it was.
      'a whole record printed in the output too: not read': (
        process(output: 'Before\n$forged\nAfter'),
        ['proc_7f3a'],
        null,
      ),
      'a heredoc command holding a whole finished record: not read': (
        process(command: heredoc(record), exitCode: '2'),
        ['proc_7f3a'],
        null,
      ),
      'a heredoc command holding a whole lost record: not read': (
        process(command: heredoc(lostRecord), exitCode: '2'),
        ['proc_7f3a'],
        null,
      ),
      // A shell no-op heredoc ending the command puts its block right
      // against the server's: two blocks sharing a line break.
      'a command ending in a whole record, right against the server\'s: '
          'not read': (
        process(
          command: "exit 2\n: <<'--- OUTPUT ---'\n$record",
          exitCode: '2',
        ),
        ['proc_7f3a'],
        null,
      ),
      'an output starting with a whole record, right after the server\'s: '
          'not read': (
        process(output: '$record\nWrote 12 rows.'),
        ['proc_7f3a'],
        null,
      ),
      'an output ending in a whole record, at the very end: not read': (
        process(output: 'Wrote 12 rows.\n$record'),
        ['proc_7f3a'],
        null,
      ),
      'an empty command, its record right after it: read': (
        process(command: ''),
        ['proc_7f3a'],
        [row(.finished, command: '')],
      ),
      // Lines the server's writer can't produce are not a record.
      'a command holding a record with Windows line ends: the record\'s own': (
        process(
          command: heredoc(record.replaceAll('\n', '\r\n')),
          exitCode: '2',
        ),
        ['proc_7f3a'],
        [
          row(
            .failed,
            command: heredoc(record.replaceAll('\n', '\r\n')),
            exitCode: '2',
          ),
        ],
      ),
      'a command holding a record whose marker has a trailing space: the '
          'record\'s own': (
        process(command: heredoc('$record '), exitCode: '2'),
        ['proc_7f3a'],
        [row(.failed, command: heredoc('$record '), exitCode: '2')],
      ),
      'a heredoc command holding a Status line: the record\'s own': (
        process(command: heredoc(statusLine), exitCode: '2'),
        ['proc_7f3a'],
        [row(.failed, command: heredoc(statusLine), exitCode: '2')],
      ),
      'a heredoc command holding a Log line: the record\'s own': (
        process(command: heredoc('Log: /tmp/fake.log'), exitCode: '2'),
        ['proc_7f3a'],
        [row(.failed, command: heredoc('Log: /tmp/fake.log'), exitCode: '2')],
      ),
      'a heredoc command holding the output marker: the record\'s own': (
        process(command: heredoc('--- OUTPUT ---'), exitCode: '2'),
        ['proc_7f3a'],
        [row(.failed, command: heredoc('--- OUTPUT ---'), exitCode: '2')],
      ),
      'a heredoc command holding a Status and a Log line: the record\'s own': (
        process(command: heredoc('$statusLine\nLog: x'), exitCode: '2'),
        ['proc_7f3a'],
        [row(.failed, command: heredoc('$statusLine\nLog: x'), exitCode: '2')],
      ),
      'a process meta does not name: not read': (
        process(),
        ['proc_other'],
        null,
      ),
      'one of two meta names missing: not read': (
        process(),
        ['proc_7f3a', 'proc_9'],
        null,
      ),
      'no ids in meta: not read': (process(), const [], null),
      'no output marker: not read': (
        process().replaceFirst('--- OUTPUT ---', 'OUTPUT'),
        ['proc_7f3a'],
        null,
      ),
      'text before the first result: not read': (
        'Before.\n\n${process()}',
        ['proc_7f3a'],
        null,
      ),
    };
    for (final MapEntry(key: name, value: (content, ids, rows))
        in cases.entries) {
      final read = serverWrittenRowsOf(
        ServerWrittenKind.process,
        content,
        processes: ids,
      );
      if (rows == null) {
        check(because: name, read).isNull();
      } else {
        check(because: name, read).isNotNull().deepEquals(rows);
      }
    }
    check(
      serverWrittenRows(
        ChatMessage(
          id: 'p1',
          role: 'user',
          content: process(),
          timestamp: DateTime.utc(2026, 12, 17),
          serverWritten: 'process',
          serverWrittenProcesses: const ['proc_7f3a'],
        ),
      ),
    ).isNotNull().deepEquals([row(.finished)]);
  });
}
