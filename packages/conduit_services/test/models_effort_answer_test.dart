@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show openWebUiChatSettingsAccessProvider;
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart'
    show setReasoningEffortForModel;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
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
    core.Model(
      id: 'gpt-5',
      name: 'GPT-5',
      supportedParameters: ['reasoning_effort'],
    ),
    // Lists the parameter among those it takes, and refuses it.
    core.Model(
      id: 'two-minded',
      name: 'Two-minded',
      supportedParameters: ['reasoning_effort'],
      capabilities: {'reasoning_effort': false},
    ),
  ];
}

ApiService _home() {
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'home',
      name: 'Home',
      url: 'http://localhost:9',
    ),
    workerManager: WorkerManager(),
  );
  addTearDown(api.dispose);
  return api;
}

void main() {
  test("a new chat's pick answers with the effort its draft sends, though "
      'another window picked one for the model meanwhile', () async {
    final asked = Completer<void>();
    final goOn = Completer<void>();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        modelsProvider.overrideWith(_Models.new),
        apiServiceProvider.overrideWithValue(_home()),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        openWebUiChatSettingsAccessProvider.overrideWith((ref) async {
          if (!asked.isCompleted) asked.complete();
          await goOn.future;
          return OpenWebUiChatSettingsAccess.all;
        }),
      ],
    );
    addTearDown(container.dispose);
    final models = ModelsService(container);

    final picked = models.setReasoningEffort(
      const SetReasoningEffort(modelId: 'gpt-5', effort: 'high'),
    );
    await asked.future;
    await setReasoningEffortForModel(
      container.read,
      (await container.read(modelsProvider.future)).first,
      'low',
    );
    goOn.complete();

    final answer = await picked;
    check(answer.draft).isNotNull()['reasoning_effort'].equals('high');
    check(answer.reasoning.current).equals('high');
  });

  test("a new chat's options show the effort its draft sends, and the model's "
      'own where the draft says nothing', () async {
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        modelsProvider.overrideWith(_Models.new),
        apiServiceProvider.overrideWithValue(_home()),
      ],
    );
    addTearDown(container.dispose);
    await setReasoningEffortForModel(
      container.read,
      (await container.read(modelsProvider.future)).first,
      'low',
    );
    final models = ModelsService(container);
    for (final (model, draft, shown) in const [
      ('gpt-5', <String, dynamic>{'reasoning_effort': 'high'}, 'high'),
      ('gpt-5', <String, dynamic>{'reasoning_effort': null}, 'automatic'),
      ('gpt-5', <String, dynamic>{'temperature': 0.4}, 'low'),
      ('gpt-5', null, 'low'),
      ('two-minded', <String, dynamic>{'reasoning_effort': 'high'}, 'automatic'),
    ]) {
      final options = await models.options(
        ModelOptionsQuery(modelId: model, draft: draft),
      );
      check(because: '$model $draft', options.reasoning.current).equals(shown);
    }
  });

  test('a pick answers with the effort its own chat sends, though one made in '
      "another chat is the model's by then", () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    for (final id in ['chat-kiln', 'chat-glaze']) {
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: id,
              title: id,
              createdAt: 1,
              updatedAt: 1,
              bodySynced: const Value(true),
              rawExtra: const Value('{}'),
            ),
          );
    }
    final now = DateTime.utc(2026, 12, 25);
    final session = Object();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        modelsProvider.overrideWith(_Models.new),
        apiServiceProvider.overrideWithValue(_home()),
        appDatabaseProvider.overrideWithValue(db),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
        openWebUiChatSettingsAccessProvider.overrideWith(
          (ref) async => OpenWebUiChatSettingsAccess.all,
        ),
        loadConversationProvider.overrideWith(
          (ref, id) async => Conversation(
            id: id,
            title: id,
            createdAt: now,
            updatedAt: now,
            chatParams: await db.chatsDao.getChatParams(id) ?? const {},
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    // The first pick waits as it is about to be saved.
    final saving = Completer<void>();
    final goOn = Completer<void>();
    var reads = 0;
    final models = ModelsService(
      container,
      temporary: (
        read: (id) async {
          if (id == 'chat-kiln' && ++reads == 2) {
            saving.complete();
            await goOn.future;
          }
          return null;
        },
        change: <T>(id, change) => change(),
      ),
    );
    Future<ModelOptionsDto> pick(String chat, String effort) =>
        models.setReasoningEffort(
          SetReasoningEffort(modelId: 'gpt-5', effort: effort, chatId: chat),
        );

    final first = pick('chat-kiln', 'high');
    await saving.future;
    check((await pick('chat-glaze', 'low')).reasoning.current).equals('low');
    goOn.complete();

    check((await first).reasoning.current).equals('high');
    // Asked later, as a window does: the chat is read anew.
    await pumpEventQueue();
    final shown = await models.options(
      const ModelOptionsQuery(modelId: 'gpt-5', chatId: 'chat-kiln'),
    );
    check(shown.reasoning.current).equals('high');
  });
}
