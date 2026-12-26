import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/unsent_chat_deletes.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/openwebui_ran_out_questions.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Transcript extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => [
    ChatMessage(
      id: 'a1',
      role: 'assistant',
      content: 'The lock stays open.',
      timestamp: DateTime.utc(2026),
    ),
  ];
}

/// That an answer's question ran out is kept on this device, as long as the
/// answer is, and is no part of the chat.
void main() {
  late AppDatabase db;

  Future<void> store(AppDatabase db, String chatId, List<String> ids) async {
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: chatId,
            title: 'Harbour',
            createdAt: 1,
            updatedAt: 1,
            bodySynced: const Value(true),
          ),
        );
    for (final (index, id) in ids.indexed) {
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              chatId: chatId,
              role: 'assistant',
              content: 'The lock stays open.',
              createdAt: 1,
              orderIndex: index,
              payload: jsonEncode({'id': id, 'role': 'assistant'}),
            ),
          );
    }
  }

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    await store(db, 'chat-1', ['a1', 'a2']);
  });
  tearDown(() => db.close());

  /// The app, started with [database].
  ProviderContainer app([AppDatabase? database]) {
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(database ?? db),
        chatMessagesProvider.overrideWith(_Transcript.new),
        reviewerModeProvider.overrideWithValue(false),
      ],
    )..listen(openWebUiRanOutQuestionsProvider, (_, _) {});
    addTearDown(container.dispose);
    return container;
  }

  Future<Set<String>> shown(ProviderContainer container) async {
    await pumpEventQueue();
    return container.read(openWebUiRanOutQuestionsProvider);
  }

  Future<void> note(ProviderContainer container, String chat, String answer) =>
      container
          .read(openWebUiRanOutQuestionsProvider.notifier)
          .note(chat, answer);

  test('is there after a restart, and in no other account', () async {
    await note(app(), 'chat-1', 'a1');
    check(await shown(app())).deepEquals({'a1'});

    final other = AppDatabase(NativeDatabase.memory());
    addTearDown(other.close);
    await store(other, 'chat-1', ['a1']);
    check(await shown(app(other))).isEmpty();
  });

  test('a temporary chat\'s is kept nowhere', () async {
    final running = app();
    await note(running, 'local:t1', 'a9');
    check(await shown(running)).deepEquals({'a9'});
    check(await db.syncMetaDao.ranOutQuestions()).isEmpty();
  });

  test('changes nothing of the chat, which is all that is saved, exported, '
      'shared or sent', () async {
    Future<String> chat() async => jsonEncode([
      (await db.chatsDao.getChat('chat-1'))!.toJson(),
      for (final row in await db.messagesDao.getForChat('chat-1')) row.toJson(),
      ChatBlobMapper.rowsToBlob(
        chatRowsFromDb(
          (await db.chatsDao.getChat('chat-1'))!,
          await db.messagesDao.getForChat('chat-1'),
        ),
      ),
      for (final op in await db.outboxDao.pendingForChat('chat-1')) op.toJson(),
    ]);
    final before = await chat();
    await note(app(), 'chat-1', 'a1');
    check(await db.syncMetaDao.ranOutQuestions()).deepEquals({'a1'});
    check(await chat()).equals(before);
  });

  test('goes with its answer', () async {
    final running = app();
    await note(running, 'chat-1', 'a1');
    await note(running, 'chat-1', 'a2');
    await db.chatsDao.settleHeldTurn(
      'chat-1',
      questionId: null,
      assistantMessageIds: ['a1'],
    );
    check(await db.syncMetaDao.getValue('question_ran_out:a1')).isNull();
    check(await shown(app())).deepEquals({'a2'});
  });

  test('goes as the person deletes the answer', () async {
    await note(app(), 'chat-1', 'a1');
    await db.chatsDao.deleteMessagesHere('chat-1', ['a1'], shown: {'a1'});
    check(await db.messagesDao.getMessage('chat-1', 'a1')).isNull();
    check(await db.syncMetaDao.getValue('question_ran_out:a1')).isNull();
  });

  test('goes with its chat', () async {
    await note(app(), 'chat-1', 'a1');
    await db.chatsDao.purgeReconciledChat('chat-1');
    check(await db.syncMetaDao.getValue('question_ran_out:a1')).isNull();
  });

  test('goes as the answer is written anew', () async {
    final running = app();
    await note(running, 'chat-1', 'a1');
    running.read(chatMessagesProvider.notifier).archiveLastAssistantAsVersion();
    check(await shown(running)).isEmpty();
    check(await shown(app())).isEmpty();
  });
}
