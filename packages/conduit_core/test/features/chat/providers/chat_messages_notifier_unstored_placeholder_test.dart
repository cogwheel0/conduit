import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/models/chat_comparison.dart'
    show kMessageUnfinishedAnswersMetadataKey;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A new Open WebUI chat is pulled into the database before its answer's
/// transport attaches. That first emission has the question and not the
/// answer placeholder, and adopting it used to drop the placeholder, so the
/// stream that attached a moment later had no answer to write into.
void main() {
  late AppDatabase db;
  late bool previousWarn;

  setUpAll(() {
    previousWarn = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousWarn,
  );
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  ProviderContainer container() {
    final c = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  final now = DateTime.utc(2026, 11, 8);
  ChatMessage question(String id) =>
      ChatMessage(id: id, role: 'user', content: 'hello', timestamp: now);
  ChatMessage placeholder(String id, {String content = ''}) => ChatMessage(
    id: id,
    role: 'assistant',
    content: content,
    timestamp: now,
    isStreaming: true,
  );

  /// Stores chat [chatId] as the server has it: the question, and [answer]
  /// after it when given.
  Future<void> storeChat(String chatId, {String? answer, int updatedAt = 1}) =>
      db.chatsDao.upsertServerChat(
        rows: ChatBlobMapper.blobToRows(
          chatId: chatId,
          blob: {
            'title': 'New Chat',
            'history': {
              'currentId': answer == null ? 'q1' : 'a1',
              'messages': {
                'q1': {
                  'id': 'q1',
                  'parentId': null,
                  'childrenIds': <String>[if (answer != null) 'a1'],
                  'role': 'user',
                  'content': 'hello',
                  'timestamp': 1,
                },
                if (answer != null)
                  'a1': {
                    'id': 'a1',
                    'parentId': 'q1',
                    'childrenIds': <String>[],
                    'role': 'assistant',
                    'content': answer,
                    'timestamp': 2,
                    'done': true,
                  },
              },
            },
          },
          title: 'New Chat',
          createdAt: 1,
          updatedAt: updatedAt,
        ),
      );

  Future<void> storeQuestionOnly(String chatId) => storeChat(chatId);

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 50));

  test(
    'the first emission of a new chat keeps the answer placeholder',
    () async {
      final c = container();
      final chat = withChatStorageProvenance(
        Conversation(
          id: 'server-chat',
          title: 'New Chat',
          createdAt: now,
          updatedAt: now,
          messages: [question('q1'), placeholder('a1')],
        ),
        ChatStorageKind.openWebUi,
      );
      c.read(activeConversationProvider.notifier).set(chat);
      expect(c.read(chatMessagesProvider).map((m) => m.id), ['q1', 'a1']);

      await storeQuestionOnly('server-chat');
      await settle();

      expect(c.read(chatMessagesProvider).map((m) => m.id), ['q1', 'a1']);
      expect(c.read(chatMessagesProvider).last.isStreaming, isTrue);
    },
  );

  test('a copy of the chat read again keeps the answer placeholder', () {
    // The chat read again from the server, as when its tags change, comes
    // back as the active chat before the new answer's transport attaches.
    final c = container();
    Conversation chat(List<ChatMessage> messages) => withChatStorageProvenance(
      Conversation(
        id: 'server-chat',
        title: 'New Chat',
        createdAt: now,
        updatedAt: now,
        messages: messages,
      ),
      ChatStorageKind.openWebUi,
    );
    c
        .read(activeConversationProvider.notifier)
        .set(chat([question('q1'), placeholder('a1')]));
    expect(c.read(chatMessagesProvider).map((m) => m.id), ['q1', 'a1']);

    c.read(activeConversationProvider.notifier).set(chat([question('q1')]));

    expect(c.read(chatMessagesProvider).map((m) => m.id), ['q1', 'a1']);
    expect(c.read(chatMessagesProvider).last.isStreaming, isTrue);
  });

  test('a regeneration that gives up shows its answer again, and takes stored '
      'copies again', () async {
    final c = container();
    final answer = ChatMessage(
      id: 'a1',
      role: 'assistant',
      content: 'Hello',
      timestamp: now,
    );
    await storeChat('server-chat', answer: 'Hello');
    // The page is open, and takes the stored copy before the regeneration.
    c.listen(chatMessagesProvider, (_, _) {});
    c
        .read(activeConversationProvider.notifier)
        .set(
          withChatStorageProvenance(
            Conversation(
              id: 'server-chat',
              title: 'New Chat',
              createdAt: now,
              updatedAt: now,
              messages: [question('q1'), answer],
            ),
            ChatStorageKind.openWebUi,
          ),
        );
    await settle();
    final stored = c.read(chatMessagesProvider).last;
    expect(stored.metadata?['parentId'], 'q1');

    // No server to send to: the regeneration archives the answer, then
    // gives up before it has one to replace it.
    try {
      await c.read(regenerateLastMessageProvider)();
    } catch (_) {}
    expect(c.read(chatMessagesProvider).last, stored);

    // Another device answered again meanwhile.
    await storeChat('server-chat', answer: 'Hello again', updatedAt: 2);
    await settle();

    final last = c.read(chatMessagesProvider).last;
    expect(last.content, 'Hello again');
    expect(last.metadata?['archivedVariant'], isNot(true));
  });

  test('only an empty, streaming placeholder the rows lack is held', () async {
    final c = container();
    final notifier = c.read(chatMessagesProvider.notifier);
    final stored = [question('q1')];

    notifier.setMessages([question('q1'), placeholder('a1')]);
    expect(notifier.debugAwaitsUnstoredPlaceholder(stored), isTrue);
    // Stored already: the database has it, so its copy is adopted.
    expect(
      notifier.debugAwaitsUnstoredPlaceholder([...stored, placeholder('a1')]),
      isFalse,
    );

    // Text has arrived: the stream owns it from here.
    notifier.setMessages([question('q1'), placeholder('a1', content: 'Hi')]);
    expect(notifier.debugAwaitsUnstoredPlaceholder(stored), isFalse);

    // A regeneration preparing: the answer it replaces is archived only
    // here, and so is the placeholder that follows it.
    final archived = ChatMessage(
      id: 'a1',
      role: 'assistant',
      content: 'Hello',
      timestamp: now,
      metadata: const {'archivedVariant': true},
    );
    final storedAnswer = archived.copyWith(metadata: const {});
    notifier.setMessages([question('q1'), archived]);
    await notifier.whileRegenerationPrepares(() async {
      expect(
        notifier.debugAwaitsUnstoredPlaceholder([...stored, storedAnswer]),
        isTrue,
      );
    });
    // Once no regeneration prepares, a marker left behind holds nothing.
    expect(
      notifier.debugAwaitsUnstoredPlaceholder([...stored, storedAnswer]),
      isFalse,
    );
    notifier.setMessages([question('q1'), archived, placeholder('a2')]);
    expect(
      notifier.debugAwaitsUnstoredPlaceholder([...stored, storedAnswer]),
      isTrue,
    );
    expect(
      notifier.debugAwaitsUnstoredPlaceholder([
        ...stored,
        storedAnswer,
        placeholder('a2'),
      ]),
      isFalse,
    );

    // Finished, or not an answer at all.
    notifier.setMessages([
      question('q1'),
      placeholder('a1').copyWith(isStreaming: false),
    ]);
    expect(notifier.debugAwaitsUnstoredPlaceholder(stored), isFalse);
    notifier.setMessages([question('q1')]);
    expect(notifier.debugAwaitsUnstoredPlaceholder(stored), isFalse);
  });

  test('answers the server cut off show finished once a regeneration gives up '
      'that began while the tasks were asked for', () async {
    final api = _Tasks();
    final c = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(c.dispose);
    final messages = [
      question('q1'),
      placeholder('a1', content: 'So far').copyWith(
        isStreaming: false,
        metadata: const {
          kMessageUnfinishedAnswersMetadataKey: ['a1', 'a2'],
        },
      ),
      question('q2'),
      placeholder('a3', content: 'Hello').copyWith(isStreaming: false),
    ];
    c
        .read(activeConversationProvider.notifier)
        .set(
          withChatStorageProvenance(
            Conversation(
              id: 'server-chat',
              title: 'Chat',
              createdAt: now,
              updatedAt: now,
              messages: messages,
            ),
            ChatStorageKind.openWebUi,
          ),
        );
    final notifier = c.read(chatMessagesProvider.notifier);
    await api.asked.future;

    await notifier.whileRegenerationPrepares(() async {
      // A Direct model's answer, before its provider is reached.
      notifier.setMessages([
        ...messages,
        placeholder('a4').copyWith(metadata: const {'transport': kDirectTransport}),
      ]);
      api.answer.complete(const []);
      await pumpEventQueue();
      notifier.setMessages(messages);
    });
    await pumpEventQueue();

    expect(
      c.read(chatMessagesProvider)[1].metadata,
      isNot(contains(kMessageUnfinishedAnswersMetadataKey)),
    );
  });
}

/// A server that says once [answer] completes which tasks a chat runs.
class _Tasks extends ApiService {
  _Tasks()
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final asked = Completer<void>();
  final answer = Completer<List<String>>();

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) {
    if (!asked.isCompleted) asked.complete();
    return answer.future;
  }
}
