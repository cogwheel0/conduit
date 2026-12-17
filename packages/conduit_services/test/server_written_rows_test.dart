@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// The messages Open WebUI's server writes into a chat (a sub-agent's
/// report, a fired timer, a command's result), as a window reads them: rows
/// on the message, in the chat and in its tree.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AccountsService accounts;
  late AuthService auth;
  late ChatsService chats;

  const chatId = 'chat-harbour';
  const subChatId = 'chat-sub-1';
  const report =
      '[ASYNC SUBAGENT COMPLETE - deleg_ab12cd34]\n'
      'A background subagent you dispatched earlier has finished.\n\n'
      'Title: Count markers\n'
      'Original task: Count the synthetic harbour markers.\n'
      'Subagent chat: $subChatId\n'
      'Status: interrupted   Duration: 3.0s\n'
      '--- RESULT ---\n'
      'Nine so far.';
  const reportRow = ServerWrittenRowDto(
    kind: ServerWrittenKind.subagent,
    outcome: SubAgentOutcome.stopped,
    title: 'Count markers',
    duration: '3.0s',
    body: 'Nine so far.',
    chatId: subChatId,
  );
  const timerRow = ServerWrittenRowDto(
    kind: ServerWrittenKind.timer,
    body: 'Check the tide gauge.',
  );
  const command =
      '[BACKGROUND PROCESS COMPLETE - proc_7f3a]\n'
      'A command you started earlier has finished.\n'
      'Command: make survey-report\n'
      'Status: exited   Exit code: 2\n'
      'Log: /tmp/processes/proc_7f3a.log\n'
      '--- OUTPUT ---\n'
      'make: *** [report] Error 2';
  const commandRow = ServerWrittenRowDto(
    kind: ServerWrittenKind.process,
    outcome: SubAgentOutcome.failed,
    title: 'make survey-report',
    body: 'make: *** [report] Error 2',
    exitCode: 2,
  );
  const lost =
      '[BACKGROUND PROCESS COMPLETE - proc_9b1c]\n'
      'A command you started earlier has finished.\n'
      'Command: tail -f survey.log\n'
      'Status: unknown\n'
      'Log: /tmp/processes/proc_9b1c.log\n'
      '--- OUTPUT ---\n'
      'Step 1 of 3';
  const lostRow = ServerWrittenRowDto(
    kind: ServerWrittenKind.process,
    outcome: SubAgentOutcome.lost,
    title: 'tail -f survey.log',
    body: 'Step 1 of 3',
  );
  // A report whose delegation the message's meta pairs with no chat: no row
  // can be drawn from it, and it is still the server's.
  const unpaired =
      '[ASYNC SUBAGENT COMPLETE - deleg_ffff0000]\n'
      'Title: Count buoys\n'
      'Original task: Count the buoys.\n'
      'Subagent chat: chat-sub-9\n'
      'Status: completed   Duration: 1.0s\n'
      '--- RESULT ---\n'
      'Four buoys.';

  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('server-written-rows');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['kiln-model'];
    final events = EventBus();
    final turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    accounts = AccountsService(runtime.container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    chats = ChatsService(runtime.container, events: events, pause: (_) async {})
      ..turns = turns;
    addTearDown(chats.dispose);
  });

  Future<void> signIn() async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Harbour', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final id = (await accounts.list()).activeAccountId!;
    final done = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !done.isCompleted) done.complete();
      },
      fireImmediately: true,
    );
    await done.future;
    watch.close();
  }

  Map<String, dynamic> msg(
    String id,
    String? parent,
    String role,
    String content, {
    Map<String, dynamic>? meta,
  }) => <String, dynamic>{
    'id': id,
    'parentId': parent,
    'childrenIds': <String>[],
    'role': role,
    'content': content,
    'timestamp': 1764000000,
    if (role == 'assistant') ...{'model': 'kiln-model', 'done': true},
    'meta': ?meta,
  };

  /// A chat with a question, its answer, a sub-agent's report and the
  /// answer to it, a timer and the answer to it, a command's result and the
  /// answer to it, then a lost command's and a report no row reads, with no
  /// answer yet, pulled here.
  Future<void> chatWithReports() async {
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Harbour count');
    final messages = <String, dynamic>{
      for (final m in [
        msg('q1', null, 'user', 'Count the markers in the background.'),
        msg('a1', 'q1', 'assistant', 'Started a sub-agent.'),
        msg(
          's1',
          'a1',
          'user',
          report,
          meta: {
            'internal': true,
            'type': 'subagent',
            'delegation_id': 'deleg_ab12cd34',
            'subagent_chat_id': subChatId,
          },
        ),
        msg('a2', 's1', 'assistant', 'Nine markers so far.'),
        msg(
          't1',
          'a2',
          'user',
          'Check the tide gauge.',
          meta: {'internal': true, 'type': 'timer'},
        ),
        msg('a3', 't1', 'assistant', 'The gauge reads 2.1 m.'),
        msg(
          'p1',
          'a3',
          'user',
          command,
          meta: {
            'internal': true,
            'type': 'process',
            'process_id': 'proc_7f3a',
          },
        ),
        msg('a4', 'p1', 'assistant', 'The report failed to build.'),
        msg(
          'p2',
          'a4',
          'user',
          lost,
          meta: {
            'internal': true,
            'type': 'process',
            'process_id': 'proc_9b1c',
          },
        ),
        msg(
          'x1',
          'p2',
          'user',
          unpaired,
          meta: {'internal': true, 'type': 'subagent'},
        ),
      ])
        m['id'] as String: m,
    };
    final chat = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    chat['history'] = <String, dynamic>{
      'currentId': 'x1',
      'messages': messages,
    };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
  }

  test('a message the server wrote carries its rows, in the chat and in its '
      'tree; every other message carries none', () async {
    await signIn();
    await chatWithReports();

    final detail = (await chats.get(chatId))!;
    check({for (final m in detail.messages) m.id: m.serverRows}).deepEquals({
      'q1': const <ServerWrittenRowDto>[],
      'a1': const <ServerWrittenRowDto>[],
      's1': const [reportRow],
      'a2': const <ServerWrittenRowDto>[],
      't1': const [timerRow],
      'a3': const <ServerWrittenRowDto>[],
      'p1': const [commandRow],
      'a4': const <ServerWrittenRowDto>[],
      'p2': const [lostRow],
      'x1': const <ServerWrittenRowDto>[],
    });
    // Each the server wrote says so, rows or none.
    check({
      for (final m in detail.messages)
        if (m.serverWritten case final kind?) m.id: kind,
    }).deepEquals({
      's1': ServerWrittenKind.subagent,
      't1': ServerWrittenKind.timer,
      'p1': ServerWrittenKind.process,
      'p2': ServerWrittenKind.process,
      'x1': ServerWrittenKind.subagent,
    });
    check(detail.readOnly).isFalse();

    final tree = await chats.tree(chatId);
    check({for (final node in tree.nodes) node.id: node.serverRows})
        .deepEquals({
          'q1': const <ServerWrittenRowDto>[],
          'a1': const <ServerWrittenRowDto>[],
          's1': const [reportRow],
          'a2': const <ServerWrittenRowDto>[],
          't1': const [timerRow],
          'a3': const <ServerWrittenRowDto>[],
          'p1': const [commandRow],
          'a4': const <ServerWrittenRowDto>[],
          'p2': const [lostRow],
          'x1': const <ServerWrittenRowDto>[],
        });
  });

  test("a sub-agent's own chat, which its row's Thread opens, is read "
      'read-only and is never listed or stored', () async {
    await signIn();
    owui.chats.seed(subChatId, userId: 'user-ada', title: 'Count markers');
    final row = owui.chats.stored[subChatId]!;
    // As insert_new_chat's internal_meta marks it.
    row['meta'] = <String, dynamic>{
      'internal': true,
      'type': 'subagent',
      'parent_chat_id': chatId,
      'delegation_id': 'deleg_ab12cd34',
    };
    (row['chat'] as Map<String, dynamic>)['history'] = <String, dynamic>{
      'currentId': 'sa1',
      'messages': {
        for (final m in [
          msg('sq1', null, 'user', 'Count the synthetic harbour markers.'),
          msg('sa1', 'sq1', 'assistant', 'Nine so far.'),
        ])
          m['id'] as String: m,
      },
    };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .requestPull(reason: 'test');

    final detail = (await chats.get(subChatId))!;
    check(detail.messages.map((m) => m.content))
        .deepEquals(['Count the synthetic harbour markers.', 'Nine so far.']);
    check(detail.readOnly).isTrue();
    check((await chats.list()).chats.map((c) => c.id))
        .not((it) => it.contains(subChatId));
    final db = runtime.container.read(appDatabaseProvider)!;
    check(await db.chatsDao.getChat(subChatId)).isNull();
    check(await db.messagesDao.getForChat(subChatId)).isEmpty();
  });
}
