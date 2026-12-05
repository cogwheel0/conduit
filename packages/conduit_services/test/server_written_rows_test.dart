@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// The messages Open WebUI's server writes into a chat (a sub-agent's
/// report, a fired timer), as a window reads them: rows on the message,
/// in the chat and in its tree; and a sub-agent's own chat, opened from
/// its report, read-only and in no list.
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

  /// A chat with a question, its answer, a sub-agent's report and the
  /// answer to it, then a timer with no answer yet, pulled here.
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
          meta: {'internal': true, 'type': 'subagent'},
        ),
        msg('a2', 's1', 'assistant', 'Nine markers so far.'),
        msg(
          't1',
          'a2',
          'user',
          'Check the tide gauge.',
          meta: {'internal': true, 'type': 'timer'},
        ),
      ])
        m['id'] as String: m,
    };
    final chat = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    chat['history'] = <String, dynamic>{
      'currentId': 't1',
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
    });
    check(detail.readOnly).isFalse();
    check(detail.internal).isFalse();

    final tree = await chats.tree(chatId);
    check({for (final node in tree.nodes) node.id: node.serverRows})
        .deepEquals({
          'q1': const <ServerWrittenRowDto>[],
          'a1': const <ServerWrittenRowDto>[],
          's1': const [reportRow],
          'a2': const <ServerWrittenRowDto>[],
          't1': const [timerRow],
        });
  });

  test('a sub-agent\'s chat, opened from its report, is read from the server '
      'read-only and joins no list', () async {
    await signIn();
    await chatWithReports();
    owui.chats.seed(subChatId, userId: 'user-ada', title: 'Count markers');
    owui.chats.stored[subChatId]!['meta'] = <String, dynamic>{
      'internal': true,
      'parent_chat_id': chatId,
    };
    final sub = owui.chats.stored[subChatId]!['chat'] as Map<String, dynamic>;
    sub['history'] = <String, dynamic>{
      'currentId': 'sq',
      'messages': <String, dynamic>{
        'sq': msg('sq', null, 'user', 'Count the synthetic harbour markers.'),
      },
    };

    final detail = (await chats.get(subChatId))!;

    check(detail.messages.single.content)
        .equals('Count the synthetic harbour markers.');
    check(detail.readOnly).isTrue();
    check(detail.internal).isTrue();
    check(detail.summary.readOnly).isTrue();
    final listed = await chats.list();
    check(listed.chats.map((c) => c.id)).not((ids) => ids.contains(subChatId));
  });

  test('a sub-agent\'s chat offers nothing that changes it, and every call '
      'that would change it is refused, whatever a window sends', () async {
    await signIn();
    owui.contextCompaction = true;
    owui.chats.seed(subChatId, userId: 'user-ada', title: 'Count markers');
    owui.chats.stored[subChatId]!['meta'] = <String, dynamic>{'internal': true};
    final sub = owui.chats.stored[subChatId]!['chat'] as Map<String, dynamic>;
    sub['history'] = <String, dynamic>{
      'currentId': 'sa',
      'messages': <String, dynamic>{
        'sq': msg('sq', null, 'user', 'Count the synthetic harbour markers.'),
        'sa': msg('sa', 'sq', 'assistant', 'There are 12 markers.'),
      },
    };
    (sub['history']['messages']['sq'] as Map)['childrenIds'] = ['sa'];
    final stored = jsonEncode(owui.chats.stored[subChatId]);

    final detail = (await chats.get(subChatId))!;
    final a = detail.abilities;
    final m = detail.summary.menu;
    check(
      {
        'fork': a.fork,
        'merge': a.merge,
        'branch': a.branch,
        'deleteMessages': a.deleteMessages,
        'markUnread': a.markUnread,
        'generateTitle': a.generateTitle,
        'share': a.share,
        'compare': a.compare,
        'stopAnswer': a.stopAnswer,
        'continueResponse': a.continueResponse,
        'compact': a.compact,
        'menu.share': m.share,
        'menu.duplicate': m.duplicate,
        'menu.move': m.move,
        'menu.markUnread': m.markUnread,
        'menu.generateTitle': m.generateTitle,
        'menu.tags': m.tags,
      }.entries.where((e) => e.value).map((e) => e.key),
    ).isEmpty();

    const id = subChatId;
    final calls = <String, Future<Object?> Function()>{
      'chats.addTag': () =>
          chats.addTag(const ChatTagEdit(chatId: id, name: 'harbour')),
      'chats.removeTag': () =>
          chats.removeTag(const ChatTagEdit(chatId: id, name: 'harbour')),
      'chats.rename': () => chats.rename(id, 'Renamed'),
      'chats.setPinned': () => chats.setPinned(id, value: true),
      'chats.setArchived': () => chats.setArchived(id, value: true),
      'chats.delete': () => chats.delete(id),
      'chats.bulk': () => chats.bulk(
        const BulkChats(chatIds: [id], action: BulkChatAction.delete),
      ),
      'chats.setCurrent': () =>
          chats.setCurrent(const ChatCurrent(chatId: id, messageId: 'sq')),
      'chats.editAnswer': () => chats.editAnswer(
        const EditAnswer(chatId: id, messageId: 'sa', text: 'Eleven.'),
      ),
      'chats.addPair': () => chats.addPair(
        const AddMessagePair(chatId: id, text: 'Hi', model: 'kiln-model'),
      ),
      'chats.generateTitle': () => chats.generateTitle(id),
      'chats.compact': () =>
          chats.compact(const CompactChat(chatId: id, modelId: 'kiln-model')),
      'chats.markUnread': () => chats.markUnread(const MarkUnread(chatId: id)),
      'chats.setSystemPrompt': () => chats.setSystemPrompt(
        const ChatSystemPrompt(chatId: id, prompt: 'Be brief.'),
      ),
      'chats.move': () => chats.move(const MoveChat(chatId: id)),
      'chats.share': () => chats.share(const ShareChat(id: id)),
      'chats.unshare': () => chats.unshare(id),
      'turns.send': () =>
          turns.send(const SendTurn(chatId: id, text: 'One more?')),
      'turns.regenerate': () =>
          turns.regenerate(const RegenerateTurn(chatId: id, messageId: 'sa')),
      'turns.continueAnswer': () =>
          turns.continueAnswer(const ContinueTurn(chatId: id, messageId: 'sa')),
      'turns.edit': () => turns.edit(
        const EditTurn(chatId: id, messageId: 'sq', text: 'Count again.'),
      ),
      'turns.deleteMessages': () => turns.deleteMessages(
        const DeleteMessages(chatId: id, messageIds: ['sa']),
      ),
      'turns.merge': () => turns.merge(
        const MergeTurn(chatId: id, messageId: 'sa', targetId: 'sa'),
      ),
      'turns.feedback': () =>
          turns.feedback(const AnswerRef(chatId: id, messageId: 'sa')),
      'turns.rate': () =>
          turns.rate(const RateTurn(chatId: id, messageId: 'sa', rating: 1)),
      'turns.unrate': () =>
          turns.unrate(const AnswerRef(chatId: id, messageId: 'sa')),
      'turns.steer': () =>
          turns.steer(const SteerTurn(chatId: id, text: 'Faster.')),
      'turns.queueSendNow': () =>
          turns.queueSendNow(const QueueDraftRef(chatId: id, draftId: 'q1')),
      'turns.retryQueued': () =>
          turns.retryQueued(const QueuedTurnRef(chatId: id, messageId: 'sa')),
      'turns.removeQueued': () =>
          turns.removeQueued(const QueuedTurnRef(chatId: id, messageId: 'sa')),
    };
    final notRefused = <String>[];
    for (final MapEntry(key: name, value: call) in calls.entries) {
      try {
        await call();
        notRefused.add(name);
      } on RpcError catch (error) {
        if (error.code != ConduitErrorCodes.unsupported) {
          notRefused.add('$name (${error.code})');
        }
      } on Object catch (error) {
        notRefused.add('$name ($error)');
      }
    }
    check(notRefused).isEmpty();
    check(jsonEncode(owui.chats.stored[subChatId])).equals(stored);
  });
}
