import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The chat as the server has it at [updatedAt]: its [messages] one after
/// another, a question first.
ChatRows _copy(int updatedAt, List<String> messages) =>
    ChatBlobMapper.blobToRows(
      chatId: 'c1',
      title: 'Birds',
      createdAt: 1,
      updatedAt: updatedAt,
      blob: {
        'title': 'Birds',
        'history': {
          'currentId': 'm${messages.length - 1}',
          'messages': {
            for (final (index, content) in messages.indexed)
              'm$index': {
                'id': 'm$index',
                'parentId': index == 0 ? null : 'm${index - 1}',
                'childrenIds': [
                  if (index < messages.length - 1) 'm${index + 1}',
                ],
                'role': index.isEven ? 'user' : 'assistant',
                'content': content,
                if (index.isOdd) 'done': true,
                'timestamp': index + 1,
              },
          },
        },
      },
    );

class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'heron',
          name: 'Heron',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  /// While set, the settings a send prepares with are on their way.
  Completer<void>? holdSettings;

  @override
  Future<Map<String, dynamic>> getUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    await holdSettings?.future;
    return const {};
  }
}

class _UnreadableTools extends SelectedToolIds {
  @override
  List<String> build() => throw StateError('the tools could not be read');
}

// The page takes newer messages from the store, which the open chat's own
// list does not follow. A change beside the messages carries that list on.
void main() {
  for (final (name, opened, stored) in <(String, List<String>, List<String>)>[
    (
      'the text of an earlier answer',
      ['Robin?', '', 'Wren?'],
      ['Robin?', 'robin', 'Wren?'],
    ),
    ('the text of the last answer', ['Robin?', ''], ['Robin?', 'robin']),
    (
      'an answer written since',
      ['Robin?', 'robin', 'Wren?'],
      ['Robin?', 'robin', 'Wren?', 'wren'],
    ),
  ]) {
    test('the open chat keeps $name when it is marked read', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await db.chatsDao.mergeServerChat(server: _copy(10, opened));
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          currentUserProvider2.overrideWithValue(
            const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
          ),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      container.listen(chatMessagesProvider, (_, _) {});
      final chat = container.read(activeConversationProvider.notifier);
      List<String> page() => [
        for (final message in container.read(chatMessagesProvider))
          message.content,
      ];
      chat.set(
        withChatStorageProvenance(
          assembleConversation(
            (await db.chatsDao.getChat('c1'))!,
            await db.messagesDao.getForChat('c1'),
          ),
          ChatStorageKind.openWebUi,
        ),
      );
      check(page()).deepEquals(opened);
      // Watched before the store changes.
      await pumpEventQueue();
      await db.chatsDao.mergeServerChat(server: _copy(20, stored));
      await pumpEventQueue(times: 100);
      check(page()).deepEquals(stored);

      chat.set(
        container
            .read(activeConversationProvider)!
            .copyWith(lastReadAt: DateTime(2026)),
      );
      await pumpEventQueue(times: 100);
      check(page()).deepEquals(stored);
    });
  }

  // Regenerate and an edit take messages off the page before they are ready to
  // send. Whoever took them off puts them back when nothing goes out.
  for (final (name, run)
      in <(String, Future<Object?> Function(ProviderContainer))>[
        ('Regenerate', (c) => c.read(regenerateLastMessageProvider)()),
        (
          'an edit sent again',
          (c) => resendEditedUserMessage(c, messageId: 'm0', newText: 'Rook?'),
        ),
      ]) {
    test('$name that cannot get ready leaves the page as it was', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      const shown = ['Robin?', 'robin', 'Wren?', 'wren'];
      await db.chatsDao.mergeServerChat(server: _copy(10, shown));
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          currentUserProvider2.overrideWithValue(
            const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
          ),
          apiServiceProvider.overrideWithValue(_Api()),
          socketServiceProvider.overrideWithValue(null),
          selectedModelProvider.overrideWithValue(
            const Model(id: 'model-0', name: 'Model 0'),
          ),
          selectedToolIdsProvider.overrideWith(_UnreadableTools.new),
        ],
      );
      addTearDown(container.dispose);
      container.listen(chatMessagesProvider, (_, _) {});
      container
          .read(activeConversationProvider.notifier)
          .set(
            withChatStorageProvenance(
              assembleConversation(
                (await db.chatsDao.getChat('c1'))!,
                await db.messagesDao.getForChat('c1'),
              ),
              ChatStorageKind.openWebUi,
            ),
          );
      await pumpEventQueue();
      final before = container.read(chatMessagesProvider);

      await check(run(container)).throws<Object>();
      check(container.read(chatMessagesProvider)).deepEquals(before);
    });
  }

  // Held off while the answer it would bring back is being replaced.
  test('a newer list that comes while a regeneration prepares is taken with '
      'the next change once that fails', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.chatsDao.mergeServerChat(server: _copy(10, ['Robin?', 'robin']));
    final api = _Api()..holdSettings = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(
          const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
        ),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWithValue(
          const Model(id: 'model-0', name: 'Model 0'),
        ),
        selectedToolIdsProvider.overrideWith(_UnreadableTools.new),
      ],
    );
    addTearDown(container.dispose);
    container.listen(chatMessagesProvider, (_, _) {});
    final chat = container.read(activeConversationProvider.notifier);
    String answer() => container.read(chatMessagesProvider).last.content;
    chat.set(
      withChatStorageProvenance(
        assembleConversation(
          (await db.chatsDao.getChat('c1'))!,
          await db.messagesDao.getForChat('c1'),
        ),
        ChatStorageKind.openWebUi,
      ),
    );
    await pumpEventQueue();

    final regenerating = regenerateHistoricalMessageById(container, 'm1');
    await pumpEventQueue();
    final open = container.read(activeConversationProvider)!;
    chat.set(
      open.copyWith(
        messages: [
          open.messages.first,
          open.messages.last.copyWith(content: 'a robin'),
        ],
      ),
    );
    check(answer()).equals('robin');
    api.holdSettings!.complete();
    await check(regenerating).throws<Object>();
    check(answer()).equals('robin');

    void markRead(int day) => chat.set(
      container
          .read(activeConversationProvider)!
          .copyWith(lastReadAt: DateTime(2026, 1, day)),
    );
    markRead(1);
    check(answer()).equals('a robin');

    // Taken now: the page goes past it, and it does not come back.
    await db.chatsDao.mergeServerChat(
      server: _copy(20, ['Robin?', 'a red robin']),
    );
    await pumpEventQueue(times: 100);
    check(answer()).equals('a red robin');
    markRead(2);
    check(answer()).equals('a red robin');
  });
}
