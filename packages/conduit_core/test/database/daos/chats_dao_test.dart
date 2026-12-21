import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:collection/collection.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../support/chat_blob_fixtures.dart';

const _deepEq = DeepCollectionEquality();

void main() {
  late AppDatabase db;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

  group('saving a merged response', () {
    const answerId = 'b1b1b1b1-0000-4000-8000-000000000002';

    Future<Map<String, dynamic>> storedBlob(String chatId) async {
      final chatRow = await db.chatsDao.getChat(chatId);
      final messageRows = await db.messagesDao.getForChat(chatId);
      return ChatBlobMapper.rowsToBlob(chatRowsFromDb(chatRow!, messageRows));
    }

    test('changes only that answer\'s merged key, and the blob carries it '
        'exactly as Open WebUI stores it', () async {
      final fixture = loadChatBlobFixtures().singleWhere(
        (f) => f.name == '13_duplicate_model_comparison',
      );
      await db.chatsDao.upsertServerChat(rows: rowsFromFixture(fixture));
      final before = await storedBlob(fixture.chatId);

      final wrote = await db.chatsDao.patchMessageMergedWithOutbox(
        fixture.chatId,
        answerId,
        merged: {'status': true, 'content': 'Both runs agree.'},
        updatedAt: 99,
      );

      check(wrote).isTrue();
      final after = await storedBlob(fixture.chatId);
      final afterMessages =
          (after['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      final beforeMessages =
          (before['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      check(
        (afterMessages[answerId] as Map<String, dynamic>)['merged'],
      ).isA<Map<String, dynamic>>().deepEquals({
        'status': true,
        'content': 'Both runs agree.',
      });
      // Every other message is exactly as it was, and so is the answer itself
      // apart from the one key.
      for (final entry in beforeMessages.entries) {
        if (entry.key == answerId) {
          check(
            {...(afterMessages[entry.key] as Map<String, dynamic>)}
              ..remove('merged'),
          ).deepEquals(entry.value as Map<String, dynamic>);
        } else {
          check(_deepEq.equals(afterMessages[entry.key], entry.value)).isTrue();
        }
      }
      // The chat is marked for push, once.
      final chat = (await db.chatsDao.getChat(fixture.chatId))!;
      check(chat.dirty).isTrue();
      check(chat.updatedAt).equals(99);
      final ops = await db.outboxDao.pendingForChat(fixture.chatId);
      check(ops.where((op) => op.kind == 'updateChat')).length.equals(1);

      // Removing it restores the stored answer.
      await db.chatsDao.patchMessageMergedWithOutbox(
        fixture.chatId,
        answerId,
        merged: null,
        updatedAt: 100,
      );
      check(
        _deepEq.equals(
          ((await storedBlob(fixture.chatId))['history']
              as Map<String, dynamic>)['messages'],
          beforeMessages,
        ),
      ).isTrue();
    });

    test('writes nothing for a user message, a missing message or a missing '
        'chat', () async {
      final fixture = loadChatBlobFixtures().singleWhere(
        (f) => f.name == '13_duplicate_model_comparison',
      );
      await db.chatsDao.upsertServerChat(rows: rowsFromFixture(fixture));

      for (final id in ['c0c0c0c0-0000-4000-8000-000000000001', 'absent']) {
        check(
          await db.chatsDao.patchMessageMergedWithOutbox(
            fixture.chatId,
            id,
            merged: {'status': true, 'content': 'x'},
            updatedAt: 5,
          ),
        ).isFalse();
      }
      check(
        await db.chatsDao.patchMessageMergedWithOutbox(
          'no-such-chat',
          answerId,
          merged: {'status': true, 'content': 'x'},
          updatedAt: 5,
        ),
      ).isFalse();
      check(await db.outboxDao.pendingForChat(fixture.chatId)).isEmpty();
      check((await db.chatsDao.getChat(fixture.chatId))!.dirty).isFalse();
    });
  });

  test('a first pull onto an envelope stub keeps an answer finished here '
      'over the empty, unfinished copy the server saved as its task '
      'started', () async {
    const chatId = 'c1c1c1c1-0000-4000-8000-000000000001';
    await db.chatsDao.upsertEnvelopeStub(
      id: chatId,
      title: 'Shelves',
      createdAt: 100,
      updatedAt: 150,
    );
    Map<String, dynamic> message(
      String id, {
      String? parentId,
      List<String> childrenIds = const <String>[],
      required String role,
      required String content,
      bool? done,
    }) => <String, dynamic>{
      'id': id,
      'parentId': parentId,
      'childrenIds': childrenIds,
      'role': role,
      'content': content,
      'timestamp': 100,
      'done': ?done,
    };
    MessageRowData row(Map<String, dynamic> payload, int orderIndex) =>
        MessageRowData(
          id: payload['id'] as String,
          chatId: chatId,
          parentId: payload['parentId'] as String?,
          role: payload['role'] as String,
          content: payload['content'] as String,
          createdAt: 100,
          orderIndex: orderIndex,
          payload: payload,
        );
    final question = message(
      'q',
      childrenIds: const ['a'],
      role: 'user',
      content: 'Which shelf?',
    );
    await db.messagesDao.upsertLocalEcho(row(question, 0));
    await db.messagesDao.upsertLocalEcho(
      row(
        message(
          'a',
          parentId: 'q',
          role: 'assistant',
          content: 'The top one',
          done: true,
        ),
        1,
      ),
    );

    await db.chatsDao.mergeServerChat(
      server: ChatBlobMapper.blobToRows(
        chatId: chatId,
        blob: <String, dynamic>{
          'title': 'Shelves',
          'history': <String, dynamic>{
            'messages': <String, dynamic>{
              'q': question,
              'a': message(
                'a',
                parentId: 'q',
                role: 'assistant',
                content: '',
                done: false,
              ),
            },
            'currentId': 'a',
          },
        },
        title: 'Shelves',
        createdAt: 100,
        updatedAt: 200,
      ),
    );

    final answer = (await db.messagesDao.getMessage(chatId, 'a'))!;
    check(answer.content).equals('The top one');
    check((jsonDecode(answer.payload) as Map<String, dynamic>)['done'])
        .equals(true);
  });

  group('DB round-trip (RFC §6.1) for every golden fixture', () {
    for (final fixture in loadChatBlobFixtures()) {
      test(fixture.name, () async {
        final rows = rowsFromFixture(fixture);
        await db.chatsDao.upsertServerChat(rows: rows);

        final chatRow = await db.chatsDao.getChat(fixture.chatId);
        check(chatRow).isNotNull();
        final messageRows = await db.messagesDao.getForChat(fixture.chatId);

        final rebuilt = ChatBlobMapper.rowsToBlob(
          chatRowsFromDb(chatRow!, messageRows),
        );
        check(
          because:
              '${fixture.name}: blobToRows -> upsertServerChat -> getChat + '
              'getForChat -> chatRowsFromDb -> rowsToBlob must deep-equal the '
              'original blob.\nDescription: ${fixture.description}\n'
              'Rebuilt: ${jsonEncode(rebuilt)}',
          _deepEq.equals(rebuilt, fixture.blob),
        ).isTrue();

        // Sync-state columns of a full server upsert.
        check(chatRow.bodySynced).isTrue();
        check(chatRow.dirty).isFalse();
        check(chatRow.deleted).isFalse();
        check(chatRow.serverUpdatedAt)
            .equals(fixture.envelope['updated_at'] as int);
      });
    }
  });

  test(
    're-upserting the same chat stays idempotent (no duplicate messages)',
    () async {
      final fixture = loadChatBlobFixtures().singleWhere(
        (f) => f.name == '02_linear_multi_turn',
      );
      final rows = rowsFromFixture(fixture);
      await db.chatsDao.upsertServerChat(rows: rows);
      final firstCount = (await db.messagesDao.getForChat(fixture.chatId))
          .length;
      await db.chatsDao.upsertServerChat(rows: rowsFromFixture(fixture));
      final messageRows = await db.messagesDao.getForChat(fixture.chatId);
      check(messageRows.length).equals(firstCount);
      final chatRow = await db.chatsDao.getChat(fixture.chatId);
      final rebuilt = ChatBlobMapper.rowsToBlob(
        chatRowsFromDb(chatRow!, messageRows),
      );
      check(_deepEq.equals(rebuilt, fixture.blob)).isTrue();
    },
  );

  test(
    're-upserting an unchanged chat does not rewrite message rows',
    () async {
      final fixture = loadChatBlobFixtures().singleWhere(
        (f) => f.name == '02_linear_multi_turn',
      );
      final rows = rowsFromFixture(fixture);
      await db.chatsDao.upsertServerChat(rows: rows);
      final before = await _totalDatabaseChanges(db);

      await db.chatsDao.upsertServerChat(rows: rowsFromFixture(fixture));

      final delta = await _totalDatabaseChanges(db) - before;
      check(
        because: 'only the chat envelope upsert should touch SQLite',
        delta,
      ).equals(1);
    },
  );

  group("a failed relay to one of the user's devices", () {
    const chatId = 'relay-chat';
    const answerId = 'relay-answer';
    const serverWords = 'Open WebUI: Server Connection Error';

    /// The chat as Open WebUI stores it, its answer failed with [error].
    /// [metadata] is what the answer's row records beside it.
    Future<void> serverCopy(
      Map<String, dynamic>? error, {
      required int updatedAt,
      Map<String, dynamic>? metadata,
    }) => db.chatsDao.upsertServerChat(
      rows: ChatBlobMapper.blobToRows(
        chatId: chatId,
        title: 'Relay',
        createdAt: 1,
        updatedAt: updatedAt,
        blob: <String, dynamic>{
          'title': 'Relay',
          'models': ['garage-llama'],
          'history': <String, dynamic>{
            'currentId': answerId,
            'messages': <String, dynamic>{
              'relay-question': <String, dynamic>{
                'id': 'relay-question',
                'parentId': null,
                'childrenIds': [answerId],
                'role': 'user',
                'content': 'Ask the device',
                'timestamp': 1,
              },
              answerId: <String, dynamic>{
                'id': answerId,
                'parentId': 'relay-question',
                'childrenIds': <String>[],
                'role': 'assistant',
                'content': '',
                'model': 'garage-llama',
                'timestamp': 2,
                'done': true,
                'error': ?error,
                'metadata': ?metadata,
              },
            },
          },
        },
      ),
    );

    Future<ChatMessageError?> storedError() async {
      final conversation = assembleConversation(
        (await db.chatsDao.getChat(chatId))!,
        await db.messagesDao.getForChat(chatId),
      );
      return conversation.messages.singleWhere((m) => m.id == answerId).error;
    }

    Future<Map<String, dynamic>> storedPayload() async =>
        jsonDecode((await db.messagesDao.getMessage(chatId, answerId))!.payload)
            as Map<String, dynamic>;

    // Conduit records on the answer's row, when its request goes out, that
    // one of the user's devices was asked. Open WebUI's copy has neither that
    // record nor the relay, so the store keeps the record and reads the
    // copy's error with it.
    for (final recorded in [true, false]) {
      test('a pull reads the server\'s error with the answer\'s record '
          '(${recorded ? 'asked of a device' : 'nothing recorded'})', () async {
        await serverCopy(
          null,
          updatedAt: 1,
          metadata: recorded
              ? const <String, dynamic>{kCompletionViaTetherKey: true}
              : null,
        );

        await serverCopy(const {'content': serverWords}, updatedAt: 2);

        check(await storedError())
            .isNotNull()
            .has((it) => it.relay, 'relay')
            .equals(recorded ? TetherRelayFailure.interrupted : null);
        final metadata = check((await storedPayload())['metadata']);
        if (recorded) {
          metadata.isA<Map<String, dynamic>>().deepEquals({
            kCompletionViaTetherKey: true,
          });
        } else {
          metadata.isNull();
        }
      });
    }

    test('a local copy that lost the record does not drop it', () async {
      await serverCopy(
        null,
        updatedAt: 1,
        metadata: const <String, dynamic>{kCompletionViaTetherKey: true},
      );
      final row = await db.messagesDao.getMessage(chatId, answerId);

      await db.messagesDao.upsertLocalEcho(
        MessageRowData(
          id: answerId,
          chatId: chatId,
          parentId: row!.parentId,
          role: 'assistant',
          content: '',
          createdAt: 2,
          orderIndex: 0,
          payload: const <String, dynamic>{
            'id': answerId,
            'role': 'assistant',
            'content': '',
            'error': {'content': serverWords},
          },
        ),
      );

      check(await storedError())
          .isNotNull()
          .has((it) => it.relay, 'relay')
          .equals(TetherRelayFailure.interrupted);
      check((await storedPayload())['metadata'])
          .isA<Map<String, dynamic>>()
          .deepEquals({kCompletionViaTetherKey: true});
    });

    test('stays recorded when the server sends its copy of the same error '
        'again, and goes with the chat when it is saved', () async {
      await serverCopy(const {'content': serverWords}, updatedAt: 1);
      await db.messagesDao.recordAnswerViaTether(
        chatId: chatId,
        messageId: answerId,
      );

      await serverCopy(const {'content': serverWords}, updatedAt: 2);

      check(
        await storedError(),
      ).isNotNull().has((it) => it.relay, 'relay').equals(
        TetherRelayFailure.interrupted,
      );
      final saved = ChatBlobMapper.rowsToBlob(
        chatRowsFromDb(
          (await db.chatsDao.getChat(chatId))!,
          await db.messagesDao.getForChat(chatId),
        ),
      );
      final messages =
          (saved['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      check(
        (messages[answerId] as Map<String, dynamic>)['error'],
      ).isA<Map<String, dynamic>>().deepEquals({
        'content': serverWords,
        'tetherRelay': 'interrupted',
      });
    });

    test("is read from the code beside the error's words", () async {
      await serverCopy(
        null,
        updatedAt: 1,
        metadata: const <String, dynamic>{kCompletionViaTetherKey: true},
      );

      await serverCopy(const {
        'content': 'Connection lost',
        'code': 'tether_interrupted',
      }, updatedAt: 2);

      check(((await storedPayload())['error'] as Map)['tetherRelay'])
          .equals('interrupted');
    });

    test('is read from the error stored when the record is made', () async {
      // The request went to a device, but the error the pull stored is
      // another model's words, not a relay's.
      await serverCopy(const {'content': 'Access denied'}, updatedAt: 1);
      await db.messagesDao.recordAnswerViaTether(
        chatId: chatId,
        messageId: answerId,
      );

      check(await storedError())
          .isNotNull()
          .has((it) => it.relay, 'relay')
          .isNull();
    });

    test('goes once the server reports another error', () async {
      await serverCopy(const {'content': serverWords}, updatedAt: 1);
      await db.messagesDao.recordAnswerViaTether(
        chatId: chatId,
        messageId: answerId,
      );

      await serverCopy(const {'content': 'Model not found'}, updatedAt: 2);

      check(await storedError())
          .isNotNull()
          .has((it) => it.relay, 'relay')
          .isNull();
    });

    test('is read from a copy that kept it', () async {
      await serverCopy(const {
        'content': serverWords,
        'tetherRelay': 'busy',
      }, updatedAt: 1);

      check(
        await storedError(),
      ).isNotNull().has((it) => it.relay, 'relay').equals(
        TetherRelayFailure.busy,
      );
    });
  });

  group('watchChatList', () {
    test(
      'projection SQL selects no payload/rawExtra/blobMeta/meta columns',
      () async {
        final selects = <String>[];
        final recordingDb = AppDatabase(
          NativeDatabase.memory().interceptWith(_SelectRecorder(selects)),
        );
        addTearDown(recordingDb.close);

        await recordingDb.chatsDao.watchChatList().first;

        final chatSelects = selects
            .where(
              (sql) =>
                  sql.toLowerCase().contains('from "chats"') ||
                  sql.toLowerCase().contains('from chats'),
            )
            .toList();
        check(
          because: 'the watched list query itself must have run',
          chatSelects,
        ).isNotEmpty();
        for (final sql in chatSelects) {
          final lower = sql.toLowerCase();
          check(because: 'REQ §10.2 narrow projection, got: $sql', lower)
            ..not((s) => s.contains('payload'))
            ..not((s) => s.contains('raw_extra'))
            ..not((s) => s.contains('blob_meta'));
          check(
            because: 'meta column must not appear in the list SQL: $sql',
            RegExp(r'(?<![a-z0-9_])meta(?![a-z0-9_])').hasMatch(lower),
          ).isFalse();
        }
      },
    );

    test(
      'the list ends when its database closes, as drift\'s streams do',
      () async {
        final closing = AppDatabase(NativeDatabase.memory());
        final list = closing.chatsDao.watchChatList();
        final ended = Completer<void>();
        final sub = list.listen((_) {}, onDone: ended.complete);
        addTearDown(sub.cancel);
        await closing.close();
        await ended.future;
      },
    );

    test('writing 50 chats in one transaction emits exactly once', () async {
      final emissions = <List<ChatListEntry>>[];
      final sub = db.chatsDao.watchChatList().listen(emissions.add);
      addTearDown(sub.cancel);

      await _waitFor(() => emissions.isNotEmpty);
      final baseline = emissions.length;

      await db.transaction(() async {
        for (var i = 0; i < 50; i++) {
          await db.chatsDao.upsertEnvelopeStub(
            id: 'chat-$i',
            title: 'Chat $i',
            createdAt: 1749700000 + i,
            updatedAt: 1749700000 + i,
          );
        }
      });

      await _waitFor(() => emissions.length > baseline);
      // Allow any straggling (incorrect) emissions to surface before counting.
      await pumpEventQueue();
      check(
        because: 'REQ §10.1: one stream emission per transaction',
        emissions.length,
      ).equals(baseline + 1);
      check(emissions.last.length).equals(50);
    });

    test('orders by updatedAt DESC then id ASC and hides tombstones', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'b',
        title: 'tie-b',
        createdAt: 1,
        updatedAt: 100,
      );
      await db.chatsDao.upsertEnvelopeStub(
        id: 'a',
        title: 'tie-a',
        createdAt: 1,
        updatedAt: 100,
      );
      await db.chatsDao.upsertEnvelopeStub(
        id: 'c',
        title: 'newest',
        createdAt: 1,
        updatedAt: 200,
      );
      await db.chatsDao.upsertEnvelopeStub(
        id: 'd',
        title: 'tombstoned',
        createdAt: 1,
        updatedAt: 300,
      );
      await (db.update(db.chats)..where((t) => t.id.equals('d'))).write(
        const ChatsCompanion(deleted: Value(true)),
      );

      final entries = await db.chatsDao.watchChatList().first;
      check(entries.map((e) => e.id).toList()).deepEquals(['c', 'a', 'b']);
    });

    test('includes archived rows (split happens downstream)', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'arch',
        title: 'Archived',
        createdAt: 1,
        updatedAt: 1,
        archived: true,
      );
      final entries = await db.chatsDao.watchChatList().first;
      check(entries.single.archived).isTrue();
    });

    test(
      'regularLimit pages unpinned rows but always includes pinned',
      () async {
        for (var i = 1; i <= 3; i++) {
          await db.chatsDao.upsertEnvelopeStub(
            id: 'regular-$i',
            title: 'Regular $i',
            createdAt: i,
            updatedAt: i,
          );
        }
        await db.chatsDao.upsertEnvelopeStub(
          id: 'old-pinned',
          title: 'Pinned',
          createdAt: 0,
          updatedAt: 0,
          pinned: true,
        );

        final entries = await db.chatsDao.watchChatList(regularLimit: 2).first;

        check(entries.map((entry) => entry.id).toList())
            .deepEquals(['regular-3', 'regular-2', 'old-pinned']);
      },
    );

    test(
      'regularLimit keeps archived rows without displacing active rows',
      () async {
        for (var i = 1; i <= 3; i++) {
          await db.chatsDao.upsertEnvelopeStub(
            id: 'active-$i',
            title: 'Active $i',
            createdAt: i,
            updatedAt: i,
          );
          await db.chatsDao.upsertEnvelopeStub(
            id: 'archived-$i',
            title: 'Archived $i',
            createdAt: 100 + i,
            updatedAt: 100 + i,
            archived: true,
          );
        }

        final entries = await db.chatsDao.watchChatList(regularLimit: 2).first;

        check(entries.map((entry) => entry.id).toList()).deepEquals([
          'archived-3',
          'archived-2',
          'archived-1',
          'active-3',
          'active-2',
        ]);
      },
    );

    test('archivedLimit independently bounds archived rows', () async {
      for (var i = 1; i <= 3; i++) {
        await db.chatsDao.upsertEnvelopeStub(
          id: 'active-$i',
          title: 'Active $i',
          createdAt: i,
          updatedAt: i,
        );
        await db.chatsDao.upsertEnvelopeStub(
          id: 'archived-$i',
          title: 'Archived $i',
          createdAt: 100 + i,
          updatedAt: 100 + i,
          archived: true,
        );
      }
      await db.chatsDao.upsertEnvelopeStub(
        id: 'old-pinned',
        title: 'Pinned',
        createdAt: 0,
        updatedAt: 0,
        pinned: true,
      );

      final bounded = await db.chatsDao
          .watchChatList(regularLimit: 2, archivedLimit: 2)
          .first;
      check(bounded.map((entry) => entry.id).toList()).deepEquals([
        'archived-3',
        'archived-2',
        'active-3',
        'active-2',
        'old-pinned',
      ]);

      final collapsed = await db.chatsDao
          .watchChatList(regularLimit: 2, archivedLimit: 0)
          .first;
      check(collapsed.map((entry) => entry.id).toList())
          .deepEquals(['active-3', 'active-2', 'old-pinned']);
    });

    test('archived count is exact, live, and excludes pinned rows', () async {
      final counts = <int>[];
      final subscription = db.chatsDao.watchArchivedChatCount().listen(
        counts.add,
      );
      addTearDown(subscription.cancel);
      await _waitFor(() => counts.isNotEmpty);
      check(counts.last).equals(0);

      await db.transaction(() async {
        for (var i = 0; i < 3; i++) {
          await db.chatsDao.upsertEnvelopeStub(
            id: 'archived-$i',
            title: 'Archived $i',
            createdAt: i,
            updatedAt: i,
            archived: true,
          );
        }
        await db.chatsDao.upsertEnvelopeStub(
          id: 'pinned-archived',
          title: 'Pinned archived',
          createdAt: 10,
          updatedAt: 10,
          pinned: true,
          archived: true,
        );
      });

      await _waitFor(() => counts.last == 3);
      check(counts.last).equals(3);
    });

    test('bounded windows and archive count avoid full chats scans', () async {
      final windowPlan = await db.chatsDao.debugExplainChatListWindow(
        regularLimit: 200,
        archivedLimit: 200,
      );
      final countPlan = await db.chatsDao.debugExplainArchivedChatCount();
      final directFullScan = RegExp(r'\bSCAN\s+(?:TABLE\s+)?chats\b');
      final chatIndexName = RegExp(r'\bidx_chats_list_window\b');

      check(
        because: 'window plan: ${windowPlan.join(' | ')}',
        windowPlan.where(directFullScan.hasMatch),
      ).isEmpty();
      check(
        because: 'count plan: ${countPlan.join(' | ')}',
        countPlan.where(directFullScan.hasMatch),
      ).isEmpty();

      final windowChatAccesses = windowPlan.where(
        (detail) => RegExp(r'\bchats\b').hasMatch(detail),
      );
      check(windowChatAccesses.length).equals(3);
      check(
        because: 'every window branch must use the composite index',
        windowChatAccesses.every(chatIndexName.hasMatch),
      ).isTrue();
      check(
        because: 'archive count must use the composite index',
        countPlan.any(
          (detail) =>
              detail.contains('USING COVERING INDEX') &&
              chatIndexName.hasMatch(detail),
        ),
      ).isTrue();
    });
  });

  group('watchChatMeta', () {
    test('emits the entry for one chat and null when absent', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'meta-1',
        title: 'Meta',
        createdAt: 11,
        updatedAt: 22,
        pinned: true,
        folderId: const Value('f-1'),
        lastReadAt: 33,
      );
      final entry = await db.chatsDao.watchChatMeta('meta-1').first;
      check(entry).isNotNull();
      check(entry!.id).equals('meta-1');
      check(entry.title).equals('Meta');
      check(entry.createdAt).equals(11);
      check(entry.updatedAt).equals(22);
      check(entry.pinned).isTrue();
      check(entry.archived).isFalse();
      check(entry.folderId).equals('f-1');
      check(entry.lastReadAt).equals(33);

      check(await db.chatsDao.watchChatMeta('missing').first).isNull();
    });
  });

  group('getChatsInFolder', () {
    test('returns non-deleted chats of the folder, updatedAt DESC', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'in-1',
        title: 'one',
        createdAt: 1,
        updatedAt: 10,
        folderId: const Value('f-1'),
      );
      await db.chatsDao.upsertEnvelopeStub(
        id: 'in-2',
        title: 'two',
        createdAt: 1,
        updatedAt: 20,
        folderId: const Value('f-1'),
      );
      await db.chatsDao.upsertEnvelopeStub(
        id: 'other',
        title: 'other folder',
        createdAt: 1,
        updatedAt: 30,
        folderId: const Value('f-2'),
      );
      final entries = await db.chatsDao.getChatsInFolder('f-1');
      check(entries.map((e) => e.id).toList()).deepEquals(['in-2', 'in-1']);
    });
  });

  group('lastReadAt is never lowered by an older read', () {
    test('upsertServerChat merges max(local, server)', () async {
      final fixture = loadChatBlobFixtures().first;

      await db.chatsDao.upsertServerChat(
        rows: rowsFromFixture(fixture),
        listLastReadAt: 100,
      );
      check((await db.chatsDao.getChat(fixture.chatId))!.lastReadAt)
          .equals(100);

      await db.chatsDao.upsertServerChat(
        rows: rowsFromFixture(fixture),
        listLastReadAt: 50,
      );
      check((await db.chatsDao.getChat(fixture.chatId))!.lastReadAt)
          .equals(100);

      await db.chatsDao.upsertServerChat(rows: rowsFromFixture(fixture));
      check((await db.chatsDao.getChat(fixture.chatId))!.lastReadAt)
          .equals(100);

      await db.chatsDao.upsertServerChat(
        rows: rowsFromFixture(fixture),
        listLastReadAt: 200,
      );
      check((await db.chatsDao.getChat(fixture.chatId))!.lastReadAt)
          .equals(200);
    });

    test('upsertServerChat keeps null when both sides are null', () async {
      final fixture = loadChatBlobFixtures().first;
      await db.chatsDao.upsertServerChat(rows: rowsFromFixture(fixture));
      check((await db.chatsDao.getChat(fixture.chatId))!.lastReadAt).isNull();
    });

    test('setLastReadAt only moves forward', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'lr',
        title: 'LR',
        createdAt: 1,
        updatedAt: 1,
      );
      await db.chatsDao.setLastReadAt('lr', 100);
      check((await db.chatsDao.getChat('lr'))!.lastReadAt).equals(100);
      await db.chatsDao.setLastReadAt('lr', 50);
      check((await db.chatsDao.getChat('lr'))!.lastReadAt).equals(100);
      await db.chatsDao.setLastReadAt('lr', 200);
      check((await db.chatsDao.getChat('lr'))!.lastReadAt).equals(200);
    });

    test('upsertEnvelopeStub merges max(...) on existing rows', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'st',
        title: 'Stub',
        createdAt: 1,
        updatedAt: 1,
        lastReadAt: 100,
      );
      await db.chatsDao.upsertEnvelopeStub(
        id: 'st',
        title: 'Stub',
        createdAt: 1,
        updatedAt: 2,
        lastReadAt: 50,
      );
      check((await db.chatsDao.getChat('st'))!.lastReadAt).equals(100);
      await db.chatsDao.upsertEnvelopeStub(
        id: 'st',
        title: 'Stub',
        createdAt: 1,
        updatedAt: 3,
        lastReadAt: 150,
      );
      check((await db.chatsDao.getChat('st'))!.lastReadAt).equals(150);
    });
  });

  group('explicit unread', () {
    test('a server unread (0) lowers a newer local read', () async {
      final fixture = loadChatBlobFixtures().first;

      await db.chatsDao.upsertServerChat(
        rows: rowsFromFixture(fixture),
        listLastReadAt: 100,
      );
      await db.chatsDao.upsertServerChat(
        rows: rowsFromFixture(fixture),
        listLastReadAt: 0,
      );
      check((await db.chatsDao.getChat(fixture.chatId))!.lastReadAt).equals(0);

      // A list row without read state keeps the unread.
      await db.chatsDao.upsertServerChat(rows: rowsFromFixture(fixture));
      check((await db.chatsDao.getChat(fixture.chatId))!.lastReadAt).equals(0);

      // Reading it again anywhere moves it forward as before.
      await db.chatsDao.upsertServerChat(
        rows: rowsFromFixture(fixture),
        listLastReadAt: 120,
      );
      check(
        (await db.chatsDao.getChat(fixture.chatId))!.lastReadAt,
      ).equals(120);
    });

    test('upsertEnvelopeStub takes a server unread', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'st',
        title: 'Stub',
        createdAt: 1,
        updatedAt: 1,
        lastReadAt: 100,
      );
      await db.chatsDao.upsertEnvelopeStub(
        id: 'st',
        title: 'Stub',
        createdAt: 1,
        updatedAt: 1,
        lastReadAt: 0,
      );
      check((await db.chatsDao.getChat('st'))!.lastReadAt).equals(0);
    });

    test('markUnread stores 0 and returns the replaced value', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'mu',
        title: 'Mark',
        createdAt: 1,
        updatedAt: 1,
        lastReadAt: 100,
      );

      check(await db.chatsDao.markUnread('mu')).equals(100);
      check((await db.chatsDao.getChat('mu'))!.lastReadAt).equals(0);
      check(await db.chatsDao.markUnread('missing')).isNull();
    });

    test('a refused unread restores only an unread still in place', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'refused',
        title: 'Refused',
        createdAt: 1,
        updatedAt: 1,
        lastReadAt: 100,
      );

      final previous = await db.chatsDao.markUnread('refused');
      await db.chatsDao.finishUnread(
        'refused',
        refused: true,
        previous: previous,
      );
      check((await db.chatsDao.getChat('refused'))!.lastReadAt).equals(100);

      await db.chatsDao.markUnread('refused');
      await db.chatsDao.setLastReadAt('refused', 300);
      await db.chatsDao.finishUnread('refused', refused: true, previous: 100);
      check((await db.chatsDao.getChat('refused'))!.lastReadAt).equals(300);

      await db.chatsDao.markUnread('refused');
      await db.chatsDao.finishUnread('refused', refused: false, previous: 300);
      check((await db.chatsDao.getChat('refused'))!.lastReadAt).equals(0);
    });

    test('a listed read state never undoes a later change here', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'listed',
        title: 'Listed',
        createdAt: 1,
        updatedAt: 1,
        lastReadAt: 100,
      );

      // A read after the list was requested.
      var since = db.chatsDao.localReadStateClock;
      await db.chatsDao.setLastReadAt('listed', 200);
      check(
        await db.chatsDao.applyListedLastReadAt('listed', 0, since: since),
      ).isFalse();
      check((await db.chatsDao.getChat('listed'))!.lastReadAt).equals(200);

      // An unread whose request is still out, then one that settled after
      // the list was requested.
      await db.chatsDao.markUnread('listed');
      since = db.chatsDao.localReadStateClock;
      check(
        await db.chatsDao.applyListedLastReadAt('listed', 200, since: since),
      ).isFalse();
      await db.chatsDao.finishUnread('listed', refused: false, previous: 200);
      check(
        await db.chatsDao.applyListedLastReadAt('listed', 200, since: since),
      ).isFalse();
      check((await db.chatsDao.getChat('listed'))!.lastReadAt).equals(0);

      // A list requested after both applies.
      since = db.chatsDao.localReadStateClock;
      check(
        await db.chatsDao.applyListedLastReadAt('listed', 400, since: since),
      ).isTrue();
      check((await db.chatsDao.getChat('listed'))!.lastReadAt).equals(400);
    });

    test('a listed stub never undoes a read made after the list', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'archived',
        title: 'Archived',
        createdAt: 1,
        updatedAt: 1,
        lastReadAt: 100,
      );
      final since = db.chatsDao.localReadStateClock;
      await db.chatsDao.setLastReadAt('archived', 200);

      await db.chatsDao.upsertEnvelopeStub(
        id: 'archived',
        title: 'Archived',
        createdAt: 1,
        updatedAt: 1,
        archived: true,
        lastReadAt: 0,
        readStateSince: since,
      );

      final row = (await db.chatsDao.getChat('archived'))!;
      check(row.lastReadAt).equals(200);
      check(row.archived).isTrue();
    });

    test("Mark All as Read reads the account's active chats through the "
        'boundary taken before the server was asked', () async {
      for (final (id, archived, folder) in [
        ('dated', false, null),
        ('filed', false, 'folder-1'),
        ('archived', true, null),
        ('shared', false, null),
        ('marked', false, null),
        ('news', false, null),
      ]) {
        await db.chatsDao.upsertEnvelopeStub(
          id: id,
          title: id,
          createdAt: 1,
          updatedAt: 500,
          archived: archived,
          folderId: Value(folder),
          lastReadAt: 100,
        );
      }
      await (db.update(db.chats)..where((t) => t.id.equals('shared'))).write(
        const ChatsCompanion(userId: Value('someone-else')),
      );
      final listAsked = db.chatsDao.localReadStateClock;

      final boundary = await db.chatsDao.allReadBoundary(ownerId: 'me');
      // While the server is asked: the person marks one unread, and a pull
      // stores news in another.
      await db.chatsDao.markUnread('marked');
      await db.chatsDao.finishUnread('marked', refused: false, previous: 100);
      await (db.update(db.chats)..where((t) => t.id.equals('news'))).write(
        const ChatsCompanion(updatedAt: Value(600)),
      );
      // What it read, and so what loses its notifications: not 'marked'.
      check(
        await db.chatsDao.markAllRead(boundary),
      ).unorderedEquals({'dated', 'filed', 'news'});

      Future<int?> readAt(String id) async =>
          (await db.chatsDao.getChat(id))!.lastReadAt;
      check(await readAt('dated')).equals(500);
      check(await readAt('filed')).equals(500);
      // As the server leaves them: archived chats, another person's.
      check(await readAt('archived')).equals(100);
      check(await readAt('shared')).equals(100);
      // A mark made after the press stays.
      check(await readAt('marked')).equals(0);
      // Read through the boundary only: the news stays unread.
      check(await readAt('news')).equals(500);
      // A list asked before, answered after, as unread on the server.
      check(
        await db.chatsDao.applyListedLastReadAt('dated', 0, since: listAsked),
      ).isFalse();
      check(await readAt('dated')).equals(500);
    });

    test('Mark All as Read ends the holds it saw, and leaves a hold made '
        'while the server was asked', () async {
      for (final id in ['before', 'during']) {
        await db.chatsDao.upsertEnvelopeStub(
          id: id,
          title: id,
          createdAt: 1,
          updatedAt: 500,
          lastReadAt: 100,
        );
      }
      // Text the server holds that no pull has stored here, from before.
      await db.chatsDao.holdUnreadUntilPulled('before', 550);

      final boundary = await db.chatsDao.allReadBoundary(ownerId: 'me');
      // While the server is asked: newer text held for the other chat.
      await db.chatsDao.holdUnreadUntilPulled('during', 700);
      await db.chatsDao.markAllRead(boundary);

      final before = (await db.chatsDao.getChat('before'))!;
      check(before.heldUnread).isFalse();
      check(before.lastReadAt).equals(550);
      final during = (await db.chatsDao.getChat('during'))!;
      check(during.heldUnread).isTrue();
      check(during.heldTextAt).equals(700);
      check(during.lastReadAt).equals(500);
    });

    test('Mark All as Read reads a chat remapped while the server was '
        'asked under its server id, and a later unread there still wins',
        () async {
      for (final id in ['local:made', 'local:marked']) {
        await db.chatsDao.upsertEnvelopeStub(
          id: id,
          title: id,
          createdAt: 1,
          updatedAt: 500,
          lastReadAt: 100,
        );
      }
      final boundary = await db.chatsDao.allReadBoundary(ownerId: 'me');
      // While the server is asked: both chats reach the server under new
      // ids; one is then marked unread there.
      for (final (local, server) in [
        ('local:made', 'srv-made'),
        ('local:marked', 'srv-marked'),
      ]) {
        await db.chatsDao.upsertEnvelopeStub(
          id: server,
          title: server,
          createdAt: 1,
          updatedAt: 500,
          lastReadAt: 100,
        );
        await (db.delete(db.chats)..where((t) => t.id.equals(local))).go();
        await db.syncMetaDao.setChatRemapTarget(local, server);
      }
      await db.chatsDao.markUnread('srv-marked');
      await db.chatsDao.finishUnread(
        'srv-marked',
        refused: false,
        previous: 100,
      );

      check(await db.chatsDao.markAllRead(boundary)).deepEquals({'srv-made'});

      check((await db.chatsDao.getChat('srv-made'))!.lastReadAt).equals(500);
      check((await db.chatsDao.getChat('srv-marked'))!.lastReadAt).equals(0);
    });

    test('Mark All as Read reads a chat whose Mark as Unread was pressed '
        'before it and settled after its boundary', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'earlier',
        title: 'earlier',
        createdAt: 1,
        updatedAt: 500,
        lastReadAt: 100,
      );
      // Pressed first; the server takes it first, then the bulk read.
      await db.chatsDao.markUnread('earlier');
      final boundary = await db.chatsDao.allReadBoundary(ownerId: 'me');
      await db.chatsDao.finishUnread('earlier', refused: false, previous: 100);

      await db.chatsDao.markAllRead(boundary);

      check((await db.chatsDao.getChat('earlier'))!.lastReadAt).equals(500);
    });

    test('two overlapping Mark All as Read commands read through the later '
        "one's date when the earlier one settles first", () async {
      Future<void> stored(int updatedAt) => db.chatsDao.upsertEnvelopeStub(
        id: 'news',
        title: 'news',
        createdAt: 1,
        updatedAt: updatedAt,
        lastReadAt: 100,
      );
      await stored(500);
      final first = await db.chatsDao.allReadBoundary(ownerId: 'me');
      await stored(600);
      final second = await db.chatsDao.allReadBoundary(ownerId: 'me');

      await db.chatsDao.markAllRead(first);
      await db.chatsDao.markAllRead(second);

      check((await db.chatsDao.getChat('news'))!.lastReadAt).equals(600);
    });

    test('serverChatLastReadAts skips local and tombstoned chats', () async {
      for (final id in ['server-chat', 'local:draft', 'gone']) {
        await db.chatsDao.upsertEnvelopeStub(
          id: id,
          title: id,
          createdAt: 1,
          updatedAt: 1,
          lastReadAt: 7,
        );
      }
      await (db.update(db.chats)..where((t) => t.id.equals('gone'))).write(
        const ChatsCompanion(deleted: Value(true)),
      );

      check(
        await db.chatsDao.serverChatLastReadAts(),
      ).deepEquals({'server-chat': 7});
    });
  });

  group('upsertEnvelopeStub', () {
    test('inserts a stub with bodySynced=false and empty blobMeta', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'stub-1',
        title: 'Stub',
        createdAt: 10,
        updatedAt: 20,
      );
      final row = await db.chatsDao.getChat('stub-1');
      check(row).isNotNull();
      check(row!.bodySynced).isFalse();
      check(row.blobMeta).equals('{}');
      check(row.dirty).isFalse();
      check(row.deleted).isFalse();
      check(row.pinned).isFalse();
      check(row.archived).isFalse();
    });

    test(
      'never touches messages/bodySynced/blobMeta/rawExtra of a full chat',
      () async {
        final fixture = loadChatBlobFixtures().singleWhere(
          (f) => f.name == '02_linear_multi_turn',
        );
        await db.chatsDao.upsertServerChat(
          rows: rowsFromFixture(fixture),
          shareId: 'share-1',
          meta: const {
            'tags': ['x'],
          },
        );
        final before = await db.chatsDao.getChat(fixture.chatId);
        final messagesBefore = await db.messagesDao.getForChat(fixture.chatId);
        check(messagesBefore).isNotEmpty();

        await db.chatsDao.upsertEnvelopeStub(
          id: fixture.chatId,
          title: 'Renamed via list',
          createdAt: (fixture.envelope['created_at'] as int),
          updatedAt: (fixture.envelope['updated_at'] as int) + 5,
          pinned: true,
          folderId: const Value('f-9'),
        );

        final after = await db.chatsDao.getChat(fixture.chatId);
        check(after!.title).equals('Renamed via list');
        check(after.updatedAt)
            .equals((fixture.envelope['updated_at'] as int) + 5);
        check(after.pinned).isTrue();
        check(after.folderId).equals('f-9');
        // Untouched:
        check(after.bodySynced).equals(before!.bodySynced);
        check(after.blobMeta).equals(before.blobMeta);
        check(after.rawExtra).equals(before.rawExtra);
        check(after.meta).equals(before.meta);
        check(after.shareId).equals(before.shareId);
        check(after.serverUpdatedAt).equals(before.serverUpdatedAt);
        final messagesAfter = await db.messagesDao.getForChat(fixture.chatId);
        check(messagesAfter.length).equals(messagesBefore.length);
      },
    );

    test('absent pinned/archived leave the existing values alone', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'flags',
        title: 'Flags',
        createdAt: 1,
        updatedAt: 1,
        pinned: true,
        archived: true,
      );
      await db.chatsDao.upsertEnvelopeStub(
        id: 'flags',
        title: 'Flags again',
        createdAt: 1,
        updatedAt: 2,
      );
      final row = await db.chatsDao.getChat('flags');
      check(row!.pinned).isTrue();
      check(row.archived).isTrue();
    });

    test(
      'preserves a dirty local title while refreshing summary fields',
      () async {
        await db.chatsDao.upsertEnvelopeStub(
          id: 'dirty-title',
          title: 'Original',
          createdAt: 1,
          updatedAt: 1,
          archived: true,
        );
        await db.chatsDao.updateEnvelopeWithOutbox(
          'dirty-title',
          title: const Value('Local rename'),
          updatedAt: const Value(10),
          enqueue: true,
        );

        await db.chatsDao.upsertEnvelopeStub(
          id: 'dirty-title',
          title: 'Server summary title',
          createdAt: 1,
          updatedAt: 2,
          archived: false,
        );

        final row = await db.chatsDao.getChat('dirty-title');
        check(row!.title).equals('Local rename');
        check(row.dirty).isTrue();
        check(row.updatedAt).equals(10);
        check(row.archived).isFalse();
      },
    );

    test('absent folderId leaves the existing value alone on update', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'foldered',
        title: 'Foldered',
        createdAt: 1,
        updatedAt: 1,
        folderId: const Value('f-1'),
      );

      await db.chatsDao.upsertEnvelopeStub(
        id: 'foldered',
        title: 'Archived summary refresh',
        createdAt: 1,
        updatedAt: 2,
        archived: true,
      );

      final row = await db.chatsDao.getChat('foldered');
      check(row!.folderId).equals('f-1');
      check(row.archived).isTrue();
      check(row.updatedAt).equals(2);
    });

    test(
      'explicit null folderId clears the existing value on update',
      () async {
        await db.chatsDao.upsertEnvelopeStub(
          id: 'folder-clear',
          title: 'Foldered',
          createdAt: 1,
          updatedAt: 1,
          folderId: const Value('f-1'),
        );

        await db.chatsDao.upsertEnvelopeStub(
          id: 'folder-clear',
          title: 'Unfoldered summary refresh',
          createdAt: 1,
          updatedAt: 2,
          folderId: const Value(null),
        );

        final row = await db.chatsDao.getChat('folder-clear');
        check(row!.folderId).isNull();
        check(row.updatedAt).equals(2);
      },
    );
  });

  group('updateEnvelope', () {
    test('affects 0 rows when the id is absent', () async {
      final affected = await db.chatsDao.updateEnvelope(
        'nope',
        title: const Value('Title'),
      );
      check(affected).equals(0);
    });

    test('writes only the provided fields', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'env',
        title: 'Original',
        createdAt: 10,
        updatedAt: 20,
        folderId: const Value('f-1'),
      );
      final affected = await db.chatsDao.updateEnvelope(
        'env',
        title: const Value('Renamed'),
        pinned: const Value(true),
        updatedAt: const Value(30),
      );
      check(affected).equals(1);
      final row = await db.chatsDao.getChat('env');
      check(row!.title).equals('Renamed');
      check(row.pinned).isTrue();
      check(row.updatedAt).equals(30);
      check(row.folderId).equals('f-1');
      check(row.createdAt).equals(10);
    });

    test('clears folderId when explicitly set to null', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'env2',
        title: 'Original',
        createdAt: 10,
        updatedAt: 20,
        folderId: const Value('f-1'),
      );
      await db.chatsDao.updateEnvelope('env2', folderId: const Value(null));
      check((await db.chatsDao.getChat('env2'))!.folderId).isNull();
    });

    test('returns 0 with an all-absent companion', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'env3',
        title: 'Original',
        createdAt: 10,
        updatedAt: 20,
      );
      check(await db.chatsDao.updateEnvelope('env3')).equals(0);
    });
  });

  group('hardDelete', () {
    test('removes the chat row and cascades messages', () async {
      final fixture = loadChatBlobFixtures().singleWhere(
        (f) => f.name == '02_linear_multi_turn',
      );
      await db.chatsDao.upsertServerChat(rows: rowsFromFixture(fixture));
      check(await db.messagesDao.getForChat(fixture.chatId)).isNotEmpty();

      await db.chatsDao.hardDelete(fixture.chatId);

      check(await db.chatsDao.getChat(fixture.chatId)).isNull();
      check(
        because: 'PRAGMA foreign_keys=ON must cascade the messages delete',
        await db.messagesDao.getForChat(fixture.chatId),
      ).isEmpty();
    });
  });

  test('a meta-only server change reaches an already-pulled chat', () async {
    // Open WebUI tags a chat by rewriting its meta column and nothing else:
    // `updated_at` does not move, so the merge sees no remote change. The
    // tags must still arrive.
    final rows = rowsFromFixture(loadChatBlobFixtures().first);
    await db.chatsDao.mergeServerChat(
      server: rows,
      meta: <String, dynamic>{
        'tags': <String>['work'],
      },
    );
    await db.chatsDao.mergeServerChat(
      server: rows,
      meta: <String, dynamic>{
        'tags': <String>['work', 'q3'],
      },
    );
    final chat = await db.chatsDao.getChat(rows.chat.id);
    check(
      _deepEq.equals(jsonDecode(chat!.meta), <String, dynamic>{
        'tags': <String>['work', 'q3'],
      }),
    ).isTrue();

    // A share made without moving `updated_at` arrives the same way, and
    // so does its deletion.
    await db.chatsDao.mergeServerChat(
      server: rows,
      shareId: 'share-1',
      meta: <String, dynamic>{
        'tags': <String>['work', 'q3'],
      },
    );
    check((await db.chatsDao.getChat(rows.chat.id))!.shareId).equals('share-1');
    await db.chatsDao.mergeServerChat(
      server: rows,
      meta: <String, dynamic>{
        'tags': <String>['work', 'q3'],
      },
    );
    check((await db.chatsDao.getChat(rows.chat.id))!.shareId).isNull();

    // And an empty meta -- a caller with none to give -- leaves it alone.
    await db.chatsDao.mergeServerChat(server: rows);
    final after = await db.chatsDao.getChat(rows.chat.id);
    check(after!.meta).equals(chat.meta);
  });

  test(
    'an explicit pull applies a same-second change to a clean row',
    () async {
      // Open WebUI's timestamps are whole seconds. A fast model writes its
      // placeholder and its answer in the same one; a pull between them
      // stored the placeholder, and the equal timestamp then made every
      // later pull a no-op.
      final rows = rowsFromFixture(
        loadChatBlobFixtures().firstWhere(
          (fixture) => rowsFromFixture(fixture).messages.isNotEmpty,
        ),
      );
      await db.chatsDao.mergeServerChat(server: rows);
      final first = rows.messages.first;
      final answered = ChatRows(
        chat: rows.chat,
        messages: <MessageRowData>[
          MessageRowData(
            id: first.id,
            chatId: first.chatId,
            parentId: first.parentId,
            role: first.role,
            content: 'the finished answer',
            model: first.model,
            createdAt: first.createdAt,
            orderIndex: first.orderIndex,
            payload: first.payload,
          ),
          ...rows.messages.skip(1),
        ],
        unmappableMessages: rows.unmappableMessages,
        unmappableMessageOrder: rows.unmappableMessageOrder,
        blobHadTitle: rows.blobHadTitle,
        blobTitleValue: rows.blobTitleValue,
        blobHadHistory: rows.blobHadHistory,
        historyHadMessages: rows.historyHadMessages,
        historyHadCurrentId: rows.historyHadCurrentId,
        historyExtra: rows.historyExtra,
      );

      Future<String> stored() async =>
          (await db.messagesDao.getForChat(rows.chat.id))
              .firstWhere((m) => m.id == first.id)
              .content;

      // A background cycle compares timestamps and leaves it.
      await db.chatsDao.mergeServerChat(server: answered);
      check(await stored()).equals(first.content);

      // A pull asked for by name takes it.
      await db.chatsDao.mergeServerChat(
        server: answered,
        refreshWhenClean: true,
      );
      check(await stored()).equals('the finished answer');

      // A copy older than the base -- read before a push of the chat landed
      // -- is not taken, asked for by name or not.
      final stale = ChatRows(
        chat: ChatRowData(
          id: rows.chat.id,
          title: rows.chat.title,
          folderId: rows.chat.folderId,
          pinned: rows.chat.pinned,
          archived: rows.chat.archived,
          currentMessageId: rows.chat.currentMessageId,
          createdAt: rows.chat.createdAt,
          updatedAt: rows.chat.updatedAt - 1,
          rawExtra: rows.chat.rawExtra,
        ),
        messages: rows.messages,
        unmappableMessages: rows.unmappableMessages,
        unmappableMessageOrder: rows.unmappableMessageOrder,
        blobHadTitle: rows.blobHadTitle,
        blobTitleValue: rows.blobTitleValue,
        blobHadHistory: rows.blobHadHistory,
        historyHadMessages: rows.historyHadMessages,
        historyHadCurrentId: rows.historyHadCurrentId,
        historyExtra: rows.historyExtra,
      );
      final skipped = await db.chatsDao.mergeServerChat(
        server: stale,
        refreshWhenClean: true,
      );
      check(skipped.staleRead).isTrue();
      check(await stored()).equals('the finished answer');
    },
  );
}

/// Records every SELECT statement that reaches the executor.
class _SelectRecorder extends QueryInterceptor {
  _SelectRecorder(this.statements);

  final List<String> statements;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    statements.add(statement);
    return executor.runSelect(statement, args);
  }
}

Future<int> _totalDatabaseChanges(AppDatabase db) async {
  final row = await db
      .customSelect('SELECT total_changes() AS total')
      .getSingle();
  return row.read<int>('total');
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}
