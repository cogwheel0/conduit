import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart'
    show folderFromRow;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/navigation/providers/drawer_section_notifiers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'server-a',
  name: 'Server A',
  url: 'https://server-a.example.test',
);

/// The folder routes, answered by [server] and recorded.
final class _ServerApi extends ApiService {
  _ServerApi(this.server)
    : super(serverConfig: _server, workerManager: WorkerManager());

  final FakeOpenWebUiServer server;
  final calls = <String>[];

  /// Completes when a rename or move has been sent.
  Completer<void> sent = Completer<void>();

  /// While set, a rename or move waits for it before the server answers.
  Completer<void>? hold;

  /// While set, what the server says to a create, a rename or a move, with 400.
  String? refusal;

  void _refuse() {
    final said = refusal;
    if (said == null) return;
    final request = RequestOptions(path: '/api/v1/folders/');
    throw DioException.badResponse(
      statusCode: 400,
      requestOptions: request,
      response: Response<Object?>(
        requestOptions: request,
        statusCode: 400,
        data: {'detail': said},
      ),
    );
  }

  @override
  Future<Map<String, dynamic>> createFolder({
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    calls.add('create $name');
    _refuse();
    return server.createFolder(name: name, parentId: parentId);
  }

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    calls.add('rename $id');
    sent.complete();
    await hold?.future;
    _refuse();
    server.updateFolder(id, name: name, data: data, meta: meta);
    return null;
  }

  @override
  Future<void> updateFolderParent(
    String id,
    String? parentId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    calls.add('move $id');
    sent.complete();
    await hold?.future;
    _refuse();
    server.updateFolderParent(id, parentId);
  }

  @override
  Future<bool> deleteFolderRaw(
    String id, {
    bool deleteContents = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    calls.add('delete $id, contents $deleteContents');
    return server.deleteFolder(id, deleteContents: deleteContents);
  }
}

/// The folder list as it was first read, not following the database.
final class _FirstListed extends Folders {
  _FirstListed(this.listed);

  final List<Folder> listed;

  @override
  Future<List<Folder>> build() async => listed;
}

final class _Sync implements PrimarySync {
  @override
  bool get canSync => true;

  int asked = 0;

  @override
  Future<PullResult?> requestPull({required String reason}) async {
    asked++;
    return null;
  }

  @override
  Future<void> drainNow() async {}

  @override
  Future<void> drainOutbox() async {}

  @override
  Future<void> reconcileNow() async {}

  @override
  Future<Conversation?> pullChatNow(String chatId) async => null;
}

final class _Engine extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

final class _Conversations extends Conversations {
  _Conversations(this.initial);

  final List<Conversation> initial;

