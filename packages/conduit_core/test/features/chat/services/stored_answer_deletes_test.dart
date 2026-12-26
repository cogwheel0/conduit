import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

/// Refuses updates while told to, and runs [beforeUpdate] ahead of one.
class _Client extends ChatSyncClient {
  _Client(super.server);

  bool refusesUpdates = false;
  void Function()? beforeUpdate;
  void Function()? afterUpdate;

  /// What was asked that changes a chat's messages, in order.
  final asked = <String>[];

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    asked.add('update');
    if (refusesUpdates) throw StateError('server gone');
    beforeUpdate?.call();
    beforeUpdate = null;
    final updated = await super.updateChat(id, fullBlob);
    afterUpdate?.call();
    afterUpdate = null;
    return updated;
  }

  @override
  Future<void> deleteEach(String chatId, List<String> messageIds) {
    asked.add('delete');
    return super.deleteEach(chatId, messageIds);
  }
}

/// [server] over HTTP, for the app's own client.
class _Http implements HttpClientAdapter {
  _Http(this.server);

  final FakeOpenWebUiServer server;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body = switch ((options.method, options.path.split('/'))) {
      (_, ['', 'api', 'config']) => {'version': '0.14.3'},
      ('GET', [..., 'chats', final id]) => server.getChatById(id),
      ('POST', [..., 'chats', final id]) => server.updateChat(
        id,
        Map<String, dynamic>.from((options.data as Map)['chat'] as Map),
      ),
      ('DELETE', [..., 'chats', final id, 'messages', final message]) =>
        server.deleteChatMessage(id, message),
      _ => throw StateError('${options.method} ${options.path}'),
    };
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Deleting an answer of an ordinary Open WebUI chat deletes that answer, on
/// the device and on a server that deletes the replies to a message with it.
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
  late _Client client;
  late ChatApp app;
  late String chatId;
  var now = 7000;

  ChatApp start({bool online = true}) {
    final app = ChatApp(db, device, client, online: online, answering: server);
    addTearDown(app.container.dispose);
    return app;
  }

  Map<String, Map<String, dynamic>> held() => {
    for (final MapEntry(:key, :value)
        in (((server.getChatById(chatId)!['chat'] as Map)['history']
                    as Map)['messages']
                as Map)
            .entries)
      '$key': Map<String, dynamic>.from(value as Map),
  };

  /// The words of the messages on the way to the chat's end.
  List<String> path(
    Object? end,
    Map<String, ({String? parent, String content})> messages,
  ) => [
    for (
      var message = messages[end];
      message != null;
      message = messages[message.parent]
    )
      message.content,
  ].reversed.toList();

  List<String> onServer() => path(
    ((server.getChatById(chatId)!['chat'] as Map)['history']
        as Map)['currentId'],
    {
      for (final MapEntry(:key, :value) in held().entries)
        key: (
          parent: value['parentId'] as String?,
          content: '${value['content']}',
        ),
    },
  );

  Future<List<String>> onDevice() async =>
      path((await db.chatsDao.getChat(chatId))!.currentMessageId, {
        for (final row in await db.messagesDao.getForChat(chatId))
          row.id: (parent: row.parentId, content: row.content),
      });

  List<String> shown() => [
    for (final message in app.container.read(chatMessagesProvider))
      message.content,
  ];

  /// Another device's change to the chat.
  void elsewhere(Map<String, Map<String, dynamic>> messages, {String? end}) {
    now++;
    server.updateChat(chatId, {
      'history': {'messages': messages, 'currentId': ?end},
    });
  }

  Map<String, dynamic> message(
    String id,
    String role,
    String content,
    String? parent,
  ) => {
    'id': id,
    'role': role,
    'content': content,
    'parentId': parent,
    'childrenIds': <String>[],
    'timestamp': now,
    if (role == 'assistant') 'done': true,
  };

  Future<void> reopen() async {
    app.container.invalidate(loadConversationProvider(chatId));
    final again = await app.container.read(
      loadConversationProvider(chatId).future,
    );
    app.container.read(activeConversationProvider.notifier).set(again);
    await pumpEventQueue();
  }

