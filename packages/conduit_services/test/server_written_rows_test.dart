@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/openwebui_ran_out_questions.dart';
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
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
  late TurnsService turns;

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
    turns = TurnsService(runtime.container, events);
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

  const started = '<think>Which markers?</think>\nStarted a sub-agent.';

  /// A chat with a question, its answer, a sub-agent's report and the
  /// answer to it, a timer and the answer to it, then a command's result
  /// with no answer yet, pulled here.
  Future<void> chatWithReports({String current = 'p1'}) async {
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Harbour count');
    final messages = <String, dynamic>{
      for (final m in [
        msg('q1', null, 'user', 'Count the markers in the background.'),
        msg('a1', 'q1', 'assistant', started),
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
      ])
        m['id'] as String: m,
    };
    final chat = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    chat['history'] = <String, dynamic>{
      'currentId': current,
      'messages': messages,
    };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
  }

  test('an answer whose question ran out on this device says so, from an '
      'earlier run, too', () async {
    await signIn();
    await chatWithReports();
    // Kept by an earlier run: nothing has read it yet.
    await runtime.container
        .read(appDatabaseProvider)!
        .syncMetaDao
        .keepRanOutQuestion(chatId, 'a2');
    Future<List<String>> ranOut() async => [
      for (final message in (await chats.get(chatId))!.messages)
        if (message.questionRanOut) message.id,
    ];
    check(await ranOut()).deepEquals(['a2']);
    await runtime.container
        .read(openWebUiRanOutQuestionsProvider.notifier)
        .note(chatId, 'a1');
    check(await ranOut()).deepEquals(['a1', 'a2']);
  });

  test('an answer that grows past its first reply has its row moved to the '
      'last part, and the first reply read again owns none', () async {
    await signIn();
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Harbour count');
    final chat = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    Future<Map<String, List<String>?>> read(
      List<Map<String, dynamic>> rows,
    ) async {
      chat['history'] = <String, dynamic>{
        'currentId': rows.last['id'],
        'messages': {for (final m in rows) m['id'] as String: m},
      };
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
      final detail = (await chats.get(chatId))!;
      return {for (final m in detail.messages) m.id: m.answerParts};
    }

    final first = [
      msg('q1', null, 'user', 'Count the markers in the background.'),
      msg('a1', 'q1', 'assistant', 'Started a sub-agent.'),
    ];
    check(await read(first)).deepEquals({
      'q1': null,
      'a1': ['a1'],
    });
    check(
      await read([
        ...first,
        msg(
          's1',
          'a1',
          'user',
          report,
          meta: {'internal': true, 'type': 'subagent'},
        ),
        msg('a2', 's1', 'assistant', 'Nine markers so far.'),
      ]),
    ).deepEquals({
      'q1': null,
      'a1': null,
      's1': null,
      'a2': ['a1', 'a2'],
    });
  });

  test('Read Aloud reads the parts the row acts on, however the models are '
      'named', () async {
    // One model goes by the other's id: the row's model names resolve
    // through the catalog's lookup, which Read Aloud resolves the same way.
    owui.models = const <String>['x', 'y'];
    owui.modelNames = const <String, String>{'x': 'Y', 'y': 'x'};
    await signIn();
    await runtime.container.read(modelsProvider.future);
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Harbour count');
    final chat = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    chat['history'] = <String, dynamic>{
      'currentId': 'a2',
      'messages': {
        for (final m in [
          msg('q1', null, 'user', 'Count the markers.'),
          {...msg('a1', 'q1', 'assistant', 'Started.'), 'model': 'x'},
          {...msg('a2', 'a1', 'assistant', 'Nine so far.'), 'model': 'y'},
        ])
          m['id'] as String: m,
      },
    };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
    final detail = (await chats.get(chatId))!;
    check(detail.messages.last.answerParts)
        .isNotNull()
        .deepEquals(['a1', 'a2']);
    check((await chats.answerFor(chatId, 'a2')).content)
        .equals('Started.\n\nNine so far.');
  });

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
    });
    check(detail.readOnly).isFalse();

    // One answer: its row is the last reply's, and acts on every reply;
    // the question, the server's rows and the earlier replies own none.
    check({for (final m in detail.messages) m.id: m.answerParts}).deepEquals({
      'q1': null,
      'a1': null,
      's1': null,
      'a2': null,
      't1': null,
      'a3': ['a1', 'a2', 'a3'],
      'p1': null,
    });
    // The thinking is the first reply's, and the row's to copy.
    check([
      for (final m in detail.messages)
        if (m.answer?.footerActions.any((a) => a.id == 'copy-with-thinking') ??
            false)
          m.id,
    ]).deepEquals(['a1', 'a3']);
    // Each reply is written again from itself: it answers the server's.
    check([for (final m in detail.messages) ?m.regenerateFrom]).isEmpty();

    // Read Aloud on the row reads the whole answer; the first reply alone
    // is still its own words.
    check((await chats.answerFor(chatId, 'a3')).content)
        .equals('$started\n\nNine markers so far.\n\nThe gauge reads 2.1 m.');
    check((await chats.answerFor(chatId, 'a1')).content).equals(started);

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
        });
  });

  test("a lost command, and a report no row reads, are the server's and "
      'stay inside the answer they sit in', () async {
    await signIn();
    const buoys = 'chat-buoys';
    owui.chats.seed(buoys, userId: 'user-ada', title: 'Buoy count');
    const lost =
        '[BACKGROUND PROCESS COMPLETE - proc_9b1c]\n'
        'A command you started earlier has finished.\n'
        'Command: tail -f survey.log\n'
        'Status: unknown\n'
        'Log: /tmp/processes/proc_9b1c.log\n'
        '--- OUTPUT ---\n'
        'Step 1 of 3';
    // Its delegation is paired with no chat in the message's meta: no row
    // can be drawn from it.
    const unpaired =
        '[ASYNC SUBAGENT COMPLETE - deleg_ffff0000]\n'
        'Title: Count buoys\n'
        'Original task: Count the buoys.\n'
        'Subagent chat: chat-sub-9\n'
        'Status: completed   Duration: 1.0s\n'
        '--- RESULT ---\n'
        'Four buoys.';
    final chat = owui.chats.stored[buoys]!['chat'] as Map<String, dynamic>;
    chat['history'] = <String, dynamic>{
      'currentId': 'b3',
      'messages': {
        for (final m in [
          msg(
            'bq',
            null,
            'user',
            'Count the buoys.\n@@@VIZ-START\n<svg></svg>\n@@@VIZ-END',
          ),
          msg('b1', 'bq', 'assistant', 'Started a command.'),
          msg(
            'bp',
            'b1',
            'user',
            lost,
            meta: {
              'internal': true,
              'type': 'process',
              'process_id': 'proc_9b1c',
            },
          ),
          msg('b2', 'bp', 'assistant', 'The log stopped; started a sub-agent.'),
          msg(
            'bx',
            'b2',
            'user',
            unpaired,
            meta: {'internal': true, 'type': 'subagent'},
          ),
          msg(
            'b3',
            'bx',
            'assistant',
            'Four<details type="reasoning" done="true">\n'
                '<summary>Thought</summary>\nTwo and two.\n</details>\n'
                'buoys.\n@@@VIZ-START\n<svg></svg>\n@@@VIZ-END',
          ),
        ])
          m['id'] as String: m,
      },
    };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(buoys);

    final detail = (await chats.get(buoys))!;
    check({for (final m in detail.messages) m.id: m.serverRows}).deepEquals({
      'bq': const <ServerWrittenRowDto>[],
      'b1': const <ServerWrittenRowDto>[],
      'bp': const [
        ServerWrittenRowDto(
          kind: ServerWrittenKind.process,
          outcome: SubAgentOutcome.lost,
          title: 'tail -f survey.log',
          body: 'Step 1 of 3',
        ),
      ],
      'b2': const <ServerWrittenRowDto>[],
      'bx': const <ServerWrittenRowDto>[],
      'b3': const <ServerWrittenRowDto>[],
    });
    // Each the server wrote says so, rows or none.
    check({for (final m in detail.messages) m.id: ?m.serverWritten}).deepEquals(
      {'bp': ServerWrittenKind.process, 'bx': ServerWrittenKind.subagent},
    );
    // And in its tree, which the Mac's Branches reads.
    final tree = await chats.tree(buoys);
    check({for (final n in tree.nodes) n.id: ?n.serverWritten}).deepEquals({
      'bp': ServerWrittenKind.process,
      'bx': ServerWrittenKind.subagent,
    });
    // Its lines are the words alone, without what the model thought or the source
    // of a drawing.
    check(tree.nodes.singleWhere((n) => n.id == 'b3').preview)
        .equals('Four buoys.');
    // A question is as it was typed.
    check(tree.nodes.singleWhere((n) => n.id == 'bq').preview)
        .equals('Count the buoys. @@@VIZ-START <svg></svg> @@@VIZ-END');
    // One answer, its row on the last reply.
    check({for (final m in detail.messages) m.id: m.answerParts}).deepEquals({
      'bq': null,
      'b1': null,
      'bp': null,
      'b2': null,
      'bx': null,
      'b3': ['b1', 'b2', 'b3'],
    });
  });

  test('the reply to a message the server wrote is written again under it, '
      'and everything above stays', () async {
    await signIn();
    await runtime.container.read(modelsProvider.future);
    await chatWithReports(current: 'a3');

    final again = await turns.regenerate(
      const RegenerateTurn(chatId: chatId, messageId: 'a3'),
    );
    await turns.settled(chatId);

    final asked = owui.chats.completions.single;
    check(asked['parent_id']).equals('a2');
    check((asked['user_message'] as Map)['id']).equals('t1');
    final shown = (await chats.get(chatId))!.messages;
    check([for (final m in shown) m.id])
        .deepEquals(['q1', 'a1', 's1', 'a2', 't1', again.assistantMessageId]);
    check(shown[4].serverWritten).equals(ServerWrittenKind.timer);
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
    // Pulled by name, as an open asks for it: read, never stored.
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(subChatId);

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