  @override
  Future<List<Conversation>> build() async => initial;
}

Conversation _chat(String id, {String? folderId}) => Conversation(
  id: id,
  title: id,
  createdAt: DateTime(2026, 11, 1),
  updatedAt: DateTime(2026, 11, 1),
  folderId: folderId,
);

Map<String, dynamic> _folder(String id, {String? parentId, String? name}) =>
    <String, dynamic>{
      'id': id,
      'name': name ?? id,
      'parent_id': parentId,
      'created_at': 1,
      'updated_at': 1,
    };

void main() {
  late AppDatabase db;
  late FakeOpenWebUiServer server;
  late _ServerApi api;
  late ProviderContainer container;
  late _Sync sync;

  /// The server and this device both hold [folders]; the account also sees
  /// a folder another user shared with it, and the loaded [chats].
  Future<Folders> start({
    required List<Map<String, dynamic>> folders,
    List<Conversation> chats = const <Conversation>[],
    bool available = true,
    bool listFollowsDatabase = true,
  }) async {
    db = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer();
    api = _ServerApi(server);
    for (final folder in folders) {
      server.seedFolderRaw(folder);
    }
    for (final chat in chats) {
      server.seedChat(
        id: chat.id,
        blob: const <String, dynamic>{},
        createdAt: 1,
        updatedAt: 1,
        folderId: chat.folderId,
      );
      await db.chatsDao.upsertEnvelopeStub(
        id: chat.id,
        title: chat.title,
        createdAt: 1,
        updatedAt: 1,
        folderId: Value(chat.folderId),
      );
    }
    await db.foldersDao.replaceServerFolders([
      ...folders,
      {..._folder('team', name: 'Team'), 'shared': true, 'permission': 'write'},
    ]);
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        if (!listFollowsDatabase)
          foldersProvider.overrideWith(
            () =>
                _FirstListed([for (final raw in folders) Folder.fromJson(raw)]),
          ),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        foldersAvailableProvider.overrideWithValue(available),
        primarySyncProvider.overrideWithValue(sync = _Sync()),
        syncEngineProvider.overrideWith(_Engine.new),
        conversationsProvider.overrideWith(() => _Conversations(chats)),
      ],
    );
    addTearDown(() async {
      container.dispose();
      api.dispose();
      await db.close();
    });
    await container.read(foldersProvider.future);
    return container.read(foldersProvider.notifier);
  }

  Matcher refused(FolderActionFailure reason) => throwsA(
    isA<FolderActionException>().having((e) => e.reason, 'reason', reason),
  );

  test('a move into the folder itself or a subfolder sends nothing', () async {
    final folders = await start(
      folders: [
        _folder('work'),
        _folder('q3', parentId: 'work'),
        _folder('deep', parentId: 'q3'),
      ],
    );
    for (final target in ['work', 'q3', 'deep']) {
      await expectLater(
        folders.moveFolder('work', target),
        refused(FolderActionFailure.intoItself),
      );
    }
    check(api.calls).isEmpty();

    check(await folders.moveFolder('deep', null)).isTrue();
    check(api.calls).deepEquals(['move deep']);
    check(
      server.getFolders().singleWhere((f) => f['id'] == 'deep')['parent_id'],
    ).isNull();
    final moved = (await container.read(foldersProvider.future))
        .singleWhere((f) => f.id == 'deep');
    check(moved.parentId).isNull();
  });

  test('a move next to a folder of the same name, or into a shared one, '
      'sends nothing', () async {
    final folders = await start(
      folders: [
        _folder('work', name: 'Work'),
        _folder('home', name: 'Home'),
        _folder('home-work', name: 'WORK', parentId: 'home'),
      ],
    );
    await expectLater(
      folders.moveFolder('work', 'home'),
      refused(FolderActionFailure.nameTaken),
    );
    await expectLater(
      folders.moveFolder('work', 'team'),
      refused(FolderActionFailure.notOwner),
    );
    await expectLater(
      folders.moveFolder('work', 'gone'),
      refused(FolderActionFailure.notFound),
    );
    check(await folders.moveFolder('work', null)).isFalse();
    check(api.calls).isEmpty();
  });

  test('a shared folder refuses rename, move and delete', () async {
    final folders = await start(folders: [_folder('work')]);
    await expectLater(
      folders.renameFolder('team', 'Ours'),
      refused(FolderActionFailure.notOwner),
    );
    await expectLater(
      folders.moveFolder('team', 'work'),
      refused(FolderActionFailure.notOwner),
    );
    await expectLater(
      folders.deleteFolder('team'),
      refused(FolderActionFailure.notOwner),
    );
    check(api.calls).isEmpty();
  });

  test('nothing is sent where folders are off', () async {
    final folders = await start(folders: [_folder('work')], available: false);
    await expectLater(
      folders.renameFolder('work', 'Field work'),
      refused(FolderActionFailure.unavailable),
    );
    await expectLater(
      folders.moveFolder('work', null),
      refused(FolderActionFailure.unavailable),
    );
    await expectLater(
      folders.deleteFolder('work'),
      refused(FolderActionFailure.unavailable),
    );
    await expectLater(
      folders.setFolderExpanded('work', true),
      refused(FolderActionFailure.unavailable),
    );
    check(api.calls).isEmpty();
  });

  test('a rename is trimmed and refuses a name its siblings have', () async {
    final folders = await start(
      folders: [
        _folder('work', name: 'Work'),
        _folder('home', name: 'Home'),
      ],
    );
    await expectLater(
      folders.renameFolder('work', 'home'),
      refused(FolderActionFailure.nameTaken),
    );
    await expectLater(
      folders.renameFolder('work', '  '),
      refused(FolderActionFailure.emptyName),
    );
    check(await folders.renameFolder('work', 'Work ')).isFalse();
    check(api.calls).isEmpty();

    check(await folders.renameFolder('work', '  Field work ')).isTrue();
    check(server.getFolders().singleWhere((f) => f['id'] == 'work')['name'])
        .equals('Field work');
  });

  test('a rename refuses a sibling\'s name where the server lists the top '
      'level with an empty parent', () async {
    final folders = await start(
      folders: [
        _folder('work', name: 'Work', parentId: ''),
        _folder('home', name: 'Home', parentId: ''),
      ],
    );
    await expectLater(
      folders.renameFolder('work', 'home'),
      refused(FolderActionFailure.nameTaken),
    );
    check(api.calls).isEmpty();
  });

  for (final (what, change) in <(String, Future<Object?> Function(Folders))>[
    ('create', (folders) => folders.createFolder('Garden')),
    ('rename', (folders) => folders.renameFolder('work', 'Garden')),
    ('move', (folders) => folders.moveFolder('plans', null)),
  ]) {
    test('a $what refused for a name only the server knows of says so, and has '
        'the folders read again', () async {
      final folders = await start(
        folders: [
          _folder('work', name: 'Work'),
          _folder('plans', name: 'Plans', parentId: 'work'),
        ],
      );
      api.refusal = '[ERROR: Folder already exists]';
      final asked = sync.asked;
      await expectLater(
        change(folders),
        refused(FolderActionFailure.nameTaken),
      );
      check(api.calls).length.equals(1);
      check(sync.asked).equals(asked + 1);
      check((await container.read(foldersProvider.future)).map((f) => f.name))
          .unorderedEquals(['Plans', 'Team', 'Work']);

      api
        ..refusal = '[ERROR: Error updating folder]'
        ..sent = Completer<void>();
      await expectLater(change(folders), throwsA(isA<DioException>()));
      check(sync.asked).equals(asked + 1);
    });
  }

  test('a delete takes the subfolders and keeps every chat, out of any '
      'folder', () async {
    final folders = await start(
      folders: [
        _folder('work'),
        _folder('q3', parentId: 'work'),
        _folder('deep', parentId: 'q3'),
        _folder('home'),
      ],
      chats: [
        _chat('a', folderId: 'work'),
        _chat('b', folderId: 'deep'),
        _chat('c', folderId: 'home'),
      ],
    );
    await folders.deleteFolder('work');

    check(api.calls).deepEquals(['delete work, contents false']);
    check(server.getFolders().map((f) => f['id'])).deepEquals(['home']);
    final serverFolderOf = {
      for (final id in ['a', 'b', 'c'])
        id: server.getChatById(id)!['folder_id'],
    };
    check(serverFolderOf).deepEquals({'a': null, 'b': null, 'c': 'home'});

    final local = await container.read(foldersProvider.future);
    check(local.map((f) => f.id)).unorderedEquals(['home', 'team']);
    final localFolderOf = {
      for (final id in ['a', 'b', 'c'])
        id: (await db.chatsDao.getChat(id))!.folderId,
    };
    check(localFolderOf).deepEquals({'a': null, 'b': null, 'c': 'home'});
  });

  test(
    'opening a folder shows in every sidebar and is kept on the row',
    () async {
      final folders = await start(folders: [_folder('work')]);
      container.read(expandedFoldersProvider.notifier).set({'work': true});

      await folders.setFolderExpanded('work', false);

      check(container.read(expandedFoldersProvider))
          .deepEquals({'work': false});
      final row = await db.foldersDao.getFolder('work');
      check((jsonDecode(row!.rawExtra) as Map<String, dynamic>)['is_expanded'])
          .equals(false);

      // A shared folder is kept on this device only, and still follows.
      await folders.setFolderExpanded('team', true);
      check(container.read(expandedFoldersProvider)['team']).equals(true);

      await expectLater(
        folders.setFolderExpanded('gone', true),
        refused(FolderActionFailure.notFound),
      );
      check(container.read(expandedFoldersProvider))
          .not((m) => m.containsKey('gone'));
    },
  );

  test('an opening that could not be stored fails for its caller', () async {
    final folders = await start(folders: [_folder('work')]);
    await db.close();

    await check(folders.setFolderExpanded('work', true)).throws<Object>();
    check(container.read(expandedFoldersProvider)['work']).equals(true);
  });

  // The list can lag the database, whose watch emits later: what the
  // server confirmed is written over the row as it is stored by then.
  for (final (action, act) in <(String, Future<bool> Function(Folders))>[
    ('rename', (folders) => folders.renameFolder('work', 'Field work')),
    ('move', (folders) => folders.moveFolder('work', 'home')),
  ]) {
    test(
      'a $action keeps a project edit stored while its request was out',
      () async {
        final folders = await start(
          folders: [
            _folder('work', name: 'Work'),
            _folder('home', name: 'Home'),
          ],
          listFollowsDatabase: false,
        );
        final hold = api.hold = Completer<void>();
        final acting = act(folders);
        await api.sent.future;
        await db.foldersDao.patchFolderDataWithOutbox(
          id: 'work',
          dataPatch: const {'system_prompt': 'Answer briefly.'},
        );
        hold.complete();
        await acting;

        final row = (await db.foldersDao.getFolder('work'))!;
        check(folderFromRow(row).data?['system_prompt'])
            .equals('Answer briefly.');
        check(row.dirty).isTrue();
      },
    );
  }

  test('a subtree survives a parent cycle', () {
    const folders = <Folder>[
      Folder(id: 'a', name: 'A', parentId: 'b'),
      Folder(id: 'b', name: 'B', parentId: 'a'),
      Folder(id: 'c', name: 'C', parentId: 'a'),
    ];
    check(folderSubtree(folders, 'a')).deepEquals({'a', 'b', 'c'});
  });
}
