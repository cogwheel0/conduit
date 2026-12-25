import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show MessageRowData;
import 'package:conduit_core/models/chat_comparison.dart'
    show kSettledHereMetadataKey, kStoppedHereMetadataKey;
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

const _chatId = 'srv-kiln';

/// The server writes the rest of an answer finished here after a save of the
/// chat has read it, and before that save arrives.
void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late PushSync push;
  late PullSync pull;

  setUp(() {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final locks = ConversationLocks();
    final remapper = IdRemapper(db);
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

  Map<String, dynamic> message(
    String id, {
    String? parent,
    List<String> children = const [],
    String content = '',
    bool? done,
  }) => {
    'id': id,
    'parentId': parent,
    'childrenIds': children,
    'role': parent == null ? 'user' : 'assistant',
    'content': content,
    'timestamp': 100 + ['q1', 'a1', 'a2'].indexOf(id),
    if (parent != null) 'model': 'kettle-model',
    'done': ?done,
  };

  Map<String, dynamic> stored() =>
      ((server.getChatById(_chatId)!['chat'] as Map)['history']
              as Map)['messages']
          as Map<String, dynamic>;

  /// A comparison on the server, pulled here: its first answer as [content]
  /// and [done], its second finished.
  Future<void> seed({String content = '', required bool done}) async {
    server.seedChat(
      id: _chatId,
      blob: {
        'title': 'Kiln',
        'history': {
          'messages': {
            'q1': message(
              'q1',
              children: ['a1', 'a2'],
              content: 'Which glaze?',
            ),
            'a1': message('a1', parent: 'q1', content: content, done: done),
            'a2': message('a2', parent: 'q1', content: 'Celadon.', done: true),
          },
          'currentId': 'a2',
        },
      },
      createdAt: 100,
      updatedAt: 6000,
    );
    await pull.pullChat(_chatId);
  }

  /// The first answer finished here with [text]: [stopped], or cut off.
  Future<void> finishHere(String text, {required bool stopped}) async {
    final row = (await db.messagesDao.getMessage(_chatId, 'a1'))!;
    await db.chatsDao.appendMessagesWithUpdateOp(
      chatId: _chatId,
      messages: [
        MessageRowData(
          id: 'a1',
          chatId: _chatId,
          parentId: 'q1',
          role: 'assistant',
          content: text,
          model: row.model,
          createdAt: row.createdAt,
          orderIndex: row.orderIndex,
          payload: {
            ...jsonDecode(row.payload) as Map<String, dynamic>,
            'content': text,
            'done': true,
            'metadata': {
              if (stopped) kStoppedHereMetadataKey: true,
              kSettledHereMetadataKey: true,
            },
          },
        ),
      ],
      updatedAt: 7000,
      enqueueCompletion: false,
    );
  }

  /// The server finishes the first answer with [text] as the next save is on
  /// its way.
  void serverWritesBeforeTheSave(String text) => client.onUpdateChat = (_, _) {
    client.onUpdateChat = null;
    final blob = server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
    (((blob['history'] as Map)['messages'] as Map)['a1'] as Map).addAll(
      <String, Object>{'content': text, 'done': true},
    );
    server.saveFromTask(_chatId, blob);
  };

  /// The comparison as it was, but for the first answer's [text].
  void checkKept(String text) {
    final messages = stored();
    check(messages.keys).deepEquals(['q1', 'a1', 'a2']);
    check(messages['q1'] as Map)
        .has((it) => it['childrenIds'], 'childrenIds')
        .isA<List<Object?>>()
        .deepEquals(['a1', 'a2']);
    check(messages['a1'] as Map)
      ..has((it) => it['content'], 'content').equals(text)
      ..has((it) => it['done'], 'done').equals(true);
    check(messages['a2'] as Map)
        .has((it) => it['content'], 'content')
        .equals('Celadon.');
  }

  for (final (name, done, stopped, here) in [
    ('stopped here, its stop asked by the save', false, true, ''),
    ('stopped here, finished on the server before', true, true, ''),
    ('cut off here, still written there', false, false, 'Tenmoku'),
  ]) {
    test('an answer $name keeps the words the server saves meanwhile, there '
        'and here', () async {
      await seed(done: done);
      await finishHere(here, stopped: stopped);
      serverWritesBeforeTheSave('Tenmoku, reduced.');

      await push.pushUpdateChat(_chatId);

      checkKept('Tenmoku, reduced.');
      await pull.pullChat(_chatId);
      check((await db.messagesDao.getMessage(_chatId, 'a1'))!.content)
          .equals('Tenmoku, reduced.');
    });
  }

  test(
    'every answer is named to a server that may drop one left out',
    () async {
      client.keepsLeftOut = false;
      await seed(done: true);
      await finishHere('', stopped: true);
      final named = <Object?>[];
      client.onUpdateChat = (_, blob) =>
          named.addAll(((blob['history'] as Map)['messages'] as Map).keys);

      await push.pushUpdateChat(_chatId);

      check(named).unorderedEquals(['q1', 'a1', 'a2']);
    },
  );

  test('an answer cut off here that holds more than the server finishes '
      'meanwhile goes to it after all', () async {
    await seed(done: false);
    await finishHere('Tenmoku, reduced.', stopped: false);
    serverWritesBeforeTheSave('Tenmoku');

    await push.pushUpdateChat(_chatId);

    checkKept('Tenmoku, reduced.');
  });
}
