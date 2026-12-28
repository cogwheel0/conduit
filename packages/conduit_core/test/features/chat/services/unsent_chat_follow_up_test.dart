import 'dart:async';
import 'dart:convert';
import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/unsent_chat_deletes.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';
import '../../../support/chat_app.dart';
import '../../../support/on_fake_time.dart';

void main() {
  late bool previousWarning;
  setUpAll(() {
    previousWarning = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousWarning,
  );

  late AppDatabase db;
  late AppDatabase device;
  late FakeOpenWebUiServer server;
  late ChatSyncClient client;

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    db = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    client = ChatSyncClient(server);
  });
  tearDown(() async {
    PreferencesStore.debugReset();
    await db.close();
    await device.close();
  });

  ChatApp start({required bool online, FakeOpenWebUiServer? answering}) {
    final app = ChatApp(db, device, client, online: online, answering: answering);
    addTearDown(app.container.dispose);
    return app;
  }

  Future<List<String>> asked(String chatId) async => questionsTo(
    (await db.chatsDao.getChat(chatId))!.currentMessageId,
    {
      for (final row in await db.messagesDao.getForChat(chatId))
        row.id: (parent: row.parentId, role: row.role, content: row.content),
    },
  );

  List<String> onServer(String chatId) {
    final chat = server.getChatById(chatId)!['chat'] as Map;
    final history = chat['history'] as Map;
    return questionsTo(history['currentId'], {
      for (final MapEntry(:key, :value) in (history['messages'] as Map).entries)
        key: (
          parent: (value as Map)['parentId'],
          role: value['role'] as String?,
          content: '${value['content']}',
        ),
    });
  }

  test(
    'messages written offline in a new chat, before and after a restart, are '
    'kept and all sent once the device is back online',
    () async {
      var app = start(online: false);
      await durableSend(app.container, 'Any herons?', null);
      final localId = app.container.read(activeConversationProvider)!.id;
      check(localId).startsWith('local:');

      await durableSend(app.container, 'And egrets?', null);
      check(await asked(localId)).deepEquals(['Any herons?', 'And egrets?']);

      app.container.dispose();
      app = start(online: false);
      app.container
          .read(activeConversationProvider.notifier)
          .set(
            await app.container.read(loadConversationProvider(localId).future),
          );
      await durableSend(app.container, 'And storks?', null);
      check(app.web.asked).not((it) => it.contains('/api/chat/completions'));

      app.container.dispose();
      app = start(online: true);
      await app.engine.drainNow();

      const questions = ['Any herons?', 'And egrets?', 'And storks?'];
      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      check(onServer(chatId)).unorderedEquals(questions);
      final answers = [
        for (final row in await db.messagesDao.getForChat(chatId))
          if (row.role == 'assistant') row.id,
      ];
      check(answers).length.equals(questions.length);
      check(app.runner.asked).deepEquals([
        for (final answer in answers) (chat: chatId, answer: answer),
      ]);
    },
  );

  test(
    'a message after a comparison that started a chat offline is kept',
    () async {
      final app = start(online: false);
      await app.container.read(modelsProvider.future);
      await durableCompareSend(
        app.container,
        'Any herons?',
        null,
        models: const [model1, model2],
      );
      final localId = app.container.read(activeConversationProvider)!.id;

      await durableSend(app.container, 'And egrets?', null);
      check(await asked(localId)).deepEquals(['Any herons?', 'And egrets?']);
    },
  );

  group('an answer regenerated in a chat its server has not made yet', () {
    const localId = 'local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';

    /// A chat with an answer, as a Direct connection leaves it offline.
    Future<ChatApp> opened({required bool online}) async {
      final rows = ChatBlobMapper.blobToRows(
        chatId: localId,
        title: 'Herons',
        createdAt: 7000,
        updatedAt: 7000,
        blob: const {
          'title': 'Herons',
          'history': {
            'currentId': 'a1',
            'messages': {
              'q1': {
                'id': 'q1',
                'parentId': null,
                'childrenIds': ['a1'],
                'role': 'user',
                'content': 'Any herons?',
                'timestamp': 7000,
              },
              'a1': {
                'id': 'a1',
                'parentId': 'q1',
                'childrenIds': <String>[],
                'role': 'assistant',
                'content': 'Two.',
                'model': 'model-1',
                'timestamp': 7000,
              },
            },
          },
        },
      );
      await db.chatsDao.insertLocalChatWithCreateOp(
        chat: rows.chat,
        messages: rows.messages,
        blobRows: rows,
        contentHash: createChatContentHash(rows),
      );
      final app = start(online: online);
      app.web.settings = online;
      app.container
          .read(activeConversationProvider.notifier)
          .set(
            await app.container.read(loadConversationProvider(localId).future),
          );
      return app;
    }

    test('is asked for in the chat the server makes', () async {
      final app = await opened(online: true);
      await regenerateHistoricalMessageById(
        app.container,
        'a1',
      ).then((_) {}, onError: (Object _) {});

      final chatId = app.container.read(activeConversationProvider)!.id;
      check(server.getChatById(chatId)).isNotNull();
      check(app.web.answersAskedIn).deepEquals([chatId]);
    });

    test('stays as it is, and is not asked for, while the server cannot make '
        'the chat', () async {
      final app = await opened(online: false);
      await check(regenerateHistoricalMessageById(app.container, 'a1'))
          .throws<StateError>();

      check(app.web.answersAskedIn).isEmpty();
      check(app.container.read(chatMessagesProvider).map((m) => m.content))
          .deepEquals(['Any herons?', 'Two.']);
      check(app.container.read(isChatStreamingProvider)).isFalse();
    });

    test('is asked for in the chat the server made already, its reply lost', () async {
      final stores = (db, device);
      // Stores of its own: what waits on the clock below closes on it too.
      onFakeTime(() async {
        db = AppDatabase(NativeDatabase.memory());
        device = AppDatabase(NativeDatabase.memory());
        final app = await opened(online: true);
        final create = (await db.outboxDao.liveCreateForChat(localId))!;
        final chat = (await db.chatsDao.getChat(localId))!;
        final made = await client.createChat(
          ChatBlobMapper.rowsToBlob(
            chatRowsFromDb(chat, await db.messagesDao.getForChat(localId)),
          )..['id'] = '',
        );
        await db.outboxDao.markFailedRetryable(
          create.seq,
          error: 'timeout',
          nextAttemptAt: 0,
        );
        // The rest of the sync is slow, which is none of this chat's business.
        client.noteListGate = Completer<void>().future;
        final began = clock.now();
        await regenerateHistoricalMessageById(
          app.container,
          'a1',
        ).then((_) {}, onError: (Object _) {});
        check(clock.now().difference(began))
            .isLessThan(const Duration(seconds: 2));

        check(await client.getChatListPage(1)).length.equals(1);
        check(app.web.answersAskedIn).deepEquals([made['id']]);
        app.container.dispose();
        await Future<void>.delayed(Duration.zero);
        await db.close();
        await device.close();
      });
      (db, device) = stores;
    });
  });

  for (final restarted in [true, false]) {
    test(
      'two messages waiting in the chat on screen are both answered once the '
      'device is online, the app ${restarted ? '' : 'not '}restarted '
      'between them',
      () async {
        var app = start(online: false, answering: server);
        await durableSend(app.container, 'Any herons?', null);
        if (restarted) {
          final localId = app.container.read(activeConversationProvider)!.id;
          app.container.dispose();
          app = start(online: false, answering: server);
          app.container
              .read(activeConversationProvider.notifier)
              .set(
                await app.container.read(
                  loadConversationProvider(localId).future,
                ),
              );
          await pumpEventQueue();
        }
        await durableSend(app.container, 'And egrets?', null);

        app.goOnline();
        await app.engine.drainNow();
        await pumpEventQueue();

        check(app.container.read(chatMessagesProvider).map((m) => m.content))
            .deepEquals(['Any herons?', 'Two.', 'And egrets?', 'Two.']);
        check(app.container.read(isChatStreamingProvider)).isFalse();
        check(await db.select(db.outboxOps).get()).isEmpty();
      },
    );
  }

  for (final compares in [false, true]) {
    test('a chat whose first ${compares ? 'comparison' : 'message'} could not '
        'be stored is not taken for a stored one, and left by then, what it '
        'held is New Chat\'s again', () async {
      await db.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON chats '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      final app = start(online: false);
      final c = app.container;
      await c.read(modelsProvider.future);
      Future<void> send() => check(
        compares
            ? durableCompareSend(c, 'Herons?', null, models: [model1, model2])
            : durableSend(c, 'Herons?', null),
      ).throws();
      final box = c.read(contextAttachmentsProvider.notifier);
      List<String> shown() => [
        for (final note in c.read(contextAttachmentsProvider)) note.id,
      ];
      box.addNote(noteId: 'seen', displayName: 'Seen');
      await send();
      final failed = c.read(activeConversationProvider)!;
      check(isUnstoredChat(failed)).isTrue();
      check(shown()).deepEquals(['seen']);
      if (compares) {
        final other = failed.copyWith(id: 'other');
        c.read(draftBoxesProvider).opening(other);
        c.read(activeConversationProvider.notifier).set(other);
        check(shown()).isEmpty();
      }
      startNewChat(c);
      check(shown()).deepEquals(['seen']);

      box
        ..clear()
        ..addNote(noteId: 'sent', displayName: 'Sent');
      final leaving = c.listen(activeConversationProvider, (_, chat) {
        if (chat == null || chat.id == 'other') return;
        scheduleMicrotask(() {
          check(shown()).deepEquals(['sent']);
          startNewChat(c);
          check(shown()).isEmpty();
          box
            ..addNote(noteId: 'typed', displayName: 'Typed')
            ..addNote(noteId: 'sent', displayName: 'Sent');
          if (!compares) return;
          final other = chat.copyWith(id: 'other');
          c.read(draftBoxesProvider).opening(other);
          c.read(activeConversationProvider.notifier).set(other);
        });
      });
      addTearDown(leaving.close);
      await send();
      if (compares) {
        check(shown()).isEmpty();
        startNewChat(c);
      }
      check(shown()).deepEquals(['sent', 'typed']);
    });
  }

  group('a chat written in a folder made here', () {
    const folderId = 'local:0f0c6a52-51f4-4f57-9d0e-3f1f2b0c7a11';

    Future<String> written(ChatApp app) async {
      app.container.read(pendingFolderIdProvider.notifier).set(folderId);
      await durableSend(app.container, 'Any herons?', null);
      await app.engine.drainNow();
      final chatId = app.container.read(activeConversationProvider)!.id;
      check((await db.chatsDao.getChat(chatId))!.folderId).equals(folderId);
      return chatId;
    }

    // Stored under the folder's old id after the server gave it another:
    // nothing here says which.
    test('that is no longer here goes to the server outside any folder, and '
        'is answered', () async {
      final app = start(online: false);
      final localId = await written(app);

      app.goOnline();
      await app.engine.drainNow();

      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      check(server.getChatById(chatId)?['folder_id']).isNull();
      check((await db.chatsDao.getChat(chatId))!.folderId).isNull();
      check(app.runner.asked.map((ask) => ask.chat)).deepEquals([chatId]);
      check(await db.select(db.outboxOps).get()).isEmpty();
    });

    test('and moved there from the server\'s stays where the server has it, '
        'and is answered', () async {
      final kept = server.createFolder(name: 'Lake')['id'] as String;
      final app = start(online: true);
      app.container.read(pendingFolderIdProvider.notifier).set(kept);
      await durableSend(app.container, 'Any herons?', null);
      await app.engine.drainNow();
      final chatId = app.container.read(activeConversationProvider)!.id;
      check(server.getChatById(chatId)?['folder_id']).equals(kept);

      await db.chatsDao.updateEnvelopeWithOutbox(
        chatId,
        folderId: const Value(folderId),
        enqueue: true,
      );
      await durableSend(app.container, 'And egrets?', null);
      await app.engine.drainNow();

      check(server.getChatById(chatId)?['folder_id']).equals(kept);
      check((await db.chatsDao.getChat(chatId))!.folderId).equals(kept);
      check(app.runner.asked).length.equals(2);
      check(await db.select(db.outboxOps).get()).isEmpty();
    });

    test('that still waits to be made itself goes into it, though the chat is '
        'first in the queue', () async {
      final app = start(online: false);
      final localId = await written(app);
      await db.foldersDao.upsertFolderWithOutbox(
        id: folderId,
        name: 'Marsh',
        createIfAbsent: true,
      );

      app.goOnline();
      await app.engine.drainNow();
      await db.customStatement('UPDATE outbox_ops SET next_attempt_at = NULL');
      await app.engine.drainNow();

      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      final made = (await db.select(db.folders).get()).single.id;
      check(made).not((it) => it.equals(folderId));
      check(server.getChatById(chatId)?['folder_id']).equals(made);
      check(app.runner.asked.map((ask) => ask.chat)).deepEquals([chatId]);
    });
  });

  test('only a chat kept nowhere is sent in as a temporary one', () {
    final app = start(online: false);
    Conversation chat(String id) => Conversation(
      id: id,
      title: 'Herons',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    final unsent = chat('local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10');
    for (final (open, temporary) in [
      (null, false),
      (chat('chat-herons'), false),
      (withChatStorageProvenance(unsent, ChatStorageKind.openWebUi), false),
      (unsent, true),
    ]) {
      final facts = chatSendRouteFactsFor(app.container, chat: open);
      check(facts.temporaryChat).equals(temporary);
      check(
        chatSendRoute(facts),
      ).equals(temporary ? ChatSendRoute.temporaryChat : ChatSendRoute.outbox);
    }
  });

  test('a second message sent while its chat is being created goes to the chat '
      'the server made, and takes its note with it', () async {
    client.holdCreate = Completer<void>();
    final app = start(online: true);
    ChatSendPlaceholderHandle? shown;
    // As the composer does whenever the open chat changes.
    app.container.listen(
      activeConversationProvider,
      (_, _) => shown?.ownsActiveChat(app.container),
    );
    final first = durableSend(app.container, 'Any herons?', null);
    await client.creating.future;
    app.container
        .read(contextAttachmentsProvider.notifier)
        .addNote(noteId: 'marsh', displayName: 'Marsh walk');
    final second = durableSend(
      app.container,
      'And egrets?',
      null,
      onAssistantPlaceholderCreated: (handle) => shown = handle,
    );
    await pumpEventQueue();
    client.holdCreate!.complete();
    await Future.wait([first, second]);
    await app.engine.drainNow();

    final chatId = app.container.read(activeConversationProvider)!.id;
    check(isTemporaryChat(chatId)).isFalse();
    check(await asked(chatId)).deepEquals(['Any herons?', 'And egrets?']);
    check(onServer(chatId)).unorderedEquals(['Any herons?', 'And egrets?']);
    check(app.runner.asked.map((ask) => ask.chat)).deepEquals([chatId, chatId]);
    check(app.container.read(contextAttachmentsProvider)).isEmpty();
  });

  test('a message stored as its chat closes is sent', () async {
    final app = start(online: false);
    await durableSend(app.container, 'Any herons?', null);
    final chatId = app.container.read(activeConversationProvider)!.id;
    // What is stored is stored: that the scope is gone by then fails nothing.
    await durableSend(
      app.container,
      'And egrets?',
      null,
      onCommitted: app.container.dispose,
    );
    check(await asked(chatId)).deepEquals(['Any herons?', 'And egrets?']);
  });

  group('what is deleted', () {
    /// Everything of the server's chats, as text.
    String held() => jsonEncode([
      for (final chat in server.getChatList(includeFolders: true))
        server.getChatById(chat['id'] as String),
    ]);

    Future<List<String>> waiting() async => [
      for (final op in await db.select(db.outboxOps).get()) op.kind,
    ];

    Future<String> written(ChatApp app, List<String> questions) async {
      for (final question in questions) {
        await durableSend(app.container, question, null);
      }
      return app.container.read(activeConversationProvider)!.id;
    }

    Future<ChatMessageDeleteOutcome> deleteQuestion(ChatApp app, String text) {
      final question = app.container
          .read(chatMessagesProvider)
          .firstWhere((message) => message.content == text);
      return deleteChatMessageGroup(app.container, [question.id]);
    }

    test('a deleted message leaves the device with its answer, offline too, '
        'and is never sent', () async {
      final app = start(online: false);
      final localId = await written(app, ['Any herons?', 'And egrets?']);

      check(await deleteQuestion(app, 'Any herons?'))
          .equals(ChatMessageDeleteOutcome.deleted);
      check(await asked(localId)).deepEquals(['And egrets?']);
      check(await waiting()).deepEquals(['createChat', 'requestCompletion']);
      check((await db.chatsDao.getChat(localId))!.title).equals('And egrets?');

      app.goOnline();
      await app.engine.drainNow();

      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      check(onServer(chatId)).deepEquals(['And egrets?']);
      check(held()).not((it) => it.contains('herons'));
      final messages = await db.messagesDao.getForChat(chatId);
      check(messages).length.equals(2);
      check(messages.firstWhere((m) => m.role == 'user').parentId).isNull();
      check(app.runner.asked)
          .deepEquals([(chat: chatId, answer: messages.firstWhere((m) => m.role == 'assistant').id)]);
    });

    test('deleting the only question cancels its answer and leaves the chat '
        'empty', () async {
      final app = start(online: false);
      final localId = await written(app, ['Any herons?']);
      await deleteQuestion(app, 'Any herons?');

      check(await waiting()).deepEquals(['createChat']);
      check(await db.messagesDao.getForChat(localId)).isEmpty();

      app.goOnline();
      await app.engine.drainNow();
      check(held()).not((it) => it.contains('herons'));
      check(app.runner.asked).isEmpty();
    });

    test('a message is not deleted, and says so, when it cannot be taken out '
        'of the store', () async {
      final app = start(online: false);
      final localId = await written(app, ['Any herons?']);
      await db.customStatement(
        'CREATE TRIGGER stuck BEFORE DELETE ON messages '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      check(await deleteQuestion(app, 'Any herons?'))
          .equals(ChatMessageDeleteOutcome.persistFailed);
      check(app.container.read(chatMessagesProvider)).length.equals(2);
      check(await asked(localId)).deepEquals(['Any herons?']);
    });

    test('a deleted chat leaves the device, offline too, with nothing asked of '
        'the server', () async {
      final app = start(online: false);
      final localId = await written(app, ['Any herons?']);
      await db.composerDraftsDao.saveDraft(
        scope: 'chat',
        chatId: localId,
        content: 'And egrets?',
        updatedAt: 7000,
      );

      app.web.asked.clear();
      await deleteConversation(app.container, localId);

      check(await db.chatsDao.getChat(localId)).isNull();
      check(await waiting()).isEmpty();
      check(await db.select(db.composerDrafts).get()).isEmpty();
      check(app.web.asked.where((path) => path.contains(localId))).isEmpty();
      check(app.container.read(activeConversationProvider)).isNull();

      app.goOnline();
      await app.engine.drainNow();
      check(client.createChatCalls).equals(0);
    });

    /// A chat of [questions] the server made in a try that lost its reply.
    Future<(ChatApp, String)> triedAndLost(List<String> questions) async {
      final app = start(online: false);
      final localId = await written(app, questions);
      client.loseReply = true;
      app.goOnline();
      await app.engine.drainNow();
      client.loseReply = false;
      check(held()).contains('herons');
      return (app, localId);
    }

    test('a copy the server made in a try that lost its reply comes with the '
        'next sync, the chat deleted here since', () async {
      final (app, localId) = await triedAndLost(['Any herons?']);
      final copy = server.getChatList().single['id'] as String;
      await deleteConversation(app.container, localId);
      await app.pull();
      await app.engine.drainNow();

      check(await db.chatsDao.getChat(copy)).isNotNull();
      check(client.createChatCalls).equals(1);
      check(await db.syncMetaDao.getChatRemapTarget(localId)).isNull();
    });

    // The server has the chat already, so the delete goes there. A second chat
    // without the message would leave the first behind with it.
    test('a message deleted while a pull waits to take the copy sent before is '
        'deleted in that copy', () async {
      final (app, localId) = await triedAndLost(['Any herons?']);
      final copy = server.getChatList().single['id'] as String;
      final turn = Completer<void>();
      final before = app.container
          .read(chatLocksProvider)
          .runExclusive(localId, () => turn.future);
      final deleting = deleteQuestion(app, 'Any herons?');
      await pumpEventQueue();
      final create = (await db.outboxDao.liveCreateForChat(localId))!;
      final claimed = db.outboxDao
          .watchOpBySeq(create.seq)
          .firstWhere((op) => op?.status == OutboxStatus.inFlight);
      final pulling = app.pull();
      await claimed;
      turn.complete();
      await Future.wait([before, deleting, pulling]);

      check(await db.syncMetaDao.getChatRemapTarget(localId)).equals(copy);
      check(await db.messagesDao.getForChat(copy)).isEmpty();
      check(await waiting()).deepEquals(['deleteMessages']);

      await app.engine.drainNow();
      check(client.createChatCalls).equals(1);
      check(onServer(copy)).isEmpty();
      check(await waiting()).isEmpty();
    });

    test('a chat emptied here is not taken for another empty chat', () async {
      final app = start(online: false);
      final localId = await written(app, ['Any herons?']);
      await deleteQuestion(app, 'Any herons?');
      final chat = (await db.chatsDao.getChat(localId))!;
      final other =
          server.createChat(
                ChatBlobMapper.rowsToBlob(chatRowsFromDb(chat, const [])),
              )['id']
              as String;

      await app.pull();
      check(await db.syncMetaDao.getChatRemapTarget(localId)).isNull();
      check(await db.chatsDao.getChat(localId)).isNotNull();
      check(await db.chatsDao.getChat(other)).isNotNull();
    });

    for (final (count, deleted) in [(2, 0), (2, 1), (3, 0), (3, 1)]) {
      test('answer $deleted of a waiting comparison of $count is not asked for '
          'once it is deleted', () async {
        final app = start(online: false);
        await app.container.read(modelsProvider.future);
        await durableCompareSend(
          app.container,
          'Any herons?',
          null,
          models: const [model1, model2, model3].take(count).toList(),
        );
        final localId = app.container.read(activeConversationProvider)!.id;
        Future<OutboxOp> request() async =>
            (await db.select(db.outboxOps).get()).firstWhere(
              (op) => op.kind == 'requestCompletion',
            );
        final all = requestCompletionAnswerIds((await request()).payload);
        check(all).length.equals(count);
        final gone = all.elementAt(deleted);
        final left = [
          for (final id in all)
            if (id != gone) id,
        ];
        await app.container
            .read(chatLocksProvider)
            .runExclusive(
              localId,
              () => db.chatsDao.deleteMessagesHere(
                localId,
                [gone],
                shown: {gone},
              ),
            );

        final payload = RequestCompletionPayload.fromJson(
          jsonDecode((await request()).payload) as Map<String, dynamic>,
        );
        check(payload.assistantMessageId).equals(left.first);
        final row = await db.messagesDao.getMessage(localId, left.first);
        check(payload.model).equals(row!.model!);
        final slots = payload.comparison?.slots;
        check(slots == null).equals(left.length == 1);
        check([...?slots?.map((slot) => slot.assistantMessageId)])
            .deepEquals(left.length == 1 ? [] : left);
      });
    }

    for (final pullFirst in [true, false]) {
      test('a message deleted while a later one waits in an update of its own, '
          'beside a create whose reply was lost, is not sent by either '
          '(${pullFirst ? 'pull' : 'retry'} first)', () async {
        final app = start(online: false);
        final localId = await written(app, ['Any herons?']);
        client.loseReply = true;
        app.goOnline();
        await app.engine.drainNow();
        client.loseReply = false;
        await durableSend(app.container, 'And egrets?', null);
        check(await waiting()).contains('updateChat');
        await deleteQuestion(app, 'Any herons?');
        check(await waiting())
            .deepEquals(['createChat', 'updateChat', 'requestCompletion']);

        app.goOnline();
        if (pullFirst) await app.pull();
        await app.engine.drainNow();
        await app.pull();

        final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
        check(onServer(chatId)).deepEquals(['And egrets?']);
        check(app.runner.asked).length.equals(1);
        check(await waiting()).isEmpty();
      });
    }

    test('a chat deleted while the server makes it is deleted there', () async {
      client.holdCreate = Completer<void>();
      final app = start(online: true);
      final sending = durableSend(app.container, 'Any herons?', null);
      await client.creating.future;
      await pumpEventQueue();
      final localId = app.container.read(activeConversationProvider)!.id;
      app.web.server = server;
      final deleting = deleteConversation(app.container, localId);
      await pumpEventQueue();
      client.holdCreate!.complete();
      await Future.wait([sending, deleting]);

      check(client.createChatCalls).equals(1);
      check(server.getChatList()).isEmpty();
      check(await db.select(db.chats).get()).isEmpty();
    });

    /// 'Any herons?' deleted, of two questions, while the server makes the
    /// chat of both. Gives the chat's server id.
    Future<String> deletedWhileMade(
      ChatApp app, {
      ChatMessageDeleteOutcome outcome = ChatMessageDeleteOutcome.deleted,
    }) async {
      await written(app, ['Any herons?', 'And egrets?']);
      client.holdCreate = Completer<void>();
      app.goOnline();
      final draining = app.engine.drainNow();
      await client.creating.future;
      final deleting = deleteQuestion(app, 'Any herons?');
      await pumpEventQueue();
      client.holdCreate!.complete();
      check(await deleting).equals(outcome);
      await draining;
      await app.engine.drainNow();
      return server.getChatList().single['id'] as String;
    }

    test('a message deleted while the server makes its chat is deleted there '
        'before what is left is asked for', () async {
      final app = start(online: false, answering: server);
      final askedBefore = <int>[];
      client.onDelete = () => askedBefore.add(app.web.answersAskedIn.length);
      final chatId = await deletedWhileMade(app);

      check(askedBefore).deepEquals([0]);
      check(onServer(chatId)).deepEquals(['And egrets?']);
      check(await asked(chatId)).deepEquals(['And egrets?']);
      check(app.web.answersAskedIn).deepEquals([chatId]);
      check(await waiting()).isEmpty();
    });

    test('a message deleted while the server makes its chat stays deleted '
        'while the server cannot be reached for it', () async {
      final app = start(online: false, answering: server);
      client.deleteError = StateError('the server was not reached');
      final chatId = await deletedWhileMade(app);
      check(onServer(chatId)).deepEquals(['Any herons?', 'And egrets?']);

      await app.pull();
      check(await asked(chatId)).deepEquals(['And egrets?']);
      check(app.container.read(chatMessagesProvider).map((m) => m.content))
          .not((it) => it.contains('Any herons?'));
      check(app.web.answersAskedIn).isEmpty();

      client.deleteError = null;
      await app.engine.drainNow();
      check(onServer(chatId)).deepEquals(['And egrets?']);
      check(app.web.answersAskedIn).length.equals(1);
    });

    // The session ended, say, and nobody can tell whose the chat is.
    test('what is left is not asked for while the delete is refused, and is '
        'once it lands', () async {
      final app = start(online: false, answering: server);
      client.deleteError = DioException.badResponse(
        statusCode: 401,
        requestOptions: RequestOptions(),
        response: Response(requestOptions: RequestOptions(), statusCode: 401),
      );
      final chatId = await deletedWhileMade(app);
      final [delete, request] = await db.select(db.outboxOps).get();
      check((delete.kind, delete.status))
          .equals(('deleteMessages', OutboxStatus.pending));
      check(request.kind).equals('requestCompletion');
      check(app.web.answersAskedIn).isEmpty();

      client.deleteError = null;
      await app.engine.drainNow();
      check(onServer(chatId)).deepEquals(['And egrets?']);
      check(app.web.answersAskedIn).deepEquals([chatId]);
      check(await waiting()).isEmpty();
    });

    test('a message is not deleted on the server either when it cannot be '
        'taken out of the store', () async {
      final app = start(online: false, answering: server);
      await db.customStatement(
        'CREATE TRIGGER stuck BEFORE DELETE ON messages '
        "WHEN OLD.chat_id NOT LIKE 'local:%' "
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      final chatId = await deletedWhileMade(
        app,
        outcome: ChatMessageDeleteOutcome.persistFailed,
      );
      check(onServer(chatId)).deepEquals(['Any herons?', 'And egrets?']);
      check(await asked(chatId)).deepEquals(['Any herons?', 'And egrets?']);
    });

    // Just before the request is made, with what was read before.
    for (final own in [true, false]) {
      test('a request taken up as ${own ? 'its' : 'an earlier'} question is '
          'deleted ${own ? 'is not made' : 'is made after the delete'}',
          () async {
        final app = start(online: false, answering: server);
        await written(app, ['Any herons?', 'And egrets?']);
        final requests = [
          for (final op in await db.select(db.outboxOps).get())
            if (op.kind == 'requestCompletion') op.seq,
        ];
        Future<void> due(int seq, String at) => db.customStatement(
          'UPDATE outbox_ops SET next_attempt_at = $at WHERE seq = $seq',
        );
        app.online = true;
        app.container.invalidate(isOnlineProvider);
        await db.customStatement('UPDATE outbox_ops SET next_attempt_at = NULL');
        for (final seq in requests.skip(own ? 0 : 1)) {
          await due(seq, '9999999999');
        }
        await app.engine.drainNowForDatabase(db);
        final chatId = server.getChatList().single['id'] as String;
        final made = app.web.answersAskedIn.length;
        check(made).equals(own ? 0 : 1);

        final askedBefore = <int>[];
        client.onDelete = () => askedBefore.add(app.web.answersAskedIn.length);
        final question = (await db.messagesDao.getForChat(chatId))
            .firstWhere((row) => row.content == 'Any herons?')
            .id;
        final hold = app.web.holdSettings = Completer<void>();
        // Else the second goes by those read for the first, and asks nothing.
        app.container.read(openWebUiUserSettingsCacheProvider).clear();
        await due(requests[own ? 0 : 1], 'NULL');
        final draining = app.engine.drainNowForDatabase(db);
        await app.web.settingsAsked.future;
        await app.container.read(chatLocksProvider).runExclusive(
          chatId,
          () => db.chatsDao.deleteMessagesHere(
            chatId,
            [question],
            shown: {question},
          ),
        );
        hold.complete();
        await draining;
        await app.engine.drainNow();

        check(askedBefore).deepEquals([made]);
        check(app.web.answersAskedIn).length.equals(made + 1);
        check(onServer(chatId)).deepEquals(['And egrets?']);
        check(await waiting()).isEmpty();
      });
    }

    test('an answer deleted as it is about to be asked for does not come back '
        'to the open chat', () async {
      final app = start(online: false, answering: server);
      await written(app, ['Any herons?']);
      final hold = app.web.holdSettings = Completer<void>();
      app.goOnline();
      final draining = app.engine.drainNow();
      await app.web.settingsAsked.future;
      final chatId = app.container.read(activeConversationProvider)!.id;
      final shown = app.container.read(chatMessagesProvider);
      // As the page does, before the store.
      app.container.read(chatMessagesProvider.notifier).setMessages(const []);
      await app.container.read(chatLocksProvider).runExclusive(
        chatId,
        () => db.chatsDao.deleteMessagesHere(
          chatId,
          [shown.first.id],
          shown: {for (final message in shown) message.id},
        ),
      );
      hold.complete();
      await draining;

      check(app.container.read(chatMessagesProvider)).isEmpty();
      check(app.web.answersAskedIn).isEmpty();
    });

    test('a request taken up as its chat is deleted is not made', () async {
      final app = start(online: false, answering: server);
      final localId = await written(app, ['Any herons?']);
      startNewChat(app.container);
      final request = (await db.select(db.outboxOps).get()).last;
      final takenUp = db.outboxDao
          .watchOpBySeq(request.seq)
          .firstWhere((op) => op?.status == OutboxStatus.inFlight);
      final hold = app.web.holdSettings = Completer<void>();
      app.goOnline();
      final draining = app.engine.drainNow();
      await takenUp;
      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      await deleteConversation(app.container, chatId);
      hold.complete();
      await draining;

      await app.engine.drainNow();

      check(server.getChatList()).isEmpty();
      check(app.web.asked).not((it) => it.contains('/api/chat/completions'));
      check(await waiting()).isEmpty();
    });

    test('a chat whose creation failed is due at once after a delete, in the '
        'next run of the app too', () async {
      final (app, localId) = await triedAndLost(['Any herons?', 'And egrets?']);
      await deleteQuestion(app, 'Any herons?');
      app.container.dispose();

      final again = start(online: true);
      await again.engine.drainNowForDatabase(db);
      final chatId = await db.syncMetaDao.getChatRemapTarget(localId);
      check(chatId).isNotNull();
      check(onServer(chatId!)).deepEquals(['And egrets?']);
      check(await waiting()).isEmpty();
    });

    test('what is left in the open chat after a delete is answered once the '
        'device is online, and the chat is named by it', () async {
      final app = start(online: false, answering: server);
      await written(app, ['Any herons?', 'And egrets?']);
      await deleteQuestion(app, 'Any herons?');
      check(app.container.read(activeConversationProvider)!.title)
          .equals('And egrets?');

      app.goOnline();
      await app.engine.drainNow();
      await pumpEventQueue();
      check(app.container.read(chatMessagesProvider).map((m) => m.content))
          .deepEquals(['And egrets?', 'Two.']);
      check(app.web.asked.where((path) => path.contains('local:'))).isEmpty();
      check(await waiting()).isEmpty();
    });

    /// Names, files, pins and archives [chatId] of [app].
    Future<void> arrange(ChatApp app, String chatId, {bool archive = true}) async {
      await renameOpenWebUiConversation(app.container, chatId, 'Wading birds');
      await moveOpenWebUiConversation(app.container, chatId, 'birds');
      await pinConversation(app.container, chatId, true);
      if (archive) await archiveConversation(app.container, chatId, true);
    }

    /// The one chat [server] has, and what [arrange] changes in it, there and
    /// here.
    Future<void> checkArranged(String localId) async {
      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      final chat = server.getChatById(chatId)!;
      check(
        (
          (chat['chat'] as Map)['title'],
          chat['folder_id'],
          chat['pinned'],
          chat['archived'],
        ),
      ).equals(('Wading birds', 'birds', true, true));
      final row = (await db.select(db.chats).get()).single;
      check((row.id, row.title, row.folderId, row.pinned, row.archived))
          .equals((chatId, 'Wading birds', 'birds', true, true));
      check(client.createChatCalls).equals(1);
      check(await waiting()).isEmpty();
    }

    test('a new name, a folder, a pin and the archive are kept offline and '
        'reach the server once it has the chat', () async {
      server.seedFolder('birds');
      final app = start(online: false);
      final localId = await written(app, ['Any herons?']);
      app.web.asked.clear();

      await arrange(app, localId, archive: false);
      final open = app.container.read(activeConversationProvider)!;
      check((open.title, open.folderId, open.pinned))
          .equals(('Wading birds', 'birds', true));
      await archiveConversation(app.container, localId, true);
      check(app.container.read(activeConversationProvider)).isNull();
      check(app.web.asked.where((path) => path.contains('local:'))).isEmpty();

      app.goOnline();
      await app.engine.drainNow();
      await checkArranged(localId);
      await app.pull();
      await checkArranged(localId);
    });

    test('the first answer still asks for a title when nobody named the chat, '
        'an update of it sent before', () async {
      final app = start(online: false, answering: server);
      final localId = await written(app, ['Any herons?', 'And egrets?']);
      await pinConversation(app.container, localId, true);
      await deleteQuestion(app, 'Any herons?');

      app.goOnline();
      await app.engine.drainNow();
      await pumpEventQueue();
      check(app.web.tasksAsked.single)
          .isA<Map<String, dynamic>>()
          .containsKey('title_generation');
    });

    test('a name given stays when a message is deleted after it, which sends '
        'the answers left behind it', () async {
      final app = start(online: false, answering: server);
      final localId = await written(app, ['Any herons?', 'And egrets?']);
      await renameOpenWebUiConversation(app.container, localId, 'Birds');
      await deleteQuestion(app, 'Any herons?');
      check((await db.chatsDao.getChat(localId))!.title).equals('Birds');

      app.goOnline();
      await app.engine.drainNow();
      await pumpEventQueue();
      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      check((server.getChatById(chatId)!['chat'] as Map)['title'])
          .equals('Birds');
      check(client.sent.single).not((it) => it.contains('herons'));
      check(held()).not((it) => it.contains('herons'));
      check(app.web.tasksAsked).length.equals(1);
      check(app.web.tasksAsked.single)
          .isA<Map<String, dynamic>>()
          .deepEquals({'tags_generation': true, 'follow_up_generation': true});
    });

    /// An update queued before edits were named, as an upgrade leaves it.
    Future<void> oldUpdate(String chatId) => db
        .into(db.outboxOps)
        .insert(
          OutboxOpsCompanion.insert(
            kind: OutboxKind.updateChat.name,
            chatId: Value(chatId),
            payload: const Value('{}'),
          ),
        );

    Future<void> rename(ChatApp app, String title) => renameOpenWebUiConversation(
      app.container,
      app.container.read(activeConversationProvider)!.id,
      title,
    );

    for (final (how, title, name)
        in <(String, String, Future<void> Function(ChatApp app))>[
          (
            'given, its first question deleted after',
            'Birds',
            (app) async {
              await durableSend(app.container, 'And egrets?', null);
              await rename(app, 'Birds');
              await deleteQuestion(app, 'Any herons?');
            },
          ),
          (
            'given before the question that is left was sent',
            'Birds',
            (app) async {
              await rename(app, 'Birds');
              await deleteQuestion(app, 'Any herons?');
              await durableSend(app.container, 'And egrets?', null);
            },
          ),
          (
            'the chat has, confirmed',
            'Any herons?',
            (app) => rename(app, 'Any herons?'),
          ),
          (
            'the chat has, confirmed, its first question deleted after',
            'Any herons?',
            (app) async {
              await durableSend(app.container, 'And egrets?', null);
              await rename(app, 'Any herons?');
              await deleteQuestion(app, 'Any herons?');
            },
          ),
          (
            'given to a chat with an old update waiting',
            'Birds',
            (app) async {
              await oldUpdate(app.container.read(activeConversationProvider)!.id);
              await rename(app, 'Birds');
            },
          ),
        ]) {
      test('a name $how, stays after a restart', () async {
        var app = start(online: false);
        final localId = await written(app, ['Any herons?']);
        await name(app);
        app.container.dispose();

        app = start(online: true, answering: server);
        await app.engine.drainNow();
        await pumpEventQueue();
        final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
        check((await db.chatsDao.getChat(chatId))!.title).equals(title);
        check((server.getChatById(chatId)!['chat'] as Map)['title'])
            .equals(title);
        check(app.web.tasksAsked).length.equals(1);
        check(app.web.tasksAsked.single)
            .isA<Map<String, dynamic>>()
            .not((it) => it.containsKey('title_generation'));
      });
    }

    for (final (how, title) in [
      ('given', 'Birds'),
      ('the chat has, confirmed', 'Any herons?'),
    ]) {
      test('a name $how, while the request for the first answer is prepared '
          'stays', () async {
        final app = start(online: false, answering: server);
        await written(app, ['Any herons?']);
        final hold = app.web.holdSettings = Completer<void>();
        app.goOnline();
        final draining = app.engine.drainNow();
        await app.web.settingsAsked.future;
        final renaming = rename(app, title);
        await pumpEventQueue();
        hold.complete();
        await Future.wait([draining, renaming]);
        await pumpEventQueue();
        check(app.web.tasksAsked.single)
            .isA<Map<String, dynamic>>()
            .not((it) => it.containsKey('title_generation'));
      });
    }

    test('an old update waiting does not keep a deleted question as the name '
        'of the chat', () async {
      final app = start(online: false);
      final localId = await written(app, ['Any herons?', 'And egrets?']);
      await oldUpdate(localId);
      await deleteQuestion(app, 'Any herons?');
      check((await db.chatsDao.getChat(localId))!.title).equals('And egrets?');
    });

    test('a pin set on another device stays when a chat with an old update '
        'waiting gets its id', () async {
      final app = start(online: false);
      final localId = await written(app, ['Any herons?']);
      await oldUpdate(localId);
      client.holdReply = Completer<void>();
      app.goOnline();
      final draining = app.engine.drainNow();
      await client.made.future;
      final chatId = server.getChatList().single['id'] as String;
      server.togglePin(chatId);
      await app.pull();
      client.holdReply!.complete();
      await draining;
      await app.engine.drainNow();

      check(server.getChatById(chatId)!['pinned']).equals(true);
      check((await db.select(db.chats).get()).single)
        ..has((row) => row.id, 'id').equals(chatId)
        ..has((row) => row.pinned, 'pinned').isTrue();
    });

    for (final refused in [false, true]) {
    test('changes of a chat go past an answer ${refused ? 'the app refused to '
        'ask for' : 'given up on'}, which stays as it was there and can be '
        'retried', () async {
      server.seedFolder('birds');
      final app = start(online: false);
      final localId = await written(app, ['Any herons?']);
      final op = (await db.select(db.outboxOps).get())
          .singleWhere((op) => op.kind == OutboxKind.requestCompletion.name);
      await db.outboxDao.markParked(op.seq, error: 'no such model');
      app.goOnline();
      await app.engine.drainNow();
      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      final answerId = requestCompletionAnswerIds(op.payload).single;
      Object? answer() => (((server.getChatById(chatId)!['chat']
          as Map)['history'] as Map)['messages'] as Map)[answerId];
      final asCreated = jsonEncode(answer());
      if (refused) {
        await db.messagesDao.markAssistantCompletionRefused(
          chatId: chatId,
          messageId: answerId,
          error: const ChatMessageError(content: 'No such model.'),
        );
      }

      await db.chatsDao.updateEnvelopeWithOutbox(
        chatId,
        title: const Value('Wading birds'),
        enqueue: true,
      );
      final clock = db.chatsDao.localTitleClock;
      await app.engine.drainNow();
      check((server.getChatById(chatId)!['chat'] as Map)['title'])
          .equals('Wading birds');
      // A list read before this keeps the name.
      check(db.chatsDao.titleWrittenSince(chatId, clock)).isTrue();
      check(jsonEncode(answer())).equals(asCreated);
      check((await db.outboxDao.opBySeq(op.seq))!.status)
          .equals(OutboxStatus.failed);
      check(app.runner.asked).isEmpty();
      // Here it still says why, also once the server's copy was read: as it
      // is, and changed by another device.
      Future<bool> saysWhy() async =>
          (await db.messagesDao.getMessage(chatId, answerId))!
              .payload
              .contains('No such model.');
      check(await saysWhy()).equals(refused);
      await app.engine.pullChatNow(chatId);
      check(await saysWhy()).equals(refused);
      server
        ..tick(60)
        ..togglePin(chatId);
      await app.pull();
      check(await saysWhy()).equals(refused);

      await db.outboxDao.requeueParked(op.seq, nowEpochSeconds: 0);
      await app.engine.drainNow();
      check(app.runner.asked)
          .deepEquals([(chat: chatId, answer: answerId)]);
      check(await waiting()).isEmpty();
    });
    }

    test('a change past a refused answer the server holds unfinished stops no '
        'reply that runs in the chat', () async {
      final app = start(online: false);
      final localId = await written(app, ['Any herons?']);
      final op = (await db.select(db.outboxOps).get())
          .singleWhere((op) => op.kind == OutboxKind.requestCompletion.name);
      await db.outboxDao.markParked(op.seq, error: 'no such model');
      app.goOnline();
      await app.engine.drainNow();
      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      final answerId = requestCompletionAnswerIds(op.payload).single;
      final history = Map<String, dynamic>.from(
        (server.getChatById(chatId)!['chat'] as Map)['history'] as Map,
      );
      final messages = Map<String, dynamic>.from(history['messages'] as Map);
      messages[answerId] = {...messages[answerId] as Map, 'done': false};
      server
        ..saveFromTask(chatId, {
          'history': {...history, 'messages': messages},
        })
        // Another device's reply.
        ..runTask(chatId, 'task-elsewhere');
      await db.messagesDao.markAssistantCompletionRefused(
        chatId: chatId,
        messageId: answerId,
        error: null,
      );

      await db.chatsDao.updateEnvelopeWithOutbox(
        chatId,
        title: const Value('Wading birds'),
        enqueue: true,
      );
      await app.engine.drainNow();
      check((server.getChatById(chatId)!['chat'] as Map)['title'])
          .equals('Wading birds');
      check(server.chatStops).isEmpty();
      check(server.getTaskIdsByChat(chatId)).deepEquals(['task-elsewhere']);
    });

    for (final early in [true, false]) {
      test('they reach the copy the server made in a try whose reply was lost, '
          '${early ? 'made before' : 'made after'} it', () async {
        server.seedFolder('birds');
        final app = start(online: false);
        final localId = await written(app, ['Any herons?']);
        if (early) await arrange(app, localId);
        client.loseReply = true;
        app.goOnline();
        await app.engine.drainNow();
        client.loseReply = false;
        if (!early) await arrange(app, localId);

        await app.pull();
        await app.engine.drainNow();
        await checkArranged(localId);
      });
    }

    test('they are kept when a pull stores the chat the server just made '
        'before its reply arrives', () async {
      server.seedFolder('birds');
      final app = start(online: false);
      final localId = await written(app, ['Any herons?']);
      await arrange(app, localId);
      client.holdReply = Completer<void>();
      app.goOnline();
      final draining = app.engine.drainNow();
      await client.made.future;
      await app.pull();
      check(await db.select(db.chats).get()).length.equals(2);
      client.holdReply!.complete();
      await draining;
      await app.engine.drainNow();

      await checkArranged(localId);
    });

    test('they are made on the server when it is making the chat meanwhile',
        () async {
      server.seedFolder('birds');
      client.holdCreate = Completer<void>();
      final app = start(online: true);
      final sending = durableSend(app.container, 'Any herons?', null);
      await client.creating.future;
      await pumpEventQueue();
      final localId = app.container.read(activeConversationProvider)!.id;
      app.web.server = server;
      final arranging = arrange(app, localId);
      await pumpEventQueue();
      client.holdCreate!.complete();
      await Future.wait([sending, arranging]);

      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      final made = server.getChatById(chatId)!;
      check(
        (
          (made['chat'] as Map)['title'],
          made['folder_id'],
          made['pinned'],
          made['archived'],
        ),
      ).equals(('Wading birds', 'birds', true, true));
      final chat = '/api/v1/chats/$chatId';
      check(app.web.asked)..contains(chat)..contains('$chat/folder');
      check(app.web.asked.where((path) => path.contains('local:'))).isEmpty();
    });

    test('a message deleted between two others leaves the later one after the '
        'earlier', () async {
      final app = start(online: false);
      final localId = await written(app, [
        'Any herons?',
        'And egrets?',
        'And storks?',
      ]);
      await deleteQuestion(app, 'And egrets?');
      await durableSend(app.container, 'And cranes?', null);

      app.goOnline();
      await app.engine.drainNow();
      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      check(
        (await app.container.read(loadConversationProvider(chatId).future))
            .messages
            .where((message) => message.role == 'user')
            .map((message) => message.content),
      ).deepEquals(['Any herons?', 'And storks?', 'And cranes?']);
      check(held()).not((it) => it.contains('egrets'));
      check(app.runner.asked).length.equals(3);
    });
  });

  const localId = 'local:0f0c6a52-51f4-4f57-9d0e-3f1f2b0c7a11';

  /// The id the server gives folder [localId], made here with its draft open.
  Future<String> made(ChatApp app) async {
    await db.foldersDao.upsertFolderWithOutbox(
      id: localId,
      name: 'Marsh',
      createIfAbsent: true,
    );
    // As the app does: the draft's folder takes its server id in place.
    final folder = app.container.read(pendingFolderIdProvider.notifier)
      ..set(localId);
    app.engine.remapEvents
        .where((event) => event.entityKind == 'folder')
        .listen((event) => folder.set(event.toId));
    app.goOnline();
    await app.engine.drainNow();
    final id = app.container.read(pendingFolderIdProvider)!;
    check(id).not((it) => it.startsWith('local:'));
    return id;
  }

  for (final compares in [false, true]) {
    test('a ${compares ? 'comparison' : 'message'} stored under the id its '
        'folder had here goes to the folder the server made of it', () async {
      final app = start(online: false);
      await app.container.read(modelsProvider.future);
      final folderId = await made(app);
      // As a voice call's first message does with the folder it was begun in.
      app.container.read(pendingFolderIdProvider.notifier).set(localId);
      if (compares) {
        await durableCompareSend(
          app.container,
          'Any herons?',
          null,
          models: const [model1, model2],
        );
      } else {
        await durableSend(app.container, 'Any herons?', null);
      }
      await app.engine.drainNow();

      final chatId = app.container.read(activeConversationProvider)!.id;
      check(server.getChatById(chatId)?['folder_id']).equals(folderId);
      check((await db.chatsDao.getChat(chatId))!.folderId).equals(folderId);
    });
  }

  for (final compares in [false, true]) {
    test('a ${compares ? 'comparison' : 'message'} is shown in its chat, though '
        'new chats have got a folder since it was sent', () async {
      final app = start(online: false);
      await app.container.read(modelsProvider.future);
      final folder = app.container.read(pendingFolderIdProvider.notifier);
      var filed = false;
      final sending = app.container.listen(chatMessagesProvider, (_, shown) {
        if (filed || shown.isEmpty) return;
        filed = true;
        // As once the account's folders are read: New Chat stays on show.
        scheduleMicrotask(() => folder.fileIn(localId));
      });
      addTearDown(sending.close);
      compares
          ? await durableCompareSend(
              app.container,
              'Any herons?',
              null,
              models: const [model1, model2],
            )
          : await durableSend(app.container, 'Any herons?', null);
      check(filed).isTrue();
      final chat = app.container.read(activeConversationProvider);
      check(chat).isNotNull();
      check(app.container.read(chatMessagesProvider).first.content)
          .equals('Any herons?');
    });
  }

  test('a chat moved to a folder by the id it had here goes to the folder the '
      'server made of it', () async {
    final app = start(online: false);
    final folderId = await made(app);
    app.container.read(pendingFolderIdProvider.notifier).clear();
    await durableSend(app.container, 'Any herons?', null);
    await app.engine.drainNow();
    final chatId = app.container.read(activeConversationProvider)!.id;
    check(server.getChatById(chatId)?['folder_id']).isNull();

    await db.chatsDao.updateEnvelopeWithOutbox(
      chatId,
      folderId: const Value(localId),
      enqueue: true,
    );
    await app.engine.drainNow();

    check(server.getChatById(chatId)?['folder_id']).equals(folderId);
    check((await db.chatsDao.getChat(chatId))!.folderId).equals(folderId);
  });
}
