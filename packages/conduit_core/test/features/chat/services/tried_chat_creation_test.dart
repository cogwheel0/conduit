import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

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
    final app = ChatApp(
      db,
      device,
      client,
      online: online,
      answering: answering,
    );
    addTearDown(app.container.dispose);
    return app;
  }

  List<String> onServer(String chatId) {
    final chat = server.getChatById(chatId)!['chat'] as Map;
    final messages = (chat['history'] as Map)['messages'] as Map;
    return [
      for (final message in messages.values.cast<Map>())
        if (message['role'] == 'user') message['content'] as String,
    ];
  }

  Future<List<String>> waiting() async => [
    for (final op in await db.select(db.outboxOps).get()) op.kind,
  ];

  Future<String> written(ChatApp app, List<String> questions) async {
    for (final question in questions) {
      await durableSend(app.container, question, null);
    }
    return app.container.read(activeConversationProvider)!.id;
  }

  Future<void> due() =>
      db.customStatement('UPDATE outbox_ops SET next_attempt_at = 0');

  /// The creation reaches the server, which makes the chat, and its reply
  /// is lost. No pull runs before the next try.
  Future<(ChatApp, String)> replyLost() async {
    final app = start(online: false);
    final localId = await written(app, ['Any herons?']);
    client.loseReply = true;
    app.goOnline();
    await app.engine.drainNow();
    client.loseReply = false;
    check(client.createChatCalls).equals(1);
    check(await db.syncMetaDao.getChatRemapTarget(localId)).isNull();
    await due();
    return (app, localId);
  }

  Future<void> isOne(String localId) async {
    final onServer = server.getChatList().single['id'] as String;
    check(await db.syncMetaDao.getChatRemapTarget(localId)).equals(onServer);
    check((await db.select(db.chats).get()).single.id).equals(onServer);
    check(await waiting()).isEmpty();
  }

  test(
    'a chat whose creation was tried is looked for before it is created again',
    () async {
      final (app, localId) = await replyLost();
      final archived = client.archivedListPageRequests;
      final (lists, bodies) = (
        client.chatListPageRequests,
        client.chatFetchStarts.length,
      );

      await app.engine.drainOutbox();

      check(client.createChatCalls).equals(1);
      check(client.chatListPageRequests - lists).equals(1);
      check(client.archivedListPageRequests).equals(archived);
      // Once to know it, and once as it is by the time it is joined.
      check(client.chatFetchStarts.length - bodies).equals(2);
      await isOne(localId);
      check(app.runner.asked).length.equals(1);
    },
  );

  test('a chat whose creation was tried is found when a pull stored it here while its reply was on the way', () async {
    final app = start(online: false);
    final localId = await written(app, ['Any herons?']);
    client.holdReply = Completer<void>();
    app.goOnline();
    await due();
    final draining = app.engine.drainOutbox();
    await client.made.future;
    await app.pull();
    final reply = client.holdReply!;
    client.holdReply = null;
    reply.completeError(StateError('the reply was lost'));
    await draining;
    await durableSend(app.container, 'And egrets?', null);
    await due();

    await app.engine.drainOutbox();
    await due();
    await app.engine.drainOutbox();

    check(client.createChatCalls).equals(1);
    await isOne(localId);
    check(onServer(server.getChatList().single['id'] as String))
        .unorderedEquals(['Any herons?', 'And egrets?']);
  });

  test('a chat whose creation was tried is looked for after the app was closed in the middle of it', () async {
    final (_, localId) = await replyLost();
    // As the app leaves it: neither failed nor done.
    await db.customStatement(
      "UPDATE outbox_ops SET status = 'inFlight', attempts = 0 "
      "WHERE kind = 'createChat'",
    );
    final app = start(online: true);

    await app.engine.drainNow();

    check(client.createChatCalls).equals(1);
    await isOne(localId);
  });

  // While both are shown, the chat and the copy a pull stored of it.
  for (final (what, words) in [
    ('changed in the copy comes along', null),
    ('changed in both is as in the chat', 'Three herons.'),
  ]) {
    test('what is $what, when the reply arrives', () async {
      final app = start(online: false);
      final localId = await written(app, ['Any herons?']);
      final answer = (await db.messagesDao.getForChat(localId))
          .firstWhere((message) => message.role == 'assistant')
          .id;
      Future<void> edit(String chatId, String text, {String? title}) async {
        await db.chatsDao.saveAnswerTextWithOutbox(
          chatId,
          answer,
          text: text,
          updatedAt: 7000,
        );
        await db.chatsDao.updateEnvelopeWithOutbox(
          chatId,
          title: Value.absentIfNull(title),
          pinned: title == null ? const Value(true) : const Value.absent(),
          enqueue: true,
        );
      }

      client.holdReply = Completer<void>();
      app.goOnline();
      await due();
      final draining = app.engine.drainOutbox();
      await client.made.future;
      await app.pull();
      final id = server.getChatList().single['id'] as String;
      await edit(id, 'Two herons.');
      if (words != null) await edit(localId, words, title: 'Waders');
      final reply = client.holdReply!;
      client.holdReply = null;
      reply.complete();
      await draining;
      for (var i = 0; i < 2; i++) {
        await due();
        await app.engine.drainNow();
      }

      check(client.createChatCalls).equals(1);
      check(await waiting()).isEmpty();
      final chat = (await db.select(db.chats).get()).single;
      final stored = server.getChatById(id)!;
      final messages =
          ((stored['chat'] as Map)['history'] as Map)['messages'] as Map;
      final title = words == null ? 'Any herons?' : 'Waders';
      check((chat.title, chat.pinned)).equals((title, true));
      check((stored['title'], stored['pinned'])).equals((title, true));
      check((await db.messagesDao.getMessage(id, answer))!.content)
          .equals(words ?? 'Two herons.');
      check((messages[answer] as Map)['content'])
          .equals(words ?? 'Two herons.');
    });
  }

  // A copy that is not stored, each time the chat is read, holds back what
  // sends the chat's words. Either op is alone, as one would hold the other.
  for (final (why, fail) in [
    ('not read', (String id) => client.failChatIds.add(id)),
    ('not found, as behind a proxy', (String id) => client.nullChatIds.add(id)),
    ('read but not stored', (String id) => db.chatsDao.notePushLanded(id)),
  ]) {
    for (final kind in ['updateChat', 'requestCompletion']) {
      test(
        'a chat found again whose copy is then $why is read before its $kind '
        'goes out',
        () async {
          final (app, localId) = await replyLost();
          final id = server.getChatList().single['id'] as String;
          final chat = server.getChatById(id)!['chat'] as Map;
          final history = chat['history'] as Map<String, dynamic>;
          final question = (history['messages'] as Map).values
              .cast<Map>()
              .firstWhere((message) => message['role'] == 'user');
          question['content'] = 'Any grey herons?';
          server.saveFromTask(id, {'history': history});
          if (kind == 'updateChat') {
            await renameOpenWebUiConversation(app.container, localId, 'Waders');
            await (db.delete(
              db.outboxOps,
            )..where((t) => t.kind.equals('requestCompletion'))).go();
          }
          // Not before the read by which the chat is known.
          client.onRead = fail;

          await app.engine.drainOutbox();
          await due();
          await app.engine.drainOutbox();

          check(await db.syncMetaDao.getChatRemapTarget(localId)).equals(id);
          check(client.updates).isEmpty();
          check(app.runner.asked).isEmpty();
          check(await waiting()).deepEquals([kind]);

          client
            ..onRead = null
            ..failChatIds.clear()
            ..nullChatIds.clear();
          await due();
          await app.engine.drainOutbox();

          check(client.createChatCalls).equals(1);
          await isOne(localId);
          if (kind == 'updateChat') {
            check(server.getChatById(id)!['title']).equals('Waders');
          } else {
            check(app.runner.asked).length.equals(1);
          }
          check(onServer(id)).deepEquals(['Any grey herons?']);
          check(
                (await db.messagesDao.getMessage(
                  id,
                  question['id'] as String,
                ))!,
              )
              .has((message) => message.content, 'content')
              .equals('Any grey herons?');
        },
      );
    }
  }

  for (final mark in ['stopped', 'held', 'submitted']) {
    test('a $mark question of a chat that cannot be read is settled all the '
        'same', () async {
      final (app, _) = await replyLost();
      client.onRead = client.failChatIds.add;
      await db.customStatement(
        "UPDATE outbox_ops SET payload = json_set(payload, '\$.$mark', "
        "json('true')) WHERE kind = 'requestCompletion'",
      );

      await app.engine.drainOutbox();
      await due();
      await app.engine.drainOutbox();

      check(app.runner.asked).length.equals(1);
      check(await waiting()).isEmpty();
    });
  }

  test(
    'a question that waited for the read of its chat goes out with the words '
    'just read',
    () async {
      final app = start(online: false, answering: server);
      final localId = await written(app, ['Any herons?']);
      client.loseReply = true;
      app.goOnline();
      await app.engine.drainNow();
      client.loseReply = false;
      final id = server.getChatList().single['id'] as String;
      final chat = server.getChatById(id)!['chat'] as Map;
      final history = chat['history'] as Map<String, dynamic>;
      (history['messages'] as Map).values.cast<Map>().firstWhere(
        (message) => message['role'] == 'user',
      )['content'] = 'Any grey herons?';
      server.saveFromTask(id, {'history': history});
      client.onRead = client.failChatIds.add;
      await due();
      await app.engine.drainOutbox();
      check(await db.syncMetaDao.getChatRemapTarget(localId)).equals(id);
      check(app.web.questionsSent).isEmpty();

      client
        ..onRead = null
        ..failChatIds.clear();
      await due();
      await app.engine.drainOutbox();

      check(app.web.questionsSent).deepEquals(['Any grey herons?']);
    },
  );

  for (final (pulls, elsewhere, title) in [
    (false, null, 'And egrets?'),
    (true, null, 'And egrets?'),
    (false, 'Birds', 'Birds'),
    (true, 'Birds', 'Birds'),
  ]) {
    test('a chat found again by ${pulls ? 'a pull' : 'the next try'} is no '
        'longer named after the question deleted here since, but keeps the '
        'name ${elsewhere ?? 'the next one gives it'}', () async {
      final app = start(online: false);
      final localId = await written(app, ['Any herons?', 'And egrets?']);
      client.loseReply = true;
      app.goOnline();
      await app.engine.drainNow();
      client.loseReply = false;
      final id = server.getChatList().single['id'] as String;
      if (elsewhere != null) server.saveFromTask(id, {'title': elsewhere});
      await deleteChatMessageGroup(app.container, [
        app.container.read(chatMessagesProvider).first.id,
      ]);

      if (pulls) await app.pull();
      for (var i = 0; i < 3; i++) {
        await due();
        await app.engine.drainNow();
      }

      check(client.createChatCalls).equals(1);
      await isOne(localId);
      check(server.getChatById(id)!['title']).equals(title);
      check((await db.chatsDao.getChat(id))!.title).equals(title);
    });
  }

  test('a chat found again whose read then fails is read by the next sync, '
      'whatever its date', () async {
    final (app, localId) = await replyLost();
    // Nothing else of it waits to be sent.
    await (db.delete(
      db.outboxOps,
    )..where((t) => t.kind.equals('requestCompletion'))).go();
    final id = server.getChatList().single['id'] as String;
    final chat = server.getChatById(id)!['chat'] as Map;
    final history = chat['history'] as Map<String, dynamic>;
    (history['messages'] as Map)['elsewhere'] = {
      'id': 'elsewhere',
      'parentId': history['currentId'],
      'childrenIds': <String>[],
      'role': 'user',
      'content': 'And storks?',
      'timestamp': 7000,
    };
    server.saveFromTask(id, {'history': history});
    client.onRead = client.failChatIds.add;
    await app.engine.drainOutbox();
    await isOne(localId);
    check(await db.messagesDao.getMessage(id, 'elsewhere')).isNull();
    // Long past its date, and not held back by it.
    await db.syncMetaDao.setPullWatermark(9000);
    server.seedChat(
      id: 'other',
      blob: const {'title': 'Other'},
      createdAt: 9100,
      updatedAt: 9100,
    );
    check((await app.pull()).success).isTrue();
    check(await db.syncMetaDao.getPullWatermark()).equals(9100);
    client
      ..onRead = null
      ..failChatIds.clear();
    await db.syncMetaDao.setPullWatermark(10000);

    await app.pull();
    check(await db.messagesDao.getMessage(id, 'elsewhere')).isNotNull();

    final reads = client.chatFetchStarts.length;
    await app.pull();
    check(client.chatFetchStarts.length).equals(reads);
  });

  test(
    'a chat whose creation was tried is found among the archived ones',
    () async {
      final (app, localId) = await replyLost();
      final id = server.getChatList().single['id'] as String;
      server.toggleArchive(id);

      await app.engine.drainOutbox();

      check(client.createChatCalls).equals(1);
      check(await db.syncMetaDao.getChatRemapTarget(localId)).equals(id);
      check((await db.chatsDao.getChat(id))!.archived).isTrue();
    },
  );

  test(
    'a clone of a chat whose creation was tried is not taken for it',
    () async {
      final (app, localId) = await replyLost();
      final id = server.getChatList().single['id'] as String;
      final clone = server.createChat({
        ...server.getChatById(id)!['chat'] as Map<String, dynamic>,
        'originalChatId': id,
      });
      server.deleteChat(id);

      await app.engine.drainOutbox();

      check(client.createChatCalls).equals(2);
      check(await db.syncMetaDao.getChatRemapTarget(localId))
          .isNotNull()
          .not((it) => it.equals(clone['id'] as String));
    },
  );

  test(
    'a chat whose creation was tried is created again once the look finds none',
    () async {
      final (app, localId) = await replyLost();
      server.deleteChat(server.getChatList().single['id'] as String);
      // Another chat of the same name is not it.
      server.createChat({
        'title': (await db.chatsDao.getChat(localId))!.title,
        'history': {
          'messages': {
            'q1': {'id': 'q1', 'role': 'user', 'content': 'Any herons?'},
          },
          'currentId': 'q1',
        },
      });

      await app.engine.drainOutbox();

      check(client.createChatCalls).equals(2);
      check(server.getChatList()).length.equals(2);
      check(await waiting()).isEmpty();
    },
  );

  test('a chat whose creation was tried is not created while the server cannot be asked', () async {
    final (app, localId) = await replyLost();
    client.failChatListPages.add(1);

    await app.engine.drainOutbox();

    check(client.createChatCalls).equals(1);
    check(await waiting()).contains('createChat');

    client.failChatListPages.clear();
    await due();
    await app.engine.drainOutbox();
    check(client.createChatCalls).equals(1);
    await isOne(localId);
  });

  // In days: the last sync, this chat by the clock here, and the other chat.
  for (final (what, seen, written, made, waits) in [
    ('made about then', 10, 10, 10, true),
    ('from long before', 10, 10, 8, false),
    ('from long before, no sync having run yet', 0, 10, 2, false),
    ('from long before, no sync yet and nothing newer', 0, 30, 2, true),
    ('from days before, no sync yet', 0, 10, 8, true),
    ('from after the last sync, this clock far ahead', 5, 30, 8, true),
  ]) {
    test('a chat whose creation was tried ${waits ? 'waits' : 'does not wait'} '
        'for a chat that the server cannot give, $what', () async {
      final (app, localId) = await replyLost();
      const day = 24 * 60 * 60;
      server
        ..deleteChat(server.getChatList().single['id'] as String)
        ..seedChat(
          id: 'broken',
          blob: const {'title': 'Broken'},
          createdAt: made * day,
          updatedAt: 10 * day,
        );
      client.failChatIds.add('broken');
      await db.customStatement(
        "UPDATE outbox_ops SET payload = json_set(payload, '\$.sent.after', ?) "
        "WHERE kind = 'createChat'",
        [seen * day],
      );
      await db.customStatement('UPDATE chats SET created_at = ? WHERE id = ?', [
        written * day,
        localId,
      ]);

      await app.engine.drainOutbox();

      check(client.createChatCalls).equals(waits ? 1 : 2);
    });
  }

  test(
    'a chat whose creation was tried is not looked for on its first try',
    () async {
      final app = start(online: false);
      await written(app, ['Any herons?']);
      app.goOnline();
      await due();
      final lists = client.chatListPageRequests;
      await app.engine.drainOutbox();
      check(client.createChatCalls).equals(1);
      check(client.chatListPageRequests).equals(lists);
    },
  );
}
