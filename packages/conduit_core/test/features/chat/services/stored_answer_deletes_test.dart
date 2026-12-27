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

/// Refuses updates while told to, runs [beforeUpdate] ahead of one, and
/// [between] ahead of every request for a chat.
class _Client extends ChatSyncClient {
  _Client(super.server);

  bool refusesUpdates = false;
  void Function()? beforeUpdate;
  void Function()? afterUpdate;

  /// Told how many requests came before.
  void Function(int before)? between;
  var _requests = 0;

  /// Fails what comes after the deletes.
  bool failsAfterDeletes = false;
  void _next() {
    if (failsAfterDeletes && asked.contains('delete')) {
      throw StateError('server gone');
    }
    between?.call(_requests++);
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) {
    _next();
    return super.getChatRaw(id);
  }

  /// What was asked that changes a chat's messages, in order.
  final asked = <String>[];

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    _next();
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
    between?.call(_requests++);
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
  // Later than what this device writes, by its own clock.
  var now = 1900000000;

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
    check(client.asked).deepEquals(['delete', 'delete', 'delete']);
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

  // The move makes it anew, which only its time tells: it had no words, or has
  // none any more.
  for (final (what, words) in [('', 'And egrets?'), (' of files alone', '')]) {
    test('a question$what deleted elsewhere as it gets its new place does not '
        'come back', () async {
      final question = app.container.read(chatMessagesProvider)[2].id;
      elsewhere({
        question: {
          ...held()[question]!,
          'content': words,
          'files': [
            {'name': 'egrets.txt'},
          ],
        },
      });
      client.beforeUpdate = () {
        now += 5;
        server.deleteChatMessage(chatId, question);
      };
      await delete(1);
      await sync();
      check(held().values.map((m) => m['content'])).deepEquals(['Any herons?']);
    });
  }

  for (final files in [true, false]) {
    test('a question whose words went elsewhere as it gets its new place stays, '
        '${files ? 'with its files' : 'empty as it is'}', () async {
      final question = app.container.read(chatMessagesProvider)[2].id;
      client.beforeUpdate = () => elsewhere({
        question: {
          ...held()[question]!,
          'content': '',
          if (files)
            'files': [
              {'name': 'egrets.txt'},
            ],
        },
      });
      await delete(1);
      await sync();
      check(held()).containsKey(question);
      check('${held()[question]!['files']}'.contains('egrets.txt'))
          .equals(files);
      check(onServer()).deepEquals(['Any herons?', '', 'Two.']);
    });
  }

  // Each has one thing alone that tells it from a row the move made anew.
  for (final (what, meanwhile, after) in [
    ('emptied elsewhere, with nothing after it', 'emptied', null),
    ('deleted elsewhere, and written anew there', 'deleted', 'words'),
    ('deleted elsewhere, and answered there', 'deleted', 'a reply'),
  ]) {
    test('a question $what stays', () async {
      final [_, answer, second, last] = [
        for (final m in app.container.read(chatMessagesProvider)) m.id,
      ];
      server.deleteChatMessage(chatId, last);
      now += 5;
      client.beforeUpdate = () => meanwhile == 'emptied'
          ? elsewhere({
              second: {...held()[second]!, 'content': '', 'files': null},
            })
          : server.deleteChatMessage(chatId, second);
      client.afterUpdate = () {
        if (after == 'words') {
          elsewhere({
            second: {...held()[second]!, 'content': 'And egrets, then?'},
          });
        } else if (after != null) {
          elsewhere({
            'reply': message('reply', 'assistant', 'Many.', second),
          });
        }
      };
      await client.deleteChatMessages(chatId, [answer]);
      check(held()).containsKey(second);
      if (after == 'a reply') check(held()).containsKey('reply');
    });
  }

  test('nothing another device wrote on a question as it moves is lost, and '
      'what it has no column for is kept', () async {
    final question = app.container.read(chatMessagesProvider)[2].id;
    final newer = <String, Object?>{
      'content': 'And white egrets?',
      'files': [
        {'name': 'white.txt'},
      ],
      'sources': [
        {'name': 'tide table'},
      ],
      'embeds': ['<p>egret</p>'],
      'meta': {'voice': true},
      'statusHistory': [
        {'action': 'look', 'done': true},
      ],
      'error': {'content': 'late'},
      'usage': {'input_tokens': 3},
      'contextSummary': 'They count birds.',
      'model': 'model-2',
      'output': [
        {'type': 'message', 'content': <Object?>[]},
      ],
    };
    // It had another one of each as it was read.
    elsewhere({
      question: {
        ...held()[question]!,
        ...newer,
        'content': 'And egrets?',
        'files': [
          {'name': 'old.txt'},
        ],
        'sources': const <Object?>[],
        'embeds': const <Object?>[],
        'meta': {'voice': false},
        'statusHistory': const <Object?>[],
        'error': {'content': 'early'},
        'usage': {'input_tokens': 1},
        'contextSummary': 'They ask.',
        'model': 'model-1',
        'output': const <Object?>[],
        'annotation': {'rating': 1},
      },
    });
    client.beforeUpdate = () => elsewhere({
      question: {...held()[question]!, ...newer},
    });
    await delete(1);
    await sync();
    final after = held()[question]!;
    for (final MapEntry(:key, :value) in newer.entries) {
      check(because: key, jsonEncode(after[key])).equals(jsonEncode(value));
    }
    check(after['annotation']).isA<Map>().deepEquals({'rating': 1});
  });

