import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/request_completion_runner_provider.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _model = Model(id: 'model-1', name: 'Model 1');
const _other = Model(id: 'model-2', name: 'Model 2');

class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [_model, _other];
}

/// Every request made outside the outbox, which reaches nothing.
class _NoConnection implements HttpClientAdapter {
  final asked = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add(options.path);
    throw DioException.connectionError(
      requestOptions: options,
      reason: 'offline',
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Notes the answers the outbox asks for, and the chat it asks them in.
class _Runner implements RequestCompletionRunner {
  final asked = <({String chat, String answer})>[];

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async => asked.add((
    chat: chatId,
    answer: RequestCompletionPayload.fromJson(payload).assistantMessageId,
  ));
}

class _Client extends FakeSyncApiClient {
  _Client(super.server);

  /// Holds back a chat's creation while set; [creating] says it was asked.
  Completer<void>? holdCreate;
  final creating = Completer<void>();

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) async {
    if (!creating.isCompleted) creating.complete();
    await holdCreate?.future;
    return super.createChat(chatBlob, folderId: folderId);
  }
}

class _App {
  _App(this.db, AppDatabase device, _Client client, {required bool online}) {
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'heron',
        name: 'Heron',
        url: 'https://heron.example.test',
      ),
      workerManager: WorkerManager(),
    );
    api.dio.httpClientAdapter = web;
    api.dio.interceptors.clear();
    final session = Object();
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        directLocalDatabaseProvider.overrideWithValue(device),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(
          const User(
            id: FakeOpenWebUiServer.userId,
            username: 'ada',
            email: 'ada@example.test',
            role: 'user',
          ),
        ),
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWithValue(_model),
        modelsProvider.overrideWith(_Models.new),
        syncApiClientProvider.overrideWithValue(client),
        isOnlineProvider.overrideWith((ref) => online),
        openWebUiAuthSessionEpochProvider.overrideWithValue(session),
        requestCompletionRunnerProvider.overrideWithValue(runner),
      ],
    );
    container
      ..listen(syncEngineProvider, (_, _) {})
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(activeConversationProvider, (_, _) {});
    // As the app does: the open chat takes its server id in place.
    engine.remapEvents.listen(
      (event) => applyChatRemapToActiveConversation(container, event),
    );
  }

  final AppDatabase db;
  final web = _NoConnection();
  final runner = _Runner();
  late final ProviderContainer container;

  SyncEngine get engine => container.read(syncEngineProvider.notifier);
}

void main() {
  late bool previousWarning;
  setUpAll(() {
    previousWarning = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousWarning,
  );

  late AppDatabase db;
  late AppDatabase device;
  late FakeOpenWebUiServer server;
  late _Client client;

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    db = AppDatabase(NativeDatabase.memory());
    device = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    client = _Client(server);
  });
  tearDown(() async {
    PreferencesStore.debugReset();
    await db.close();
    await device.close();
  });

  _App start({required bool online}) {
    final app = _App(db, device, client, online: online);
    addTearDown(app.container.dispose);
    return app;
  }

  Future<List<String>> asked(String chatId) async => [
    for (final row in await db.messagesDao.getForChat(chatId))
      if (row.role == 'user') row.content,
  ];

  List<String> onServer(String chatId) {
    final chat = server.getChatById(chatId)!['chat'] as Map;
    final messages = (chat['history'] as Map)['messages'] as Map;
    return [
      for (final message in messages.values.cast<Map>())
        if (message['role'] == 'user') message['content'] as String,
    ];
  }

  test(
    'messages written offline in a new chat, before and after a restart, are '
    'kept and all sent once the device is back online',
    () async {
      var app = start(online: false);
      await durableSend(app.container, 'Any herons?', null);
      final localId = app.container.read(activeConversationProvider)!.id;
      check(localId).startsWith('local:');

      await durableSend(app.container, 'And egrets?', null);
      check(await asked(localId)).deepEquals(['Any herons?', 'And egrets?']);

      app.container.dispose();
      app = start(online: false);
      app.container
          .read(activeConversationProvider.notifier)
          .set(
            await app.container.read(loadConversationProvider(localId).future),
          );
      await durableSend(app.container, 'And storks?', null);
      check(app.web.asked).not((it) => it.contains('/api/chat/completions'));

      app.container.dispose();
      app = start(online: true);
      await app.engine.drainNow();

      const questions = ['Any herons?', 'And egrets?', 'And storks?'];
      final chatId = (await db.syncMetaDao.getChatRemapTarget(localId))!;
      check(onServer(chatId)).unorderedEquals(questions);
      final answers = [
        for (final row in await db.messagesDao.getForChat(chatId))
          if (row.role == 'assistant') row.id,
      ];
      check(answers).length.equals(questions.length);
      check(app.runner.asked).deepEquals([
        for (final answer in answers) (chat: chatId, answer: answer),
      ]);
    },
  );

  test(
    'a message after a comparison that started a chat offline is kept',
    () async {
      final app = start(online: false);
      await app.container.read(modelsProvider.future);
      await durableCompareSend(
        app.container,
        'Any herons?',
        null,
        models: const [_model, _other],
      );
      final localId = app.container.read(activeConversationProvider)!.id;

      await durableSend(app.container, 'And egrets?', null);
      check(await asked(localId)).deepEquals(['Any herons?', 'And egrets?']);
    },
  );

  test('a second message sent while its chat is being created goes to the chat '
      'the server made', () async {
    client.holdCreate = Completer<void>();
    final app = start(online: true);
    final first = durableSend(app.container, 'Any herons?', null);
    await client.creating.future;
    final second = durableSend(app.container, 'And egrets?', null);
    await pumpEventQueue();
    client.holdCreate!.complete();
    await Future.wait([first, second]);
    await app.engine.drainNow();

    final chatId = app.container.read(activeConversationProvider)!.id;
    check(isTemporaryChat(chatId)).isFalse();
    check(await asked(chatId)).deepEquals(['Any herons?', 'And egrets?']);
    check(onServer(chatId)).unorderedEquals(['Any herons?', 'And egrets?']);
    check(app.runner.asked.map((ask) => ask.chat)).deepEquals([chatId, chatId]);
  });
}
