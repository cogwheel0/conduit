import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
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
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A server that lists [models] at `/api/models`, and has nothing else.
class _Server extends ApiService implements HttpClientAdapter {
  _Server(this.models)
    : super(
        serverConfig: const ServerConfig(
          id: 'heron',
          name: 'Heron',
          url: 'https://heron.example.test',
        ),
        workerManager: WorkerManager(),
      ) {
    dio.httpClientAdapter = this;
  }

  final List<Map<String, dynamic>> models;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final listed = options.path.endsWith('/api/models');
    return ResponseBody.fromString(
      jsonEncode(listed ? {'data': models} : const <String, dynamic>{}),
      listed ? 200 : 404,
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
  for (final (name, entry, takesImages, marked) in [
    ('switched on, and no word from the provider', vision(true), true, true),
    ('not set', const <String, dynamic>{}, true, false),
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
    ),
    ('switched off', vision(false), false, false),
    (
      'switched off, though the provider says it sees',
      {...vision(false), 'architecture': seesImages},
      false,
      false,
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
          ], models: models);
        } on ComparisonAdmissionException catch (error) {
          check(error.reason)
              .equals(ComparisonAdmissionFailure.visionUnsupported);
          refused = error.modelIds;
        }
        check(refused).deepEquals(takesImages ? [] : ['asked']);
      },
    );
  }
}
