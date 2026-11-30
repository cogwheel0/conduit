import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Editing an answer (Save, Save as Copy) and adding a message pair: rows and
/// their `updateChat` op written together, the blob ready for the server.
void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<void> seed({bool withAnswer = true}) async {
    await db.chatsDao.upsertServerChat(
      rows: ChatBlobMapper.blobToRows(
        chatId: 'c1',
        title: 'Pottery plans',
        createdAt: 1,
        updatedAt: 1,
        blob: <String, dynamic>{
          'title': 'Pottery plans',
          'history': <String, dynamic>{
            'currentId': withAnswer ? 'a1' : 'u1',
            'messages': <String, dynamic>{
              'u1': <String, dynamic>{
                'id': 'u1',
                'parentId': null,
                'childrenIds': <String>[if (withAnswer) 'a1'],
                'role': 'user',
                'content': 'When is the kiln free?',
                'timestamp': 1,
              },
              if (withAnswer)
                'a1': <String, dynamic>{
                  'id': 'a1',
                  'parentId': 'u1',
                  'childrenIds': <String>[],
                  'role': 'assistant',
                  'content': 'Tuesday.',
                  'model': 'kiln-helper',
                  'files': <Object?>[
                    <String, dynamic>{'type': 'image', 'url': 'x'},
                  ],
                  'annotation': <String, dynamic>{'rating': 1},
                  'timestamp': 2,
                  'done': true,
                },
            },
          },
        },
      ),
    );
  }

  Future<Map<String, dynamic>> history() async {
    final chat = (await db.chatsDao.getChat('c1'))!;
    final rows = await db.messagesDao.getForChat('c1');
    return ChatBlobMapper.rowsToBlob(chatRowsFromDb(chat, rows))['history']
        as Map<String, dynamic>;
  }

  Future<List<Map<String, dynamic>>> ops() async => [
    for (final op in await db.outboxDao.pendingForChat('c1'))
      <String, dynamic>{
        'kind': op.kind,
        'payload': jsonDecode(op.payload),
      },
  ];

  group('saving an edited answer', () {
    test('replaces its text, keeps the old one as originalContent, and '
        'queues it for the server', () async {
      await seed();

      final saved = await db.chatsDao.saveAnswerTextWithOutbox(
        'c1',
        'a1',
        text: 'Wednesday, after the glaze firing.',
        updatedAt: 9,
      );

      check(saved).equals(AnswerTextSave.saved);
      final a1 = (await history())['messages']['a1'] as Map;
      check(a1['content']).equals('Wednesday, after the glaze firing.');
      check(a1['originalContent']).equals('Tuesday.');
      check(a1['annotation']).isA<Map>().deepEquals({'rating': 1});
      final row = (await db.messagesDao.getMessage('c1', 'a1'))!;
      check(row.content).equals('Wednesday, after the glaze firing.');
      check(row.dirty).isTrue();
      final chat = (await db.chatsDao.getChat('c1'))!;
      check(chat.dirty).isTrue();
      check(chat.updatedAt).equals(9);
      check(await ops()).deepEquals([
        {'kind': OutboxKind.updateChat.name, 'payload': <String, dynamic>{}},
      ]);
    });

    test('writes nothing for the same text, a question or an unknown '
        'message', () async {
      await seed();
      Future<AnswerTextSave> save(String id, String text) => db.chatsDao
          .saveAnswerTextWithOutbox('c1', id, text: text, updatedAt: 9);

      check(await save('a1', 'Tuesday.')).equals(AnswerTextSave.unchanged);
      check(await save('u1', 'x')).equals(AnswerTextSave.unavailable);
      check(await save('ghost', 'x')).equals(AnswerTextSave.unavailable);
      check(
        await db.chatsDao.saveAnswerTextWithOutbox(
          'absent',
          'a1',
          text: 'x',
          updatedAt: 9,
        ),
      ).equals(AnswerTextSave.unavailable);
      check(await ops()).isEmpty();
      check((await db.chatsDao.getChat('c1'))!.dirty).isFalse();
    });
  });

  group('saving an edited answer as a copy', () {
    test('adds another answer to the same question, made current, and leaves '
        'the original as it was', () async {
      await seed();
      final before = Map<String, dynamic>.from(
        (await history())['messages']['a1'] as Map,
      );

      final saved = await db.chatsDao.insertAnswerCopyWithOutbox(
        'c1',
        'a1',
        copyId: 'a2',
        text: 'Thursday.',
        updatedAt: 9,
      );

      check(saved).equals(AnswerTextSave.saved);
      final h = await history();
      final messages = h['messages'] as Map;
      check(h['currentId']).equals('a2');
      check(messages['a1'] as Map).deepEquals(before);
      check(messages['u1']['childrenIds'] as List).deepEquals(['a1', 'a2']);
      check(messages['a2'] as Map).deepEquals(<String, dynamic>{
        'id': 'a2',
        'parentId': 'u1',
        'childrenIds': <String>[],
        'role': 'assistant',
        'content': 'Thursday.',
        'model': 'kiln-helper',
        'timestamp': 9,
        'done': true,
      });
      check((await db.chatsDao.getChat('c1'))!.currentMessageId).equals('a2');
      // The branch flag keeps the copy current against an older pull.
      check(await ops()).deepEquals([
        {
          'kind': OutboxKind.updateChat.name,
          'payload': {kUpdateChatBranchEditKey: true},
        },
      ]);
    });

    test('is refused for a question or an unknown message', () async {
      await seed();
      for (final id in ['u1', 'ghost']) {
        check(
          await db.chatsDao.insertAnswerCopyWithOutbox(
            'c1',
            id,
            copyId: 'a2',
            text: 'x',
            updatedAt: 9,
          ),
        ).equals(AnswerTextSave.unavailable);
      }
      check(await ops()).isEmpty();
      check(await db.messagesDao.getMessage('c1', 'a2')).isNull();
    });
  });

  group('adding a message pair', () {
    test('puts a question and an empty answer after the current message, '
        'without asking the model', () async {
      await seed();

      final added = await db.chatsDao.insertMessagePairWithOutbox(
        'c1',
        questionId: 'u2',
        answerId: 'a2',
        text: 'And the glaze kiln?',
        model: 'kiln-helper',
        updatedAt: 9,
      );

      check(added).isTrue();
      final h = await history();
      final messages = h['messages'] as Map;
      check(h['currentId']).equals('a2');
      check(messages['a1']['childrenIds'] as List).deepEquals(['u2']);
      check(messages['u2'] as Map).deepEquals(<String, dynamic>{
        'id': 'u2',
        'parentId': 'a1',
        'childrenIds': <String>['a2'],
        'role': 'user',
        'content': 'And the glaze kiln?',
        'models': <String>['kiln-helper'],
        'timestamp': 9,
      });
      check(messages['a2'] as Map).deepEquals(<String, dynamic>{
        'id': 'a2',
        'parentId': 'u2',
        'childrenIds': <String>[],
        'role': 'assistant',
        'content': '',
        'model': 'kiln-helper',
        'modelIdx': 0,
        'timestamp': 9,
        'done': true,
      });
      check(await ops()).deepEquals([
        {
          'kind': OutboxKind.updateChat.name,
          'payload': {kUpdateChatBranchEditKey: true},
        },
      ]);
    });

    test('is refused for a chat that is not stored', () async {
      check(
        await db.chatsDao.insertMessagePairWithOutbox(
          'absent',
          questionId: 'u2',
          answerId: 'a2',
          text: 'x',
          model: 'm',
          updatedAt: 9,
        ),
      ).isFalse();
    });
  });
}
