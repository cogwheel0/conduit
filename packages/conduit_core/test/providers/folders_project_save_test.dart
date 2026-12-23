import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();

  void rotate() => state = Object();
}

final _epochProvider = NotifierProvider<_Epoch, Object>(_Epoch.new);

class _CountingEngine extends SyncEngine {
  final drained = <AppDatabase>[];

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {
    drained.add(expectedDatabase);
  }
}

/// A real [ApiService] whose folder-by-id and file-info reads are answered
/// locally, with the server's own status for a file: 200, 404 or a failure.
class _DetailApi extends ApiService {
  _DetailApi()
    : super(
        serverConfig: _server,
        workerManager: WorkerManager(),
        authToken: 'session-a',
      );

  Map<String, dynamic>? detail;
  bool offline = false;
  Completer<void>? detailGate;
  final detailRequests = <ApiAuthSnapshot?>[];
  final fileStatus = <String, int>{};
  Completer<void>? fileGate;

  @override
  Future<Map<String, dynamic>?> getFolderById(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    detailRequests.add(authSnapshot);
    final answer = detail;
    await detailGate?.future;
    if (offline) {
      throw DioException(
        requestOptions: RequestOptions(path: '/api/v1/folders/$id'),
        type: DioExceptionType.connectionError,
      );
    }
    return answer;
  }

  /// While set, a folder delete waits for it before the server answers.
  Completer<void>? deleteGate;
  final deletedFolders = <String>[];

