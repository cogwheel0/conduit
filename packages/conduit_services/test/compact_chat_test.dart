@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/sync/chat_locks.dart' show chatLocksProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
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
    chats = ChatsService(runtime.container, events: events, pause: (_) async {})
      ..turns = turns;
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

  test('a save of the chat made while Compact runs waits for it, and '
      'finds the summary stored', () async {
    await signIn();
    await answeredChat();
    final reply = owui.chats.holdCompactionReply = Completer<void>();
    addTearDown(() {
      if (!reply.isCompleted) reply.complete();
    });

    final compacting = chats.compact(compact);
    await owui.chats.compactStored.future;
    // A save takes the chat's lock and builds the chat from the stored rows:
    // here, what it would find, asked while the server's reply is out.
    final database = runtime.container.read(appDatabaseProvider)!;
    final seen = runtime.container.read(chatLocksProvider).runExclusive(
      chatId,
      () async {
        final row = await database.messagesDao.getMessage(chatId, 'glaze-a');
        return (jsonDecode(row!.payload) as Map)['contextSummary'];
      },
    );
    reply.complete();

    check((await compacting).compacted).isTrue();
    check(await seen).equals(summary);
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
