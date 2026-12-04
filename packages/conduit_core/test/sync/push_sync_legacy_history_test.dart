import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show MessageRowData;
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:drift/drift.dart' show Value;
import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/testing.dart';

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

/// A chat as another client or an import writes it: a top-level `messages`
/// list and no `history`.
Map<String, dynamic> _flatChat({Object? history = _absent}) => {
  'title': 'Seed potatoes',
  if (!identical(history, _absent)) 'history': history,
  'messages': [
    {
      'id': 'q1',
      'role': 'user',
      'content': 'When do seed potatoes go in?',
      'timestamp': 100,
    },
    {
      'id': 'a1',
      'role': 'assistant',
      'content': 'Once the soil reaches 7 °C.',
      'model': 'model-1',
      'timestamp': 101,
    },
  ],
};

const Object _absent = Object();

void main() {
  late FakeOpenWebUiServer server;
  late int serverNow;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late ConversationLocks locks;
  late IdRemapper remapper;
  late PushSync push;
  late PullSync pull;

  setUp(() {
    serverNow = 7000;
    server = FakeOpenWebUiServer(nowEpochSeconds: () => serverNow);
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    locks = ConversationLocks();
    remapper = IdRemapper(db);
    push = PushSync(
      client: client,
      db: db,
      chatLocks: locks,
      folderLocks: FolderLocks(),
      clock: _Clock(),
      remapper: remapper,
    );
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
  });

  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  /// A question and its empty answer sent from here under [parentId], as a
  /// send in an existing chat stores them.
  Future<void> send(
    String chatId, {
    required String questionId,
    required String answerId,
    required String? parentId,
    String text = 'And how deep?',
  }) => db.chatsDao.appendMessagesWithUpdateOp(
    chatId: chatId,
    messages: [
      MessageRowData(
        id: questionId,
        chatId: chatId,
        parentId: parentId,
        role: 'user',
        content: text,
        createdAt: 200,
        orderIndex: 0,
        payload: {
          'id': questionId,
          'parentId': parentId,
          'childrenIds': [answerId],
          'role': 'user',
          'content': text,
          'models': ['model-1'],
          'timestamp': 200,
        },
      ),
      MessageRowData(
        id: answerId,
        chatId: chatId,
        parentId: questionId,
        role: 'assistant',
        content: '',
        model: 'model-1',
        createdAt: 200,
        orderIndex: 1,
        payload: {
          'id': answerId,
          'parentId': questionId,
          'childrenIds': <String>[],
          'role': 'assistant',
          'content': '',
          'model': 'model-1',
          'timestamp': 200,
        },
      ),
    ],
    currentMessageId: answerId,
    updatedAt: 200,
    enqueueCompletion: false,
  );

  Map<String, dynamic> stored(String chatId) =>
      server.getChatById(chatId)!['chat'] as Map<String, dynamic>;

  Map<String, dynamic> storedHistory(String chatId) =>
      stored(chatId)['history'] as Map<String, dynamic>;

  Map<String, dynamic> storedMessages(String chatId) =>
      storedHistory(chatId)['messages'] as Map<String, dynamic>;

  /// The chat as this device reads it from its own copy: the open chat's
  /// reader, or, with [current], the headless runner's (the branch ending at
  /// a queued answer).
  Future<Conversation> readHere(String chatId, {String? current}) async {
    final chat = (await db.chatsDao.getChat(chatId))!;
    return assembleConversation(
      current == null ? chat : chat.copyWith(currentMessageId: Value(current)),
      await db.messagesDao.getForChat(chatId),
    );
  }

  for (final (name, history) in [
    ('no history', _absent),
    ('a null history', null),
  ]) {
    test(
      'a send in a chat with $name writes the history the web client '
      'builds from its messages list, the turn under its last message',
      () async {
        server.seedChat(
          id: 'flat',
          blob: _flatChat(history: history),
          createdAt: 100,
          updatedAt: 7000,
        );
        await pull.pullChat('flat');
        await db.chatsDao.setLastReadAt('flat', 7000);

        await send('flat', questionId: 'q2', answerId: 'r2', parentId: 'a1');
        await push.pushUpdateChat('flat');

        final messages = storedMessages('flat');
        check(messages.keys.toList()).deepEquals(['q1', 'a1', 'q2', 'r2']);
        check({
          for (final MapEntry(:key, :value) in messages.entries)
            key: (value as Map)['parentId'],
        }).deepEquals({'q1': null, 'a1': 'q1', 'q2': 'a1', 'r2': 'q2'});
        check({
          for (final MapEntry(:key, :value) in messages.entries)
            key: (value as Map)['childrenIds'],
        }).deepEquals({
          'q1': ['a1'],
          'a1': ['q2'],
          'q2': ['r2'],
          'r2': <String>[],
        });
        check(storedHistory('flat')['currentId']).equals('r2');
        // Open WebUI continues the chat only under a parent its history holds.
        check(messages).containsKey('a1');
        check(messages['a1'] as Map).deepEquals({
          'id': 'a1',
          'role': 'assistant',
          'content': 'Once the soil reaches 7 °C.',
          'model': 'model-1',
          'timestamp': 101,
          'parentId': 'q1',
          'childrenIds': ['q2'],
        });
        // The list itself is kept as it was.
        check(stored('flat')['messages'] as List)
            .deepEquals(_flatChat()['messages'] as List);

        final read = await pull.pullChat('flat');
        check([for (final m in read!.messages) m.id])
            .deepEquals(['q1', 'a1', 'q2', 'r2']);
        check([for (final m in read.messages) m.content]).deepEquals([
          'When do seed potatoes go in?',
          'Once the soil reaches 7 °C.',
          'And how deep?',
          '',
        ]);
        // This device's own save: the chat stays read.
        check(isConversationUnread(read)).isFalse();
      },
    );
  }

  test('entries without an id are named by their place in the list, as Open '
      'WebUI 0.13.5 names them, when read and on every push: a send under the '
      'last one read is answered under it', () async {
    server.seedChat(
      id: 'flat-ids',
      blob: {
        'title': 'Seed potatoes',
        'messages': [
          {'role': 'user', 'content': 'When do seed potatoes go in?'},
          {'role': 'assistant', 'content': 'Once the soil reaches 7 °C.'},
        ],
      },
      createdAt: 100,
      updatedAt: 7000,
    );
    await pull.pullChat('flat-ids');
    final shown = await readHere('flat-ids');
    final [root, last] = [for (final m in shown.messages) m.id];
    check([root, last]).deepEquals(['0', '1']);

    await send('flat-ids', questionId: 'q2', answerId: 'r2', parentId: last);
    await push.pushUpdateChat('flat-ids');
    final first = storedMessages('flat-ids');
    await push.pushUpdateChat('flat-ids');
    final second = storedMessages('flat-ids');

    check(first.keys.toList()).deepEquals([root, last, 'q2', 'r2']);
    check(second.keys.toList()).deepEquals(first.keys.toList());
    check((first[last] as Map)['parentId']).equals(root);
    // The completion names this parent: the server must hold it.
    check((first['q2'] as Map)['parentId']).equals(last);
  });

  test('a long imported list converts whole: each entry under the one '
      'before it, the send under the last', () async {
    const count = 3000;
    server.seedChat(
      id: 'flat-long',
      blob: {
        'title': 'Seed potatoes',
        'messages': [
          for (var i = 0; i < count; i++)
            {
              'id': 'm$i',
              'role': i.isEven ? 'user' : 'assistant',
              'content': 'Row $i of the planting plan',
            },
        ],
      },
      createdAt: 100,
      updatedAt: 7000,
    );
    await pull.pullChat('flat-long');
    await send(
      'flat-long',
      questionId: 'q2',
      answerId: 'r2',
      parentId: 'm${count - 1}',
    );
    await push.pushUpdateChat('flat-long');

    final messages = storedMessages('flat-long');
    check(messages.keys.toList())
        .deepEquals([for (var i = 0; i < count; i++) 'm$i', 'q2', 'r2']);
    for (var i = 0; i < count; i++) {
      final message = messages['m$i'] as Map;
      check(
        because: 'm$i',
        message['parentId'],
      ).equals(i == 0 ? null : 'm${i - 1}');
      check(
        because: 'm$i',
        message['childrenIds'] as List,
      ).deepEquals([i == count - 1 ? 'q2' : 'm${i + 1}']);
    }
    check((messages['q2'] as Map)['childrenIds'] as List).deepEquals(['r2']);
    check((await readHere('flat-long', current: 'r2')).messages.length)
        .equals(count + 2);
  });

  test('a queued send read back here, as the headless runner reads it, is '
      'the question just sent after the imported ones', () async {
    server.seedChat(
      id: 'flat-queued',
      blob: _flatChat(),
      createdAt: 100,
      updatedAt: 7000,
    );
    await pull.pullChat('flat-queued');
    await send('flat-queued', questionId: 'q2', answerId: 'r2', parentId: 'a1');

    for (final pushed in [false, true]) {
      if (pushed) await push.pushUpdateChat('flat-queued');
      final read = await readHere('flat-queued', current: 'r2');
      check(because: 'pushed: $pushed', [
        for (final m in read.messages) m.id,
      ]).deepEquals(['q1', 'a1', 'q2', 'r2']);
      check(read.messages[2].content).equals('And how deep?');
      // The open chat reads the same.
      check([for (final m in (await readHere('flat-queued')).messages) m.id])
          .deepEquals(['q1', 'a1', 'q2', 'r2']);
    }
  });

  test('a copy kept here of an imported answer keeps the question it '
      'follows', () async {
    server.seedChat(
      id: 'flat-copy',
      blob: _flatChat(),
      createdAt: 100,
      updatedAt: 7000,
    );
    await pull.pullChat('flat-copy');
    // A Direct or Hermes turn stores the answer it follows as it shows it:
    // with no parent, as the list gives none.
    await db.chatsDao.appendMessagesWithUpdateOp(
      chatId: 'flat-copy',
      messages: [
        MessageRowData(
          id: 'a1',
          chatId: 'flat-copy',
          parentId: null,
          role: 'assistant',
          content: 'Once the soil reaches 7 °C.',
          model: 'model-1',
          createdAt: 101,
          orderIndex: 0,
          payload: {
            'id': 'a1',
            'parentId': null,
            'childrenIds': ['q2'],
            'role': 'assistant',
            'content': 'Once the soil reaches 7 °C.',
            'model': 'model-1',
            'timestamp': 101,
          },
        ),
      ],
      enqueueCompletion: false,
    );
    await send('flat-copy', questionId: 'q2', answerId: 'r2', parentId: 'a1');
    await push.pushUpdateChat('flat-copy');

    final messages = storedMessages('flat-copy');
    check((messages['a1'] as Map)['parentId']).equals('q1');
    check((messages['q1'] as Map)['childrenIds'] as List).deepEquals(['a1']);
    check((messages['a1'] as Map)['childrenIds'] as List).deepEquals(['q2']);
    check([for (final m in (await readHere('flat-copy')).messages) m.id])
        .deepEquals(['q1', 'a1', 'q2', 'r2']);
  });

  test('a send in an emptied chat (a history with no message) leaves the '
      'messages list out', () async {
    for (final (id, history) in [
      ('emptied', <String, dynamic>{'messages': {}, 'currentId': null}),
      ('no-messages-map', <String, dynamic>{}),
      ('null-messages', <String, dynamic>{'messages': null}),
    ]) {
      server.seedChat(
        id: id,
        blob: _flatChat(history: history),
        createdAt: 100,
        updatedAt: 7000,
      );
      await pull.pullChat(id);
      await send(id, questionId: 'q2', answerId: 'r2', parentId: null);
      await push.pushUpdateChat(id);

      final sent = stored(id)['history'] as Map<String, dynamic>;
      final messages = sent['messages'];
      final keys = messages is Map ? messages.keys : const <String>[];
      check(because: id, keys.where(['q1', 'a1'].contains)).isEmpty();
    }
  });

  test('a list another client rewrote before the push lands is kept whole, '
      'the turn under the message it was sent under', () async {
    server.seedChat(
      id: 'flat-busy',
      blob: _flatChat(),
      createdAt: 100,
      updatedAt: 7000,
    );
    await pull.pullChat('flat-busy');
    await send('flat-busy', questionId: 'q2', answerId: 'r2', parentId: 'a1');

    // Another client adds to the list before this device's push.
    serverNow = 7100;
    server.saveFromTask('flat-busy', {
      'messages': [
        ...(_flatChat()['messages'] as List),
        {'id': 'q-other', 'role': 'user', 'content': 'Chitting first?'},
      ],
    });
    await pull.pullChat('flat-busy');
    await push.pushUpdateChat('flat-busy');

    final messages = storedMessages('flat-busy');
    check(messages.keys.toList())
        .deepEquals(['q1', 'a1', 'q-other', 'q2', 'r2']);
    check((messages['q-other'] as Map)['parentId']).equals('a1');
    check((messages['q2'] as Map)['parentId']).equals('a1');
    check((messages['a1'] as Map)['childrenIds'] as List)
        .deepEquals(['q-other', 'q2']);
    check(storedHistory('flat-busy')['currentId']).equals('r2');
  });

  test('a turn this device stored under the name an earlier build gave an '
      'entry without an id stays under that entry', () async {
    const entries = [
      {'role': 'user', 'content': 'When do seed potatoes go in?'},
      {'role': 'assistant', 'content': 'Once the soil reaches 7 °C.'},
      {'role': 'user', 'content': 'How deep?'},
      {'role': 'assistant', 'content': 'About 10 cm.'},
    ];
    server.seedChat(
      id: 'flat-queued',
      blob: {'title': 'Seed potatoes', 'messages': entries},
      createdAt: 100,
      updatedAt: 7000,
    );
    await pull.pullChat('flat-queued');
    // Queued before the update, as an edit of the second question is: under
    // the first answer, by the name the earlier build made from the chat's
    // id and the entry's role, content and timestamp.
    final earlierName = const Uuid().v5(
      Namespace.url.value,
      'conduit:list-entry:flat-queued:0:'
      '${jsonEncode(['assistant', 'Once the soil reaches 7 °C.', null])}',
    );
    await send(
      'flat-queued',
      questionId: 'q2',
      answerId: 'r2',
      parentId: earlierName,
    );

    await push.pushUpdateChat('flat-queued');

    final messages = storedMessages('flat-queued');
    check((messages['q2'] as Map)['parentId']).equals('1');
    check(messages.keys).not((it) => it.contains(earlierName));
  });

  test('a turn whose unnamed parent another client rewrites stays under it, '
      'with its new words', () async {
    server.seedChat(
      id: 'flat-unnamed-edited',
      blob: {
        'title': 'Seed potatoes',
        'messages': [
          {'role': 'user', 'content': 'When do seed potatoes go in?'},
          {'role': 'assistant', 'content': 'Once the soil reaches 7 °C.'},
          {'role': 'user', 'content': 'How deep?'},
          {'role': 'assistant', 'content': 'About 10 cm.'},
        ],
      },
      createdAt: 100,
      updatedAt: 7000,
    );
    await pull.pullChat('flat-unnamed-edited');
    final shown = (await readHere('flat-unnamed-edited')).messages;
    // Sent under the first answer, as an edit of the second question is.
    await send(
      'flat-unnamed-edited',
      questionId: 'q2',
      answerId: 'r2',
      parentId: shown[1].id,
    );

    // Another client rewrites that answer's words.
    serverNow = 7100;
    server.saveFromTask('flat-unnamed-edited', {
      'messages': [
        {'role': 'user', 'content': 'When do seed potatoes go in?'},
        {'role': 'assistant', 'content': 'Once the soil reaches 8 °C.'},
        {'role': 'user', 'content': 'How deep?'},
        {'role': 'assistant', 'content': 'About 10 cm.'},
      ],
    });
    await pull.pullChat('flat-unnamed-edited');
    await push.pushUpdateChat('flat-unnamed-edited');

    final messages = storedMessages('flat-unnamed-edited');
    check((messages['q2'] as Map)['parentId']).equals(shown[1].id);
    check((messages[shown[1].id] as Map)['content'])
        .equals('Once the soil reaches 8 °C.');
    check(storedHistory('flat-unnamed-edited')['currentId']).equals('r2');
  });

  test(
    'a send in a chat with neither a history nor a messages list shows '
    'from the moment it is sent, and its push gives the chat a history',
    () async {
      // An empty chat another client created: a title and nothing else.
      server.seedChat(
        id: 'bare',
        blob: {'title': 'Seed potatoes'},
        createdAt: 100,
        updatedAt: 7000,
      );
      await pull.pullChat('bare');
      check((await readHere('bare')).messages).isEmpty();

      await send('bare', questionId: 'q1', answerId: 'r1', parentId: null);
      Future<void> shown(String step) async {
        check(because: step, [
          for (final m in (await readHere('bare')).messages) m.id,
        ]).deepEquals(['q1', 'r1']);
        final queued = await readHere('bare', current: 'r1');
        check(because: step, [
          for (final m in queued.messages) m.content,
        ]).deepEquals(['And how deep?', '']);
      }

      await shown('after the send');
      // A pull before the push stores the server's copy as it is and keeps
      // the unsent turn.
      await pull.pullChat('bare');
      check(stored('bare')).not((it) => it.containsKey('history'));
      await shown('after a pull before the push');

      await push.pushUpdateChat('bare');
      final messages = storedMessages('bare');
      check(messages.keys.toList()).deepEquals(['q1', 'r1']);
      check((messages['q1'] as Map)['parentId']).isNull();
      check((messages['r1'] as Map)['parentId']).equals('q1');
      check(storedHistory('bare')['currentId']).equals('r1');
      check(stored('bare')).not((it) => it.containsKey('messages'));

      // The turn ends: the server stores the answer, and the pull reads it.
      serverNow = 7100;
      server.saveFromTask('bare', {
        'history': {
          'messages': {
            ...messages,
            'r1': {...messages['r1'] as Map, 'content': 'About 10 cm.'},
          },
          'currentId': 'r1',
        },
      });
      final read = await pull.pullChat('bare');
      check([for (final m in read!.messages) m.content])
          .deepEquals(['And how deep?', 'About 10 cm.']);
      check([for (final m in (await readHere('bare')).messages) m.content])
          .deepEquals(['And how deep?', 'About 10 cm.']);
    },
  );
}
