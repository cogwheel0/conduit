import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'heron',
          name: 'Heron',
          url: 'https://heron.example.test',
        ),
        workerManager: WorkerManager(),
      );

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const {};

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async => const [];
}

/// The drain that follows the stored message fails.
class _NoDrain extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async =>
      throw StateError('the drain failed');
}

void main() {
  const shown = ['Robin?', 'robin', 'Wren?', 'wren'];
  late AppDatabase db;
  late AppDatabase direct;
  late ProviderContainer container;

  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    db = AppDatabase(NativeDatabase.memory());
    direct = AppDatabase(NativeDatabase.memory());
    await db.chatsDao.mergeServerChat(
      server: ChatBlobMapper.blobToRows(
        chatId: 'c1',
        title: 'Birds',
        createdAt: 1,
        updatedAt: 10,
        blob: {
          'title': 'Birds',
          'history': {
            'currentId': 'm3',
            'messages': {
              for (final (index, content) in shown.indexed)
                'm$index': {
                  'id': 'm$index',
                  'parentId': index == 0 ? null : 'm${index - 1}',
                  'childrenIds': [if (index < 3) 'm${index + 1}'],
                  'role': index.isEven ? 'user' : 'assistant',
                  'content': content,
                  if (index.isOdd) 'done': true,
                  'timestamp': index + 1,
                },
            },
          },
        },
      ),
    );
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        directLocalDatabaseProvider.overrideWithValue(direct),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(
          const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
        ),
        apiServiceProvider.overrideWithValue(_Api()),
        socketServiceProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(_NoDrain.new),
        selectedModelProvider.overrideWithValue(
          const Model(id: 'model-0', name: 'Model 0'),
        ),
      ],
    );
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
  });

  tearDown(() async {
    container.dispose();
    await db.close();
    await direct.close();
    PreferencesStore.debugReset();
  });

  Iterable<String> page() =>
      container.read(chatMessagesProvider).map((message) => message.content);

  test('an edit the device cannot store is not taken, and the chat is shown as '
      'it was', () async {
    final before = container.read(chatMessagesProvider);
    await db.customStatement(
      'CREATE TRIGGER full BEFORE INSERT ON messages '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    var taken = 0;
    await check(
      resendEditedUserMessage(
        container,
        messageId: 'm2',
        newText: 'Rook?',
        onTaken: () => taken += 1,
      ),
    ).throws<SqliteException>();
    check(container.read(chatMessagesProvider)).deepEquals(before);
    check(taken).equals(0);
  });

  test('an edit that is stored is taken once, whatever fails after', () async {
    var taken = 0;
    await check(
      resendEditedUserMessage(
        container,
        messageId: 'm2',
        newText: 'Rook?',
        onTaken: () => taken += 1,
      ),
    ).throws<StateError>();
    check(page()).deepEquals(['Robin?', 'robin', 'Rook?', '']);
    check(container.read(chatMessagesProvider).last.error).isNotNull();
    check(taken).equals(1);
  });
}
