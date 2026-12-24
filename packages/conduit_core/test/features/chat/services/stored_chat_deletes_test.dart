import 'dart:async';
import 'dart:convert';
import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/message_delete_undo.dart';
import 'package:conduit_core/database/local_conversation_loader.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/message_deletes.dart';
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
    final app = ChatApp(db, device, client, online: online, answering: answering);
    addTearDown(app.container.dispose);
    return app;
  }

  Future<List<String>> asked(String chatId) async => [
    for (final row in await db.messagesDao.getForChat(chatId))
      if (row.role == 'user') row.content,
  ];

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

  DioException refusal() => DioException.badResponse(
    statusCode: 403,
    requestOptions: RequestOptions(),
    response: Response(requestOptions: RequestOptions(), statusCode: 403),
  );

  List<String> said(ChatApp app) {
    final chats = <String>[];
    app.container
        .read(messageDeletesTakenBackProvider)
        .stream
        .listen(chats.add);
    return chats;
  }

  Future<void> tries(ChatApp app, int count) async {
    for (var i = 0; i < count; i++) {
      // One asked for while another runs is part of that one.
      await app.engine.drainNow();
      await pumpEventQueue();
    }
  }

  List<String> questionsShown(ChatApp app) => [
    for (final message in app.container.read(chatMessagesProvider))
      if (message.role == 'user') message.content,
  ];

  /// The questions as the chat opens from the store.
  Future<List<String>> questionsRead(ChatApp app, String chatId) async => [
    for (final message
        in (await readStoredConversation(app.container, chatId))!.messages)
      if (message.role == 'user') message.content,
  ];

  test('a message the server refuses to delete five times is back as it was, '
      'and that is said once', () async {
    final (app, chatId) = await stored();
    final chats = said(app);
    Future<List<Object?>> rows() async => [
      for (final row in await db.messagesDao.getForChat(chatId))
        (row.id, row.parentId, jsonDecode(row.payload)['childrenIds'].toString()),
    ];
    final before = await rows();
    final current = (await db.chatsDao.getChat(chatId))!.currentMessageId;
    client.deleteError = refusal();
    check(await deleteQuestion(app, 'Any herons?'))
        .equals(ChatMessageDeleteOutcome.deleted);
    await pumpEventQueue();
    await tries(app, 3);
    check(await asked(chatId)).deepEquals(['And egrets?']);
    check(chats).isEmpty();

    await tries(app, 3);
    check(await rows()).deepEquals(before);
    check((await db.chatsDao.getChat(chatId))!.currentMessageId)
        .equals(current);
    check(questionsShown(app)).deepEquals(['Any herons?', 'And egrets?']);
    check(chats).deepEquals([chatId]);
    check(await waiting()).isEmpty();
  });

  test('a message sent while a delete is refused goes out after it is taken '
      'back, and follows the message that is back', () async {
    final (app, chatId) = await stored();
    client.deleteError = refusal();
    await deleteQuestion(app, 'And egrets?');
    final before = app.web.answersAskedIn.length;
    await durableSend(app.container, 'And storks?', null);
    check(app.web.answersAskedIn).length.equals(before);
    check(onServer(chatId)).not((it) => it.contains('And storks?'));

    const all = ['Any herons?', 'And egrets?', 'And storks?'];
    final hold = app.web.holdSettings = Completer<void>();
    // Else the answer goes by those read for the ones before.
    app.container.read(openWebUiUserSettingsCacheProvider).clear();
    final back = app.container
        .read(messageDeletesTakenBackProvider)
        .stream
        .first;
    final trying = tries(app, 6);
    await back;
    await pumpEventQueue();
    // On screen while the answer still waits to be asked for.
    check(questionsShown(app)).deepEquals(all);
    check(app.container.read(chatMessagesProvider).last.isStreaming).isTrue();
    check(app.web.answersAskedIn).length.equals(before);

    hold.complete();
    await trying;
    check(app.web.answersAskedIn).length.equals(before + 1);
    check(app.web.lastQuestions).deepEquals(all);
    check(onServer(chatId)).unorderedEquals(all);
    check(await questionsRead(app, chatId)).deepEquals(all);
    check(questionsShown(app)).deepEquals(all);
    check(await waiting()).isEmpty();
  });

  for (final restarts in [true, false]) {
    test('a refused delete is taken back ${restarts ? 'after a restart' : 'beside a change of the name'}',
        () async {
      var (app, chatId) = await stored();
      client.deleteError = refusal();
      await deleteQuestion(app, 'Any herons?');
      await pumpEventQueue();
      if (restarts) {
        app.container.dispose();
        app = start(online: true, answering: server);
      } else {
        await db.chatsDao.updateEnvelopeWithOutbox(
          chatId,
          title: const Value('Birds'),
          enqueue: true,
        );
      }
      final chats = said(app);
      await tries(app, 5);

      check(await questionsRead(app, chatId))
          .deepEquals(['Any herons?', 'And egrets?']);
      check(chats).deepEquals([chatId]);
      if (!restarts) check(server.getChatById(chatId)!['title']).equals('Birds');
      check(await waiting()).isEmpty();
    });
  }

  test('a server that fails to delete is asked for as long as it takes',
      () async {
    final (app, chatId) = await stored();
    final chats = said(app);
    client.deleteError = StateError('the server was not reached');
    await deleteQuestion(app, 'Any herons?');
    await tries(app, 8);
    check(await waiting()).deepEquals(['deleteMessages']);
    check(await asked(chatId)).deepEquals(['And egrets?']);

    client.deleteError = null;
    await tries(app, 1);
    check(onServer(chatId)).deepEquals(['And egrets?']);
    check(chats).isEmpty();
  });

  test('of a delete refused in part, only what the server still has is back',
      () async {
    final (app, chatId) = await stored();
    final [_, a1, q2, a2] = await db.messagesDao.getForChat(chatId);
    client.refused.add(a1.id);
    check(await deleteChatMessageGroup(app.container, [a1.id, q2.id]))
        .equals(ChatMessageDeleteOutcome.deleted);
    check(await db.messagesDao.getForChat(chatId)).length.equals(1);
    await pumpEventQueue();
    await tries(app, 5);

    check((await db.messagesDao.getForChat(chatId)).map((row) => row.id))
        .not((it) => it.contains(a2.id));
    check(await questionsRead(app, chatId)).deepEquals(['Any herons?']);
    check(await db.messagesDao.getMessage(chatId, a1.id)).isNotNull();
    check(await waiting()).isEmpty();
  });

  test('a question not sent yet is sent once its delete is taken back, '
      'without the answer nobody asked for', () async {
    final (app, chatId) = await stored();
    goOffline(app);
    await durableSend(app.container, 'And storks?', null);
    client.deleteError = refusal();
    await deleteQuestion(app, 'And storks?');
    app.goOnline();
    await tries(app, 7);

    const all = ['Any herons?', 'And egrets?', 'And storks?'];
    check(await questionsRead(app, chatId)).deepEquals(all);
    check((await db.messagesDao.getForChat(chatId)).last.content)
        .equals('And storks?');
    check(onServer(chatId)).unorderedEquals(all);
    check(await waiting()).isEmpty();
  });

  test('a message whose own question went meanwhile comes back after the '
      'last one before it', () async {
    final (app, chatId) = await stored();
    goOffline(app);
    final [q1, a1, _, _] = await db.messagesDao.getForChat(chatId);
    await deleteQuestion(app, 'And egrets?');
    await db.customStatement("DELETE FROM messages WHERE id = '${a1.id}'");
    final seq = (await db.select(db.outboxOps).get()).single.seq;
    check(await db.chatsDao.takeBackMessageDelete(seq)).equals(true);

    final q2 = (await db.messagesDao.getForChat(chatId))[1];
    check(q2.content).equals('And egrets?');
    check(q2.parentId).equals(q1.id);
  });

  test('a delete parked because its chat is gone is not taken back, and '
      'nothing is said', () async {
    final (app, chatId) = await stored();
    final chats = said(app);
    client.deleteError = const SyncTerminalException(
      statusCode: 401,
      message: 'refused',
    );
    await deleteQuestion(app, 'Any herons?');
    await tries(app, 6);
    check(chats).isEmpty();
    check(await asked(chatId)).deepEquals(['And egrets?']);
  });

  // An administrator may delete there, and the server says who may.
  test('a message in another account\'s chat is not taken from the device '
      'before the server deletes it', () async {
    final (app, chatId) = await stored();
    await db.customStatement("UPDATE chats SET user_id = 'someone-else'");
    app.web.asked.clear();
    check(await deleteQuestion(app, 'Any herons?'))
        .equals(ChatMessageDeleteOutcome.deleted);

    check(app.web.asked.where((path) => path.contains('/messages/')))
        .length
        .equals(1);
    check(await waiting()).isEmpty();
    check(onServer(chatId)).deepEquals(['And egrets?']);
  });
}
