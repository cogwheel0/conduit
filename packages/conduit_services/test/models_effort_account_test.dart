@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show openWebUiChatSettingsAccessProvider;
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart'
    show localReasoningEffortForModel;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _Models extends Models {
  @override
  Future<List<core.Model>> build() async => const [
    core.Model(id: 'gpt-5', name: 'GPT-5'),
  ];
}

/// An account whose store holds the chat `chat-kiln`.
Future<({ProviderContainer container, AppDatabase db})> _signedIn(
  Object Function() session,
) async {
  final db = AppDatabase(NativeDatabase.memory());
  addTearDown(db.close);
  await db
      .into(db.chats)
      .insert(
        ChatsCompanion.insert(
          id: 'chat-kiln',
          title: 'Kiln notes',
          createdAt: 1,
          updatedAt: 1,
          bodySynced: const Value(true),
          rawExtra: const Value('{}'),
        ),
      );
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'home',
      name: 'Home',
      url: 'http://localhost:9',
    ),
    workerManager: WorkerManager(),
  );
  addTearDown(api.dispose);
  final now = DateTime.utc(2026, 12, 24);
  final container = ProviderContainer(
    retry: (_, _) => null,
    overrides: [
      modelsProvider.overrideWith(_Models.new),
      apiServiceProvider.overrideWithValue(api),
      appDatabaseProvider.overrideWithValue(db),
      openWebUiAuthSessionEpochProvider.overrideWith((ref) => session()),
      openWebUiChatSettingsAccessProvider.overrideWith(
        (ref) async => OpenWebUiChatSettingsAccess.all,
      ),
      loadConversationProvider.overrideWith(
        (ref, id) async => Conversation(
          id: id,
          title: 'Kiln notes',
          createdAt: now,
          updatedAt: now,
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  return (container: container, db: db);
}

void main() {
  test('a pick whose account made way for another as the chat was looked up '
      "is not saved on the next one's chat of that id", () async {
    var session = Object();
    final (:container, :db) = await _signedIn(() => session);
    var reads = 0;
    final models = ModelsService(
      container,
      temporary: (
        read: (id) async {
          // The last look before the save.
          if (++reads == 2) {
            session = Object();
            container.invalidate(openWebUiAuthSessionEpochProvider);
          }
          return null;
        },
        change: <T>(id, change) => change(),
      ),
    );

    await check(
      models.setReasoningEffort(
        const SetReasoningEffort(
          modelId: 'gpt-5',
          effort: 'high',
          chatId: 'chat-kiln',
        ),
      ),
    ).throws<RpcError>(
      (e) =>
          e.has((e) => e.code, 'code').equals(ConduitErrorCodes.sessionExpired),
    );
    check(reads).equals(2);
    check(await db.chatsDao.getChatParams('chat-kiln')).isNotNull().isEmpty();
  });

  test('a pick for a new chat whose model was looked up meanwhile does not '
      'take the place of a later one', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final session = Object();
    final (:container, db: _) = await _signedIn(() => session);
    final saving = Completer<void>();
    final models = ModelsService(
      container,
      temporary: (
        read: (id) async {
          await saving.future;
          return null;
        },
        change: <T>(id, change) => change(),
      ),
    );

    final earlier = models.setReasoningEffort(
      const SetReasoningEffort(modelId: 'gpt-5', effort: 'low'),
    );
    final later = models.setReasoningEffort(
      const SetReasoningEffort(
        modelId: 'gpt-5',
        effort: 'high',
        chatId: 'chat-kiln',
      ),
    );
    await earlier;
    saving.complete();
    await later;
    check(
      localReasoningEffortForModel(
        container.read,
        const core.Model(id: 'gpt-5', name: 'GPT-5'),
      ),
    ).equals('high');
  });
}
