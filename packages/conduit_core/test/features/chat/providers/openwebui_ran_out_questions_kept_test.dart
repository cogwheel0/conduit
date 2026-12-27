import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart' show AnswerTextSave;
import 'package:conduit_core/database/daos/unsent_chat_deletes.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_ran_out_questions.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// That an answer's question ran out is kept on this device, as long as the
/// chat is, and is no part of it.
void main() {
  late AppDatabase db;
  final epoch = Object();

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
        apiServiceProvider.overrideWithValue(null),
        openWebUiAuthSessionEpochProvider.overrideWithValue(epoch),
        reviewerModeProvider.overrideWithValue(false),
      ],
    )..listen(openWebUiRanOutQuestionsProvider, (_, _) {});
    addTearDown(container.dispose);
    return container;
  }

  RanOutQuestion of(String chatId, String answerId) =>
      (chatId: chatId, answerId: answerId);

  Future<Set<RanOutQuestion>> shown(ProviderContainer container) async {
    await pumpEventQueue();
    return container.read(openWebUiRanOutQuestionsProvider);
  }

  Future<Set<RanOutQuestion>> kept() =>
      db.syncMetaDao.watchRanOutQuestions().first;

  Future<void> note(ProviderContainer container, String chat, String answer) =>
      container
          .read(openWebUiRanOutQuestionsProvider.notifier)
          .note(chat, answer);

  test('is there after a restart, and in no other account', () async {
    await note(app(), 'chat-1', 'a1');
    check(await shown(app())).deepEquals({of('chat-1', 'a1')});

    final other = AppDatabase(NativeDatabase.memory());
    addTearDown(other.close);
    await store(other, 'chat-1', ['a1']);
    check(await shown(app(other))).isEmpty();
  });

  test('a temporary chat\'s is kept nowhere, and follows the chat to the ids '
      'it gets, until it is saved', () async {
    final running = app();
    final questions = running.read(openWebUiRanOutQuestionsProvider.notifier);
    await note(running, 'local:t1', 'a9');
    check(await shown(running)).deepEquals({of('local:t1', 'a9')});
    check(await kept()).isEmpty();

    await questions.moved('local:t1', 'local:t2');
    check(await shown(running)).deepEquals({of('local:t2', 'a9')});
    check(await kept()).isEmpty();

    await store(db, 'chat-9', ['a9']);
    await questions.moved('local:t2', 'chat-9');
    check(await shown(running)).deepEquals({of('chat-9', 'a9')});
    check(await kept()).deepEquals({of('chat-9', 'a9')});
  });

  test('the live prompt has it follow the open chat', () async {
    final running = app()..listen(openWebUiLivePromptProvider, (_, _) {});
    final active = running.read(activeConversationProvider.notifier)
      ..set(
        Conversation(
          id: 'local:t1',
          title: 'Harbour',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
      );
    await note(running, 'local:t1', 'a9');
    active.remapIdInPlace(fromId: 'local:t1', toId: 'local:t2');
    check(await shown(running)).deepEquals({of('local:t2', 'a9')});
  });

  test(
    'is that chat\'s alone, not a copy\'s with answers of the same ids',
    () async {
      await store(db, 'copy-1', ['a1', 'a2']);
      final running = app();
      await note(running, 'copy-1', 'a1');
      final all = await shown(running);
      check(all.has('copy-1', 'a1')).isTrue();
      check(all.has('chat-1', 'a1')).isFalse();
      check(
        await running
            .read(openWebUiRanOutQuestionsProvider.notifier)
            .known('chat-1'),
      ).isEmpty();
    },
  );

  for (final late in [false, true]) {
    test('a chat not sent yet takes it along to the id the server gives, noted '
        '${late ? 'after' : 'before'} that', () async {
      await store(db, 'local:c1', ['a7']);
      final running = app();
      if (!late) {
        await note(running, 'local:c1', 'a7');
        check(await shown(app())).deepEquals({of('local:c1', 'a7')});
      }
      final remapper = IdRemapper(db);
      addTearDown(remapper.dispose);
      await remapper.remapChat(
        localId: 'local:c1',
        serverId: 'chat-7',
        serverCreatedAt: 2,
        serverUpdatedAt: 2,
      );
      if (late) await note(running, 'local:c1', 'a7');
      check((await shown(running)).has('chat-7', 'a7')).isTrue();
      check(await shown(app())).deepEquals({of('chat-7', 'a7')});
    });
  }

  test(
    'an account that leaves meanwhile is no error, and leaves nothing to the '
    'next',
    () async {
      final gone = AppDatabase(NativeDatabase.memory());
      await store(gone, 'chat-1', ['a1']);
      AppDatabase? current = gone;
      final running = ProviderContainer(
        overrides: [appDatabaseProvider.overrideWith((ref) => current)],
      )..listen(openWebUiRanOutQuestionsProvider, (_, _) {});
      addTearDown(running.dispose);
      final noted = note(running, 'chat-1', 'a1');
      await gone.close();
      await noted;
      await note(running, 'chat-1', 'a2');
      current = db;
      running.invalidate(appDatabaseProvider);
      check(await shown(running)).isEmpty();
      check(
        await running
            .read(openWebUiRanOutQuestionsProvider.notifier)
            .known('chat-1'),
      ).isEmpty();
    },
  );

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
    check(await kept()).deepEquals({of('chat-1', 'a1')});
    check(await chat()).equals(before);
  });

  test('stays while its chat is stored, whatever becomes of its answer or '
      'another', () async {
    final running = app();
    // Streams still: no row holds it.
    await note(running, 'chat-1', 'a9');
    await note(running, 'chat-1', 'a1');
    await db.chatsDao.deleteMessagesHere('chat-1', ['a2'], shown: {'a2'});
    check(
      await db.chatsDao.saveAnswerTextWithOutbox(
        'chat-1',
        'a1',
        text: 'The lock closes at nine.',
        updatedAt: 2,
      ),
    ).equals(AnswerTextSave.saved);
    final both = {of('chat-1', 'a1'), of('chat-1', 'a9')};
    check(await shown(running)).deepEquals(both);
    check(await shown(app())).deepEquals(both);
  });

  for (final (how, act) in [
    ('that is deleted', () => db.chatsDao.purgeReconciledChat('chat-1')),
    (
      'that goes with all of the account',
      () => db.chatsDao.purgeServerWideChats('user-1'),
    ),
  ]) {
    test('goes at once with a chat $how', () async {
      await store(db, 'local:c1', ['a1']);
      final running = app();
      await note(running, 'chat-1', 'a1');
      await note(running, 'local:c1', 'a1');
      await act();
      check(await kept()).deepEquals({of('local:c1', 'a1')});
      // In the run that noted it, and in the next.
      for (final container in [running, app()]) {
        check(await shown(container)).deepEquals({of('local:c1', 'a1')});
        check(
          await container
              .read(openWebUiRanOutQuestionsProvider.notifier)
              .known('chat-1'),
        ).isEmpty();
      }
    });
  }

  test(
    'one noted under the stream that took it counts for no answer',
    () async {
      const key = 'question_ran_out:chat-1/a1';
      await db.syncMetaDao.setValue(key, 'a1');
      final running = app();
      check(await shown(running)).isEmpty();
      check(
        await running
            .read(openWebUiRanOutQuestionsProvider.notifier)
            .known('chat-1'),
      ).isEmpty();
      check(await db.syncMetaDao.getValue(key)).isNull();
    },
  );

  test('is known as soon as it is noted', () async {
    final questions = app().read(openWebUiRanOutQuestionsProvider.notifier);
    for (final chat in ['local:t1', 'chat-1']) {
      final noted = questions.note(chat, 'a1');
      check(await questions.known(chat)).deepEquals({'a1'});
      await noted;
    }
  });
}
