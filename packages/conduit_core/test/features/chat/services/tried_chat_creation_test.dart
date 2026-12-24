import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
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
    client = ChatSyncClient(server)..addsAuthors = true;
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

  test('a chat whose creation was tried is found with a message written after it, which goes there too', () async {
    final (app, localId) = await replyLost();
    await durableSend(app.container, 'And egrets?', null);

    await app.engine.drainOutbox();
    await due();
    await app.engine.drainOutbox();

    check(client.createChatCalls).equals(1);
    await isOne(localId);
    check(onServer(server.getChatList().single['id'] as String))
        .unorderedEquals(['Any herons?', 'And egrets?']);
  });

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

  for (final pulls in [false, true]) {
    test('a chat whose creation was tried is known by '
        '${pulls ? 'a pull' : 'the look'} with a parameter taken out and other '
        'words here since', () async {
      final app = start(online: false);
      final localId = await written(app, ['Any herons?']);
      Future<void> set(String sql) => db.customStatement(sql, [localId]);
      await set(
        r"UPDATE chats SET raw_extra = json_set(raw_extra, '$.params', "
        '''json('{"temperature": 0.5}')) WHERE id = ?''',
      );
      // As the app does for a change that still goes with the creation.
      final create = (await db.outboxDao.liveCreateForChat(localId))!;
      final fingerprint = createChatContentHash(
        chatRowsFromDb(
          (await db.chatsDao.getChat(localId))!,
          await db.messagesDao.getForChat(localId),
        ),
      );
      check(fingerprint).not((it) => it.equals(create.contentHash!));
      await db.customStatement(
        'UPDATE outbox_ops SET content_hash = ? WHERE seq = ?',
        [fingerprint, create.seq],
      );
      client.loseReply = true;
      app.goOnline();
      await app.engine.drainNow();
      client.loseReply = false;
      await due();
      await set(
        r"UPDATE chats SET raw_extra = json_remove(raw_extra, '$.params') "
        'WHERE id = ?',
      );
      await set(
        r"UPDATE messages SET payload = json_set(payload, '$.content', "
        "'Any egrets?') WHERE role = 'user' AND chat_id = ?",
      );

      if (pulls) await app.pull();
      await app.engine.drainOutbox();

      check(client.createChatCalls).equals(1);
      await isOne(localId);
    });
  }

  /// Another device writes a message in chat [id] on the server.
  void goesOnElsewhere(String id) {
    final chat = server.getChatById(id)!['chat'] as Map;
    final history = chat['history'] as Map;
    server.saveFromTask(id, {
      'history': {
        'messages': {
          ...history['messages'] as Map,
          'elsewhere': {
            'id': 'elsewhere',
            'parentId': history['currentId'],
            'childrenIds': <String>[],
            'role': 'user',
            'content': 'And storks?',
            'timestamp': 8000,
          },
        },
        'currentId': 'elsewhere',
      },
    });
  }

  // The joined chat must not count as read up to a date whose copy holds more.
  for (final (how, change, pulls) in [
    ('the next try', false, false),
    ('the next try, with a change of it waiting here', true, false),
    ('a pull', false, true),
    ('a pull, with a change of it waiting here', true, true),
  ]) {
    test('a chat whose creation was tried and that went on elsewhere comes '
        'with that by $how', () async {
      final (app, localId) = await replyLost();
      final id = server.getChatList().single['id'] as String;
      goesOnElsewhere(id);
      if (change) {
        await renameOpenWebUiConversation(app.container, localId, 'Waders');
      }

      if (pulls) {
        await app.pull();
        check(await db.messagesDao.getMessage(id, 'elsewhere')).isNotNull();
      }
      await due();
      await app.engine.drainOutbox();

      check(client.createChatCalls).equals(1);
      await isOne(localId);
      check(await db.messagesDao.getMessage(id, 'elsewhere')).isNotNull();
      check(onServer(id)).unorderedEquals(['Any herons?', 'And storks?']);
      if (change) check(server.getChatById(id)!['title']).equals('Waders');
    });
  }

  test('a chat a pull stored, with a message from elsewhere, keeps it when the '
      'reply to its creation arrives', () async {
    final app = start(online: false);
    final localId = await written(app, ['Any herons?']);
    client.holdReply = Completer<void>();
    app.goOnline();
    await due();
    final draining = app.engine.drainOutbox();
    await client.made.future;
    final id = server.getChatList().single['id'] as String;
    goesOnElsewhere(id);
    await app.pull();
    final reply = client.holdReply!;
    client.holdReply = null;
    reply.complete();
    await draining;

    check(client.createChatCalls).equals(1);
    await isOne(localId);
    check(await db.messagesDao.getMessage(id, 'elsewhere')).isNotNull();
    check((await db.chatsDao.getChat(id))!.currentMessageId)
        .equals('elsewhere');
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

  for (final (age, createdAt, waits) in [
    ('made about then', 7000, true),
    ('from long before', 7000 - 2 * 24 * 60 * 60, false),
  ]) {
    test('a chat whose creation was tried ${waits ? 'waits' : 'does not wait'} '
        'for a chat $age that the server cannot give', () async {
      final (app, _) = await replyLost();
      server
        ..deleteChat(server.getChatList().single['id'] as String)
        ..seedChat(
          id: 'broken',
          blob: const {'title': 'Broken'},
          createdAt: createdAt,
          updatedAt: 7000,
        );
      client.failChatIds.add('broken');
      // By the server's clock, which is this test's.
      await db.customStatement(
        "UPDATE outbox_ops SET payload = json_set(payload, '\$.sent.at', 7000) "
        "WHERE kind = 'createChat'",
      );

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