  @override
  Future<bool> deleteFolderRaw(
    String id, {
    bool deleteContents = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    deletedFolders.add('$id, contents $deleteContents');
    await deleteGate?.future;
    return true;
  }

  @override
  Future<void> deleteConversationMessage(
    String conversationId,
    String messageId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {}

  @override
  Future<Map<String, dynamic>> getFileInfo(
    String fileId, {
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async {
    await fileGate?.future;
    final status = fileStatus[fileId] ?? 200;
    if (status == 200) return <String, dynamic>{'id': fileId};
    final request = RequestOptions(path: '/api/v1/files/$fileId');
    throw DioException(
      requestOptions: request,
      response: Response<Object?>(requestOptions: request, statusCode: status),
    );
  }
}

/// Chat locks that say when a chat's lock has been asked for.
final class _ObservedLocks extends ConversationLocks {
  final _asks = <String, int>{};
  final _waiters = <(String, int), Completer<void>>{};

  /// Completes once [chatId]'s lock has been asked for [times] times.
  Future<void> askedFor(String chatId, int times) {
    if ((_asks[chatId] ?? 0) >= times) return Future<void>.value();
    return (_waiters[(chatId, times)] ??= Completer<void>()).future;
  }

  @override
  Future<T> runExclusive<T>(String chatId, Future<T> Function() action) {
    final times = _asks[chatId] = (_asks[chatId] ?? 0) + 1;
    _waiters.remove((chatId, times))?.complete();
    return super.runExclusive(chatId, action);
  }
}

final class _LoadedConversations extends Conversations {
  _LoadedConversations(this.loaded);

  final List<Conversation> loaded;

  @override
  Future<List<Conversation>> build() async => loaded;
}

final class _Transcript extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];

  @override
  void setMessages(List<ChatMessage> messages) => state = messages;

  @override
  void cancelActiveMessageStream() {}
}

/// Marks a folder answer that has no `data` key at all.
const _absent = Object();

const _server = ServerConfig(
  id: 'server-a',
  name: 'Server A',
  url: 'https://server-a.example.test',
);

void main() {
  late AppDatabase db;
  late _DetailApi api;
  late _CountingEngine engine;
  late ProviderContainer container;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    api = _DetailApi();
    engine = _CountingEngine();
    PreferencesStore.debugReset();
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    await db.foldersDao.replaceServerFolders([
      {
        'id': 'p',
        'name': 'Project',
        'created_at': 1,
        'updated_at': 2,
        'data': {'system_prompt': 'Be brief'},
      },
      {
        'id': 'shared',
        'name': 'Shared',
        'created_at': 1,
        'updated_at': 2,
        'shared': true,
        'permission': 'write',
        'data': {'system_prompt': 'Be brief'},
      },
    ]);
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('session-a'),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
        activeServerProvider.overrideWith((ref) async => _server),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_epochProvider),
        ),
        syncEngineProvider.overrideWith(() => engine),
      ],
    );
    container.listen(activeServerProvider, (_, _) {});
    await container.read(activeServerProvider.future);
  });

  tearDown(() async {
    container.dispose();
    api.dispose();
    await db.close();
    PreferencesStore.debugReset();
  });

  Future<Map<String, dynamic>> storedData() async =>
      (jsonDecode((await db.foldersDao.getFolder('p'))!.rawExtra)
              as Map<String, dynamic>)['data']
          as Map<String, dynamic>;

  Matcher ownerChanged = isA<FolderProjectWriteException>().having(
    (error) => error.reason,
    'reason',
    FolderProjectWriteFailure.ownerChanged,
  );

  test('saves under the folder lock and asks for a drain', () async {
    final folders = container.read(foldersProvider.notifier);
    final owner = folders.captureProjectOwner()!;

    await folders.saveProjectDefaults(owner, 'p', modelIds: ['m-a']);

    check(await storedData()).deepEquals({
      'system_prompt': 'Be brief',
      'model_ids': ['m-a'],
    });
    check(engine.drained).length.equals(1);
  });

  test('clearing every default model saves null, not an empty list', () async {
    final folders = container.read(foldersProvider.notifier);
    final owner = folders.captureProjectOwner()!;
    await folders.saveProjectDefaults(owner, 'p', modelIds: ['m-a']);

    await folders.saveProjectDefaults(owner, 'p', modelIds: const <Object?>[]);

    // The web client treats a stored empty list as "select no model", but a
    // null as "no default", so null is what an emptied list is saved as.
    final data = await storedData();
    check(data.containsKey('model_ids')).isTrue();
    check(data['model_ids']).isNull();
    final queued = (await db.outboxDao.pendingForChat('p')).single;
    check((jsonDecode(queued.payload) as Map<String, dynamic>)['data'])
        .isA<Map<String, dynamic>>()
        .deepEquals({'model_ids': null});
  });

  test('an account that changed before Save writes nothing', () async {
    final folders = container.read(foldersProvider.notifier);
    final owner = folders.captureProjectOwner()!;

    container.read(_epochProvider.notifier).rotate();

    await expectLater(
      folders.saveProjectDefaults(owner, 'p', modelIds: ['m-a']),
      throwsA(ownerChanged),
    );
    check(await db.outboxDao.pendingForChat('p')).isEmpty();
    check(engine.drained).isEmpty();
  });

  test(
    'an account that changed while Save waited for the lock writes nothing',
    () async {
      final folders = container.read(foldersProvider.notifier);
      final owner = folders.captureProjectOwner()!;

      // Another operation holds the folder; Save queues behind it, and the
      // account changes in that window, after Save's first check has passed.
      final release = Completer<void>();
      final holder = container
          .read(folderLocksProvider)
          .runExclusive('p', () => release.future);
      final save = folders.saveProjectDefaults(owner, 'p', modelIds: ['m-a']);
      final outcome = expectLater(save, throwsA(ownerChanged));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      container.read(_epochProvider.notifier).rotate();
      release.complete();
      await holder;
      await outcome;

      check(await storedData()).deepEquals({'system_prompt': 'Be brief'});
      check(await db.outboxDao.pendingForChat('p')).isEmpty();
      check(engine.drained).isEmpty();
    },
  );

  test(
    'the server copy is not offered over edits this device has not sent',
    () async {
      final folders = container.read(foldersProvider.notifier);
      final owner = folders.captureProjectOwner()!;
      await folders.saveProjectDefaults(owner, 'p', modelIds: ['m-offline']);

      // The row is dirty now, so no request is made and nothing replaces it.
      check(await folders.loadProjectDetail(owner, 'p')).isNull();
    },
  );

  // The real GET /folders/{id}: write_access and access_grants, and none of the
  // shared listing's own `shared` / `permission`.
  Map<String, dynamic> detail({required bool writeAccess}) => {
    'id': 'shared',
    'name': 'Shared',
    'user_id': 'someone-else',
    'created_at': 1,
    'updated_at': 3,
    'data': {'system_prompt': 'Changed on the server'},
    'access_grants': [
      {
        'principal_type': 'user',
        'principal_id': 'me',
        'permission': writeAccess ? 'write' : 'read',
      },
    ],
    'write_access': writeAccess,
  };

  Future<Map<String, dynamic>> sharedData() async =>
      (jsonDecode((await db.foldersDao.getFolder('shared'))!.rawExtra)
              as Map<String, dynamic>)['data']
          as Map<String, dynamic>;

  test('a server verdict of no write access refuses a save a cached write '
      'grant would have allowed', () async {
    final folders = container.read(foldersProvider.notifier);
    final owner = folders.captureProjectOwner()!;
    api.detail = detail(writeAccess: false);

    final loaded = await folders.loadProjectDetail(owner, 'shared');
    check(loaded).isNotNull();

    await expectLater(
      folders.saveProjectDefaults(owner, 'shared', modelIds: ['m-a']),
      throwsA(
        isA<FolderProjectWriteException>().having(
          (error) => error.reason,
          'reason',
          FolderProjectWriteFailure.readOnly,
        ),
      ),
    );
    check(await db.outboxDao.pendingForChat('shared')).isEmpty();
    check(engine.drained).isEmpty();
  });

  test(
    'the verdict is kept when this device has unsent edits, and they stay',
    () async {
      final folders = container.read(foldersProvider.notifier);
      final owner = folders.captureProjectOwner()!;
      await folders.saveProjectDefaults(owner, 'shared', modelIds: ['m-mine']);
      api.detail = detail(writeAccess: false);

      // The unsent edit still wins over the server copy in the form...
      check(await folders.loadProjectDetail(owner, 'shared')).isNull();

      // ...is not overwritten by it, and no further edit is admitted.
      check(await sharedData()).deepEquals({
        'system_prompt': 'Be brief',
        'model_ids': ['m-mine'],
      });
      await expectLater(
        folders.saveProjectDefaults(owner, 'shared', modelIds: ['m-other']),
        throwsA(isA<FolderProjectWriteException>()),
      );
      check(await db.outboxDao.pendingForChat('shared')).length.equals(1);
    },
  );

  test(
    'a detail that allows writing leaves the cached grant as it was',
    () async {
      final folders = container.read(foldersProvider.notifier);
      final owner = folders.captureProjectOwner()!;
      api.detail = detail(writeAccess: true);

      await folders.loadProjectDetail(owner, 'shared');
      await folders.saveProjectDefaults(owner, 'shared', modelIds: ['m-a']);

      check((await sharedData())['model_ids'])
          .isA<List<dynamic>>()
          .deepEquals(['m-a']);
    },
  );

  // What a new draft starts from. The list the server sends has no `data`, so
  // this is read from the folder itself, as the account that asked.
  group('the project data of a folder for a new draft', () {
    Map<String, dynamic> answer(String id, {Object? data = _absent}) => {
      'id': id,
      'name': id,
      'created_at': 1,
      'updated_at': 3,
      if (data != _absent) 'data': data,
    };

    test('a folder only just listed takes the saved models and the account '
        'that asked made the request', () async {
      await db.foldersDao.upsertServerFolder({
        'id': 'lean',
        'name': 'lean',
        'created_at': 1,
        'updated_at': 2,
        'meta': null,
      });
      final folders = container.read(foldersProvider.notifier);
      final owner = folders.captureProjectOwner()!;
      api.detail = answer(
        'lean',
        data: {
          'system_prompt': 'Be brief',
          'model_ids': ['m-a', 'm-b'],
        },
      );

      final folder = await folders.refreshProjectData(owner, 'lean');

      check(folder!.projectModelIds).deepEquals(['m-a', 'm-b']);
      check(api.detailRequests.single).isNotNull();
      final stored = jsonDecode(
        (await db.foldersDao.getFolder('lean'))!.rawExtra,
      ) as Map<String, dynamic>;
      check(stored['data']).isA<Map<String, dynamic>>().deepEquals({
        'system_prompt': 'Be brief',
        'model_ids': ['m-a', 'm-b'],
      });
      check((await db.foldersDao.getFolder('lean'))!.dirty).isFalse();
    });

    test('defaults changed or cleared in another client replace the cached '
        'ones, and a shared folder keeps its grant', () async {
      final folders = container.read(foldersProvider.notifier);
      final owner = folders.captureProjectOwner()!;

      api.detail = answer(
        'shared',
        data: {
          'system_prompt': 'Changed on the server',
          'model_ids': ['m-b'],
        },
      );
      final changed = await folders.refreshProjectData(owner, 'shared');
      check(changed!.projectModelIds).deepEquals(['m-b']);
      check(changed.shared).isTrue();
      check(changed.permission).equals('write');

      api.detail = answer(
        'shared',
        data: {'system_prompt': 'Changed on the server', 'model_ids': null},
      );
      check(
        (await folders.refreshProjectData(owner, 'shared'))!.projectModelIds,
      ).isEmpty();

      // data: null is the server clearing everything; an answer with no data
      // key at all is not.
      api.detail = answer('shared', data: null);
      final cleared = await folders.refreshProjectData(owner, 'shared');
      check(cleared!.data).isNull();
      check(cleared.canWrite).isTrue();

      await db.foldersDao.upsertServerFolder({
        'id': 'shared',
        'name': 'Shared',
        'created_at': 1,
        'updated_at': 3,
        'shared': true,
        'permission': 'write',
        'data': {
          'model_ids': ['m-kept'],
        },
      });
      api.detail = answer('shared');
      final unchanged = await folders.refreshProjectData(owner, 'shared');
      check(unchanged!.projectModelIds).deepEquals(['m-kept']);
    });

    test('a failed read leaves the cached defaults as the answer', () async {
      await db.foldersDao.upsertServerFolder({
        'id': 'p',
        'name': 'Project',
        'created_at': 1,
        'updated_at': 2,
        'data': {
          'model_ids': ['m-cached'],
        },
      });
      final folders = container.read(foldersProvider.notifier);
      final owner = folders.captureProjectOwner()!;
      api
        ..detail = answer('p', data: null)
        ..offline = true;

      final folder = await folders.refreshProjectData(owner, 'p');

      check(folder!.projectModelIds).deepEquals(['m-cached']);
      check((await storedData())['model_ids'])
          .isA<List<dynamic>>()
          .deepEquals(['m-cached']);
    });

    test(
      'an edit saved while the read was out is not overwritten by it',
      () async {
        final folders = container.read(foldersProvider.notifier);
        final owner = folders.captureProjectOwner()!;
        api
          ..detail = answer(
            'p',
            data: {
              'model_ids': ['m-server'],
            },
          )
          ..detailGate = Completer<void>();

        final read = folders.refreshProjectData(owner, 'p');
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await folders.saveProjectDefaults(owner, 'p', modelIds: ['m-mine']);
        api.detailGate!.complete();
        final folder = await read;

        check(folder!.projectModelIds).deepEquals(['m-mine']);
        check((await storedData())['model_ids'])
            .isA<List<dynamic>>()
            .deepEquals(['m-mine']);
        check(await db.outboxDao.pendingForChat('p')).length.equals(1);
      },
    );

    test(
      'a read of an account that has since changed stores nothing',
      () async {
        final folders = container.read(foldersProvider.notifier);
        final owner = folders.captureProjectOwner()!;
        api
          ..detail = answer(
            'p',
            data: {
              'model_ids': ['m-server'],
            },
          )
          ..detailGate = Completer<void>();

        final read = folders.refreshProjectData(owner, 'p');
        final outcome = expectLater(read, throwsA(ownerChanged));
        await Future<void>.delayed(const Duration(milliseconds: 10));
        container.read(_epochProvider.notifier).rotate();
        api.detailGate!.complete();
        await outcome;

        check((await storedData()).containsKey('model_ids')).isFalse();
      },
    );
  });

  group('a saved file', () {
    test('is gone only when the server says it is not found', () async {
      final folders = container.read(foldersProvider.notifier);
      final owner = folders.captureProjectOwner()!;
      api.fileStatus
        ..['gone'] = 404
        ..['broken'] = 500
        ..['denied'] = 401;

      check(await folders.projectFileExists(owner, 'here')).equals(true);
      check(await folders.projectFileExists(owner, 'gone')).equals(false);
      // A failure says nothing about whether the file exists.
      check(await folders.projectFileExists(owner, 'broken')).isNull();
      check(await folders.projectFileExists(owner, 'denied')).isNull();
    });

    test('is not judged by an answer that outlives the account', () async {
      final folders = container.read(foldersProvider.notifier);
      final owner = folders.captureProjectOwner()!;
      api.fileStatus['gone'] = 404;
      api.fileGate = Completer<void>();

      final answer = folders.projectFileExists(owner, 'gone');
      container.read(_epochProvider.notifier).rotate();
      api.fileGate!.complete();

      check(await answer).isNull();
      // And a sheet that starts under the old account asks nothing at all.
      check(await folders.projectFileExists(owner, 'gone')).isNull();
    });
  });

  group('opening or closing a folder', () {
    test('is queued for the signed-in account and drained', () async {
      await container
          .read(foldersProvider.notifier)
          .saveFolderExpanded('p', true);

      final op = (await db.outboxDao.pendingForChat('p')).single;
      check(
        (jsonDecode(op.payload) as Map<String, dynamic>)['isExpanded'],
      ).equals(true);
      check(engine.drained).deepEquals([db]);
    });

    test('a folder shared with this account is neither queued nor drained',
        () async {
      await container
          .read(foldersProvider.notifier)
          .saveFolderExpanded('shared', true);

      check(await db.outboxDao.pendingForChat('shared')).isEmpty();
      check(engine.drained).isEmpty();
    });

    // A send holds the folder lock until its request ends; a tap made then
    // waited behind it, and was lost if the app was closed meanwhile.
    test('is saved at once while a send holds the folder lock', () async {
      final sending = Completer<void>();
      final held = container
          .read(folderLocksProvider)
          .runExclusive('p', () => sending.future);
      addTearDown(() async {
        if (!sending.isCompleted) sending.complete();
        await held;
      });

      await container
          .read(foldersProvider.notifier)
          .saveFolderExpanded('p', false)
          .timeout(const Duration(seconds: 2));

      check(await db.outboxDao.pendingForChat('p')).length.equals(1);
    });

    // Opening a folder marked its row as having unsent edits, which skips the
    // read of its project, so a chat started there took the default model.
    test('leaves its project to load before it is sent', () async {
      final folders = container.read(foldersProvider.notifier);
      await folders.saveFolderExpanded('p', true);
      api.detail = {
        'id': 'p',
        'name': 'Project',
        'created_at': 1,
        'updated_at': 3,
        'data': {
          'system_prompt': 'Be brief',
          'model_ids': ['m-a'],
        },
      };

      final folder = await folders.refreshProjectData(
        folders.captureProjectOwner()!,
        'p',
      );

      check(folder!.projectModelIds).deepEquals(['m-a']);
      check(folder.isExpanded).isTrue();
    });
  });

  // Open WebUI moves a deleted folder's chats out without touching their
  // `updated_at`, so no pull rewrites them; a chat left naming the folder
  // would be moved back into it by its next push.
  test('a folder deleted with its contents kept leaves this device with its '
      'subfolders, and every chat in them leaves the folder', () async {
    await db.foldersDao.upsertServerFolder({
      'id': 'child',
      'name': 'Child',
      'parent_id': 'p',
      'created_at': 1,
      'updated_at': 2,
    });
    for (final (id, folderId) in [
      ('in-p', 'p'),
      ('in-child', 'child'),
      ('in-shared', 'shared'),
    ]) {
      await db.chatsDao.upsertEnvelopeStub(
        id: id,
        title: id,
        createdAt: 1,
        updatedAt: 2,
        folderId: Value(folderId),
      );
    }
    final folders = container.read(foldersProvider.notifier);
    await container.read(foldersProvider.future);

    await folders.deleteFolderKeepingContents('p');

    check((await container.read(foldersProvider.future)).map((f) => f.id))
        .deepEquals(['shared']);
    check(await db.foldersDao.getFolder('p')).isNull();
    check(await db.foldersDao.getFolder('child')).isNull();
    final folderOf = {
      for (final id in ['in-p', 'in-child', 'in-shared'])
        id: (await db.chatsDao.getChat(id))!.folderId,
    };
    check(folderOf)
        .deepEquals({'in-p': null, 'in-child': null, 'in-shared': 'shared'});
  });

  test('a chat moved here into a folder deleted here since does not go back '
      'to it as a copy read in between lands', () async {
    await db.chatsDao.upsertEnvelopeStub(
      id: 'kite',
      title: 'Kite',
      createdAt: 1,
      updatedAt: 2,
      folderId: const Value('p'),
    );
    db.chatsDao.noteFolderSetHere('kite', 'p');
    final readAt = db.chatsDao.beginServerRead();
    final folders = container.read(foldersProvider.notifier);
    await container.read(foldersProvider.future);

    await folders.deleteFolderKeepingContents('p');
    await db.chatsDao.mergeServerChat(
      server: const ChatRows(
        chat: ChatRowData(
          id: 'kite',
          title: 'Kite',
          folderId: 'p',
          createdAt: 1,
          updatedAt: 2,
        ),
        blobHadTitle: true,
        blobHadHistory: false,
      ),
      readAt: readAt,
    );

    check((await db.chatsDao.getChat('kite'))!.folderId).isNull();
  });

  group('a server copy read before folder p was deleted here', () {
    ChatRows copyIn(String folderId) => ChatRows(
      chat: ChatRowData(
        id: 'kite',
        title: 'Kite',
        folderId: folderId,
        createdAt: 1,
        updatedAt: 2,
      ),
      blobHadTitle: true,
      blobHadHistory: false,
    );
    Future<void> hold(String? folderId) => db.chatsDao.upsertEnvelopeStub(
      id: 'kite',
      title: 'Kite',
      createdAt: 1,
      updatedAt: 1,
      folderId: Value(folderId),
    );

    for (final (name, before, land) in [
      (
        'of a chat not held here',
        () async {},
        (int readAt) =>
            db.chatsDao.mergeServerChat(server: copyIn('p'), readAt: readAt),
      ),
      (
        'of a chat not held here, moved into the folder here',
        () async => db.chatsDao.noteFolderSetHere('kite', 'p'),
        (int readAt) =>
            db.chatsDao.mergeServerChat(server: copyIn('other'), readAt: 0),
      ),
      (
        'of a chat held here outside it',
        () => hold(null),
        (int readAt) =>
            db.chatsDao.mergeServerChat(server: copyIn('p'), readAt: readAt),
      ),
      (
        'for its pin',
        () => hold(null),
        (int readAt) => db.chatsDao.applyServerPinAndArchive(
          'kite',
          pinned: true,
          folderId: const Value('p'),
        ),
      ),
      ('for the list', () async {}, (int readAt) => hold('p')),
    ]) {
      test('$name does not bring the folder back', () async {
        await before();
        final readAt = db.chatsDao.beginServerRead();
        final folders = container.read(foldersProvider.notifier);
        await container.read(foldersProvider.future);
        await folders.deleteFolderKeepingContents('p');

        await land(readAt);

        check(await db.chatsDao.getChat('kite'))
            .isNotNull()
            .has((chat) => chat.folderId, 'folderId')
            .isNull();
      });
    }

    const listed = [
      {'id': 'p', 'name': 'Project', 'created_at': 1, 'updated_at': 2},
      {'id': 'shared', 'name': 'Shared', 'created_at': 1, 'updated_at': 2},
    ];

    test('with the folders does not bring it back, and one read after it does: '
        'the server still has it', () async {
      final before = await db.foldersDao.beforePull();
      final folders = container.read(foldersProvider.notifier);
      await container.read(foldersProvider.future);
      await folders.deleteFolderKeepingContents('p');

      await db.foldersDao.replaceServerFolders(listed, before: before);
      check(await db.foldersDao.getFolder('p')).isNull();
      check(await db.foldersDao.getFolder('shared')).isNotNull();

      final after = await db.foldersDao.beforePull();
      await db.foldersDao.replaceServerFolders(listed, before: after);
      check(await db.foldersDao.getFolder('p')).isNotNull();
      // Its chats show in it again too.
      await db.chatsDao.mergeServerChat(server: copyIn('p'));
      check((await db.chatsDao.getChat('kite'))!.folderId).equals('p');
    });

    test('with a folder made and deleted here since does not bring it back',
        () async {
      await db.foldersDao.hardDelete('p');
      final before = await db.foldersDao.beforePull();
      await db.foldersDao.upsertServerFolder(listed.first);
      container.invalidate(foldersProvider);
      final folders = container.read(foldersProvider.notifier);
      await container.read(foldersProvider.future);
      await folders.deleteFolderKeepingContents('p');

      await db.foldersDao.replaceServerFolders(listed, before: before);
      check(await db.foldersDao.getFolder('p')).isNull();
      await db.chatsDao.mergeServerChat(server: copyIn('p'));
      check((await db.chatsDao.getChat('kite'))!.folderId).isNull();
    });

    // A subfolder moved elsewhere on another device outlives its parent here.
    test('puts its chats back once a later list still has the folder, but for '
        'one moved since', () async {
      Future<void> holdIn(String id, String? folderId) =>
          db.chatsDao.upsertEnvelopeStub(
            id: id,
            title: id,
            createdAt: 1,
            updatedAt: 1,
            folderId: Value(folderId),
          );
      await holdIn('held', 'p');
      await holdIn('moved', 'p');
      final folders = container.read(foldersProvider.notifier);
      await container.read(foldersProvider.future);
      await folders.deleteFolderKeepingContents('p');
      // Read before the new list of folders arrives.
      await db.chatsDao.mergeServerChat(server: copyIn('p'));
      check((await db.chatsDao.getChat('kite'))!.folderId).isNull();
      await holdIn('moved', 'shared');

      await db.foldersDao.replaceServerFolders(
        listed,
        before: await db.foldersDao.beforePull(),
      );

      check({
        for (final id in ['kite', 'held', 'moved'])
          id: (await db.chatsDao.getChat(id))!.folderId,
      }).deepEquals({'kite': 'p', 'held': 'p', 'moved': 'shared'});
    });

    test('is taken as it is when the server refused to delete the folder',
        () async {
      final before = await db.foldersDao.beforePull();
      final folders = container.read(foldersProvider.notifier);
      await container.read(foldersProvider.future);
      api.deleteGate = Completer<void>()..completeError(StateError('refused'));
      await check(folders.deleteFolderKeepingContents('p')).throws<StateError>();

      await db.foldersDao.replaceServerFolders(listed, before: before);
      await db.chatsDao.mergeServerChat(server: copyIn('p'));

      check(await db.foldersDao.getFolder('p')).isNotNull();
      check((await db.chatsDao.getChat('kite'))!.folderId).equals('p');
    });

    test('leaves a chat in another folder there', () async {
      final folders = container.read(foldersProvider.notifier);
      await container.read(foldersProvider.future);
      await folders.deleteFolderKeepingContents('p');

      await db.chatsDao.mergeServerChat(server: copyIn('shared'));

      check((await db.chatsDao.getChat('kite'))!.folderId).equals('shared');
    });
  });

  // A message action in the chat on screen writes its copy of the chat back
  // to the list and the database: a copy still naming the deleted folder
  // would file the chat there again, and its next push would move it back.
  test('a chat open in a deleted folder is out of it for the message actions '
      'that follow', () async {
    await db.chatsDao.upsertEnvelopeStub(
      id: 'open',
      title: 'Open',
      createdAt: 1,
      updatedAt: 2,
      folderId: const Value('p'),
    );
    final messages = <ChatMessage>[
      ChatMessage(
        id: 'u1',
        role: 'user',
        content: 'A question',
        timestamp: DateTime.utc(2026, 12, 1),
        metadata: const {
          'childrenIds': ['a1'],
        },
      ),
      ChatMessage(
        id: 'a1',
        role: 'assistant',
        content: 'An answer',
        timestamp: DateTime.utc(2026, 12, 1),
        metadata: const {'parentId': 'u1', 'childrenIds': <String>[]},
      ),
    ];
    final open = withChatStorageProvenance(
      Conversation(
        id: 'open',
        title: 'Open',
        createdAt: DateTime.utc(2026, 12, 1),
        updatedAt: DateTime.utc(2026, 12, 1),
        folderId: 'p',
        messages: messages,
      ),
      ChatStorageKind.openWebUi,
    );
    final chat = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(() => _LoadedConversations([open])),
        chatMessagesProvider.overrideWith(_Transcript.new),
      ],
    );
    addTearDown(chat.dispose);
    await chat.read(conversationsProvider.future);
    await chat.read(foldersProvider.future);
    chat.read(activeConversationProvider.notifier).set(open);
    chat.read(chatMessagesProvider.notifier).setMessages(messages);

    await chat.read(foldersProvider.notifier).deleteFolderKeepingContents('p');
    await deleteChatMessageGroup(chat, ['a1']);
    // The list writes its envelope under the chat's lock; once the lock is
    // free again, that write has landed.
    await chat.read(chatLocksProvider).runExclusive('open', () async {});

    check((await db.chatsDao.getChat('open'))!.folderId).isNull();
    check(await db.outboxDao.activeForChat('open')).isEmpty();
    check(chat.read(activeConversationProvider)?.folderId).isNull();
  });

  group('a folder deleted with its contents kept', () {
    Future<void> seedTree() async {
      await db.foldersDao.upsertServerFolder({
        'id': 'child',
        'name': 'Child',
        'parent_id': 'p',
        'created_at': 1,
        'updated_at': 2,
      });
      for (final (id, folderId) in [
        ('x', 'p'),
        ('y', 'p'),
        ('in-child', 'child'),
      ]) {
        await db.chatsDao.upsertEnvelopeStub(
          id: id,
          title: id,
          createdAt: 1,
          updatedAt: 2,
          folderId: Value(folderId),
        );
      }
    }

    Future<void> deleteP(Folders folders) =>
        folders.deleteFolderKeepingContents('p');

    Future<String?> folderOf(String chatId) async =>
        (await db.chatsDao.getChat(chatId))!.folderId;

    test('a pull that drops the subfolders while the delete is out leaves '
        'their chats out of the folder too', () async {
      await seedTree();
      final folders = container.read(foldersProvider.notifier);
      await container.read(foldersProvider.future);
      final gate = api.deleteGate = Completer<void>();

      final deleting = deleteP(folders);
      // A pull lands while the request is out: the server lists neither.
      folders
        ..removeFolderFromRemote('child')
        ..removeFolderFromRemote('p');
      gate.complete();
      await deleting;

      check(await folderOf('in-child')).isNull();
      check(await folderOf('x')).isNull();
    });

    test('a chat moved elsewhere while the cleanup waits for it stays where '
        'it was moved', () async {
      await seedTree();
      final locks = _ObservedLocks();
      final chat = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          apiServiceProvider.overrideWithValue(api),
          isAuthenticatedProvider2.overrideWithValue(true),
          syncEngineProvider.overrideWith(() => engine),
          chatLocksProvider.overrideWithValue(locks),
        ],
      );
      addTearDown(chat.dispose);
      await chat.read(foldersProvider.future);
      final moved = Completer<void>();
      // The person moves y into another folder; its write waits for y's
      // lock, which the cleanup asks for meanwhile.
      final moving = locks.runExclusive('y', () async {
        await moved.future;
        await db.chatsDao.updateEnvelope('y', folderId: const Value('shared'));
      });

      final deleting = deleteP(chat.read(foldersProvider.notifier));
      await locks.askedFor('y', 2);
      moved.complete();
      await moving;
      await deleting;

      check(await folderOf('y')).equals('shared');
      check(await folderOf('x')).isNull();
    });
  });
}
