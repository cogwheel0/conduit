import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/services/direct_replay_output.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Since 0.13.5 Open WebUI keeps a message's field that an update leaves out.
/// What an answer made anew no longer has must not come back from there.
void main() {
  late AppDatabase db;
  late FakeOpenWebUiServer server;
  late PullSync pull;
  late PushSync push;
  var now = 100;

  const old = <String, Object>{
    'error': {'content': 'The provider refused the request.'},
    'files': [
      {'type': 'image', 'url': 'heron.png'},
    ],
    'sources': [
      {
        'source': {'name': 'Herons'},
      },
    ],
    'embeds': ['<p>Heron</p>'],
    'statusHistory': [
      {'description': 'Searching', 'done': true},
    ],
    'output': [
      {
        'type': 'message',
        'content': [
          {'type': 'output_text', 'text': 'The old answer.'},
        ],
      },
    ],
    'usage': {'total_tokens': 7},
  };

  Map<String, dynamic> answer(String content, [Map<String, Object>? also]) => {
    'id': 'a1',
    'parentId': 'q1',
    'childrenIds': <String>[],
    'role': 'assistant',
    'content': content,
    'done': true,
    'timestamp': 100,
    ...?also,
  };

  MessageRowData row(Map<String, dynamic> payload) => MessageRowData(
    id: 'a1',
    chatId: 'c1',
    parentId: 'q1',
    role: 'assistant',
    content: payload['content'] as String,
    createdAt: 100,
    orderIndex: 1,
    payload: payload,
  );

  Map<String, dynamic> onServer() =>
      (((server.getChatById('c1')!['chat'] as Map)['history']
                  as Map)['messages']
              as Map)['a1']
          as Map<String, dynamic>;

  Future<Map<String, dynamic>> here() async =>
      jsonDecode((await db.messagesDao.getMessage('c1', 'a1'))!.payload)
          as Map<String, dynamic>;

  Future<void> start({
    required bool older,
    Map<String, Object> old = old,
  }) async {
    now = 100;
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    server = FakeOpenWebUiServer(nowEpochSeconds: () => now)
      ..messagesInChat = older
      ..seedChat(
        id: 'c1',
        createdAt: 100,
        updatedAt: 100,
        blob: {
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
                'timestamp': 100,
              },
              'a1': answer('The old answer.', old),
            },
          },
        },
      );
    final client = FakeSyncApiClient(server);
    final locks = ConversationLocks();
    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    push = PushSync(
      client: client,
      db: db,
      chatLocks: locks,
      folderLocks: FolderLocks(),
      clock: _Clock(() => now),
      remapper: remapper,
    );
    await pull.pullChat('c1');
  }

  /// Another device's change, so that the next pull stores the chat.
  Future<void> syncAgain() async {
    now += 100;
    server.saveFromTask('c1', {
      'history': {'messages': <String, dynamic>{}},
    });
    await pull.pullChat('c1');
  }

  for (final older in [false, true]) {
    test(
      'an answer made anew keeps nothing of the old one on '
      '${older ? 'an older' : 'the'} server, nor after the next sync',
      () async {
        await start(older: older);
        // As Regenerate stores it: empty at first, then whole.
        for (final text in ['', 'The new answer.']) {
          await db.chatsDao.appendMessagesWithUpdateOp(
            chatId: 'c1',
            enqueueCompletion: false,
            currentMessageId: 'a1',
            messages: [row(answer(text))],
          );
        }
        now += 100;
        await push.pushUpdateChat('c1');
        await syncAgain();

        for (final message in [onServer(), await here()]) {
          check(message['content']).equals('The new answer.');
          for (final field in old.keys) {
            check(because: field, message[field]).anyOf([
              (it) => it.isNull(),
              (it) => it.isA<List<Object?>>().isEmpty(),
            ]);
          }
        }
      },
    );
  }

  test('a list is cleared as a list, which older servers go through', () async {
    await start(older: true);
    await db.messagesDao.upsertLocalEcho(row(answer('The new answer.')));
    final stored = await here();
    for (final MapEntry(:key, :value) in old.entries) {
      check(because: key, stored).containsKey(key);
      check(because: key, stored[key] is List).equals(value is List);
    }
  });

  test('a list stored as null is cleared as a list too', () async {
    await start(older: true);
    final stored = {
      ...answer('The old answer.'),
      for (final MapEntry(:key) in old.entries) key: null,
    };
    await db.customStatement('UPDATE messages SET payload = ? WHERE id = ?', [
      jsonEncode(stored),
      'a1',
    ]);
    await db.messagesDao.upsertLocalEcho(row(answer('The new answer.')));
    for (final MapEntry(:key, :value) in old.entries) {
      check(because: key, (await here())[key] is List).equals(value is List);
    }
  });

  // The words an output shows are its own, but for a Direct answer's, which
  // mirrors the provider's text for the next turn and shows none.
  for (final (kind, output) in [
    ('an answer', old['output']! as List),
    (
      'a Direct answer',
      buildConduitDirectReplayOutput(
        assistantMessageId: 'a1',
        rawContent: 'The old answer.',
      )!,
    ),
  ]) {
    for (final (content, stays) in [('The old answer.', true), ('', false)]) {
      test('the output of $kind stored again as "$content" '
          '${stays ? 'stays on' : 'leaves'} the server', () async {
        await start(older: false, old: {'output': output});
        await db.chatsDao.appendMessagesWithUpdateOp(
          chatId: 'c1',
          enqueueCompletion: false,
          messages: [row(answer(content))],
        );
        now += 100;
        await push.pushUpdateChat('c1');
        await syncAgain();
        for (final message in [onServer(), await here()]) {
          check(message['content']).equals(content);
          check(message['output'] as List).deepEquals(stays ? output : const []);
        }
      });
    }
  }

  test('a stopped answer\'s output does not come back after a try that fails '
      'before the next sync', () async {
    await start(older: false, old: {'output': old['output']!});
    // Stopped, where only its text is held; then asked again, in vain.
    for (final payload in [
      answer('The old answer.'),
      answer(''),
      answer('', {'error': old['error']!}),
    ]) {
      await db.chatsDao.appendMessagesWithUpdateOp(
        chatId: 'c1',
        enqueueCompletion: false,
        messages: [row(payload)],
      );
    }
    now += 100;
    await push.pushUpdateChat('c1');
    await syncAgain();
    for (final message in [onServer(), await here()]) {
      check(message['content']).equals('');
      check(message['error'] as Map).deepEquals(old['error']! as Map);
      check(message['output'] as List).isEmpty();
    }
  });

  test('what an answer still has goes as it is, and what it never had is not '
      'named', () async {
    await start(older: false);
    await db.messagesDao.upsertLocalEcho(
      row(answer('The new answer.', {'usage': old['usage']!})),
    );
    check((await here())['usage']! as Map).deepEquals(old['usage']! as Map);

    final payload = {...answer('Fresh.'), 'id': 'a2'};
    await db.messagesDao.upsertLocalEcho(
      MessageRowData(
        id: 'a2',
        chatId: 'c1',
        parentId: 'q1',
        role: 'assistant',
        content: 'Fresh.',
        createdAt: 100,
        orderIndex: 2,
        payload: payload,
      ),
    );
    final fresh = (await db.messagesDao.getMessage('c1', 'a2'))!;
    check(jsonDecode(fresh.payload) as Map).deepEquals(payload);
  });

  test('an error a new try takes off is cleared by name', () async {
    await start(older: false);
    await db.messagesDao.markAssistantCompletionSubmitted(
      chatId: 'c1',
      messageId: 'a1',
    );
    check(await here())
      ..containsKey('error')
      ..has((it) => it['error'], 'error').isNull();
  });
}

class _Clock implements SyncClock {
  _Clock(this._now);

  final int Function() _now;

  @override
  int nowEpochSeconds() => _now();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
