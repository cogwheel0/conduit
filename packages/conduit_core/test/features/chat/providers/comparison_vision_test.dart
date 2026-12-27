import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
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
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A server that lists [models] at `/api/models`, and has nothing else but the
/// account's settings, when there are any; [failing] at them.
class _Server extends ApiService implements HttpClientAdapter {
  _Server(this.models, {this.settings, this.failing = false})
    : super(
        serverConfig: const ServerConfig(
          id: 'heron',
          name: 'Heron',
          url: 'https://heron.example.test',
        ),
        workerManager: WorkerManager(),
        authToken: 'synthetic-session',
      ) {
    dio.httpClientAdapter = this;
  }

  final List<Map<String, dynamic>> models;
  final Map<String, dynamic>? settings;
  final bool failing;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body = options.path.endsWith('/api/models')
        ? {'data': models}
        : options.path.endsWith('/user/settings')
        ? settings
        : null;
    return ResponseBody.fromString(
      jsonEncode(body ?? const <String, dynamic>{}),
      failing
          ? 500
          : body == null
          ? 404
          : 200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _Models extends Models {
  _Models(this.listed);

  final List<Model> listed;

  @override
  Future<List<Model>> build() async => listed;
}

/// Leaves what is queued in the outbox.
class _NoDrain extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

void main() {
  late bool previousDontWarn;
  setUpAll(() {
    previousDontWarn = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousDontWarn,
  );

  const seesImages = {'modality': 'text+image->text'};
  Map<String, dynamic> vision(bool on) => {
    'info': {
      'meta': {
        'capabilities': {'vision': on},
      },
    },
  };

  // As Open WebUI reads it: `info.meta.capabilities.vision ?? true`.
  // [opened] is the model as the comparison's sheet opened with it.
  for (final (name, entry, takesImages, marked, opened) in [
    (
      'switched on, and no word from the provider',
      vision(true),
      true,
      true,
      null,
    ),
    ('not set', const <String, dynamic>{}, true, false, null),
    (
      'not among the capabilities set',
      const {
        'info': {
          'meta': {
            'capabilities': {'usage': true},
          },
        },
      },
      true,
      false,
      null,
    ),
    (
      'not set, though the provider says both that it sees and that not',
      const {
        'capabilities': {'vision': false},
        'architecture': seesImages,
      },
      true,
      true,
      null,
    ),
    ('switched off', vision(false), false, false, null),
    (
      'switched off, though the provider says it sees',
      {...vision(false), 'architecture': seesImages},
      false,
      false,
      null,
    ),
    (
      'switched off since the sheet opened',
      vision(false),
      false,
      false,
      vision(true),
    ),
    (
      'switched on since the sheet opened',
      vision(true),
      true,
      true,
      vision(false),
    ),
  ]) {
    test(
      'a comparison ${takesImages ? 'sends an image to' : 'refuses an '
                'image for'} a model whose vision is $name',
      () async {
        PreferencesStore.debugOverride(InMemoryKeyValueStore());
        addTearDown(PreferencesStore.debugReset);
        final db = AppDatabase(NativeDatabase.memory());
        final direct = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        addTearDown(direct.close);
        final server = _Server([
          {'id': 'asked', 'name': 'Asked', ...entry},
          {'id': 'other', 'name': 'Other', 'architecture': seesImages},
        ]);
        final models = await server.getModels();
        // The picker's mark; the other model has its provider's word alone.
        check(models.map(modelIsMarkedMultimodal)).deepEquals([marked, true]);
        final chosen = [
          Model.fromJson({'id': 'asked', 'name': 'Asked', ...opened ?? entry}),
          models.last,
        ];
        final container = ProviderContainer(
          overrides: [
            ...openWebUiStorageOpenOverrides(database: db),
            directLocalDatabaseProvider.overrideWithValue(direct),
            isAuthenticatedProvider2.overrideWithValue(true),
            reviewerModeProvider.overrideWithValue(false),
            currentUserProvider2.overrideWithValue(
              const User(
                id: 'me',
                username: 'ada',
                email: 'a@b.c',
                role: 'user',
              ),
            ),
            apiServiceProvider.overrideWithValue(server),
            socketServiceProvider.overrideWithValue(null),
            syncEngineProvider.overrideWith(_NoDrain.new),
            modelsProvider.overrideWith(() => _Models(models)),
            selectedModelProvider.overrideWithValue(models.first),
          ],
        );
        addTearDown(container.dispose);
        container.listen(chatMessagesProvider, (_, _) {});
        await container.read(modelsProvider.future);

        var refused = const <String>[];
        try {
          await durableCompareSend(container, 'Which bird?', const [
            'data:image/png;base64,iVBORw0KGgo=',
          ], models: chosen);
        } on ComparisonAdmissionException catch (error) {
          check(error.reason)
              .equals(ComparisonAdmissionFailure.visionUnsupported);
          refused = error.modelIds;
        }
        check(refused).deepEquals(takesImages ? [] : ['asked']);
      },
    );
  }

  test('who searches is named for the settings of the chat, the account and '
      'the server in use', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    const legacy = {'function_calling': 'legacy'};
    const native = {'function_calling': 'native'};
    const models = [
      Model(id: 'can', name: 'Can', capabilities: {'web_search': true}),
      Model(id: 'cannot', name: 'Cannot', capabilities: {'web_search': false}),
    ];
    for (final (why, account, server, pending, own, expected) in [
      ('nothing set', const <String, dynamic>{}, 'heron', null, null, ['can']),
      ('the account says Legacy', legacy, 'heron', null, null, <String>[]),
      ('the account is not read', null, 'heron', null, null, <String>[]),
      (
        "another server's version",
        const <String, dynamic>{},
        'wren',
        null,
        null,
        <String>[],
      ),
      (
        "the app's new chat says Native",
        legacy,
        'heron',
        native,
        null,
        ['can'],
      ),
      (
        "a window's new chat goes by its own",
        const <String, dynamic>{},
        'heron',
        native,
        legacy,
        <String>[],
      ),
    ]) {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          currentUserProvider2.overrideWithValue(
            const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
          ),
          apiServiceProvider.overrideWithValue(
            _Server(
              const [],
              settings: {
                'ui': {'params': account},
              },
              failing: account == null,
            ),
          ),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          socketServiceProvider.overrideWithValue(null),
          userPermissionsProvider.overrideWith((ref) async => const {}),
          modelsProvider.overrideWith(() => _Models(models)),
          backendConfigProvider.overrideWithBuild(
            (_, _) => BackendConfig(version: '0.14.2', serverId: server),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(modelsProvider.future);
      await container.read(backendConfigProvider.future);
      await container.read(userPermissionsProvider.future);
      if (pending != null) {
        container
            .read(pendingOpenWebUiChatSettingsProvider.notifier)
            .replace(pending);
      }
      final named = await comparisonFeaturesFor(
        container,
        models,
        chat: null,
        newChatParams: own,
      );
      check(because: why, named.webSearch).deepEquals(expected);
    }
  });

  test('a comparison takes the switches along that any of its models can '
      'use', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    Model model(String id, {required bool searches, required bool draws}) =>
        Model(
          id: id,
          name: id,
          capabilities: {'web_search': searches, 'image_generation': draws},
        );
    final neither = model('neither', searches: false, draws: false);
    final searches = model('searches', searches: true, draws: false);
    final draws = model('draws', searches: false, draws: true);
    for (final (chosen, on, webSearch, images) in [
      ([neither, searches], true, true, false),
      ([searches, neither], true, true, false),
      ([neither, draws], true, false, true),
      ([neither, neither], true, false, false),
      ([searches, draws], false, false, false),
    ]) {
      final db = AppDatabase(NativeDatabase.memory());
      final direct = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      addTearDown(direct.close);
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          directLocalDatabaseProvider.overrideWithValue(direct),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          currentUserProvider2.overrideWithValue(
            const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
          ),
          apiServiceProvider.overrideWithValue(_Server(const [])),
          socketServiceProvider.overrideWithValue(null),
          syncEngineProvider.overrideWith(_NoDrain.new),
          modelsProvider.overrideWith(
            () => _Models([neither, searches, draws]),
          ),
          selectedModelProvider.overrideWithValue(chosen.first),
          messagesOnTheirWayProvider.overrideWithValue(
            MessagesOnTheirWay(pause: (_) => Completer<void>().future),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.listen(chatMessagesProvider, (_, _) {});
      await container.read(modelsProvider.future);
      container.read(webSearchEnabledProvider.notifier).set(on);
      container.read(imageGenerationEnabledProvider.notifier).set(on);

      final sending = durableCompareSend(
        container,
        'Which bird?',
        null,
        models: chosen,
      );
      // The session doesn't end under it.
      check(container.read(messagesOnTheirWayProvider).sent).isNotNull();
      await sending;
      final op = (await db.select(db.outboxOps).get())
          .firstWhere((op) => op.kind == OutboxKind.requestCompletion.name);
      final payload = RequestCompletionPayload.fromJson(
        jsonDecode(op.payload) as Map<String, dynamic>,
      );
      check(
        because: '${[for (final model in chosen) model.id]}, on: $on',
        (payload.enableWebSearch, payload.enableImageGeneration),
      ).equals((webSearch, images));
    }
  });
}
