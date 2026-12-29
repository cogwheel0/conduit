import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show folderForNewChat;
import 'package:conduit_core/features/chat/providers/new_chat_folder_shown.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _boats = Folder(id: 'boats', name: 'Boats');
const _tides = Folder(id: 'tides', name: 'Tides');

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const [_boats, _tides];
}

class _Selected extends SelectedModel {
  @override
  Model? build() => null;
}

class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

class _History extends DirectHistoryPolicyController {
  _History(this.policy);
  final DirectHistoryPolicy policy;

  @override
  DirectHistoryPolicy build() => policy;
}

void main() {
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
  });

  Future<ProviderContainer> newChat({
    DirectHistoryPolicy history = DirectHistoryPolicy.syncWithOpenWebUI,
    PrimaryAccountKind account = PrimaryAccountKind.openWebUi,
    bool chosen = true,
  }) async {
    final c = ProviderContainer(
      overrides: [
        appSettingsProvider.overrideWithValue(const AppSettings()),
        activeConversationProvider.overrideWith(_Active.new),
        selectedModelProvider.overrideWith(_Selected.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        primaryAccountKindProvider.overrideWithValue(account),
        directHistoryPolicyProvider.overrideWith(() => _History(history)),
        activeServerProvider.overrideWith((ref) async => null),
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        foldersAvailableProvider.overrideWithValue(true),
        foldersProvider.overrideWith(_Folders.new),
      ],
    );
    addTearDown(c.dispose);
    c.listen(newChatFolderShownProvider, (_, _) {});
    await c.read(foldersProvider.future);
    await c
        .read(newChatFolderChoiceProvider.notifier)
        .choose(chosen ? 'boats' : null);
    return c;
  }

  test('names the folder of an account\'s chat, and none where chats have '
      'none', () async {
    const server = Model(id: 'server', name: 'Server');
    final direct = DirectModelRegistry().replaceProfileModels(
      DirectConnectionProfile(
        id: 'dc',
        name: 'Own',
        adapterKey: 'ollama',
        baseUrl: 'https://own.example.test/v1',
      ),
      [DirectRemoteModel(id: 'own')],
    ).single;
    for (final (model, history, named) in [
      (null, DirectHistoryPolicy.localOnly, true),
      (server, DirectHistoryPolicy.localOnly, true),
      (direct, DirectHistoryPolicy.syncWithOpenWebUI, true),
      (direct, DirectHistoryPolicy.localOnly, false),
      (hermesSyntheticModel(), DirectHistoryPolicy.syncWithOpenWebUI, false),
    ]) {
      final c = await newChat(history: history);
      if (model != null) c.read(selectedModelProvider.notifier).set(model);
      check(
        because: '${model?.id} $history',
        c.read(newChatFolderShownProvider)?.folder,
      ).equals(named ? _boats : null);
    }
    final libre = await newChat(account: PrimaryAccountKind.libreChat);
    check(libre.read(newChatFolderShownProvider)).isNull();
  });

  test('says none for a chat taken out of the usual folder, and nothing '
      'without one or in an open chat', () async {
    final c = await newChat();
    c.read(pendingFolderIdProvider.notifier).set(null);
    check(c.read(newChatFolderShownProvider))
        .equals((folder: null, usual: _boats));
    c.read(pendingFolderIdProvider.notifier).set('tides');
    check(c.read(newChatFolderShownProvider))
        .equals((folder: _tides, usual: _boats));

    c
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'chat',
            title: 'Harbour',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
          ),
        );
    check(c.read(newChatFolderShownProvider)).isNull();

    final without = await newChat(chosen: false);
    check(without.read(newChatFolderShownProvider)).isNull();
  });

  test('a new chat goes in no folder that is only readable, though the list '
      'has not got it', () async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    await database.foldersDao.replaceServerFolders([
      {'id': 'glaze', 'name': 'Glaze', 'shared': true, 'permission': 'read'},
      {'id': 'jars', 'name': 'Jars', 'shared': true, 'permission': 'write'},
    ]);
    final c = ProviderContainer(
      overrides: [
        foldersProvider.overrideWith(_Folders.new),
        ...openWebUiStorageOpenOverrides(database: database),
      ],
    );
    addTearDown(c.dispose);
    for (final (folder, goesTo) in [
      ('glaze', null),
      ('jars', 'jars'),
      ('boats', 'boats'),
      ('gone', null),
    ]) {
      check(because: folder, await folderForNewChat(c, folder)).equals(goesTo);
    }
  });
}
