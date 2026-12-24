import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _NoSelection extends SelectedModel {
  @override
  Model? build() => null;
}

void main() {
  const server = LibreChatServer(baseUrl: 'https://chat.example.com');
  final heron = LibreChatAccount.forUser(
    server,
    const LibreChatUser(id: 'heron', name: 'Heron'),
  );
  final plover = LibreChatAccount.forUser(
    server,
    const LibreChatUser(id: 'plover', name: 'Plover'),
  );
  late AppDatabase database;
  late ProviderContainer container;

  setUp(() async {
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    database = AppDatabase(NativeDatabase.memory());
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: database),
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        libreChatDatabaseProvider.overrideWithValue(database),
        directLocalDatabaseProvider.overrideWithValue(database),
        activeServerProvider.overrideWith((ref) async => null),
        currentUserProvider2.overrideWithValue(null),
        isAuthenticatedProvider2.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWith(_NoSelection.new),
      ],
    );
    final accounts = container.read(libreChatRegistryProvider.notifier);
    await accounts.save(heron, activate: true);
    await accounts.save(plover);
    await container
        .read(preferredBackendProvider.notifier)
        .set(PreferredBackend.libreChat);
  });

  tearDown(() async {
    container.dispose();
    await database.close();
    PreferencesStore.debugReset();
  });

  void open(
    String id, [
    ChatStorageKind storage = ChatStorageKind.libreChat,
  ]) => container
      .read(activeConversationProvider.notifier)
      .set(
        withChatStorageProvenance(
          Conversation(
            id: id,
            title: 'Example',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
          ),
          storage,
        ),
      );

  Future<void> switchTo(LibreChatAccount account) async {
    await container.read(libreChatRegistryProvider.notifier).setActive(
      account.id,
    );
    await pumpEventQueue();
  }

  test('switching LibreChat accounts closes the chat before anything reads it '
      'under the new account, and providers go on updating', () async {
    final drafts = <(String, String)>[];
    container.listen(
      composerDraftContextProvider,
      (_, next) => drafts.add((next.owner.account, next.chatId)),
    );
    open('reeds');
    await pumpEventQueue();
    drafts.clear();

    await switchTo(plover);
    check(drafts).deepEquals([(plover.id, '')]);

    open('shore');
    await pumpEventQueue();
    check(drafts.last).equals((plover.id, 'shore'));
  });

  test('a chat of this device stays open across the switch', () async {
    open('direct-local:kites', ChatStorageKind.directLocal);
    await switchTo(plover);
    check(
      container.read(activeConversationProvider)?.id,
    ).equals('direct-local:kites');
  });

  test('a switch while nothing listens to the open chat closes it, and leaves '
      'the next one open', () async {
    final page = container.listen(activeConversationProvider, (_, _) {});
    open('reeds');
    page.close();
    await switchTo(plover);
    check(container.read(activeConversationProvider)).isNull();

    open('shore');
    container.listen(activeConversationProvider, (_, _) {});
    await pumpEventQueue();
    check(container.read(activeConversationProvider)?.id).equals('shore');
  });
}
