@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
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
    duration: '2',
    body: 'make: *** [report] Error 2',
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
  /// answer to it, a timer and the answer to it, then a command's result
  /// with no answer yet, pulled here.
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
      ])
        m['id'] as String: m,
    };
    final chat = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    chat['history'] = <String, dynamic>{
      'currentId': 'p1',
      'messages': messages,
    };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
  }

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

    // Read Aloud on the row reads the whole answer; the first reply alone
    // is still its own words.
    check((await chats.answerFor(chatId, 'a3')).content).equals(
      'Started a sub-agent.\n\nNine markers so far.\n\nThe gauge reads 2.1 m.',
    );
    check((await chats.answerFor(chatId, 'a1')).content)
        .equals('Started a sub-agent.');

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
}
