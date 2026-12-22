import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
  late FakeOpenWebUiServer server;
  late AppDatabase db;
  late PullSync pull;

  setUp(() {
    server = FakeOpenWebUiServer();
    db = AppDatabase(NativeDatabase.memory());
    pull = PullSync(
      client: FakeSyncApiClient(server),
      db: db,
      locks: ConversationLocks(),
    );
  });

  tearDown(() => db.close());

  test('an answer this device streamed no text of is not the one the server '
      'has yet to write', () async {
    Map<String, Object?> answer(List<Object?>? output) => {
      'id': 'a1',
      'role': 'assistant',
      'content': '',
      'output': ?output,
    };
    const thought = [
      {'type': 'reasoning', 'id': 'r1'},
    ];
    server.seedChat(
      id: 'chat-heron',
      blob: {
        'title': 'Herons',
        'history': {
          'currentId': 'a1',
          'messages': {'a1': answer(null)},
        },
      },
      createdAt: 1,
      updatedAt: 20,
    );
    // Renamed here since, so the pull leaves the rows as they are.
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'chat-heron',
            title: 'Grey herons',
            createdAt: 1,
            updatedAt: 20,
            serverUpdatedAt: const Value(20),
            bodySynced: const Value(true),
            dirty: const Value(true),
          ),
        );
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: 'a1',
            chatId: 'chat-heron',
            role: 'assistant',
            content: '',
            createdAt: 1,
            orderIndex: 0,
            payload: jsonEncode(answer(thought)),
          ),
        );

    final chat = await pull.pullChat('chat-heron');
    check((await db.messagesDao.getMessage('chat-heron', 'a1'))!.payload)
        .contains('reasoning');
    check(tookMessage(chat!, 'a1')).isFalse();
  });

  // What an answer lands from: only what a read stored.
  for (final (name, synced, serverAt, answer, taken) in [
    ('stored', true, 30, 'Grey.', true),
    ('older than what is stored', true, 10, 'Grey.', false),
    ('older, of a chat never read in full', false, 10, 'Grey.', false),
    ('without the message', true, 30, null, false),
  ]) {
    test('a copy $name ${taken ? 'gave' : 'did not give'} the message its '
        'words', () async {
      server.seedChat(
        id: 'chat-heron',
        blob: {
          'title': 'Herons',
          'history': {
            'currentId': answer == null ? 'q1' : 'a1',
            'messages': {
              'q1': {'id': 'q1', 'role': 'user', 'content': 'Herons?'},
              if (answer != null)
                'a1': {
                  'id': 'a1',
                  'parentId': 'q1',
                  'role': 'assistant',
                  'content': answer,
                },
            },
          },
        },
        createdAt: 1,
        updatedAt: serverAt,
      );
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'chat-heron',
              title: 'Herons',
              createdAt: 1,
              updatedAt: 20,
              serverUpdatedAt: const Value(20),
              bodySynced: Value(synced),
              dirty: Value(!synced),
            ),
          );

      final chat = await pull.pullChat('chat-heron');
      check(tookMessage(chat!, 'a1')).equals(taken);
    });
  }
}