  test("a question takes its answer's tool rows along, and an answer its own; "
      'what follows them stays', () async {
    final [first, answer, second, last] = app.container.read(
      chatMessagesProvider,
    );
    elsewhere({
      'tool': message('tool', 'tool', '12', answer.id),
      second.id: {...held()[second.id]!, 'parentId': 'tool'},
    });
    await app.pull();
    await reopen();
    await client.deleteChatMessages(chatId, [first.id]);
    check(held().keys).unorderedEquals([second.id, last.id]);
    check(held()[second.id]!['parentId']).isNull();
  });

  test('once the messages are gone the delete is done, whatever becomes of the '
      'branch that was open', () async {
    final [_, answer, _, last] = app.container.read(chatMessagesProvider);
    elsewhere({
      'edited': message('edited', 'user', 'And storks?', answer.id),
    }, end: last.id);
    await app.pull();
    client.failsAfterDeletes = true;
    await client.deleteChatMessages(chatId, [answer.id]);
    check(held()).not((it) => it.containsKey(answer.id));
    check(onServer().last).equals('And storks?');
  });

  test('the branch that was open stays open where the server moved what '
      'follows by itself, unless someone went on from there', () async {
    final [first, answer, second, last] = app.container.read(
      chatMessagesProvider,
    );
    for (final goesOn in [false, true]) {
      elsewhere({
        'q': message('q', 'user', 'And terns?', last.id),
        'a': message('a', 'assistant', 'Six.', 'q'),
        'older': message('older', 'user', 'And ducks?', 'a'),
        'newer': message('newer', 'user', 'And swans?', 'a'),
      }, end: 'older');
      // It deletes the question with its answer, and goes on to its last branch.
      if (goesOn) {
        client.between = (before) {
          if (client.asked.lastOrNull != 'delete') return;
          client.between = null;
          elsewhere({
            'reply': message('reply', 'assistant', 'Many.', 'older'),
          }, end: 'reply');
        };
      }
      client.asked.clear();
      await client.deleteChatMessages(chatId, ['q']);
      check(onServer()).deepEquals([
        first.content,
        answer.content,
        second.content,
        last.content,
        'And ducks?',
        if (goesOn) 'Many.',
      ]);
      check(client.asked).deepEquals(['delete', if (!goesOn) 'update']);
      for (final id in ['older', 'newer']) {
        await client.deleteChatMessages(chatId, [id]);
      }
    }
  });

  // One change of another device, ahead of any one request.
  test('whenever another device changes the chat, its change stays', () async {
    final messages = app.container.read(chatMessagesProvider);
    final [first, answer, second, last] = [for (final m in messages) m.id];
    final whole = held();
    final changes = <String, (void Function(), void Function())>{
      'files': (
        () => elsewhere({
          second: {
            ...held()[second]!,
            'files': [
              {'name': 'new.txt'},
            ],
          },
        }),
        () => check(held()[second]!['files']).isNotNull(),
      ),
      'no words': (
        () => elsewhere({
          second: {...held()[second]!, 'content': ''},
        }),
        () => check(held()[second]!['content']).equals(''),
      ),
      'a delete': (
        () => server.deleteChatMessage(chatId, second),
        () => check(held()).not((it) => it.containsKey(second)),
      ),
      'a question': (
        () => elsewhere({
          'theirs': message('theirs', 'user', 'And terns?', last),
        }, end: 'theirs'),
        () => check(held()['theirs']!['parentId']).equals(last),
      ),
    };
    for (final MapEntry(key: what, value: (change, holds)) in changes.entries) {
      for (var at = 0; at < 7; at++) {
        for (final id in held().keys.toList()) {
          server.deleteChatMessage(chatId, id);
        }
        elsewhere(whole, end: last);
        now += 10;
        var changed = false;
        final from = client._requests;
        client.between = (before) {
          if (before - from != at) return;
          changed = true;
          change();
        };
        await client.deleteChatMessages(chatId, [answer]);
        client.between = null;
        if (!changed) break;
        check(because: '$what ahead of request $at', held())
            .not((it) => it.containsKey(answer));
        check(held()).containsKey(first);
        holds();
      }
    }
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

  ApiService overHttp() {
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
    return api;
  }

  test("the app's own client asks a server so", () async {
    final messages = app.container.read(chatMessagesProvider);
    await ApiSyncApiClient(overHttp(), ownsDatabase: (_) => true)
        .deleteChatMessages(chatId, [messages[1].id]);
    check(onServer()).deepEquals(left);
  });

  test('a question asked elsewhere after an answer the server holds back stays '
      'when that empty answer goes', () async {
    final last = app.container.read(chatMessagesProvider).last.id;
    elsewhere({
      'held': message('held', 'user', 'And storks?', last),
      'empty': message('empty', 'assistant', '', 'held'),
      'theirs': message('theirs', 'user', 'And terns?', 'empty'),
    }, end: 'theirs');
    final api = overHttp();
    await settleHeldOpenWebUiCompletion(
      app.container,
      api: api,
      owner: captureOpenWebUiCompletionOwner(
        app.container,
        chatId: chatId,
        api: api,
      ),
      questionId: 'held',
      assistantMessageIds: const ['empty'],
    );
    check(held()).not((it) => it.containsKey('empty'));
    check(held()['theirs']!['parentId']).equals('held');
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
