import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show MessageRowData;
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 8000;
}

const _chat = 'chat';

class _Rig {
  _Rig({required bool keepsLeftOut, AppDatabase? database})
    : db = database ?? AppDatabase(NativeDatabase.memory()) {
    client.keepsLeftOut = keepsLeftOut;
    client.onUpdateChat = (_, _) => saves++;
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    push = PushSync(
      client: client,
      db: db,
      chatLocks: locks,
      folderLocks: FolderLocks(),
      clock: _Clock(),
      remapper: remapper,
    );
  }

  final AppDatabase db;
  final server = FakeOpenWebUiServer(nowEpochSeconds: () => 8000);
  late final client = FakeSyncApiClient(server);
  final locks = ConversationLocks();
  late final remapper = IdRemapper(db);
  late final PullSync pull;
  late final PushSync push;
  var saves = 0;

  void seed(Map<String, dynamic> chat) => server.seedChat(
    id: _chat,
    blob: jsonDecode(jsonEncode(chat)) as Map<String, dynamic>,
    createdAt: 1,
    updatedAt: 7500,
  );

  String get onServer => jsonEncode(server.getChatById(_chat)!['chat']);

  /// What the server gives a model: the way up from its newest message.
  List<String> get serversWay {
    final history =
        (server.getChatById(_chat)!['chat'] as Map)['history'] as Map;
    final messages = history['messages'] as Map;
    final way = <String>[];
    var id = history['currentId'] as String?;
    while (id != null && !way.contains(id)) {
      way.insert(0, id);
      id = (messages[id] as Map?)?['parentId'] as String?;
    }
    return way;
  }

  Future<List<String>> shown() async => [
    for (final row in (await db.messagesDao.getActiveBranchPage(
      _chat,
    )).primaryRows)
      row.id,
  ];

  Future<void> ask(String after) async {
    MessageRowData row(String id, String parent, String role) => MessageRowData(
      id: id,
      chatId: _chat,
      parentId: parent,
      role: role,
      content: 'Text of $id',
      createdAt: 1000,
      orderIndex: 0,
      payload: {
        'id': id,
        'parentId': parent,
        'childrenIds': <String>[],
        'role': role,
        'content': 'Text of $id',
        'timestamp': 1000,
      },
    );
    await db.chatsDao.appendMessagesWithUpdateOp(
      chatId: _chat,
      messages: [row('q10', after, 'user'), row('a10', 'q10', 'assistant')],
      currentMessageId: 'a10',
      enqueueCompletion: false,
    );
    await push.pushUpdateChat(_chat, opSeq: (await _ops()).single.seq);
  }

  Future<List<OutboxOp>> _ops() => db.select(db.outboxOps).get();
}

