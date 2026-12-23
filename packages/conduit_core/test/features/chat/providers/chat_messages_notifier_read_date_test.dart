import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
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
}
