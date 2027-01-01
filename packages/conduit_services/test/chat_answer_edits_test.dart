@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedTerminalIdProvider;
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeChatIdsProvider,
        activeConversationProvider,
        isManualModelSelectionProvider,
        loadConversationProvider,
        selectedModelProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// Duplicate (Open WebUI's clone), an edited answer saved in place or as a
/// copy, and a message pair added by hand: each reaches the server's copy of
/// the chat, and the window is answered with the chat as it is afterwards.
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
    temporary = Directory.systemTemp.createTempSync('chat-answer-edits');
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
    // The checks' short waits pass at once. The deadline of a sending never comes:
    // what waits for that is not answered while the server holds it.
    chats = ChatsService(
      runtime.container,
      events: events,
      pause: (wait) async {
        if (wait >= const Duration(seconds: 1)) await Completer<void>().future;
      },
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

  /// The next save of a chat on the server, once the edit's push lands.
  Future<String> nextSave() =>
      (owui.chats.chatSaved = Completer<String>()).future;

  Map<String, dynamic> serverMessages() =>
      ((owui.chats.stored[chatId]!['chat'] as Map)['history']
              as Map)['messages']
          as Map<String, dynamic>;

  Object? serverCurrentId() =>
      ((owui.chats.stored[chatId]!['chat'] as Map)['history']
          as Map)['currentId'];

  test('edited first questions keep stored order, full content, and their own replies', () async {
    await signIn();
    await answeredChat(pull: false);
    const longMultiline =
        'First line about <@M:clay|Clay> bowls before bisque firing.\n\n'
        '  Second paragraph with leading indentation and enough detail to '
        'cross the one hundred sixty character preview cutoff without '
        'losing line breaks or the closing words.';
    expect(longMultiline.length, greaterThan(160));
    final messages = serverMessages();
    messages['alternate'] = <String, dynamic>{
      'id': 'alternate',
      'parentId': '',
      'childrenIds': ['reply'],
      'role': 'user',
      'content': longMultiline,
      // Stored after glaze-q, despite the earlier timestamp.
      'timestamp': 1763000000,
    };
    messages['reply'] = <String, dynamic>{
      'id': 'reply',
      'parentId': 'alternate',
      'childrenIds': <String>[],
      'role': 'assistant',
      'content': 'Two days.',
      'model': 'kiln-model',
      'done': true,
      'timestamp': 1763000001,
    };
    messages['parts-root'] = <String, dynamic>{
      'id': 'parts-root',
      'parentId': '',
      'childrenIds': <String>[],
      'role': 'user',
      'content': <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': 'Line one\n'},
        <String, dynamic>{
          'type': 'image_url',
          'image_url': <String, dynamic>{
            'url': 'https://example.invalid/a.png',
          },
        },
        <String, dynamic>{
          'type': 'text',
          'text':
              'Line two with enough extra words to verify multipart '
              'root questions are also returned verbatim past the '
              'one hundred sixty character preview limit.',
        },
      ],
      'timestamp': 1763000002,
    };
    messages['timer'] = <String, dynamic>{
      'id': 'timer',
      'role': 'user',
      'content': 'Scheduled report',
      'meta': {'internal': true, 'type': 'timer'},
      'timestamp': 1763000002,
    };
    messages['system'] = <String, dynamic>{
      'id': 'system',
      'role': 'system',
      'content': 'Short answers.',
      'timestamp': 1763000002,
    };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);

    final initial = (await chats.get(chatId))!;
    expect(initial.abilities.branch, isTrue);
    final question = initial.messages.first;
    expect(question.siblingIds, ['glaze-q', 'alternate', 'parts-root']);
    expect(question.versions.map((v) => v.id), ['alternate', 'parts-root']);
    final byId = <String, String>{
      for (final version in question.versions) version.id: version.content,
    };
    expect(byId['alternate'], longMultiline);
    expect(
      question.versions.first.shownText,
      longMultiline.replaceFirst('<@M:clay|Clay>', '@Clay'),
    );
    expect(question.versions.last.shownText, isNull);
    expect(
      byId['parts-root'],
      'Line one\n'
      'Line two with enough extra words to verify multipart '
      'root questions are also returned verbatim past the '
      'one hundred sixty character preview limit.',
    );
    expect(initial.messages.last.versions, isEmpty);
    final selected = (await chats.setCurrent(
      const ChatCurrent(
        chatId: chatId,
        alternativeTo: 'glaze-q',
        messageId: 'alternate',
      ),
    ))!;
    expect(selected.messages.map((m) => m.id), ['alternate', 'reply']);
    expect(selected.messages.first.versions.map((v) => v.id), [
      'glaze-q',
      'parts-root',
    ]);
    await chats.sent();
    expect(serverCurrentId(), 'reply');
  });

  test('an answer and its versions each say whose their links are', () async {
    await signIn();
    await answeredChat();
    final chat = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
    final messages =
        (chat['history'] as Map)['messages'] as Map<String, dynamic>;
    messages['glaze-b'] = <String, dynamic>{
      ...messages['glaze-a'] as Map<String, dynamic>,
      'id': 'glaze-b',
      'model': 'direct:studio:kiln-model',
      'content': 'Two days.',
    };
    (messages['glaze-q'] as Map)['childrenIds'] = ['glaze-b', 'glaze-a'];
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);

    final [question, answer] = (await chats.get(chatId))!.messages;
    expect(question.openWebUiLinks, isFalse);
    expect(answer.id, 'glaze-a');
    expect(answer.openWebUiLinks, isTrue);
    expect(answer.versions.single.openWebUiLinks, isFalse);
  });

  test('each answer being written says whose its links are', () async {
    await signIn();
    final events = EventBus();
    Map<Object?, Object?> links(List<EventEnvelope> to) => {
      for (final e in to)
        if (e.event == ConduitEvents.turnBlocks)
          e.payload['messageId']: e.payload['openWebUiLinks'],
    };
    final heard = <EventEnvelope>[];
    final both = Completer<void>();
    events.attach('window', (event) {
      heard.add(event);
      if (links(heard).length == 2 && !both.isCompleted) both.complete();
    });
    final turns = TurnsService(runtime.container, events, followsAppChat: true);
    addTearDown(turns.dispose);
    final now = DateTime.utc(2026, 1, 1);
    // An ordinary model's name, but a Hermes run's answer.
    ChatMessage answer(int slot, String content, {String? transport}) =>
        ChatMessage(
          id: 'slot-$slot',
          role: 'assistant',
          timestamp: now,
          content: content,
          isStreaming: true,
          model: 'model-$slot',
          metadata: {
            'parentId': 'question',
            kMessageModelIdxMetadataKey: slot,
            'transport': ?transport,
          },
        );
    final chat = Conversation(
      id: 'wood',
      title: 'Garden',
      createdAt: now,
      updatedAt: now,
      messages: [
        ChatMessage(
          id: 'question',
          role: 'user',
          timestamp: now,
          content: 'Trees',
        ),
      ],
    );
    runtime.container.read(activeConversationProvider.notifier).set(chat);
    subscribeWindow(events, turns, 'window', [chat.id]);
    for (final content in ['Part', 'Part of it']) {
      runtime.container.read(chatMessagesProvider.notifier).setMessages([
        ...chat.messages,
        answer(0, content),
        answer(1, content, transport: 'hermesRun'),
      ]);
      await pumpEventQueue();
    }
    const said = {'slot-0': true, 'slot-1': false};
    await both.future;
    expect(links(heard), said);
    // A window that comes later is told by a snapshot of its own.
    final late = <EventEnvelope>[];
    events.attach('late', late.add);
    subscribeWindow(events, turns, 'late', [chat.id]);
    expect(links(late), said);
  });

  test('reading an ordinary chat does not inherit another active chat\'s terminal-agent selection', () async {
    await signIn();
    await answeredChat();
    const agent = Model(
      id: 'agent:north:codex:gpt-5-1',
      name: 'Codex · gpt-5.1',
    );
    runtime.container.read(selectedModelProvider.notifier).set(agent);
    runtime.container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'other-terminal-chat',
            title: 'Terminal session',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            model: agent.id,
          ),
        );

    final ordinary = (await chats.get(chatId))!;
    expect(ordinary.messages.first.questionActions, contains('edit'));
    expect(ordinary.messages.last.answer?.canRegenerate, isTrue);

    runtime.container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: chatId,
            title: 'Glaze test',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            model: 'kiln-model',
          ),
        );
    // Picked by hand in this chat, on its own terminal.
    runtime.container.read(selectedTerminalIdProvider.notifier).set('north');
    runtime.container.read(isManualModelSelectionProvider.notifier).set(true);
    runtime.container
        .read(selectedModelProvider.notifier)
        .set(agent, allowHidden: true);
    final activeSame = (await chats.get(chatId))!;
    expect(activeSame.messages.first.questionActions, isNot(contains('edit')));
    expect(activeSame.messages.last.answer?.canRegenerate, isFalse);
  });

  test('Save puts the edited text on the server, the old text kept', () async {
    await signIn();
    await answeredChat();

    final saved = nextSave();
    final chat = await chats.editAnswer(
      const EditAnswer(
        chatId: chatId,
        messageId: 'glaze-a',
        text: 'Two days, somewhere cool.',
      ),
    );

    await saved;
    expect(chat?.summary.id, chatId);
    final answer = serverMessages()['glaze-a'] as Map;
    expect(answer['content'], 'Two days, somewhere cool.');
    expect(answer['originalContent'], 'A day.');
    expect(serverCurrentId(), 'glaze-a');
  });

  test(
    'Save as Copy adds another version the server shows, the answer kept',
    () async {
      await signIn();
      await answeredChat();

      final saved = nextSave();
      await chats.editAnswer(
        const EditAnswer(
          chatId: chatId,
          messageId: 'glaze-a',
          text: 'Overnight is enough.',
          asCopy: true,
        ),
      );

      await saved;
      final messages = serverMessages();
      expect((messages['glaze-a'] as Map)['content'], 'A day.');
      final copyId = serverCurrentId()! as String;
      expect(copyId, isNot('glaze-a'));
      expect((messages[copyId] as Map)['content'], 'Overnight is enough.');
      expect((messages[copyId] as Map)['parentId'], 'glaze-q');
      expect((messages['glaze-q'] as Map)['childrenIds'], <Object?>[
        'glaze-a',
        copyId,
      ]);
    },
  );

  test('a saved answer, a copy, a pair and another version are answered '
      'before the server has them', () async {
    await signIn();
    await answeredChat();
    String? copyId;
    Future<ChatDetail?> edit(String text, {bool asCopy = false}) =>
        chats.editAnswer(
          EditAnswer(
            chatId: chatId,
            messageId: 'glaze-a',
            text: text,
            asCopy: asCopy,
          ),
        );
    for (final (ask, said) in <(Future<ChatDetail?> Function(), String)>[
      (() => edit('Two days.'), 'Two days.'),
      (() => edit('Overnight.', asCopy: true), 'Overnight.'),
      (
        () => chats.setCurrent(
          ChatCurrent(
            chatId: chatId,
            messageId: 'glaze-a',
            alternativeTo: copyId,
          ),
        ),
        'Two days.',
      ),
      (
        () async => (await chats.addPair(
          const AddMessagePair(
            chatId: chatId,
            text: 'And a thick coat?',
            model: 'kiln-model',
          ),
        )).chat,
        '',
      ),
    ]) {
      final before = serverCurrentId();
      final held = owui.chats.holdChatSaves = Completer<void>();
      addTearDown(() {
        if (!held.isCompleted) held.complete();
      });

      final shown = (await ask())!.messages.last;

      expect(shown.content, said);
      expect(serverCurrentId(), before);
      if (said == 'Overnight.') copyId = shown.id;
      held.complete();
      await owui.chats.storedAs(
        () =>
            serverCurrentId() == shown.id &&
            (serverMessages()[shown.id] as Map)['content'] == said,
      );
      await chats.sent();
    }
  });

  test('a copy saved while the version chosen before is still checked stays '
      'the one shown', () async {
    await signIn();
    await answeredChat();
    Future<ChatMessageDto> copy(String text) async =>
        (await chats.editAnswer(
          EditAnswer(
            chatId: chatId,
            messageId: 'glaze-a',
            text: text,
            asCopy: true,
          ),
        ))!.messages.last;
    final first = await copy('Overnight.');
    await owui.chats.storedAs(() => serverCurrentId() == first.id);
    final check = owui.chats.holdChatReads = Completer<void>();
    owui.chats.chatReadAsked = Completer<void>();
    addTearDown(() {
      if (!check.isCompleted) check.complete();
    });
    await chats.setCurrent(
      ChatCurrent(
        chatId: chatId,
        messageId: 'glaze-a',
        alternativeTo: first.id,
      ),
    );
    await owui.chats.chatReadAsked.future;

    final second = await copy('Three days.');
    await owui.chats.storedAs(() => serverCurrentId() == second.id);
    check.complete();
    await chats.sent();

    expect((await chats.get(chatId))!.messages.last.id, second.id);
    expect(serverCurrentId(), second.id);
  });

  test('a message pair reaches the server with no completion asked', () async {
    await signIn();
    await answeredChat();

    final saved = nextSave();
    final added = await chats.addPair(
      const AddMessagePair(
        chatId: chatId,
        text: 'And for a thick coat?',
        model: 'kiln-model',
      ),
    );

    await saved;
    final messages = serverMessages();
    expect(
      (messages[added.questionId] as Map)['content'],
      'And for a thick coat?',
    );
    expect((messages[added.questionId] as Map)['parentId'], 'glaze-a');
    expect((messages[added.answerId] as Map)['parentId'], added.questionId);
    expect((messages[added.answerId] as Map)['content'], '');
    expect(serverCurrentId(), added.answerId);
    expect(owui.chats.completions, isEmpty);
  });

  test(
    'an edit starts from the answer as stored, not as it is drawn',
    () async {
      await signIn();
      final chat = await answeredChat(pull: false);
      const stored = r'It costs $5, see [1]. Keep <b>this</b> as written.';
      ((chat['history'] as Map)['messages'] as Map)['glaze-a']['content'] =
          stored;
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);

      final text = await chats.answerText(
        const AnswerRef(chatId: chatId, messageId: 'glaze-a'),
      );

      expect(text.text, stored);
    },
  );

  test('an empty edit is refused before anything is written', () async {
    await signIn();
    await answeredChat();

    await expectLater(
      chats.editAnswer(
        const EditAnswer(chatId: chatId, messageId: 'glaze-a', text: '  '),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.invalidParams,
        ),
      ),
    );
    expect((serverMessages()['glaze-a'] as Map)['content'], 'A day.');
  });

  test('Duplicate stores the server\'s clone of the chat here', () async {
    await signIn();
    await answeredChat();

    final copy = await chats.clone(chatId);

    expect(copy.chatId, isNot(chatId));
    expect(owui.chats.stored[copy.chatId]?['title'], 'Clone of Glaze test');
    final detail = await chats.get(copy.chatId);
    expect(detail?.summary.title, 'Clone of Glaze test');
  });

  test('what the server refused of a chat comes with what it said, as plain '
      'text of a sensible length', () async {
    await signIn();
    await answeredChat();
    final actions = <String, Future<Object?> Function()>{
      'Duplicate': () => chats.clone(chatId),
      'Branch': () =>
          chats.fork(const ForkChat(chatId: chatId, messageId: 'glaze-a')),
      'Share': () => chats.share(const ShareChat(id: chatId, publish: true)),
    };
    Future<Map<String, (String, String?, int?)>> refusals() async => {
      for (final MapEntry(key: name, value: act) in actions.entries)
        name: await act().then(
          (_) => ('done', null, null),
          onError: (Object error) => error is RpcError
              ? (error.code, error.args['name'], error.args['detail']?.length)
              : ('$error', null, null),
        ),
    };
    const said = 'The copy is not allowed here.';
    owui.chats.actionRefusal = {'detail': said};
    expect(await refusals(), {
      for (final name in actions.keys)
        name: (ConduitErrorCodes.serverError, 'Studio', said.length),
    });
    owui.chats.actionRefusal = {'detail': 'word ' * 900};
    for (final (_, _, length) in (await refusals()).values) {
      expect(length, inInclusiveRange(1, 512));
    }
    // Nothing that helps a person.
    owui.chats.actionRefusal = const {};
    expect(await refusals(), {
      for (final name in actions.keys)
        name: (ConduitErrorCodes.serverError, null, null),
    });
  });

  test('Duplicate is refused while the chat answers, as the app reports '
      'it', () async {
    await signIn();
    await answeredChat();
    // An answer the app runs, or one the server says runs elsewhere: the
    // turns here never see it. The server lists it too, or a refresh of the
    // answering chats would take the chat out again.
    owui.chats.runElsewhere(chatId);
    runtime.container.read(activeChatIdsProvider.notifier).setActive(chatId);
    final before = owui.chats.stored.length;

    await expectLater(
      chats.clone(chatId),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
            .having((e) => e.args['reason'], 'reason', 'responseRunning'),
      ),
    );
    expect(owui.chats.stored.length, before);
  });

  test('a move of the open chat reaches the chat the app shows', () async {
    await signIn();
    await answeredChat();
    final open = await runtime.container.read(
      loadConversationProvider(chatId).future,
    );
    runtime.container.read(activeConversationProvider.notifier).set(open);

    await chats.move(const MoveChat(chatId: chatId, folderId: 'folder-kiln'));

    expect(
      runtime.container.read(activeConversationProvider)?.folderId,
      'folder-kiln',
    );
    // The server is told behind it.
    await owui.chats.storedAs(
      () => owui.chats.stored[chatId]?['folder_id'] == 'folder-kiln',
    );
  });

  test('a pin of the open chat reaches the chat the app shows, and the '
      'chat as it is read', () async {
    await signIn();
    await answeredChat();
    final open = await runtime.container.read(
      loadConversationProvider(chatId).future,
    );
    runtime.container.read(activeConversationProvider.notifier).set(open);

    await chats.setPinned(chatId, value: true);

    expect(runtime.container.read(activeConversationProvider)?.pinned, isTrue);
    expect((await chats.get(chatId))?.summary.pinned, isTrue);
    // The server is told behind it.
    await owui.chats.storedAs(
      () => owui.chats.stored[chatId]?['pinned'] == true,
    );
  });

  test('an unarchive of the open chat reaches the chat the app shows, and '
      'the chat as it is read', () async {
    await signIn();
    await answeredChat(pull: false);
    owui.chats.stored[chatId]!['archived'] = true;
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
    final open = await runtime.container.read(
      loadConversationProvider(chatId).future,
    );
    runtime.container
        .read(activeConversationProvider.notifier)
        .set(open.copyWith(archived: true));

    await chats.setArchived(chatId, value: false);

    expect(
      runtime.container.read(activeConversationProvider)?.archived,
      isFalse,
    );
    expect((await chats.get(chatId))?.summary.archived, isFalse);
    // The server is told behind it.
    await owui.chats.storedAs(
      () => owui.chats.stored[chatId]?['archived'] == false,
    );
  });

  test('an edit whose chat is read after the account changed is refused, '
      'and written to neither account', () async {
    await signIn();
    await answeredChat(pull: false);
    final reads = owui.chats.holdChatReads = Completer<void>();
    addTearDown(() {
      if (!reads.isCompleted) reads.complete();
    });

    final editing = chats.editAnswer(
      const EditAnswer(chatId: chatId, messageId: 'glaze-a', text: 'Later.'),
    );
    await owui.chats.chatReadAsked.future;
    await signIn(email: 'bob@example.com', password: 'pw-bob');
    reads.complete();

    await expectLater(
      editing,
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect((serverMessages()['glaze-a'] as Map)['content'], 'A day.');
  });
}
