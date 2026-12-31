import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:drift/drift.dart' show BooleanExpressionOperators, Value;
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
      <String, dynamic>{'kind': op.kind, 'payload': jsonDecode(op.payload)},
  ];

  group('saving an edited answer', () {
    test('the text from before stays beside it as the turn is stored once '
        'more, until the answer has other words', () async {
      await seed();
      await db.chatsDao.saveAnswerTextWithOutbox(
        'c1',
        'a1',
        text: 'Wednesday.',
        updatedAt: 9,
      );
      for (final (words, before) in [
        ('Wednesday.', 'Tuesday.'),
        ('Wednesday. Or Friday.', null),
      ]) {
        await db.messagesDao.upsertLocalEchoTurn(
          chatId: 'c1',
          user: null,
          assistant: MessageRowData(
            id: 'a1',
            chatId: 'c1',
            parentId: 'u1',
            role: 'assistant',
            content: words,
            model: 'kiln-helper',
            createdAt: 2,
            orderIndex: 0,
            payload: {'id': 'a1', 'role': 'assistant', 'content': words},
          ),
        );
        final stored = (await history())['messages']['a1'] as Map;
        check(stored['content']).equals(words);
        check(stored['originalContent']).equals(before);
      }
    });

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
        {
          'kind': OutboxKind.updateChat.name,
          'payload': <String, dynamic>{'v': 2},
        },
      ]);
    });

    for (final (what, row, taken) in <(String, Map<String, Object?>, bool)>[
      ('as it was given', {'content': 'Tuesday.', 'done': true}, true),
      (
        'as it was given, in blocks',
        {
          'content': '',
          'done': true,
          'output': [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': 'Tuesday.'},
              ],
            },
          ],
        },
        true,
      ),
      (
        'with more words by now',
        {'content': 'Tuesday. Or Friday.', 'done': true},
        false,
      ),
      ('edited meanwhile', {'content': 'Monday.', 'done': true}, false),
      ('going on again', {'content': 'Tuesday.', 'done': false}, false),
      ('not there yet', {'content': '', 'done': false}, false),
    ]) {
      test('what a filter left is ${taken ? '' : 'not '}taken for an answer '
          '$what', () async {
        await seed();
        final stored = (await db.messagesDao.getMessage('c1', 'a1'))!;
        final before = {...jsonDecode(stored.payload) as Map, ...row};
        await (db.update(
          db.messages,
        )..where((t) => t.chatId.equals('c1') & t.id.equals('a1'))).write(
          MessagesCompanion(
            content: Value(row['content']! as String),
            payload: Value(jsonEncode(before)),
          ),
        );

        final saved = await db.chatsDao.saveAnswerTextWithOutbox(
          'c1',
          'a1',
          text: 'Tue…',
          updatedAt: 9,
          leftOf: 'Tuesday.',
        );

        check(saved).equals(
          taken ? AnswerTextSave.saved : AnswerTextSave.unchanged,
        );
        final now = (await db.messagesDao.getMessage('c1', 'a1'))!;
        check(now.content).equals(taken ? 'Tue…' : row['content']! as String);
        check(now.dirty).equals(taken);
        check(await ops()).length.equals(taken ? 1 : 0);
        if (!taken) check(jsonDecode(now.payload)).isA<Map>().deepEquals(before);
      });
    }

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
          'payload': {'v': 2, kUpdateChatBranchEditKey: true},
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
          'payload': {'v': 2, kUpdateChatBranchEditKey: true},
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

  group('what a push would lose', () {
    Future<void> seedBlob(Map<String, dynamic> history) =>
        db.chatsDao.upsertServerChat(
          rows: ChatBlobMapper.blobToRows(
            chatId: 'c1',
            title: 'Pottery plans',
            createdAt: 1,
            updatedAt: 1,
            blob: <String, dynamic>{
              'title': 'Pottery plans',
              'history': history,
            },
          ),
        );

    Map<String, dynamic> question({List<String> children = const ['a1']}) =>
        <String, dynamic>{
          'id': 'u1',
          'parentId': null,
          'childrenIds': children,
          'role': 'user',
          'content': 'When is the kiln free?',
          'timestamp': 1,
        };

    Map<String, dynamic> answer(Map<String, dynamic> extra) =>
        <String, dynamic>{
          'id': 'a1',
          'parentId': 'u1',
          'childrenIds': <String>[],
          'role': 'assistant',
          'content': 'Tuesday, unless the glaze firing runs long.',
          'timestamp': 2,
          'done': true,
          ...extra,
        };

    test('an edit of an answer stopped or cut off here drops the marks that '
        'let a push put the longer text back', () async {
      await seedBlob(<String, dynamic>{
        'currentId': 'a1',
        'messages': <String, dynamic>{
          'u1': question(),
          'a1': answer({
            'metadata': <String, dynamic>{
              'settledHere': true,
              'stoppedHere': true,
              'kept': 1,
            },
          }),
        },
      });

      await db.chatsDao.saveAnswerTextWithOutbox(
        'c1',
        'a1',
        text: 'Tuesday.',
        updatedAt: 9,
      );
      await db.chatsDao.insertAnswerCopyWithOutbox(
        'c1',
        'a1',
        copyId: 'a2',
        text: 'Wednesday.',
        updatedAt: 10,
      );

      final messages = (await history())['messages'] as Map;
      check(messages['a1']['metadata'] as Map).deepEquals({'kept': 1});
      check(messages['a2']['metadata'] as Map).deepEquals({'kept': 1});
    });

    test('an answer whose output says otherwise is saved even when its '
        'content already has the text', () async {
      await seedBlob(<String, dynamic>{
        'currentId': 'a1',
        'messages': <String, dynamic>{
          'u1': question(),
          'a1': answer({
            'content': 'Tuesday.',
            'output': <Object?>[
              <String, dynamic>{
                'type': 'message',
                'content': <Object?>[
                  <String, dynamic>{'type': 'output_text', 'text': 'Monday.'},
                ],
              },
            ],
          }),
        },
      });

      check(
        await db.chatsDao.saveAnswerTextWithOutbox(
          'c1',
          'a1',
          text: 'Tuesday.',
          updatedAt: 9,
        ),
      ).equals(AnswerTextSave.saved);
      final output = ((await history())['messages']['a1']['output']) as List;
      check((output.single as Map)['content'] as List).deepEquals([
        {'type': 'output_text', 'text': 'Tuesday.'},
      ]);
    });

    test('a copy or a pair is refused while a malformed currentId would '
        'shadow the new current message', () async {
      await seedBlob(<String, dynamic>{
        'currentId': 7,
        'messages': <String, dynamic>{'u1': question(), 'a1': answer({})},
      });

      check(
        await db.chatsDao.insertAnswerCopyWithOutbox(
          'c1',
          'a1',
          copyId: 'a2',
          text: 'x',
          updatedAt: 9,
        ),
      ).equals(AnswerTextSave.unavailable);
      check(
        await db.chatsDao.insertMessagePairWithOutbox(
          'c1',
          questionId: 'u2',
          answerId: 'a2',
          text: 'x',
          model: 'm',
          updatedAt: 9,
        ),
      ).isFalse();
      check(await ops()).isEmpty();
      check(await db.messagesDao.getMessage('c1', 'a2')).isNull();
    });

    test('a pair in a chat whose history has no messages yet reaches the '
        'blob', () async {
      await seedBlob(<String, dynamic>{});

      check(
        await db.chatsDao.insertMessagePairWithOutbox(
          'c1',
          questionId: 'u2',
          answerId: 'a2',
          text: 'First question',
          model: 'm',
          updatedAt: 9,
        ),
      ).isTrue();
      final h = await history();
      check((h['messages'] as Map).keys).unorderedEquals(['u2', 'a2']);
      check(h['currentId']).equals('a2');
    });

    test("an edit dated before the chat by this device's clock keeps the "
        "chat's date, and an unread chat unread", () async {
      await db.chatsDao.upsertServerChat(
        rows: ChatBlobMapper.blobToRows(
          chatId: 'c1',
          title: 'Pottery plans',
          createdAt: 1,
          updatedAt: 100,
          blob: <String, dynamic>{
            'title': 'Pottery plans',
            'history': <String, dynamic>{
              'currentId': 'a1',
              'messages': <String, dynamic>{'u1': question(), 'a1': answer({})},
            },
          },
        ),
      );
      await db.chatsDao.setLastReadAt('c1', 90);
      Future<(int, bool)> state() async {
        final chat = (await db.chatsDao.getChat('c1'))!;
        return (chat.updatedAt, (chat.lastReadAt ?? 0) >= chat.updatedAt);
      }

      await db.chatsDao.saveAnswerTextWithOutbox(
        'c1',
        'a1',
        text: 'Thursday.',
        updatedAt: 80,
      );
      check(await state()).equals((100, false));
      await db.chatsDao.insertMessagePairWithOutbox(
        'c1',
        questionId: 'u2',
        answerId: 'a3',
        text: 'And Saturday?',
        model: 'm',
        updatedAt: 81,
      );
      check(await state()).equals((100, false));
    });

    test('an edit here keeps a chat that was read, read', () async {
      await seed();
      await db.chatsDao.setLastReadAt('c1', 1);
      Future<bool> read() async {
        final chat = (await db.chatsDao.getChat('c1'))!;
        return (chat.lastReadAt ?? 0) >= chat.updatedAt;
      }

      await db.chatsDao.saveAnswerTextWithOutbox(
        'c1',
        'a1',
        text: 'Thursday.',
        updatedAt: 9,
      );
      check(await read()).isTrue();
      await db.chatsDao.insertAnswerCopyWithOutbox(
        'c1',
        'a1',
        copyId: 'a2',
        text: 'Friday.',
        updatedAt: 10,
      );
      check(await read()).isTrue();
      await db.chatsDao.insertMessagePairWithOutbox(
        'c1',
        questionId: 'u2',
        answerId: 'a3',
        text: 'And Saturday?',
        model: 'm',
        updatedAt: 11,
      );
      check(await read()).isTrue();
    });
  });
}
