import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider, libreChatDatabaseProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Where a stored chat's composer draft lives: the database that holds the
/// chat, which the draft's save checks.
void main() {
  late AppDatabase server;
  late AppDatabase local;
  late AppDatabase libreChat;
  late ProviderContainer container;
  late String libreChatUser;

  setUp(() {
    server = AppDatabase(NativeDatabase.memory());
    local = AppDatabase(NativeDatabase.memory());
    libreChat = AppDatabase(NativeDatabase.memory());
    libreChatUser = 'wren';
    container = ProviderContainer(
      overrides: [
        activeServerProvider.overrideWith((ref) async => null),
        currentUserProvider2.overrideWithValue(null),
        appDatabaseProvider.overrideWith((ref) => server),
        directLocalDatabaseProvider.overrideWithValue(local),
        libreChatDatabaseProvider.overrideWithValue(libreChat),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.libreChat,
        ),
        activeLibreChatAccountProvider.overrideWith(
          (ref) => LibreChatAccount(
            id: LibreChatAccount.idFor(
              'https://chat.example.com',
              libreChatUser,
            ),
            server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
            userId: libreChatUser,
          ),
        ),
      ],
    );
  });
  tearDown(() async {
    container.dispose();
    await server.close();
    await local.close();
    await libreChat.close();
  });

  test('a stored LibreChat chat keeps its draft in its account\'s database, '
      'where the chat is', () async {
    await libreChat.chatsDao.upsertServerChat(
      rows: const ChatRows(
        chat: ChatRowData(
          id: 'harbour',
          title: 'Example',
          createdAt: 1,
          updatedAt: 1,
        ),
        blobHadTitle: true,
        blobHadHistory: false,
      ),
    );
    final context = resolveComposerDraftContext(
      container.read,
      active: withChatStorageProvenance(
        Conversation(
          id: 'harbour',
          title: 'Example',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
        ChatStorageKind.libreChat,
      ),
      selected: null,
      pendingFolderId: null,
      temporaryEnabled: false,
    );
    expect(context.scope, 'chat');

    await context.store!.save(context.scope, 'harbour', 'Pack the kite.');

    expect(
      await ComposerDraftStore(libreChat).read('chat', 'harbour'),
      'Pack the kite.',
    );
    expect(await ComposerDraftStore(local).read('chat', 'harbour'), isNull);
  });

  ComposerDraftContext newLibreChatChat() => resolveComposerDraftContext(
    container.read,
    active: null,
    selected: libreChatCatalog(
      startupConfig: const {},
      endpoints: const {
        'Ollama': {'type': 'custom'},
      },
      models: const {
        'Ollama': ['llama3.2'],
      },
    ).single,
    pendingFolderId: null,
    temporaryEnabled: false,
  );

  test('a new LibreChat chat keeps its draft in the account\'s database',
      () async {
    final context = newLibreChatChat();

    expect(context.store, isNotNull);
    await context.store!.save(context.scope, context.chatId, 'Pack the kite.');

    expect(
      await ComposerDraftStore(libreChat).read(context.scope, ''),
      'Pack the kite.',
    );
    expect(await ComposerDraftStore(server).read(context.scope, ''), isNull);
  });

  test('two LibreChat accounts never share a new chat\'s draft', () {
    final first = newLibreChatChat();
    libreChatUser = 'heron';
    container.invalidate(activeLibreChatAccountProvider);

    expect(composerDraftKey(newLibreChatChat()), isNot(composerDraftKey(first)));
  });
}
