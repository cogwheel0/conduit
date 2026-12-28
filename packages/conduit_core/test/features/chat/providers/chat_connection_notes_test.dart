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
    app.goOnline();
    await app.engine.drainNow();
    for (var i = 0; i < 100 && server.getChatList().isEmpty; i++) {
      await pumpEventQueue();
    }
    await pumpEventQueue();
    return server.getChatList().single['id'] as String;
  }

  Future<Map<String, String>> noted(ChatApp app) async => {
    for (final MapEntry(:key, :value) in (await app.container.read(
      chatConnectionNotesProvider.future,
    )).entries)
      key: value.profileId,
  };

  test('a chat stored before its server had it keeps its note under the '
      'server\'s id, now and after a restart', () async {
    await storedHere('shared');
    final app = start(online: false);
    noteChatConnection(
      app.container,
      await open(app, _local),
      _model(app.container, 'first'),
    );
    await pumpEventQueue();
    check(await noted(app)).deepEquals({_local: 'first'});

    final id = await made(app);
    check(id).not((it) => it.equals(_local));
    check(await noted(app)).deepEquals({id: 'first'});

    final again = start(online: true);
    check(await noted(again)).deepEquals({id: 'first'});
  });

  test('a note put as the chat gets its id is under the new one', () async {
    await storedHere('shared');
    final app = start(online: false);
    final chat = await open(app, _local);
    final first = _model(app.container, 'first');
    await app.container.read(chatConnectionNotesProvider.future);
    final id = await made(app);
    noteChatConnection(app.container, chat, first);
    await pumpEventQueue();
    check(await noted(app)).deepEquals({id: 'first'});
    check(await noted(start(online: true))).deepEquals({id: 'first'});
  });

  test('a temporary chat leaves none', () async {
    final app = start(online: true);
    noteChatConnection(
      app.container,
      Conversation(
        id: 'local:socket',
        title: 'Herons',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      ),
      _model(app.container, 'first'),
    );
    await pumpEventQueue();
    check(await noted(app)).isEmpty();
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
    noteChatConnection(
      scopes.first.container,
      chat,
      _model(app.container, 'first'),
    );
    await pumpEventQueue();
    final seen = await scopes.last.container.read(
      chatConnectionNotesProvider.future,
    );
    check(seen[_local]?.profileId).equals('first');
  });

  test('a copy goes on where its chat was', () async {
    await storedHere('shared');
    final app = start(online: false);
    noteChatConnection(
      app.container,
      await open(app, _local),
      _model(app.container, 'first'),
    );
    final notes = app.container.read(chatConnectionNotesProvider.notifier);
    await notes.copy(_local, 'copy');
    await notes.copy('unnoted', 'other');
    check(await noted(app)).deepEquals({_local: 'first', 'copy': 'first'});
    check(await noted(start(online: true)))
        .deepEquals({_local: 'first', 'copy': 'first'});
  });
}
