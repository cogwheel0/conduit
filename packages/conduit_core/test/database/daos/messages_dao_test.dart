import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:collection/collection.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/models/chat_transcript_window.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../support/chat_blob_fixtures.dart';

import 'package:conduit_core/testing.dart';

const _deepEq = DeepCollectionEquality();

void main() {
  late AppDatabase db;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

  group('active branch windowing', () {
    Future<void> seedChain({
      required String chatId,
      required int count,
      List<MessageRowData> extras = const [],
    }) {
      return db.chatsDao.upsertServerChat(
        rows: buildLinearChatRows(chatId: chatId, count: count, extras: extras),
      );
    }

    test('page and watch traversal stop after the requested window', () async {
      await db.close();
      var visitedParents = 0;
      db = AppDatabase(
        NativeDatabase.memory(
          setup: (connection) {
            // Count cycle checks without a machine-dependent wall-clock budget.
            connection.createFunction(
              functionName: 'instr',
              function: (arguments) {
                visitedParents++;
                return (arguments[0] as String).indexOf(
                      arguments[1] as String,
                    ) +
                    1;
              },
            );
          },
        ),
      );
      await seedChain(chatId: 'bounded-window', count: 1500);

      for (final limit in [1, 50, 500]) {
        visitedParents = 0;
        final page = await db.messagesDao.getActiveBranchPage(
          'bounded-window',
          limit: limit,
        );
        check(page.primaryRows.length).equals(limit);
        check(page.primaryRows.last.id).equals('m1499');
        check(page.hasOlder).isTrue();
        check(visitedParents).isGreaterThan(0);
        check(visitedParents).isLessOrEqual(limit);

        visitedParents = 0;
        final watched = await db.messagesDao
            .watchActiveBranchWindow('bounded-window', limit: limit)
            .first;
        check(watched.primaryRows.map((row) => row.id).toList())
            .deepEquals(page.primaryRows.map((row) => row.id).toList());
        check(visitedParents).isLessOrEqual(limit);
      }
      final complete = await db.messagesDao.getCompleteActiveBranchRows(
        'bounded-window',
      );
      check(complete.length).equals(1500);
      check(complete.first.id).equals('m0');
    });

    test('loads chronological pages without gaps or duplicates', () async {
      await seedChain(chatId: 'window-120', count: 120);

      final newest = await db.messagesDao.getActiveBranchPage('window-120');
      check(newest.primaryRows.length).equals(50);
      check(newest.primaryRows.first.id).equals('m70');
      check(newest.primaryRows.last.id).equals('m119');
      check(newest.hasOlder).isTrue();

      final middle = await db.messagesDao.getActiveBranchPage(
        'window-120',
        before: newest.olderCursor,
      );
      check(middle.primaryRows.first.id).equals('m20');
      check(middle.primaryRows.last.id).equals('m69');
      check(middle.hasOlder).isTrue();

      final oldest = await db.messagesDao.getActiveBranchPage(
        'window-120',
        before: middle.olderCursor,
      );
      check(oldest.primaryRows.map((row) => row.id).toList())
          .deepEquals([for (var index = 0; index < 20; index += 1) 'm$index']);
      check(oldest.hasOlder).isFalse();

      final allIds = [
        ...oldest.primaryRows,
        ...middle.primaryRows,
        ...newest.primaryRows,
      ].map((row) => row.id).toList();
      check(allIds.toSet().length).equals(120);
      check(allIds)
          .deepEquals([for (var index = 0; index < 120; index += 1) 'm$index']);
    });

    test(
      'siblings do not consume page capacity or replace chain order',
      () async {
        await seedChain(
          chatId: 'window-sibling',
          count: 60,
          extras: const [
            MessageRowData(
              id: 'm58-alt',
              chatId: 'window-sibling',
              parentId: 'm57',
              role: 'user',
              content: 'alternate response version',
              createdAt: 100,
              orderIndex: 1000,
              payload: {
                'id': 'm58-alt',
                'parentId': 'm57',
                'role': 'user',
                'content': 'alternate response version',
                'timestamp': 100,
              },
            ),
          ],
        );

        final page = await db.messagesDao.getActiveBranchPage('window-sibling');
        check(page.primaryRows.length).equals(50);
        check(page.primaryRows.first.id).equals('m10');
        check(page.primaryRows.last.id).equals('m59');
        check(page.rows.map((row) => row.id)).contains('m58-alt');
      },
    );

    test('root siblings keep their role and chat ownership', () async {
      for (final owner in ['root-window', 'other-window']) {
        await seedChain(
          chatId: owner,
          count: 2,
          extras: [
            for (final role in ['user', 'assistant'])
              MessageRowData(
                id: '$owner-$role',
                chatId: owner,
                role: role,
                content: 'Synthetic root alternative',
                createdAt: 100,
                orderIndex: 10,
              ),
          ],
        );
      }
      final roots = await db.messagesDao.rootQuestionVersions('root-window');
      check(roots.map((row) => row.id).toList())
          .deepEquals(['m0', 'root-window-user']);
      await seedChain(chatId: 'linear', count: 5);
      check(await db.messagesDao.rootQuestionVersions('linear')).isEmpty();
      final page = await db.messagesDao.getActiveBranchPage('root-window');
      check(page.primaryRows.map((row) => row.id).toList())
          .deepEquals(['m0', 'm1']);
      check(page.rows.map((row) => row.id).toSet())
          .deepEquals({'m0', 'm1', 'root-window-user'});
    });

    test('pathological sibling groups are bounded and reported', () async {
      await seedChain(
        chatId: 'window-pathological',
        count: 2,
        extras: [
          for (var index = 0; index < 220; index += 1)
            MessageRowData(
              id: 'alternate-$index',
              chatId: 'window-pathological',
              parentId: 'm0',
              role: 'assistant',
              content: 'alternate $index',
              createdAt: 100,
              orderIndex: index + 10,
              payload: {
                'id': 'alternate-$index',
                'parentId': 'm0',
                'role': 'assistant',
                'content': 'alternate $index',
                'timestamp': 100,
              },
            ),
        ],
      );

      final page = await db.messagesDao.getActiveBranchPage(
        'window-pathological',
      );
      check(page.semanticBoundaryTruncated).isTrue();
      check(page.primaryRows.length).equals(2);
      check(page.rows.length).isLessOrEqual(202);
    });

    test('missing parents and cycles terminate safely', () async {
      await seedChain(chatId: 'window-cycle', count: 3);
      await (db.update(db.messages)..where(
            (row) => row.chatId.equals('window-cycle') & row.id.equals('m1'),
          ))
          .write(const MessagesCompanion(parentId: Value('m2')));

      final cycle = await db.messagesDao.getActiveBranchPage('window-cycle');
      check(cycle.primaryRows.length).equals(2);
      check(cycle.primaryRows.map((row) => row.id).toSet())
          .deepEquals({'m1', 'm2'});

      await (db.update(db.messages)..where(
            (row) => row.chatId.equals('window-cycle') & row.id.equals('m1'),
          ))
          .write(const MessagesCompanion(parentId: Value('missing')));
      final missing = await db.messagesDao.getActiveBranchPage('window-cycle');
      check(missing.primaryRows.map((row) => row.id).toList())
          .deepEquals(['m1', 'm2']);
    });

    test('cursor rooted at the oldest row returns an empty page', () async {
      await seedChain(chatId: 'window-root', count: 2);
      final page = await db.messagesDao.getActiveBranchPage(
        'window-root',
        before: const MessageWindowCursor('m0'),
      );
      check(page.primaryRows).isEmpty();
      check(page.hasOlder).isFalse();
    });

    test(
      'missing current tip falls back to the newest deterministic row',
      () async {
        await seedChain(chatId: 'window-null-tip', count: 75);
        await (db.update(db.chats)
              ..where((row) => row.id.equals('window-null-tip')))
            .write(const ChatsCompanion(currentMessageId: Value(null)));

        final page = await db.messagesDao.getActiveBranchPage(
          'window-null-tip',
        );

        check(page.primaryRows.length).equals(50);
        check(page.primaryRows.first.id).equals('m25');
        check(page.primaryRows.last.id).equals('m74');
        check(page.hasOlder).isTrue();
      },
    );

    test(
      'dangling current tip falls back for paged and watched windows',
      () async {
        await seedChain(chatId: 'window-dangling-tip', count: 75);
        await (db.update(db.chats)
              ..where((row) => row.id.equals('window-dangling-tip')))
            .write(const ChatsCompanion(currentMessageId: Value('missing')));

        final page = await db.messagesDao.getActiveBranchPage(
          'window-dangling-tip',
        );
        final watched = await db.messagesDao
            .watchActiveBranchWindow('window-dangling-tip')
            .first;

        for (final window in [page, watched]) {
          check(window.primaryRows.length).equals(50);
          check(window.primaryRows.first.id).equals('m25');
          check(window.primaryRows.last.id).equals('m74');
          check(window.hasOlder).isTrue();
        }
      },
    );

    test(
      'complete reads chunk sibling predicates below SQLite limits',
      () async {
        await seedChain(chatId: 'window-large-chain', count: 1200);

        final rows = await db.messagesDao.getCompleteActiveBranchRows(
          'window-large-chain',
        );

        check(rows.length).equals(1200);
        check(rows.first.id).equals('m0');
        check(rows.last.id).equals('m1199');
      },
    );
  });

  group('ordering (createdAt ASC, orderIndex ASC)', () {
    test('createdAt ties respect orderIndex (fixture 10)', () async {
      final fixture = loadChatBlobFixtures().singleWhere(
        (f) => f.name == '10_timestamp_ties_and_unmappable',
      );
      final rows = rowsFromFixture(fixture);
      await db.chatsDao.upsertServerChat(rows: rows);

      final fetched = await db.messagesDao.getForChat(fixture.chatId);

      final expectedOrder = [...rows.messages]
        ..sort((a, b) {
          final byCreatedAt = a.createdAt.compareTo(b.createdAt);
          if (byCreatedAt != 0) return byCreatedAt;
          return a.orderIndex.compareTo(b.orderIndex);
        });
      check(fetched.map((m) => m.id).toList())
          .deepEquals(expectedOrder.map((m) => m.id).toList());

      // The three regenerated siblings share one timestamp second; their
      // relative order must be their original map iteration order.
      final tiedIds = fetched
          .where((m) => m.id.startsWith('a'))
          .map((m) => m.id)
          .toList();
      check(tiedIds).deepEquals([
        'a1111111-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
        'a2222222-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
        'a3333333-cccc-4ccc-8ccc-cccccccccccc',
      ]);
    });

    test('watchForChat emits the same order as getForChat', () async {
      final fixture = loadChatBlobFixtures().singleWhere(
        (f) => f.name == '03_branched_regeneration',
      );
      await db.chatsDao.upsertServerChat(rows: rowsFromFixture(fixture));

      final watched = await db.messagesDao.watchForChat(fixture.chatId).first;
      final fetched = await db.messagesDao.getForChat(fixture.chatId);
      check(watched.map((m) => m.id).toList())
          .deepEquals(fetched.map((m) => m.id).toList());
    });

    test('only returns rows of the requested chat', () async {
      final fixtures = loadChatBlobFixtures();
      final one = fixtures.singleWhere((f) => f.name == '02_linear_multi_turn');
      final two = fixtures.singleWhere(
        (f) => f.name == '03_branched_regeneration',
      );
      await db.chatsDao.upsertServerChat(rows: rowsFromFixture(one));
      await db.chatsDao.upsertServerChat(rows: rowsFromFixture(two));

      final fetched = await db.messagesDao.getForChat(one.chatId);
      check(fetched).isNotEmpty();
      for (final row in fetched) {
        check(row.chatId).equals(one.chatId);
      }
    });
  });

  group('upsertLocalEcho', () {
    MessageRowData echo({
      required String chatId,
      required String id,
      String? parentId,
      String role = 'assistant',
      String content = 'echoed',
      int createdAt = 1749700100,
      Map<String, dynamic>? payload,
    }) {
      return MessageRowData(
        id: id,
        chatId: chatId,
        parentId: parentId,
        role: role,
        content: content,
        model: 'llama3.1:8b',
        createdAt: createdAt,
        orderIndex: -1, // ignored: the DAO assigns/keeps orderIndex itself
        payload:
            payload ??
            {
              'id': id,
              'role': role,
              'content': content,
              'timestamp': createdAt,
            },
      );
    }

    test('is a no-op returning false when the chats row is absent', () async {
      final inserted = await db.messagesDao.upsertLocalEcho(
        echo(chatId: 'ghost-chat', id: 'm-1'),
      );
      check(inserted).isFalse();
      check(await db.messagesDao.getForChat('ghost-chat')).isEmpty();
    });

    test('appends new rows with orderIndex = max(order_index) + 1', () async {
      final fixture = loadChatBlobFixtures().singleWhere(
        (f) => f.name == '02_linear_multi_turn',
      );
      final rows = rowsFromFixture(fixture);
      await db.chatsDao.upsertServerChat(rows: rows);
      final maxExisting = rows.messages
          .map((m) => m.orderIndex)
          .reduce((a, b) => a > b ? a : b);

      final inserted = await db.messagesDao.upsertLocalEcho(
        echo(chatId: fixture.chatId, id: 'local-echo-1'),
      );
      check(inserted).isTrue();

      final fetched = await db.messagesDao.getForChat(fixture.chatId);
      final echoed = fetched.singleWhere((m) => m.id == 'local-echo-1');
      check(echoed.orderIndex).equals(maxExisting + 1);
      check(echoed.dirty).isFalse();
    });

    test('starts at orderIndex 0 in an empty chat', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'empty-chat',
        title: 'Empty',
        createdAt: 1,
        updatedAt: 1,
      );
      await db.messagesDao.upsertLocalEcho(
        echo(chatId: 'empty-chat', id: 'm-0'),
      );
      final fetched = await db.messagesDao.getForChat('empty-chat');
      check(fetched.single.orderIndex).equals(0);
    });

    test('keeps the meta Open WebUI stored on the message', () async {
      // The server replaces each message whole on the next push, so a local
      // echo without `meta` would erase a call's spoken transcripts there.
      await db.chatsDao.upsertEnvelopeStub(
        id: 'chat-meta',
        title: 'Meta',
        createdAt: 1,
        updatedAt: 1,
      );
      await db.messagesDao.upsertLocalEcho(
        echo(
          chatId: 'chat-meta',
          id: 'a-1',
          payload: {
            'id': 'a-1',
            'role': 'assistant',
            'content': 'answer',
            'meta': {
              'voice': {'call_id': 'web-call'},
              'other': 1,
            },
          },
        ),
      );

      await db.messagesDao.upsertLocalEcho(
        echo(chatId: 'chat-meta', id: 'a-1', content: 'answer, settled'),
      );
      var payload = jsonDecode(
        (await db.messagesDao.getMessage('chat-meta', 'a-1'))!.payload,
      );
      check(payload['content']).equals('answer, settled');
      check(payload['meta']).isA<Map<String, dynamic>>().deepEquals({
        'voice': {'call_id': 'web-call'},
        'other': 1,
      });

      await db.messagesDao.upsertLocalEcho(
        echo(
          chatId: 'chat-meta',
          id: 'a-1',
          payload: {
            'id': 'a-1',
            'role': 'assistant',
            'content': 'answer',
            'meta': {
              'voice': {'call_id': 'app-call'},
            },
          },
        ),
      );
      payload = jsonDecode(
        (await db.messagesDao.getMessage('chat-meta', 'a-1'))!.payload,
      );
      check(payload['meta']).isA<Map<String, dynamic>>().deepEquals({
        'voice': {'call_id': 'app-call'},
        'other': 1,
      });
    });

    test('updates existing rows in place, keeping their orderIndex', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'chat-up',
        title: 'Up',
        createdAt: 1,
        updatedAt: 1,
      );
      await db.messagesDao.upsertLocalEcho(
        echo(chatId: 'chat-up', id: 'm-a', content: 'one'),
      );
      await db.messagesDao.upsertLocalEcho(
        echo(chatId: 'chat-up', id: 'm-b', content: 'two'),
      );

      final updated = await db.messagesDao.upsertLocalEcho(
        echo(chatId: 'chat-up', id: 'm-a', content: 'one, streamed further'),
      );
      check(updated).isTrue();

      final fetched = await db.messagesDao.getForChat('chat-up');
      check(fetched.length).equals(2);
      final rowA = fetched.singleWhere((m) => m.id == 'm-a');
      check(rowA.orderIndex).equals(0);
      check(rowA.content).equals('one, streamed further');
      check(fetched.singleWhere((m) => m.id == 'm-b').orderIndex).equals(1);
    });

    test(
      'completed turn links to previous tip and advances currentMessageId',
      () async {
        await db.chatsDao.upsertEnvelopeStub(
          id: 'chat-turn',
          title: 'Turn',
          createdAt: 1,
          updatedAt: 1,
        );
        await db.messagesDao.upsertLocalEcho(
          echo(chatId: 'chat-turn', id: 'prev-a'),
        );
        await (db.update(db.chats)..where((t) => t.id.equals('chat-turn')))
            .write(const ChatsCompanion(currentMessageId: Value('prev-a')));

        final wrote = await db.messagesDao.upsertLocalEchoTurn(
          chatId: 'chat-turn',
          user: echo(
            chatId: 'chat-turn',
            id: 'u-2',
            role: 'user',
            content: 'next question',
          ),
          assistant: echo(chatId: 'chat-turn', id: 'a-2', content: 'answer'),
        );

        check(wrote).isTrue();
        final rows = await db.messagesDao.getForChat('chat-turn');
        check(rows.singleWhere((m) => m.id == 'u-2').parentId).equals('prev-a');
        check(rows.singleWhere((m) => m.id == 'a-2').parentId).equals('u-2');
        check((await db.chatsDao.getChat('chat-turn'))!.currentMessageId)
            .equals('a-2');
      },
    );

    // Three turns are stored and the last answer shows as a turn that branches
    // off ends: one answered again, or an earlier question edited.
    for (final (what, question, parent, shown) in [
      ('the first question answered again', 'u-1', null, ['u-1', 'new-a']),
      (
        'an earlier question answered again',
        'u-2',
        'a-1',
        ['u-1', 'a-1', 'u-2', 'new-a'],
      ),
      (
        'the last question answered again',
        'u-3',
        'a-2',
        ['u-1', 'a-1', 'u-2', 'a-2', 'u-3', 'new-a'],
      ),
      (
        'an earlier question edited',
        'new-u',
        'a-1',
        ['u-1', 'a-1', 'new-u', 'new-a'],
      ),
      ('the first question edited', 'new-u', null, ['new-u', 'new-a']),
    ]) {
      test('$what shows under the turns before it, and no later ones', () async {
        await db.chatsDao.upsertEnvelopeStub(
          id: 'chat-cut',
          title: 'Cut',
          createdAt: 1,
          updatedAt: 1,
        );
        MessageRowData user(String id, String? parentId) => echo(
          chatId: 'chat-cut',
          id: id,
          parentId: parentId,
          role: 'user',
          payload: {'id': id, 'role': 'user', 'parentId': parentId},
        );
        for (var turn = 1; turn <= 3; turn++) {
          await db.messagesDao.upsertLocalEchoTurn(
            chatId: 'chat-cut',
            user: user('u-$turn', turn == 1 ? null : 'a-${turn - 1}'),
            assistant: echo(chatId: 'chat-cut', id: 'a-$turn'),
          );
        }

        await db.messagesDao.upsertLocalEchoTurn(
          chatId: 'chat-cut',
          user: user(question, parent),
          assistant: echo(chatId: 'chat-cut', id: 'new-a'),
          followsNothing: parent == null,
        );

        final page = await db.messagesDao.getActiveBranchPage('chat-cut');
        check([for (final row in page.primaryRows) row.id]).deepEquals(shown);
        final row = (await db.messagesDao.getMessage('chat-cut', question))!;
        check((jsonDecode(row.payload) as Map)['parentId']).equals(parent);
      });
    }

    // As its follow-ups come late, or it ends while the next is queued.
    test('an earlier turn stored again leaves the later ones in the chat, and '
        'a new answer in it does not', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'chat-late',
        title: 'Late',
        createdAt: 1,
        updatedAt: 1,
      );
      Future<List<String>> store(String question, String answer) async {
        await db.messagesDao.upsertLocalEchoTurn(
          chatId: 'chat-late',
          user: echo(chatId: 'chat-late', id: question, role: 'user'),
          assistant: echo(chatId: 'chat-late', id: answer),
        );
        final page = await db.messagesDao.getActiveBranchPage('chat-late');
        return [for (final row in page.primaryRows) row.id];
      }

      await store('u-1', 'a-1');
      final both = ['u-1', 'a-1', 'u-2', 'a-2'];
      check(await store('u-2', 'a-2')).deepEquals(both);
      check(await store('u-1', 'a-1')).deepEquals(both);
      check(await store('u-1', 'b-1')).deepEquals(['u-1', 'b-1']);
      // The one it had before, chosen by being answered to its end.
      check(await store('u-2', 'a-2')).deepEquals(both);
    });

    test(
      'replaying a completed turn preserves the original parent chain',
      () async {
        await db.chatsDao.upsertEnvelopeStub(
          id: 'chat-replay',
          title: 'Replay',
          createdAt: 1,
          updatedAt: 1,
        );
        await db.messagesDao.upsertLocalEcho(
          echo(chatId: 'chat-replay', id: 'prev-a'),
        );
        await (db.update(db.chats)..where((t) => t.id.equals('chat-replay')))
            .write(const ChatsCompanion(currentMessageId: Value('prev-a')));

        final user = echo(
          chatId: 'chat-replay',
          id: 'u-2',
          role: 'user',
          content: 'next question',
        );
        await db.messagesDao.upsertLocalEchoTurn(
          chatId: 'chat-replay',
          user: user,
          assistant: echo(
            chatId: 'chat-replay',
            id: 'a-2',
            content: 'partial answer',
          ),
        );

        final replayed = await db.messagesDao.upsertLocalEchoTurn(
          chatId: 'chat-replay',
          user: user,
          assistant: echo(
            chatId: 'chat-replay',
            id: 'a-2',
            content: 'final answer',
          ),
        );

        check(replayed).isTrue();
        final rows = await db.messagesDao.getForChat('chat-replay');
        check(rows.singleWhere((m) => m.id == 'u-2').parentId).equals('prev-a');
        final assistantRow = rows.singleWhere((m) => m.id == 'a-2');
        check(assistantRow.parentId).equals('u-2');
        check(assistantRow.content).equals('final answer');
        check((await db.chatsDao.getChat('chat-replay'))!.currentMessageId)
            .equals('a-2');
      },
    );

    test(
      'payload round-trips verbatim through jsonEncode/jsonDecode',
      () async {
        await db.chatsDao.upsertEnvelopeStub(
          id: 'chat-pl',
          title: 'Payload',
          createdAt: 1,
          updatedAt: 1,
        );
        final payload = {
          'id': 'm-pl',
          'role': 'assistant',
          'content': 'final answer',
          'timestamp': 1749700123,
          'usage': {'prompt_tokens': 12, 'completion_tokens': 34},
          'sources': [
            {
              'source': {'name': 'doc.pdf'},
            },
          ],
        };
        await db.messagesDao.upsertLocalEcho(
          echo(chatId: 'chat-pl', id: 'm-pl', payload: payload),
        );
        final row = (await db.messagesDao.getForChat('chat-pl')).single;
        check(_deepEq.equals(jsonDecode(row.payload), payload)).isTrue();
      },
    );

    test(
      'markAssistantResponseDone marks replay-safe completion metadata',
      () async {
        await db.chatsDao.upsertEnvelopeStub(
          id: 'chat-headless',
          title: 'Headless',
          createdAt: 1,
          updatedAt: 1,
        );
        await db.messagesDao.upsertLocalEcho(
          echo(
            chatId: 'chat-headless',
            id: 'assistant-headless',
            content: '',
            payload: const {
              'id': 'assistant-headless',
              'role': 'assistant',
              'content': '',
              'error': {'content': 'stale recovery failure'},
              'metadata': {'checkpoint': true},
            },
          ),
        );

        final marked = await db.messagesDao.markAssistantResponseDone(
          chatId: 'chat-headless',
          messageId: 'assistant-headless',
        );

        check(marked).isTrue();
        final row = (await db.messagesDao.getForChat('chat-headless')).single;
        final payload = jsonDecode(row.payload) as Map<String, dynamic>;
        check(payload['isStreaming']).equals(false);
        check(payload['done']).equals(true);
        check((payload['metadata'] as Map<String, dynamic>)['responseDone'])
            .equals(true);
        check((payload['metadata'] as Map<String, dynamic>)['checkpoint'])
            .equals(true);
        check(payload['error']).isNull();
        check(row.content).equals('');
        check(row.dirty).isFalse();
      },
    );

    test(
      'completion resubmission clears stale terminal failure state',
      () async {
        await db.chatsDao.upsertEnvelopeStub(
          id: 'chat-retry',
          title: 'Retry',
          createdAt: 1,
          updatedAt: 1,
        );
        await db.messagesDao.upsertLocalEcho(
          echo(
            chatId: 'chat-retry',
            id: 'assistant-retry',
            content: 'partial',
            payload: const {
              'id': 'assistant-retry',
              'role': 'assistant',
              'content': 'partial',
              'isStreaming': false,
              'done': true,
              'error': {'content': 'previous attempt failed'},
              'metadata': {
                'checkpoint': true,
                'completionSubmitted': true,
                'responseDone': true,
              },
            },
          ),
        );

        final marked = await db.messagesDao.markAssistantCompletionSubmitted(
          chatId: 'chat-retry',
          messageId: 'assistant-retry',
        );

        check(marked).isTrue();
        final row = (await db.messagesDao.getForChat('chat-retry')).single;
        final payload = jsonDecode(row.payload) as Map<String, dynamic>;
        final metadata = payload['metadata'] as Map<String, dynamic>;
        check(payload['isStreaming']).equals(true);
        check(payload.containsKey('done')).isFalse();
        check(payload['error']).isNull();
        check(metadata['completionSubmitted']).equals(true);
        check(metadata.containsKey('responseDone')).isFalse();
        check(metadata['checkpoint']).equals(true);
        check(row.dirty).isFalse();
      },
    );
  });

  group('payloadLengthForChat', () {
    test('sums one chat\'s stored message JSON and nothing else', () async {
      await db.chatsDao.upsertServerChat(
        rows: buildLinearChatRows(chatId: 'sized', count: 3),
      );
      await db.chatsDao.upsertServerChat(
        rows: buildLinearChatRows(chatId: 'other', count: 5),
      );
      final rows = await db.messagesDao.getForChat('sized');

      check(
        await db.messagesDao.payloadLengthForChat('sized'),
      ).equals(rows.fold<int>(0, (total, row) => total + row.payload.length));
      check(await db.messagesDao.payloadLengthForChat('missing')).equals(0);
    });
  });
}
