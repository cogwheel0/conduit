import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider, libreChatDatabaseProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _Input implements ComposerDraftInput {
  String text = '';
  void Function()? _listener;

  @override
  void addListener(void Function() listener) => _listener = listener;
  @override
  void removeListener(void Function() listener) => _listener = null;
  @override
  void replacePlainText(String value) {
    text = value;
    _listener?.call();
  }

  @override
  String snapshotDraft() => text;
  @override
  bool restoreDraft(String snapshot) {
    replacePlainText(snapshot);
    return true;
  }
}

/// Where a stored chat's composer draft lives: the database that holds the
/// chat, which the draft's save checks.
void main() {
  late AppDatabase server;
  late AppDatabase local;
  late AppDatabase libreChat;
  late ProviderContainer container;
  late String libreChatUser;
  late Model direct;

  setUp(() {
    server = AppDatabase(NativeDatabase.memory());
    local = AppDatabase(NativeDatabase.memory());
    libreChat = AppDatabase(NativeDatabase.memory());
    libreChatUser = 'wren';
    final models = DirectModelRegistry();
    direct = models.replaceProfileModels(
      DirectConnectionProfile(
        id: 'shed',
        name: 'Shed',
        adapterKey: 'openai-compatible',
        baseUrl: 'https://models.example.com/v1',
      ),
      [DirectRemoteModel(id: 'finch')],
    ).single;
    container = ProviderContainer(
      overrides: [
        activeServerProvider.overrideWith((ref) async => null),
        currentUserProvider2.overrideWithValue(null),
        appDatabaseProvider.overrideWith((ref) => server),
        directLocalDatabaseProvider.overrideWithValue(local),
        libreChatDatabaseProvider.overrideWithValue(libreChat),
        directModelRegistryProvider.overrideWithValue(models),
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

  Future<void> store(AppDatabase database, String id) =>
      database.chatsDao.upsertServerChat(
        rows: ChatRows(
          chat: ChatRowData(id: id, title: 'Example', createdAt: 1, updatedAt: 1),
          blobHadTitle: true,
          blobHadHistory: false,
        ),
      );

  Conversation chat(String id, ChatStorageKind storage) =>
      withChatStorageProvenance(
        Conversation(
          id: id,
          title: 'Example',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
        storage,
      );

  test('a stored LibreChat chat keeps its draft in its account\'s database, '
      'where the chat is', () async {
    await store(libreChat, 'harbour');
    final context = resolveComposerDraftContext(
      container.read,
      active: chat('harbour', ChatStorageKind.libreChat),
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

  test('a stored chat its server has not made yet keeps its draft; a temporary '
      'chat, whose id looks the same, does not', () {
    const id = 'local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';
    ComposerDraftContext draftOf(Conversation active) =>
        resolveComposerDraftContext(
          container.read,
          active: active,
          selected: null,
          pendingFolderId: null,
          temporaryEnabled: false,
        );
    final stored = chat(id, ChatStorageKind.openWebUi);

    expect(draftOf(stored).store, isNotNull);
    expect(draftOf(stored.copyWith(metadata: const {})).store, isNull);
  });

  ComposerDraftContext newChat(Model? selected) => resolveComposerDraftContext(
    container.read,
    active: null,
    selected: selected,
    pendingFolderId: null,
    temporaryEnabled: false,
  );

  ComposerDraftContext newLibreChatChat() => newChat(
    libreChatCatalog(
      startupConfig: const {},
      endpoints: const {
        'Ollama': {'type': 'custom'},
      },
      models: const {
        'Ollama': ['llama3.2'],
      },
    ).single,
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

  test('a LibreChat account not known yet is not the device with no account',
      () {
    String owner(PrimaryAccountKind kind) {
      final starting = ProviderContainer(
        overrides: [
          activeServerProvider.overrideWith((ref) async => null),
          currentUserProvider2.overrideWithValue(null),
          appDatabaseProvider.overrideWith((ref) => server),
          libreChatDatabaseProvider.overrideWithValue(null),
          primaryAccountKindProvider.overrideWithValue(kind),
          activeLibreChatAccountProvider.overrideWithValue(null),
        ],
      );
      addTearDown(starting.dispose);
      return resolveComposerDraftContext(
        starting.read,
        active: null,
        selected: null,
        pendingFolderId: null,
        temporaryEnabled: false,
      ).owner.account;
    }

    expect(
      owner(PrimaryAccountKind.libreChat),
      isNot(owner(PrimaryAccountKind.openWebUi)),
    );
  });

  test('beside a LibreChat account, a new chat\'s draft is the account\'s with a '
      'model of this device picked, and with none', () {
    final account = newLibreChatChat();

    expect(newChat(direct), account);
    expect(newChat(null), account);
  });

  test('a message sent with a model of this device clears the account\'s draft, '
      'and its chat keeps its own on the device', () async {
    final input = _Input();
    final binding = ComposerDraftBinding(input, onFailure: (_, _) => fail('No'));
    addTearDown(binding.dispose);
    final origin = newChat(direct);
    await binding.bind(origin);
    input.replacePlainText('Pack the kite.');
    await binding.flush();
    expect(
      await ComposerDraftStore(libreChat).read('new:', ''),
      'Pack the kite.',
    );

    await store(local, 'direct-local:kites');
    final sent = resolveComposerDraftContext(
      container.read,
      active: chat('direct-local:kites', ChatStorageKind.directLocal),
      selected: direct,
      pendingFolderId: null,
      temporaryEnabled: false,
    );
    await binding.bind(sent, preserveInput: true);
    await binding.markSent(origin, 'Pack the kite.');
    input.replacePlainText('And the string?');
    await binding.flush();

    expect(await ComposerDraftStore(libreChat).read('new:', ''), isNull);
    expect(await ComposerDraftStore(local).read('new:', ''), isNull);
    expect(
      await ComposerDraftStore(local).read('chat', 'direct-local:kites'),
      'And the string?',
    );
  });
}