void main() {
  final saved = (jsonDecode(
    File('test/fixtures/looped_chats.json').readAsStringSync(),
  ) as List).cast<Map<String, dynamic>>();

  for (final keepsLeftOut in [true, false]) {
    group('on a server that ${keepsLeftOut ? 'keeps' : 'loses'} '
        'what a save leaves out,', () {
      for (final {
            'name': String name,
            'looped': bool looped,
            'shows': List<dynamic> shows,
            'chat': Map<String, dynamic> chat,
          }
          in saved) {
        test(name, () async {
          final rig = _Rig(keepsLeftOut: keepsLeftOut);
          addTearDown(rig.db.close);
          rig.seed(chat);
          final before = rig.onServer;

          final opened = await rig.pull.pullChat(_chat);
          check([for (final message in opened!.messages) message.id])
              .deepEquals(shows);
          check(await rig.shown()).deepEquals(shows.cast<String>());

          // Opening it saves nothing, and leaves nothing to save.
          check(rig.saves).equals(0);
          check(rig.onServer).equals(before);
          check(await rig._ops()).isEmpty();
          check((await rig.db.chatsDao.getChat(_chat))!.dirty).isFalse();

          await rig.ask(shows.last as String);
          final now = [...shows.cast<String>(), 'q10', 'a10'];
          check(rig.serversWay).deepEquals(now);
          if (!looped && keepsLeftOut) check(rig.saves).equals(1);
          await rig.pull.pullChat(_chat);
          check(await rig.shown()).deepEquals(now);
        });
      }
    });
  }

  for (final version in [18, 15]) {
    test(
      'a chat stored in a loop by version $version is put back once, and sent '
      'with the next question',
      () async {
        final directory = Directory.systemTemp.createTempSync('conduit_looped');
        addTearDown(() => directory.deleteSync(recursive: true));
        final file = File(p.join(directory.path, 'chats.sqlite'));
        final {
          'shows': List<dynamic> shows,
          'chat': Map<String, dynamic> chat,
        } = saved.firstWhere(
          (it) => it['name'].startsWith('again-q3, next'),
        );
        final messages =
            ((chat['history'] as Map)['messages'] as Map<String, dynamic>);

        final old = _Rig(
          keepsLeftOut: true,
          database: AppDatabase(NativeDatabase(file)),
        )..seed(chat);
        await old.pull.pullChat(_chat);
        // As the version before stored it.
        for (final MapEntry(key: id, value: message) in messages.entries) {
          await old.db.customStatement(
            'UPDATE messages SET parent_id = ?, payload = ? WHERE id = ?',
            [(message as Map)['parentId'], jsonEncode(message), id],
          );
        }
        check((await old.shown()).contains('q1')).isFalse();
        if (version < 16) {
          await old.db.customStatement(
            'ALTER TABLE messages DROP COLUMN server_print',
          );
        }
        await old.db.customStatement('PRAGMA user_version = $version');
        await old.db.close();

        final rig = _Rig(
          keepsLeftOut: true,
          database: AppDatabase(NativeDatabase(file)),
        )..seed(chat);
        addTearDown(rig.db.close);
        check(await rig.shown()).deepEquals(shows.cast<String>());
        check(await rig._ops()).isEmpty();
        final rows = await rig.db.messagesDao.getForChat(_chat);
        check(rows.where((row) => row.dirty)).isEmpty();
        // Under the answer before it, and no longer under its own.
        for (final row in rows) {
          if (const {'q3', 'a2', 'a3'}.contains(row.id)) continue;
          check(row.payload).equals(jsonEncode(messages[row.id]));
        }

        await rig.ask(shows.last as String);
        check(rig.serversWay)
            .deepEquals([...shows.cast<String>(), 'q10', 'a10']);
      },
    );
  }

  test('an upgrade puts back what it can read, and leaves the rest', () async {
    final directory = Directory.systemTemp.createTempSync('conduit_unread');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File(p.join(directory.path, 'chats.sqlite'));
    String message(
      String id,
      Object? parent,
      Object? at, {
      Object? children = const <String>[],
    }) => jsonEncode({
      'id': id,
      'parentId': parent,
      'childrenIds': children,
      'role': id.startsWith('q') ? 'user' : 'assistant',
      'content': 'Text of $id',
      'timestamp': at,
    });
    List<String> chat({Object? a1Parent = 'q1', Object? children}) => [
      message('q1', null, 1),
      message('a1', a1Parent, 2, children: children),
      message('q2', 'b2', 3),
      message('b2', 'q2', 4, children: ['q2']),
    ];
    final readable = {
      'looped': chat(),
      'number for a parent': chat(a1Parent: 7),
      'map for children': chat(children: {'q2': true}),
      'dates in one second': [
        message('q1', null, 1),
        message('a1', 'q1', 2),
        message('q2', 'b2', 3.1),
        message('b2', 'q2', 3.9),
      ],
    };
    final left = {
      'no JSON': [...chat().take(3), '{"id":'],
      'a list for a message': [...chat().take(3), '[1]'],
      'nothing for a message': [...chat().take(3), 'null'],
      'a date no JSON can hold': [
        message('q1', null, 1),
        message('a1', 'q1', 2),
        message('q2', 'b2', 3),
        '{"id":"b2","parentId":"q2","childrenIds":["q2"],"role":"assistant","timestamp":1e999}',
      ],
      'dates as text': [
        for (final (id, parent, at) in [
          ('q1', null, '1'), ('a1', 'q1', '2'), //
          ('q2', 'b2', '3'), ('b2', 'q2', '4'),
        ])
          message(id, parent, at),
      ],
    };

    final old = AppDatabase(NativeDatabase(file));
    for (final MapEntry(key: id, value: messages) in {
      ...left,
      ...readable,
    }.entries) {
      await old.customStatement(
        'INSERT INTO chats (id, title, created_at, updated_at, '
        "current_message_id) VALUES (?, 'T', 1, 9, 'b2')",
        [id],
      );
      for (final (index, (name, parent, at)) in [
        ('q1', null, 1), ('a1', 'q1', 2), ('q2', 'b2', 3), //
        ('b2', 'q2', id == 'dates in one second' ? 3 : 4),
      ].indexed) {
        await old.customStatement(
          'INSERT INTO messages (id, chat_id, parent_id, role, content, '
          'created_at, order_index, payload) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [
            name, id, parent, name.startsWith('q') ? 'user' : 'assistant', //
            'Text', at, index, messages[index],
          ],
        );
      }
    }
    await old.customStatement('PRAGMA user_version = 18');
    await old.close();

    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    for (final id in readable.keys) {
      check(
        because: id,
        (await db.messagesDao.getMessage(id, 'q2'))!.parentId,
      ).equals('a1');
    }
    for (final MapEntry(key: id, value: messages) in left.entries) {
      final rows = await db.messagesDao.getForChat(id);
      check(because: id, [
        for (final row in rows) row.payload,
      ]).deepEquals(messages);
      check(because: id, [
        for (final row in rows) row.parentId,
      ]).deepEquals([null, 'q1', 'b2', 'q2']);
    }
  });
}
