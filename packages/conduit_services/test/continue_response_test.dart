@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Continue Response, as Open WebUI's: the model keeps writing the chat's
/// last answer in that same message, which the server appends to and keeps
/// as one message.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late TurnsService turns;
  late AccountsService accounts;
  late AuthService auth;
  late ChatsService chats;

  const chatId = 'chat-glaze';

  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('continue-response');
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
  Future<Map<String, dynamic>> answeredChat({bool pull = true}) async {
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
    if (pull) {
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
    }
    return chat;
  }

  Map<String, dynamic> serverMessages() =>
      ((owui.chats.stored[chatId]!['chat'] as Map)['history']
              as Map)['messages']
          as Map<String, dynamic>;

  test('the answer goes on in the same message, kept as one', () async {
    await signIn();
    await answeredChat();
    owui.chats.answer = 'Then fire it.';
    final opened = await chats.get(chatId);
    expect(opened!.abilities.continueResponse, isTrue);

    final accepted = await turns.continueAnswer(
      const ContinueTurn(chatId: chatId, messageId: 'glaze-a'),
    );
    await turns.settled(chatId);

    expect(accepted.assistantMessageId, 'glaze-a');
    final shown = (await chats.get(chatId))!.messages;
    expect([for (final m in shown) m.id], ['glaze-q', 'glaze-a']);
    expect(shown.last.content, 'A day. Then fire it.');
    expect(serverMessages().keys, unorderedEquals(['glaze-q', 'glaze-a']));
    expect(
      (serverMessages()['glaze-a'] as Map)['content'],
      'A day. Then fire it.',
    );
  });

  test('Stop ends it where it got to, the earlier words kept', () async {
    await signIn();
    await answeredChat();
    owui.chats
      ..answer = 'Then fire it slowly.'
      ..holdStream = Completer<void>();

    await turns.continueAnswer(
      const ContinueTurn(chatId: chatId, messageId: 'glaze-a'),
    );
    await owui.chats.taskStarted.future;
    await turns.stop(chatId);
    await turns.settled(chatId);

    expect(owui.chats.stopped, isNotEmpty);
    final shown = (await chats.get(chatId))!.messages;
    expect([for (final m in shown) m.id], ['glaze-q', 'glaze-a']);
    expect(shown.last.content, startsWith('A day.'));
    expect(shown.last.content, isNot('A day. Then fire it slowly.'));
  });

  test('a refused continuation leaves the answer as it was, to continue '
      'again', () async {
    await signIn();
    await answeredChat();
    owui.chats.refusal = <String, dynamic>{'detail': 'Synthetic refusal'};

    // Refused to the caller, or taken as a turn that then fails: the
    // refusal ends it either way.
    await turns
        .continueAnswer(
          const ContinueTurn(chatId: chatId, messageId: 'glaze-a'),
        )
        .then<void>(
          (_) {},
          onError: (Object error) => expect(error, isA<RpcError>()),
        );
    await turns.settled(chatId);

    final shown = (await chats.get(chatId))!.messages;
    expect([for (final m in shown) m.id], ['glaze-q', 'glaze-a']);
    expect(shown.last.content, 'A day.');
    expect(shown.last.streaming, isFalse);
    expect(shown.last.errorCode, isNull);
    expect((serverMessages()['glaze-a'] as Map)['content'], 'A day.');

    // The answer is finished again here, so it can be continued once the
    // server takes it.
    owui.chats
      ..refusal = null
      ..answer = 'Then fire it.';
    await turns.continueAnswer(
      const ContinueTurn(chatId: chatId, messageId: 'glaze-a'),
    );
    await turns.settled(chatId);
    expect(
      (await chats.get(chatId))!.messages.last.content,
      'A day. Then fire it.',
    );
  });

  test('only the last finished answer is continued', () async {
    await signIn();
    await answeredChat();

    await expectLater(
      turns.continueAnswer(
        const ContinueTurn(chatId: chatId, messageId: 'glaze-q'),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.invalidParams,
        ),
      ),
    );
    expect(owui.chats.completions, isEmpty);
  });

  test('an account without chat.continue_response is not offered it, '
      'and is refused it', () async {
    owui.permissions = <String, dynamic>{
      'chat': <String, dynamic>{'continue_response': false},
    };
    await signIn();
    await answeredChat();

    final opened = await chats.get(chatId);
    expect(opened!.abilities.continueResponse, isFalse);
    await expectLater(
      turns.continueAnswer(
        const ContinueTurn(chatId: chatId, messageId: 'glaze-a'),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.unsupported,
        ),
      ),
    );
    expect(owui.chats.completions, isEmpty);
  });
}
