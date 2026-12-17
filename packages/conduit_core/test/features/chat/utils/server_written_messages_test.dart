import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/utils/server_written_messages.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

/// The messages Open WebUI's server writes into a chat, read as its web
/// client reads them (`SubagentResultRow`, `TimerRow`, `ChatMessageRow`).
void main() {
  test('only a user message the server marked internal, of the three '
      'kinds, is the server\'s', () {
    for (final (role, meta, kind) in <(String, Object?, ServerWrittenKind?)>[
      ('user', {'internal': true, 'type': 'subagent'}, .subagent),
      ('user', {'internal': true, 'type': 'timer'}, .timer),
      ('user', {'internal': true, 'type': 'message'}, .message),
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
}
