import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/unsent_chat_deletes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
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

  /// A chat of two answered questions the server has.
  Future<(ChatApp, String)> stored() async {
    final app = start(online: true, answering: server);
    await written(app, ['Any herons?', 'And egrets?']);
    await app.engine.drainNow();
    await pumpEventQueue();
    final chatId = app.container.read(activeConversationProvider)!.id;
    check(onServer(chatId)).deepEquals(['Any herons?', 'And egrets?']);
    return (app, chatId);
  }

  void goOffline(ChatApp app) {
    app.online = false;
    app.container.invalidate(isOnlineProvider);
  }

  for (final sends in [true, false]) {
    test('a message deleted in a chat the server has does not come back with '
        'the next ${sends ? 'message' : 'change of its name'}', () async {
      final (app, chatId) = await stored();
      check(await deleteQuestion(app, 'Any herons?'))
          .equals(ChatMessageDeleteOutcome.deleted);
      check(await asked(chatId)).deepEquals(['And egrets?']);
      if (sends) {
        await durableSend(app.container, 'And storks?', null);
      } else {
        await db.chatsDao.updateEnvelopeWithOutbox(
          chatId,
          title: const Value('Birds'),
          enqueue: true,
        );
      }
      await app.engine.drainNow();
      await pumpEventQueue();
      await app.engine.drainNow();

      final left = ['And egrets?', if (sends) 'And storks?'];
      check(onServer(chatId)).deepEquals(left);
      check(await asked(chatId)).deepEquals(left);
    });
  }

  test('a message deleted offline in a chat the server has leaves the device '
      'at once, and the server once it is reached', () async {
    final (app, chatId) = await stored();
    goOffline(app);
    check(await deleteQuestion(app, 'Any herons?'))
        .equals(ChatMessageDeleteOutcome.deleted);
    check(await asked(chatId)).deepEquals(['And egrets?']);
    check(onServer(chatId)).deepEquals(['Any herons?', 'And egrets?']);

    app.goOnline();
    await app.engine.drainNow();
    await pumpEventQueue();
    await app.engine.drainNow();
    check(onServer(chatId)).deepEquals(['And egrets?']);
    check(await waiting()).isEmpty();
  });

  DioException answered(int status) => DioException.badResponse(
    statusCode: status,
    requestOptions: RequestOptions(),
    response: Response(requestOptions: RequestOptions(), statusCode: status),
  );

  Future<void> tries(ChatApp app, int count) async {
    for (var i = 0; i < count; i++) {
      // One asked for while another runs is part of that one.
      await app.engine.drainNow();
      await pumpEventQueue();
    }
  }

  Future<OutboxOp> theDelete() async => (await db.select(db.outboxOps).get())
      .firstWhere((op) => op.kind == 'deleteMessages');

  test(
    'a delete refused five times holds up nothing: the next message and a new '
    'name go out without it, and it goes once the server takes it',
    () async {
      final (app, chatId) = await stored();
      client.deleteError = answered(403);
      await deleteQuestion(app, 'Any herons?');
      await pumpEventQueue();
      final asks = app.web.answersAskedIn.length;
      await durableSend(app.container, 'And storks?', null);
      check((await theDelete()).status).equals(OutboxStatus.pending);
      check(app.web.answersAskedIn).length.equals(asks);
      client.updates.clear();

      await tries(app, 6);
      check((await theDelete()).status).equals(OutboxStatus.failed);
      check(app.web.answersAskedIn).length.equals(asks + 1);
      await db.chatsDao.updateEnvelopeWithOutbox(
        chatId,
        title: const Value('Birds'),
        enqueue: true,
      );
      await tries(app, 1);
      check(server.getChatById(chatId)!['title']).equals('Birds');
      check(client.updates).isNotEmpty();
      check(jsonEncode(client.updates)).not((it) => it.contains('Any herons?'));
      check(await asked(chatId)).deepEquals(['And egrets?', 'And storks?']);

      client.deleteError = null;
      await tries(app, 1);
      check(await waiting()).isEmpty();
      check(onServer(chatId)).unorderedEquals(['And egrets?', 'And storks?']);
    },
  );

  test('a chat is not held up again when the connection is back and its delete '
      'is asked for once more', () async {
    final (app, _) = await stored();
    client.deleteError = answered(403);
    await deleteQuestion(app, 'Any herons?');
    await tries(app, 6);
    check((await theDelete()).status).equals(OutboxStatus.failed);

    client.deleteError = answered(500);
    goOffline(app);
    app.goOnline();
    await tries(app, 1);
    final asks = app.web.answersAskedIn.length;
    await durableSend(app.container, 'And storks?', null);
    await tries(app, 1);
    check(app.web.answersAskedIn).length.equals(asks + 1);
    check(await waiting()).deepEquals(['deleteMessages']);
  });

  test(
    'a message sent while a parked delete writes the chat back is not lost on '
    'the server',
    () async {
      final (app, chatId) = await stored();
      client.deleteError = answered(403);
      await deleteQuestion(app, 'Any herons?');
      await tries(app, 6);
      check((await theDelete()).status).equals(OutboxStatus.failed);

      client.deleteError = null;
      final rewrite = client.holdRewrite = Completer<void>();
      goOffline(app);
      app.goOnline();
      final draining = app.engine.drainNow();
      await client.rewriting.future;
      final sending = durableSend(app.container, 'And storks?', null);
      await pumpEventQueue();
      client.holdRewrite = null;
      rewrite.complete();
      await sending;
      await draining;
      await tries(app, 2);
      check(await waiting()).isEmpty();
      check(onServer(chatId)).unorderedEquals(['And egrets?', 'And storks?']);
    },
  );

  test(
    "a delete refused because the chat is not the account's holds up nothing",
    () async {
      final (app, _) = await stored();
      client.deleteError = const SyncTerminalException(
        statusCode: 403,
        message: 'deleteChatMessages forbidden',
      );
      await deleteQuestion(app, 'Any herons?');
      await tries(app, 1);
      final asks = app.web.answersAskedIn.length;
      await durableSend(app.container, 'And storks?', null);
      await tries(app, 1);
      check(app.web.answersAskedIn).length.equals(asks + 1);
    },
  );

  for (final parked in [false, true]) {
    test(
      'a pull while a delete ${parked ? 'is parked' : 'waits'} does not bring '
      'its message back',
      () async {
        final (app, chatId) = await stored();
        client.deleteError = answered(403);
        await deleteQuestion(app, 'Any herons?');
        await tries(app, parked ? 6 : 1);
        check((await theDelete()).status)
            .equals(parked ? OutboxStatus.failed : OutboxStatus.pending);
        check(onServer(chatId)).contains('Any herons?');

        await app.engine.pullChatNow(chatId);
        check(await asked(chatId)).deepEquals(['And egrets?']);
        check(
          app.container
              .read(chatMessagesProvider)
              .where((message) => message.role == 'user')
              .map((message) => message.content),
        ).deepEquals(['And egrets?']);
      },
    );
  }

  test('a server that fails to delete is asked for as long as it takes, and '
      'nothing goes before the delete', () async {
    final (app, chatId) = await stored();
    client.deleteError = answered(500);
    await deleteQuestion(app, 'Any herons?');
    final asks = app.web.answersAskedIn.length;
    await durableSend(app.container, 'And storks?', null);
    await tries(app, 8);
    check((await theDelete()).status).equals(OutboxStatus.pending);
    check(app.web.answersAskedIn).length.equals(asks);

    client.deleteError = null;
    await tries(app, 2);
    check(onServer(chatId)).unorderedEquals(['And egrets?', 'And storks?']);
    check(app.web.answersAskedIn).length.equals(asks + 1);
  });

  /// The ids of the messages in the server's copy.
  Iterable<Object?> idsOnServer(String chatId) {
    final chat = server.getChatById(chatId)!['chat'] as Map;
    return ((chat['history'] as Map)['messages'] as Map).keys;
  }

  for (final readable in [true, false]) {
    test('a message ${readable ? '' : 'without a role '}deleted after its chat '
        'was moved into a folder the server does not make leaves the server '
        'all the same', () async {
      final (app, chatId) = await stored();
      var id = (await db.messagesDao.getForChat(chatId))
          .firstWhere((row) => row.content == 'Any herons?')
          .id;
      if (!readable) {
        // Kept as it is, beside the rows.
        final chat = server.getChatById(chatId)!['chat'] as Map;
        final history = {...chat['history'] as Map};
        server.saveFromTask(chatId, {
          'history': {
            ...history,
            'messages': {
              ...history['messages'] as Map,
              'heron-note': {
                'id': 'heron-note',
                'parentId': id,
                'childrenIds': <String>[],
                'content': 'Grey, by the reeds',
              },
            },
          },
        });
        id = 'heron-note';
        await app.engine.pullChatNow(chatId);
      }
      client.folderError = answered(500);
      const folderId = 'local:marsh';
      await db.foldersDao.upsertFolderWithOutbox(
        id: folderId,
        name: 'Marsh',
        createIfAbsent: true,
      );
      await db.chatsDao.updateEnvelopeWithOutbox(
        chatId,
        folderId: const Value(folderId),
        enqueue: true,
      );
      if (readable) {
        await deleteQuestion(app, 'Any herons?');
      } else {
        await db.chatsDao.deleteMessagesHere(chatId, [id], shown: {id});
      }
      check(idsOnServer(chatId)).contains(id);
      await tries(app, 2);
      check(idsOnServer(chatId)).not((it) => it.contains(id));
      check(await waiting()).unorderedEquals(['folderUpsert', 'updateChat']);

      // The move goes once there is a folder, and brings nothing back.
      client.folderError = null;
      for (var i = 0; i < 2; i++) {
        await db.customStatement(
          'UPDATE outbox_ops SET next_attempt_at = NULL',
        );
        await tries(app, 1);
      }
      check(await waiting()).isEmpty();
      check(server.getChatById(chatId)?['folder_id']).isNotNull();
      check(idsOnServer(chatId)).not((it) => it.contains(id));
      final left = [if (!readable) 'Any herons?', 'And egrets?'];
      check(onServer(chatId)).deepEquals(left);
      check(await asked(chatId)).unorderedEquals(left);
    });
  }

  for (final (kind, status, goes) in [
    (OutboxKind.updateChat, OutboxStatus.pending, true),
    (OutboxKind.updateChat, OutboxStatus.inFlight, false),
    (OutboxKind.createChat, OutboxStatus.pending, false),
    (OutboxKind.requestCompletion, OutboxStatus.pending, false),
  ]) {
    test('a delete ${goes ? 'goes past' : 'waits for'} a ${kind.name} that is '
        '$status', () async {
      for (final (kind, status) in [
        (kind, status),
        (OutboxKind.deleteMessages, OutboxStatus.pending),
      ]) {
        await db
            .into(db.outboxOps)
            .insert(
              OutboxOpsCompanion.insert(
                kind: kind.name,
                chatId: const Value('c1'),
                status: Value(status),
                // Put off, so that only the delete can be claimed.
                nextAttemptAt: Value(
                  kind == OutboxKind.deleteMessages ? null : 9000,
                ),
              ),
            );
      }
      final claimed = await db.outboxDao.claimNextRunnable(
        nowEpochSeconds: 7000,
        busyChatIds: const {},
      );
      check(claimed?.kind).equals(goes ? 'deleteMessages' : null);
    });
  }

  test('a delete that goes past a change held up behind a parked one is work '
      'that waits to be sent', () async {
    for (final (kind, status) in [
      // Only a Retry moves this one: a newer change has a refused update tried
      // again, and would go itself.
      (OutboxKind.createChat, OutboxStatus.failed),
      (OutboxKind.updateChat, OutboxStatus.pending),
      (OutboxKind.deleteMessages, OutboxStatus.pending),
    ]) {
      check(await db.outboxDao.watchWaitingToBeSent().first).isFalse();
      await db.into(db.outboxOps).insert(
            OutboxOpsCompanion.insert(
              kind: kind.name,
              chatId: const Value('c1'),
              status: Value(status),
            ),
          );
    }
    check(await db.outboxDao.watchWaitingToBeSent().first).isTrue();
    final claimed = await db.outboxDao.claimNextRunnable(
      nowEpochSeconds: 7000,
      busyChatIds: const {},
    );
    check(claimed?.kind).equals('deleteMessages');
  });

  // An administrator may delete there, and the server says who may.
  test('a message in another account\'s chat is not taken from the device '
      'before the server deletes it', () async {
    final (app, chatId) = await stored();
    await db.customStatement("UPDATE chats SET user_id = 'someone-else'");
    app.web.asked.clear();
    check(await deleteQuestion(app, 'Any herons?'))
        .equals(ChatMessageDeleteOutcome.deleted);

    check(app.web.asked.where((path) => path.contains('/messages/'))).length
        .equals(1);
    check(await waiting()).isEmpty();
    check(onServer(chatId)).deepEquals(['And egrets?']);
  });
}