  Future<void> sync() async {
    await app.engine.drainNow();
    await pumpEventQueue();
    await app.engine.drainNow();
    await app.pull();
    await pumpEventQueue();
  }

  /// The message [place] of the chat as shown is deleted, as the app does once
  /// it has said how many go.
  Future<int> delete(int place) async {
    final messages = app.container.read(chatMessagesProvider);
    final id = messages[place].id;
    final said = chatMessageIdsRemovedByDelete(messages, [id]).length;
    check(await deleteChatMessageGroup(app.container, [id]))
        .equals(ChatMessageDeleteOutcome.deleted);
    return said;
  }

  void goOffline() {
    app.online = false;
    app.container.invalidate(isOnlineProvider);
  }

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    db = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer(nowEpochSeconds: () => now);
    client = _Client(server);
    app = start();
    await durableSend(app.container, 'Any herons?', null);
    await durableSend(app.container, 'And egrets?', null);
    await app.engine.drainNow();
    await pumpEventQueue();
    chatId = app.container.read(activeConversationProvider)!.id;
    check(onServer())
        .deepEquals(['Any herons?', 'Two.', 'And egrets?', 'Two.']);
    client.asked.clear();
    client.updates.clear();
  });
  tearDown(() async {
    PreferencesStore.debugReset();
    await db.close();
    await device.close();
  });

  const left = ['Any herons?', 'And egrets?', 'Two.'];

  for (final reopened in [false, true]) {
    for (final offline in [false, true]) {
      test('one answer goes and nothing else'
          '${reopened ? ', in a chat opened again' : ''}'
          '${offline ? ', offline' : ''}', () async {
        if (reopened) await reopen();
        if (offline) goOffline();
        check(await delete(1)).equals(1);
        check(shown()).deepEquals(left);
        check(await onDevice()).deepEquals(left);
        if (offline) {
          check(client.asked).isEmpty();
          app.goOnline();
        }
        await sync();

        check(onServer()).deepEquals(left);
        check(held()).length.equals(3);
        check(await onDevice()).deepEquals(left);
        check(client.asked.take(2)).deepEquals(['update', 'delete']);
        check(await db.select(db.outboxOps).get()).isEmpty();
      });
    }
  }

  test('the last answer, and a question with its answer, need no other '
      'request', () async {
    check(await delete(3)).equals(1);
    await sync();
    check(onServer()).deepEquals(['Any herons?', 'Two.', 'And egrets?']);
    check(await delete(0)).equals(2);
    await sync();
    check(onServer()).deepEquals(['And egrets?']);
    check(client.asked).deepEquals(['delete', 'delete']);
  });

  test('the server deletes nothing before the question has its new place, also '
      'after a restart', () async {
    client.refusesUpdates = true;
    await delete(1);
    await sync();
    check(client.asked).not((it) => it.contains('delete'));
    check(onServer())
        .deepEquals(['Any herons?', 'Two.', 'And egrets?', 'Two.']);
    check(await onDevice()).deepEquals(left);

    app.container.dispose();
    client.refusesUpdates = false;
    client.asked.clear();
    app = start();
    await sync();
    check(client.asked.take(2)).deepEquals(['update', 'delete']);
    check(onServer()).deepEquals(left);
    check(await onDevice()).deepEquals(left);
  });

  test('what another device did meanwhile stays', () async {
    goOffline();
    final [_, answer, question, _] = app.container.read(chatMessagesProvider);
    await delete(1);
    elsewhere({
      question.id: {
        ...held()[question.id]!,
        'content': 'And white egrets?',
        'annotation': {'rating': 1},
      },
      'other': message('other', 'user', 'And storks?', answer.id),
      'other-answer': message('other-answer', 'assistant', 'None.', 'other'),
    }, end: 'other-answer');
    // One more as the question before gets its new place.
    client.beforeUpdate = () =>
        elsewhere({'late': message('late', 'user', 'And cranes?', answer.id)});
    app.goOnline();
    await sync();

    final messages = held();
    check(messages).not((it) => it.containsKey(answer.id));
    check(messages[question.id]!)
      ..['content'].equals('And white egrets?')
      ..['annotation'].isA<Map>().deepEquals({'rating': 1});
    for (final id in [question.id, 'other', 'late']) {
      check(
        because: id,
        messages[id]?['parentId'],
      ).equals(messages[messages[id]?['parentId']]?['id']);
      check(messages[messages[id]!['parentId']]!['content'])
          .equals('Any herons?');
    }
    check(messages['other-answer']!['parentId']).equals('other');
    check(onServer()).deepEquals(['Any herons?', 'And storks?', 'None.']);
  });

  test('a question deleted elsewhere as it gets its new place does not come '
      'back', () async {
    final question = app.container.read(chatMessagesProvider)[2].id;
    client.beforeUpdate = () => server.deleteChatMessage(chatId, question);
    await delete(1);
    await sync();
    check(held().values.map((m) => m['content'])).deepEquals(['Any herons?']);
  });

  test('the other answer to the question stays, and so do both versions of the '
      'question after it', () async {
    final [first, answer, question, _] = app.container.read(
      chatMessagesProvider,
    );
    elsewhere({
      'again': message('again', 'assistant', 'Three.', first.id),
      'edited': message('edited', 'user', 'And little egrets?', answer.id),
      'edited-answer': message('edited-answer', 'assistant', 'One.', 'edited'),
    }, end: 'edited-answer');
    await app.pull();
    await reopen();
    check(shown())
        .deepEquals(['Any herons?', 'Two.', 'And little egrets?', 'One.']);
    check(await delete(1)).equals(1);
    await sync();

    final after = ['Any herons?', 'And little egrets?', 'One.'];
    check(shown()).deepEquals(after);
    check(onServer()).deepEquals(after);
    check(await onDevice()).deepEquals(after);
    final messages = held();
    check(messages).not((it) => it.containsKey(answer.id));
    for (final id in ['again', question.id, 'edited']) {
      check(messages[id]!['parentId']).equals(first.id);
    }
    await reopen();
    check(shown()).deepEquals(after);
    // Beside the other answer, the question still goes with its own alone.
    check(await delete(1)).equals(2);
    await sync();
    check(held().values.map((m) => m['content']))
        .unorderedEquals(['Any herons?', 'Three.', 'And egrets?', 'Two.']);
  });

  test("the app's own client asks a server so", () async {
    final messages = app.container.read(chatMessagesProvider);
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'heron',
        name: 'Heron',
        url: 'https://heron.example.test',
      ),
      workerManager: WorkerManager(),
      authToken: 'synthetic-token',
    )..dio.httpClientAdapter = _Http(server);
    addTearDown(api.dispose);
    await ApiSyncApiClient(
      api,
      ownsDatabase: (_) => true,
    ).deleteChatMessages(chatId, [messages[1].id]);
    check(onServer()).deepEquals(left);
  });

  test('a question right after another stays when that one goes', () async {
    await delete(1);
    await sync();
    await reopen();
    check(await delete(0)).equals(1);
    await sync();
    check(onServer()).deepEquals(['And egrets?', 'Two.']);
    check(await onDevice()).deepEquals(['And egrets?', 'Two.']);
  });

  test(
    "another person's question after the answer keeps it on the server",
    () async {
      final answer = app.container.read(chatMessagesProvider)[1].id;
      server.saveFromTask(chatId, {
        'history': {
          'messages': {
            'theirs': {
              ...message('theirs', 'user', 'And storks?', answer),
              'user_id': 'someone-else',
            },
          },
        },
      });
      await delete(1);
      await sync();
      check(client.asked).not((it) => it.contains('delete'));
      check(held()).length.equals(5);
      check((await db.select(db.outboxOps).get()).map((op) => op.status))
          .deepEquals([OutboxStatus.failed]);
    },
  );

  for (final (keeps, sends) in [(true, 1), (false, 4)]) {
    test('a server that would lose the rest is sent '
        '${keeps ? 'the whole message' : 'the whole chat'}', () async {
      client
        ..mergesFields = false
        ..keepsLeftOut = keeps;
      await delete(1);
      await sync();
      final sent = (client.updates.first['history'] as Map)['messages'] as Map;
      check(sent).length.equals(sends);
      check(sent.values.map((m) => (m as Map)['content']))
          .contains('And egrets?');
      check(onServer()).deepEquals(left);
    });
  }
}
