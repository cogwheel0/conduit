import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/chat/providers/chat_connection_notes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_storage.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/chat_app.dart';

const _local = 'local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';

/// The model `shared` of connection [profile].
Model _model(
  ProviderContainer container,
  String profile, {
  DirectModelSource source = DirectModelSource.openWebUi,
}) => container
    .read(directModelRegistryProvider)
    .replaceProfileModels(
      DirectConnectionProfile(
        id: profile,
        name: profile,
        adapterKey: 'openai-compatible',
        baseUrl: 'https://$profile.example.test/v1',
      ),
      [DirectRemoteModel(id: 'shared')],
      source: source,
      openWebUiUrlIndex: source == DirectModelSource.openWebUi ? 0 : null,
    )
    .single;

void main() {
  late AppDatabase db;
  late AppDatabase device;
  late FakeOpenWebUiServer server;

  setUp(() {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
    );
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    db = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
  });
  tearDown(() async {
    PreferencesStore.debugReset();
    await db.close();
    await device.close();
  });

  /// The app, started anew on the same store.
  ChatApp start({required bool online}) {
    final app = ChatApp(db, device, ChatSyncClient(server), online: online);
    addTearDown(app.container.dispose);
    return app;
  }

  /// A chat with an answer of [modelId], stored while the server is away.
  Future<void> storedHere(String modelId) async {
    final at = DateTime.utc(2026);
    final rows = ChatBlobMapper.blobToRows(
      chatId: _local,
      title: 'Herons',
      createdAt: 7000,
      updatedAt: 7000,
      blob: directNewChatBlob(
        title: 'Herons',
        modelId: modelId,
        messages: [
          ChatMessage(id: 'q', role: 'user', content: 'Any?', timestamp: at),
          ChatMessage(
            id: 'a',
            role: 'assistant',
            content: 'Two.',
            timestamp: at,
            model: modelId,
          ),
        ],
      ),
    );
    await db.chatsDao.insertLocalChatWithCreateOp(
      chat: rows.chat,
      messages: rows.messages,
      blobRows: rows,
      contentHash: createChatContentHash(rows),
    );
  }

  Future<Conversation> open(ChatApp app, String id) async {
    final chat = await app.container.read(loadConversationProvider(id).future);
    app.container.read(activeConversationProvider.notifier).set(chat);
    return chat;
  }

  /// The server is back: the outbox has it make the chat, which gets its id.
  Future<String> made(ChatApp app) async {
    final given = app.engine.remapEvents.first;
    app.goOnline();
    await app.engine.drainNow();
    await given;
    await pumpEventQueue();
    return server.getChatList().single['id'] as String;
  }

  /// What is noted of chat [id], as whoever asks in [container] is told.
  Future<String?> noted(
    ProviderContainer container,
    String id, [
    String model = 'shared',
  ]) async {
    await container.read(chatConnectionNotesProvider.future);
    return container
        .read(chatConnectionNotesProvider.notifier)
        .of(id, model)!
        .note
        ?.profileId;
  }

  Future<void> answer(ProviderContainer container, Conversation chat) async {
    answererToNote(container, [_model(container, 'first')])(chat, db);
    await pumpEventQueue();
  }

  test('a chat stored before its server had it keeps its note under the '
      'server\'s id, now and after a restart', () async {
    await storedHere('shared');
    final app = start(online: false);
    await answer(app.container, await open(app, _local));
    check(await noted(app.container, _local)).equals('first');

    final id = await made(app);
    check(id).not((it) => it.equals(_local));
    check(await noted(app.container, id)).equals('first');
    // A window may still know the chat by its first id.
    check(await noted(app.container, _local)).equals('first');

    final again = start(online: true);
    check(await noted(again.container, id)).equals('first');
    check(await noted(again.container, _local)).isNull();
  });

  test('a note put as the chat gets its id is under the new one', () async {
    await storedHere('shared');
    final app = start(online: false);
    final chat = await open(app, _local);
    await app.container.read(chatConnectionNotesProvider.future);
    final id = await made(app);
    await answer(app.container, chat);
    check(await noted(app.container, id)).equals('first');
    check(await noted(start(online: true).container, id)).equals('first');
  });

  test('a temporary chat leaves none', () async {
    final app = start(online: true);
    await answer(
      app.container,
      Conversation(
        id: 'local:socket',
        title: 'Herons',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      ),
    );
    check(await noted(app.container, 'local:socket')).isNull();
    check(await db.select(db.appCache).get()).isEmpty();
  });

  test('a chat on a connection saved on this device says itself which it is, '
      'also once its server has it', () async {
    await storedHere(DirectModelId.encode('first', 'shared'));
    final id = await made(start(online: false));

    final again = start(online: true);
    final chat = await open(again, id);
    check(ModelService.saved(chat.model!, chat)).equals(
      ModelService.of(
        _model(again.container, 'first', source: DirectModelSource.device),
      ),
    );
  });

  test('each window\'s chat sees the note another wrote', () async {
    await storedHere('shared');
    final app = start(online: false);
    final scopes = [
      for (var i = 0; i < 2; i++) ChatSessionScope.open(app.container),
    ];
    for (final scope in scopes) {
      addTearDown(scope.dispose);
    }
    final chat = await app.container.read(
      loadConversationProvider(_local).future,
    );
    await answer(scopes.first.container, chat);
    check(await noted(scopes.last.container, _local)).equals('first');
  });

  test('a message and a comparison that the account answers say so, once '
      'stored', () async {
    await storedHere('model-1');
    final app = start(online: false);
    await open(app, _local);
    final notes = app.container.read(chatConnectionNotesProvider.notifier);
    await app.container.read(chatConnectionNotesProvider.future);
    await durableSend(app.container, 'More?', null);
    check(notes.allOf(_local).values)
        .deepEquals([const ChatConnectionNote.account('model-1')]);
    // One its server has not made yet takes no comparison.
    final id = await made(app);
    await open(app, id);
    await app.container.read(modelsProvider.future);
    await durableCompareSend(
      app.container,
      'And now?',
      null,
      models: const [model2, model3],
    );
    await pumpEventQueue();
    check(notes.allOf(id).keys)
        .unorderedEquals(['model-1', 'model-2', 'model-3']);
  });
}
