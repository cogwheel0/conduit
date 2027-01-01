@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/daos/outbox_dao.dart'
    show OutboxKind, RequestCompletionPayload;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show backendConfigProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart' show AsyncValueExtensions;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// Compact, as Open WebUI's web client runs `/compact`: the server writes a
/// summary of the older messages on the chat's current message, which the
/// chat shows and this device's later saves keep.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late TurnsService turns;
  late AccountsService accounts;
  late AuthService auth;
  late ChatsService chats;
  late EventBus events;

  const chatId = 'chat-glaze';
  const summary = 'The glaze needs a day to dry.';

  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('compact-chat');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    addTearDown(owui.close);
    owui
      ..models = const <String>['kiln-model']
      ..contextCompaction = true;
    owui.chats.compactSummary = summary;
    events = EventBus();
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    accounts = AccountsService(runtime.container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    chats = ChatsService(
      runtime.container,
      events: events,
      temporary: turns.temporary,
      pause: (_) async {},
    )..turns = turns;
    addTearDown(chats.dispose);
  });

  Future<void> signIn({
    String email = 'ada@example.com',
    String password = 'pw-ada',
  }) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Studio', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: email, password: password),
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
    // Compact is offered only once this server's config has arrived.
    final configured = Completer<void>();
    final config = runtime.container.listen(backendConfigProvider, (_, next) {
      if (next.asData?.value?.serverId == id && !configured.isCompleted) {
        configured.complete();
      }
    }, fireImmediately: true);
    await configured.future;
    config.close();
  }

  /// A chat on the server with one question and its answer, pulled here.
  Future<void> answeredChat() async {
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Glaze test');
    final chat = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    chat['history'] = <String, dynamic>{
      'currentId': 'glaze-a',
      'messages': <String, dynamic>{
        'glaze-q': <String, dynamic>{
          'id': 'glaze-q',
          'parentId': null,
          'childrenIds': <String>['glaze-a'],
          'role': 'user',
          'content': 'How long should the glaze dry?',
          'timestamp': 1764000000,
        },
        'glaze-a': <String, dynamic>{
          'id': 'glaze-a',
          'parentId': 'glaze-q',
          'childrenIds': <String>[],
          'role': 'assistant',
          'content': 'A day.',
          'model': 'kiln-model',
          'done': true,
          'timestamp': 1764000001,
        },
      },
    };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
    subscribeWindow(events, turns, 'probe', <String>[chatId]);
  }

  Map<String, dynamic> serverMessages() =>
      ((owui.chats.stored[chatId]!['chat'] as Map)['history']
              as Map)['messages']
          as Map<String, dynamic>;

  const compact = CompactChat(chatId: chatId, modelId: 'kiln-model');

  test('the summary is stored on the server, shown on its message, and kept '
      "by this device's next save of that message", () async {
    await signIn();
    await answeredChat();
    check((await chats.get(chatId))!.abilities.compact).isTrue();

    final result = await chats.compact(compact);

    check(result.compacted).isTrue();
    check(owui.chats.compactions.single)
      ..has((c) => c.chatId, 'chatId').equals(chatId)
      ..has((c) => c.model, 'model').equals('kiln-model');
    final shown = result.chat!.messages;
    check(shown.last.contextSummary).equals(summary);
    check(shown.first.contextSummary).isNull();

    final saved = (owui.chats.chatSaved = Completer<String>()).future;
    await chats.editAnswer(
      const EditAnswer(chatId: chatId, messageId: 'glaze-a', text: 'Two days.'),
    );
    await saved;
    final answer = serverMessages()['glaze-a'] as Map;
    check(answer['content']).equals('Two days.');
    check(answer['contextSummary']).equals(summary);
    check((serverMessages()['glaze-q'] as Map).containsKey('contextSummary'))
        .isFalse();
  });

  /// The chat as an earlier version saved it, on the server and, put back,
  /// here.
  Future<void> loopedChat() async {
    Map<String, dynamic> message(String id, String? parent, int at) => {
      'id': id,
      'parentId': parent,
      'childrenIds': <String>[],
      'role': id.startsWith('q') ? 'user' : 'assistant',
      'content': 'Text of $id',
      'timestamp': 1764000000 + at,
      if (!id.startsWith('q')) ...{'model': 'kiln-model', 'done': true},
    };
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Glaze test');
    (owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>)['history'] = {
      'currentId': 'b2',
      'messages': <String, dynamic>{
        'q1': message('q1', null, 0),
        'a1': message('a1', 'q1', 1),
        'q2': message('q2', 'a2', 2),
        'a2': message('a2', 'q2', 3),
        'b2': message('b2', 'q2', 4),
      },
    };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
    subscribeWindow(events, turns, 'probe', <String>[chatId]);
    check((serverMessages()['q2'] as Map)['parentId']).equals('a2');
  }

  test('a chat put back here is compacted in the right order', () async {
    await signIn();
    await loopedChat();

    check((await chats.compact(compact)).compacted).isTrue();

    check((serverMessages()['q2'] as Map)['parentId']).equals('a1');
  });

  test("one account's chat is never saved as the next one's", () async {
    await signIn();
    final ada = runtime.container.read(appDatabaseProvider)!;
    await signIn(email: 'bob@example.com', password: 'pw-bob');
    // Theirs has the same id, and was put back here as well.
    final bob = runtime.container.read(appDatabaseProvider)!;
    await bob.customStatement(
      'INSERT INTO chats (id, title, created_at, updated_at, '
      'server_updated_at, body_synced, current_message_id, blob_meta) '
      "VALUES (?, 'Theirs', 1, 1, 1, 1, 'a2', ?)",
      [
        chatId,
        '{"blobHadHistory":true,"historyHadMessages":true,'
            '"historyHadCurrentId":true}',
      ],
    );
    for (final (id, role, parent, print) in [
      ('q2', 'user', null, 'hash a2'),
      ('a2', 'assistant', 'q2', null),
    ]) {
      await bob.customStatement(
        'INSERT INTO messages (id, chat_id, parent_id, role, content, '
        'created_at, order_index, payload, server_print) '
        "VALUES (?, ?, ?, ?, 'Text', 1, 0, ?, ?)",
        [id, chatId, parent, role, '{"role":"$role"}', print],
      );
    }
    check(await bob.messagesDao.serverHasLoop(chatId)).isTrue();
    Iterable<String> saves() => owui.requests.where(
      (it) => it.startsWith('POST') && it.endsWith('/chats/$chatId'),
    );
    final engine = runtime.container.read(syncEngineProvider.notifier);

    await engine.saveNowForDatabase(ada, chatId);
    check(saves()).isEmpty();
    await engine.saveNowForDatabase(bob, chatId).catchError((Object _) {});
    check(saves()).isNotEmpty();
  });

  test('a temporary chat the server shortened by itself shows it, and tells the '
      'server with the next message', () async {
    final done = StreamController<void>.broadcast();
    addTearDown(done.close);
    events.attach('probe', (envelope) {
      if (envelope.event == ConduitEvents.turnFinished) done.add(null);
    });
    await signIn();
    final held = owui.chats.holdFirstWord = Completer<void>();
    final sent = await turns.send(
      const SendTurn(
        model: 'kiln-model',
        text: 'How long should the glaze dry?',
        temporary: true,
      ),
    );
    subscribeWindow(events, turns, 'probe', <String>[sent.chatId]);
    final request = owui.chats.completions.single;
    final question = (request['messages'] as List).last as Map;
    check(question['id']).equals(sent.userMessageId);
    owui.chats.tell(sent.chatId, request['id'] as String, {
      'type': 'context_compaction',
      'data': {
        'checkpoint_message_id': question['id'],
        'context_summary': summary,
      },
    });
    var completed = done.stream.first;
    held.complete();
    await completed;

    final shown = (await chats.get(sent.chatId))!.messages;
    check(shown.map((message) => message.contextSummary))
        .deepEquals([summary, null]);

    completed = done.stream.first;
    await turns.send(
      SendTurn(chatId: sent.chatId, model: 'kiln-model', text: 'And then?'),
    );
    await completed;
    check([
      for (final message in owui.chats.completions.last['messages'] as List)
        (message as Map)['contextSummary'],
    ]).deepEquals([summary, null, null]);
  });

  test('a message sent while Compact is out gets its answer at once, and '
      'the summary still lands on its message', () async {
    final ended = <String, Completer<String>>{};
    events.attach('probe', (envelope) {
      if (envelope.event != ConduitEvents.turnCompleted &&
          envelope.event != ConduitEvents.turnFailed) {
        return;
      }
      final id = envelope.payload['messageId'];
      if (id is! String) return;
      final done = ended.putIfAbsent(id, Completer<String>.new);
      if (!done.isCompleted) done.complete(envelope.event);
    });
    await signIn();
    await answeredChat();
    final held = owui.chats.holdCompaction = Completer<void>();
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });

    final compacting = chats.compact(compact);
    await owui.chats.compactAsked.future;
    final sent = await turns.send(
      const SendTurn(chatId: chatId, model: 'kiln-model', text: 'And then?'),
    );
    // It may have ended before the send returned.
    final answered = ended.putIfAbsent(
      sent.assistantMessageId,
      Completer<String>.new,
    );
    // The answer starts while the summary is still being written.
    await owui.chats.taskStarted.future;
    check(await answered.future).equals(ConduitEvents.turnCompleted);
    held.complete();

    final result = await compacting;
    check(result.compacted).isTrue();
    final onServer = <String, String>{
      for (final entry in serverMessages().entries)
        if ((entry.value as Map)['contextSummary'] case final String summary)
          entry.key: summary,
    };
    check(onServer.values).deepEquals([summary]);
    final shown = <String, String>{
      for (final message in result.chat!.messages)
        message.id: ?message.contextSummary,
    };
    check(shown).deepEquals(onServer);
  });

  test('a reply lost after the server stored the summary counts as '
      'compacted, and the summary is shown', () async {
    await signIn();
    await answeredChat();
    owui.chats.dropCompactionReply = true;

    final result = await chats.compact(compact);

    check(result.compacted).isTrue();
    check(result.chat!.messages.last.contextSummary).equals(summary);
  });

  test(
    'changes that cannot reach the server stop Compact before it asks',
    () async {
      await signIn();
      await answeredChat();
      // Every save of the chat is cut off: the edit stays to be sent.
      owui.chats
        ..holdChatSaves = (Completer<void>()..complete())
        ..dropHeldChats = true;
      await chats.editAnswer(
        const EditAnswer(
          chatId: chatId,
          messageId: 'glaze-a',
          text: 'Two days.',
        ),
      );

      await expectLater(
        chats.compact(compact),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
              .having((e) => e.args['reason'], 'reason', 'unsavedChanges'),
        ),
      );
      check(owui.chats.compactions).isEmpty();
    },
  );

  for (final (name, submitted, stopped, reason) in [
    ('the server still answers', true, false, 'responseRunning'),
    ('stopped as the server answered it', true, true, 'unsavedChanges'),
    ('waits to be sent', false, false, 'unsavedChanges'),
  ]) {
    test('a queued message $name: Compact says so, and asks nothing', () async {
      await signIn();
      await answeredChat();
      final outbox = runtime.container.read(appDatabaseProvider)!.outboxDao;
      final seq = await outbox.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: chatId,
        payload: RequestCompletionPayload(
          assistantMessageId: 'glaze-a2',
          model: 'kiln-model',
          submitted: submitted,
          stopped: stopped,
        ).toJson(),
      );
      // Not due while Compact sends what waits.
      await outbox.markDeferred(
        seq,
        error: 'later',
        nextAttemptAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
      );

      await expectLater(
        chats.compact(compact),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
              .having((e) => e.args['reason'], 'reason', reason),
        ),
      );
      check(owui.chats.compactions).isEmpty();
    });
  }

  test('a server with compaction off offers no Compact, and is asked '
      'nothing', () async {
    owui.contextCompaction = false;
    await signIn();
    await answeredChat();
    check((await chats.get(chatId))!.abilities.compact).isFalse();

    await expectLater(
      chats.compact(compact),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.unsupported,
        ),
      ),
    );
    check(owui.chats.compactions).isEmpty();
  });

  test('a chat that is answering is not compacted', () async {
    await signIn();
    await answeredChat();
    final held = owui.chats.holdStream = Completer<void>();
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });
    await turns.continueAnswer(
      const ContinueTurn(chatId: chatId, messageId: 'glaze-a'),
    );
    await owui.chats.taskStarted.future;

    await expectLater(
      chats.compact(compact),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.conflict,
        ),
      ),
    );
    check(owui.chats.compactions).isEmpty();
    await turns.stop(chatId);
    await turns.settled(chatId);
  });

  test('a Compact that ends after the account changed answers with no '
      'chat', () async {
    await signIn();
    await answeredChat();
    final held = owui.chats.holdCompaction = Completer<void>();
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });

    final compacting = chats.compact(compact);
    await owui.chats.compactAsked.future;
    await signIn(email: 'bob@example.com', password: 'pw-bob');
    held.complete();

    final result = await compacting;
    check(result.compacted).isTrue();
    check(result.chat).isNull();
  });
}
