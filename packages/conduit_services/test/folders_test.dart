@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show openWebUiChatSettingsAccessProvider;
import 'package:conduit_core/features/navigation/providers/drawer_section_notifiers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'account',
  name: 'Home',
  url: 'https://owui.example',
);

const _ava = User(
  id: 'user-1',
  username: 'ava',
  email: 'ava@example.com',
  name: 'Ava',
  role: 'user',
);

/// The folder routes of Open WebUI, recorded rather than sent.
final class _FolderApi extends ApiService {
  _FolderApi() : super(serverConfig: _server, workerManager: WorkerManager());

  final calls = <String>[];
  void Function()? onCreate;
  void Function()? onDelete;

  /// While set, a create or a rename is answered as this one ends.
  Completer<void>? hold;

  /// The status a change of a folder is refused with, if it is.
  int? answers;

  @override
  Future<Map<String, dynamic>> createFolder({
    ApiAuthSnapshot? authSnapshot,
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    calls.add('create $name in ${parentId ?? 'top'}');
    onCreate?.call();
    await hold?.future;
    return <String, dynamic>{
      'id': 'made-${calls.length}',
      'name': name,
      'parent_id': parentId,
      'user_id': 'me',
    };
  }

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    calls.add(
      name == null ? 'icon of $id to ${meta?['icon']}' : 'rename $id to $name',
    );
    await hold?.future;
    if (answers case final status?) {
      final options = RequestOptions(path: '/folders/$id/update');
      throw DioException.badResponse(
        statusCode: status,
        requestOptions: options,
        response: Response(requestOptions: options, statusCode: status),
      );
    }
    return null;
  }

  @override
  Future<void> updateFolderParent(
    String id,
    String? parentId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    calls.add('move $id to ${parentId ?? 'top'}');
  }

  @override
  Future<bool> deleteFolderRaw(
    String id, {
    bool deleteContents = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    calls.add('delete $id, contents $deleteContents');
    onDelete?.call();
    return true;
  }
}

final class _Engine extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
}

final class _Sync implements PrimarySync {
  var pulls = 0;

  @override
  bool get canSync => true;

  @override
  Future<PullResult?> requestPull({required String reason}) async {
    pulls++;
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

final class _Folders extends Folders {
  _Folders(this.initial, {this.listed});

  final List<Folder> initial;

  /// When given, the list answers once it completes.
  final Future<void>? listed;

  /// The prompts each project save sent; null where it sent none.
  final savedPrompts = <String?>[];

  @override
  Future<List<Folder>> build() async {
    await listed;
    return initial;
  }

  @override
  Future<void> saveProjectDefaults(
    FolderProjectOwner owner,
    String folderId, {
    List<Object?>? files,
    List<Object?>? modelIds,
    String? systemPrompt,
  }) async {
    savedPrompts.add(systemPrompt);
  }
}

final class _Conversations extends Conversations {
  _Conversations(this.initial);

  final List<Conversation> initial;

  @override
  Future<List<Conversation>> build() async => List.of(initial);
}

Conversation _chat(String id, {String? folderId}) => Conversation(
  id: id,
  title: id,
  createdAt: DateTime(2026, 11, 1),
  updatedAt: DateTime(2026, 11, 1),
  folderId: folderId,
);

void main() {
  late _FolderApi api;
  late _Sync sync;
  late ProviderContainer container;
  late ChatsService chats;

  /// A container over [folders] and [conversations], with folders on
  /// unless [available] says otherwise.
  void start({
    List<Folder> folders = const <Folder>[],
    List<Conversation> conversations = const <Conversation>[],
    bool available = true,
    AppDatabase? database,
    EventBus? events,
    bool listsFoldersBeingMade = false,
  }) {
    api = _FolderApi();
    sync = _Sync();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        appDatabaseProvider.overrideWithValue(database),
        syncEngineProvider.overrideWith(_Engine.new),
        primarySyncProvider.overrideWithValue(sync),
        foldersProvider.overrideWith(() => _Folders(folders)),
        conversationsProvider.overrideWith(() => _Conversations(conversations)),
        for (final chat in conversations)
          loadConversationProvider(chat.id).overrideWith((ref) => chat),
        foldersAvailableProvider.overrideWithValue(available),
        currentUserProvider2.overrideWithValue(null),
      ],
    );
    chats = ChatsService(
      container,
      events: events,
      listsFoldersBeingMade: listsFoldersBeingMade,
    );
  }

  for (final forMac in [true, false]) {
    test('while the server is asked, the windows are told and list the folders '
        'with the change${forMac ? '' : ', but none being made for a phone'}; '
        'refused, they are told again', () {
      // On fake time, and none of it passes after the start: what is told then
      // is told at once, and not by the list's own delayed word.
      fakeAsync((async) {
        final database = AppDatabase(NativeDatabase.memory());
        addTearDown(database.close);
        final told = <String>[];
        final events = EventBus()
          ..attach('window', (envelope) => told.add(envelope.event));
        start(
          folders: const [Folder(id: 'work', name: 'Work')],
          database: database,
          events: events,
          listsFoldersBeingMade: forMac,
        );
        List<(String, bool, bool)>? listed() {
          List<(String, bool, bool)>? folders;
          unawaited(
            chats.list().then(
              (list) => folders = [
                for (final folder in list.folders)
                  (
                    folder.name,
                    folder.id.startsWith('local:'),
                    folder.canWrite,
                  ),
              ],
            ),
          );
          async.elapse(Duration.zero);
          return folders;
        }

        expect(listed(), [('Work', false, true)]);
        async.elapse(const Duration(minutes: 1));
        told.clear();

        final hold = api.hold = Completer<void>();
        final refused = <Object>[];
        void ask(Future<Object?> change) {
          unawaited(change.then((_) {}, onError: refused.add));
          async.elapse(Duration.zero);
        }

        ask(chats.renameFolder(const RenameFolder(id: 'work', name: 'Field')));
        expect(told, contains(ConduitEvents.chatsChanged));
        expect(listed(), [('Field', false, true)]);
        told.clear();
        ask(chats.createFolder(const CreateFolder(name: 'Shed')));
        if (forMac) expect(told, contains(ConduitEvents.chatsChanged));
        expect(listed(), [
          ('Field', false, true),
          if (forMac) ('Shed', true, false),
        ]);

        told.clear();
        hold.completeError(StateError('refused'));
        async.elapse(Duration.zero);
        expect(refused, hasLength(2));
        expect(told, contains(ConduitEvents.chatsChanged));
        expect(listed(), [('Work', false, true)]);
      });
    });
  }

  tearDown(() => container.dispose());

  Matcher refused(String code) =>
      throwsA(isA<RpcError>().having((e) => e.code, 'code', code));

  group('folders.create', () {
    test('makes a folder, which the list then holds', () async {
      start(
        folders: const <Folder>[Folder(id: 'work', name: 'Work')],
      );
      final made = await chats.createFolder(
        const CreateFolder(name: '  Field notes  ', parentId: 'work'),
      );
      expect(api.calls, ['create Field notes in work']);
      expect(made.folder.name, 'Field notes');
      expect(made.folder.parentId, 'work');
      expect(
        made.list.folders.map((f) => f.name),
        containsAll(<String>['Work', 'Field notes']),
      );
      // The core is asked to refresh what it caches, as a phone's drawer
      // does after a folder write.
      expect(sync.pulls, greaterThan(0));
    });

    test('refuses a name its siblings already have, in any case', () async {
      start(
        folders: const <Folder>[
          Folder(id: 'work', name: 'Work'),
          Folder(id: 'notes', name: 'Notes', parentId: 'work'),
        ],
      );
      expect(
        () => chats.createFolder(const CreateFolder(name: 'work')),
        refused(ConduitErrorCodes.conflict),
      );
      expect(
        () => chats.createFolder(
          const CreateFolder(name: 'NOTES', parentId: 'work'),
        ),
        refused(ConduitErrorCodes.conflict),
      );
      // The same name somewhere else is fine.
      await chats.createFolder(const CreateFolder(name: 'Notes'));
      expect(api.calls, ['create Notes in top']);

      // One made on another device a moment ago.
      api.onCreate = () => throw DioException.badResponse(
        statusCode: 400,
        requestOptions: RequestOptions(),
        response: Response<Object?>(
          requestOptions: RequestOptions(),
          statusCode: 400,
          data: const {'detail': '[ERROR: Folder already exists]'},
        ),
      );
      await expectLater(
        chats.createFolder(const CreateFolder(name: 'Garden')),
        refused(ConduitErrorCodes.conflict),
      );
    });

    test('goes into a shared folder only with a write grant', () async {
      start(
        folders: const <Folder>[
          Folder(id: 'read', name: 'Plans', shared: true, permission: 'read'),
          Folder(id: 'write', name: 'Team', shared: true, permission: 'write'),
        ],
      );
      expect(
        () => chats.createFolder(
          const CreateFolder(name: 'Mine', parentId: 'read'),
        ),
        refused(ConduitErrorCodes.unsupported),
      );
      await chats.createFolder(
        const CreateFolder(name: 'Mine', parentId: 'write'),
      );
      expect(api.calls, ['create Mine in write']);
    });

    // LibreChat in charge, only Direct connections or Apple's models, or
    // Hermes alone: no Open WebUI account, so folders are off.
    test('is refused, and not offered, where folders are off', () async {
      start(
        folders: const <Folder>[Folder(id: 'work', name: 'Work')],
        available: false,
      );
      expect((await chats.list()).foldersEnabled, isFalse);
      await expectLater(
        chats.createFolder(const CreateFolder(name: 'Work')),
        refused(ConduitErrorCodes.unsupported),
      );
      await expectLater(
        chats.renameFolder(const RenameFolder(id: 'work', name: 'Home')),
        refused(ConduitErrorCodes.unsupported),
      );
      await expectLater(
        chats.deleteFolder('work'),
        refused(ConduitErrorCodes.unsupported),
      );
      await expectLater(
        chats.moveFolder(const MoveFolder(id: 'work')),
        refused(ConduitErrorCodes.unsupported),
      );
      await expectLater(
        chats.setFolderExpanded(
          const SetFolderExpanded(id: 'work', expanded: true),
        ),
        refused(ConduitErrorCodes.unsupported),
      );
      expect(api.calls, isEmpty);
    });

    test('refuses an empty name', () {
      start();
      expect(
        () => chats.createFolder(const CreateFolder(name: '   ')),
        refused(ConduitErrorCodes.invalidParams),
      );
    });
  });

  group('folders.rename', () {
    test('renames a folder of the account', () async {
      start(
        folders: const <Folder>[
          Folder(id: 'work', name: 'Work'),
          Folder(id: 'home', name: 'Home'),
        ],
      );
      final list = await chats.renameFolder(
        const RenameFolder(id: 'work', name: 'Side project'),
      );
      expect(api.calls, ['rename work to Side project']);
      expect(
        list.folders.singleWhere((f) => f.id == 'work').name,
        'Side project',
      );
    });

    test('an unchanged name sends nothing', () async {
      start(
        folders: const <Folder>[Folder(id: 'work', name: 'Work')],
      );
      await chats.renameFolder(const RenameFolder(id: 'work', name: 'Work '));
      expect(api.calls, isEmpty);
    });

    test('is refused for a shared folder, a taken name or no name', () {
      start(
        folders: const <Folder>[
          Folder(id: 'work', name: 'Work'),
          Folder(id: 'home', name: 'Home'),
          Folder(id: 'team', name: 'Team', shared: true, permission: 'write'),
        ],
      );
      expect(
        () => chats.renameFolder(const RenameFolder(id: 'team', name: 'Ours')),
        refused(ConduitErrorCodes.unsupported),
      );
      expect(
        () => chats.renameFolder(const RenameFolder(id: 'work', name: 'home')),
        refused(ConduitErrorCodes.conflict),
      );
      expect(
        () => chats.renameFolder(const RenameFolder(id: 'work', name: '')),
        refused(ConduitErrorCodes.invalidParams),
      );
      expect(
        () => chats.renameFolder(const RenameFolder(id: 'gone', name: 'X')),
        refused(ConduitErrorCodes.notFound),
      );
    });
  });

  group('folders.delete', () {
    // The chats leaving the folder are the core's, in its database
    // (folder_actions_test.dart); this container has none.
    test(
      'the delete reply reflects moved chats before the next list event',
      () async {
        final stored = [_chat('a', folderId: 'work')];
        start(
          folders: const [Folder(id: 'work', name: 'Work')],
          conversations: stored,
        );
        expect((await chats.list()).chats.single.folderId, 'work');
        api.onDelete = () => stored[0] = _chat('a');
        expect(
          (await chats.deleteFolder('work')).chats.single.folderId,
          isNull,
        );
      },
    );

    test('deletes the folder and its subfolders', () async {
      start(
        folders: const <Folder>[
          Folder(id: 'work', name: 'Work'),
          Folder(id: 'q3', name: 'Q3', parentId: 'work'),
          Folder(id: 'deep', name: 'Deep', parentId: 'q3'),
          Folder(id: 'home', name: 'Home'),
        ],
        conversations: <Conversation>[
          _chat('a', folderId: 'work'),
          _chat('b', folderId: 'deep'),
          _chat('c', folderId: 'home'),
          _chat('d'),
        ],
      );
      final list = await chats.deleteFolder('work');
      // One call: the server deletes the subfolders itself, and keeps the
      // chats.
      expect(api.calls, ['delete work, contents false']);
      expect(list.folders.map((f) => f.id), ['home']);
    });

    test('is refused for another user\'s folder', () {
      start(
        folders: const <Folder>[
          Folder(id: 'team', name: 'Team', shared: true, permission: 'write'),
        ],
      );
      expect(
        () => chats.deleteFolder('team'),
        refused(ConduitErrorCodes.unsupported),
      );
    });
  });

  group('folders.move', () {
    test('moves an own folder, never into its own subtree', () async {
      start(
        folders: const <Folder>[
          Folder(id: 'work', name: 'Work'),
          Folder(id: 'q3', name: 'Q3', parentId: 'work'),
          Folder(id: 'home', name: 'Home'),
          Folder(id: 'team', name: 'Team', shared: true, permission: 'write'),
        ],
      );
      await expectLater(
        chats.moveFolder(const MoveFolder(id: 'work', parentId: 'q3')),
        refused(ConduitErrorCodes.invalidParams),
      );
      await expectLater(
        chats.moveFolder(const MoveFolder(id: 'work', parentId: 'team')),
        refused(ConduitErrorCodes.unsupported),
      );
      await expectLater(
        chats.moveFolder(const MoveFolder(id: 'team', parentId: 'work')),
        refused(ConduitErrorCodes.unsupported),
      );
      expect(api.calls, isEmpty);

      final list = await chats.moveFolder(
        const MoveFolder(id: 'work', parentId: 'home'),
      );
      expect(api.calls, ['move work to home']);
      final moved = list.folders.singleWhere((f) => f.id == 'work');
      expect(moved.parentId, 'home');
    });
  });

  group('folders.setExpanded', () {
    test("is what the list says, as the phone's sidebar shows it", () async {
      start(
        folders: const <Folder>[
          Folder(id: 'work', name: 'Work', isExpanded: true),
        ],
      );
      final list = await chats.setFolderExpanded(
        const SetFolderExpanded(id: 'work', expanded: false),
      );
      expect(list.folders.single.expanded, isFalse);
      expect(container.read(expandedFoldersProvider), {'work': false});
      await expectLater(
        chats.setFolderExpanded(
          const SetFolderExpanded(id: 'gone', expanded: true),
        ),
        refused(ConduitErrorCodes.notFound),
      );
    });
  });

  // A saved empty `params.system` replaces every other prompt for the
  // chat's turns, the legacy `chat.system` included: the detail says so.
  test("a chat's empty prompt is its prompt, over the legacy one", () async {
    final chat = _chat('kept').copyWith(
      systemPrompt: 'An older prompt',
      chatParams: const <String, dynamic>{'system': ''},
    );
    start(conversations: <Conversation>[chat]);
    final detail = await chats.get('kept');
    expect(detail?.systemPrompt, isNull);

    start(conversations: <Conversation>[chat.copyWith(chatParams: const {})]);
    expect((await chats.get('kept'))?.systemPrompt, 'An older prompt');
  });

  group('folder account and settings', () {
    late Object epoch;
    late Completer<void> listed;
    var access = OpenWebUiChatSettingsAccess.all;

    /// When set, the account's rights answer once it completes, and
    /// [accessAsked] says they were asked for.
    Completer<void>? accessGate;
    Completer<void>? accessAsked;

    /// [client] in place of the recorded routes.
    FolderSettingsService settings(List<Folder> folders, {ApiService? client}) {
      api = _FolderApi();
      epoch = Object();
      listed = Completer<void>();
      container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          apiServiceProvider.overrideWith((ref) => client ?? api),
          isOnlineProvider.overrideWithValue(true),
          syncEngineProvider.overrideWith(_Engine.new),
          foldersProvider.overrideWith(
            () => _Folders(folders, listed: listed.future),
          ),
          conversationsProvider.overrideWith(() => _Conversations(const [])),
          foldersAvailableProvider.overrideWithValue(true),
          currentUserProvider2.overrideWith((ref) => _ava),
          isAuthenticatedProvider2.overrideWithValue(true),
          authTokenProvider3.overrideWithValue('token'),
          activeServerProvider.overrideWith((ref) async => _server),
          openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
          openWebUiChatSettingsAccessProvider.overrideWith((ref) async {
            accessAsked?.complete();
            await accessGate?.future;
            return access;
          }),
        ],
      );
      return FolderSettingsService(container);
    }

    test(
      'a folder deletion never returns the next session’s chat list',
      () async {
        settings(const [Folder(id: 'work', name: 'Work')]);
        listed.complete();
        await container.read(activeServerProvider.future);
        api.onDelete = () {
          epoch = Object();
          container.invalidate(openWebUiAuthSessionEpochProvider);
        };
        await expectLater(
          ChatsService(container).deleteFolder('work'),
          refused(ConduitErrorCodes.sessionExpired),
        );
      },
    );

    for (final sent in [false, true]) {
      test('a switch ${sent ? 'after' : 'before'} the create request keeps '
          'the folder out of the new account', () async {
        settings(const []);
        await container.read(activeServerProvider.future);
        void switchAccount() {
          epoch = Object();
          container.invalidate(openWebUiAuthSessionEpochProvider);
        }

        if (sent) api.onCreate = switchAccount;
        final making = ChatsService(container)
            .createFolder(const CreateFolder(name: 'Grove'));
        if (!sent) switchAccount();
        listed.complete();
        await expectLater(making, refused(ConduitErrorCodes.sessionExpired));
        expect(api.calls, hasLength(sent ? 1 : 0));
        expect(await container.read(foldersProvider.future), isEmpty);
      });
    }

    test('a rename asked for one account never reaches the next', () async {
      final folders = settings(const <Folder>[
        Folder(id: 'work', name: 'Work'),
      ]);
      await container.read(activeServerProvider.future);
      final renaming = folders.update(
        const FolderUpdate(id: 'work', name: 'Field work'),
      );
      // Another account signs in while the folder is looked up.
      epoch = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      listed.complete();
      await expectLater(renaming, refused(ConduitErrorCodes.conflict));
      expect(api.calls, isEmpty);
    });

    test(
      "a folder's settings read for one account are not the next one's",
      () async {
        final gate = accessGate = Completer<void>();
        final asked = accessAsked = Completer<void>();
        addTearDown(() => accessGate = accessAsked = null);
        final folders = settings(const <Folder>[
          Folder(id: 'work', name: 'Work'),
        ]);
        await container.read(activeServerProvider.future);
        listed.complete();
        final reading = folders.get('work');
        // Another account signs in while the settings are put together.
        await asked.future;
        epoch = Object();
        container.invalidate(openWebUiAuthSessionEpochProvider);
        gate.complete();
        await expectLater(reading, refused(ConduitErrorCodes.conflict));
      },
    );

    test('a server that is not there is told as not reached', () async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final url = 'http://127.0.0.1:${socket.port}';
      await socket.close();
      final workers = WorkerManager();
      addTearDown(workers.dispose);
      final folders = settings(
        const <Folder>[Folder(id: 'work', name: 'Work')],
        client: ApiService(
          serverConfig: _server.copyWith(url: url),
          workerManager: workers,
          authToken: 'token',
        ),
      );
      await container.read(activeServerProvider.future);
      listed.complete();
      for (final asked in <Future<Object?> Function()>[
        () =>
            folders.update(const FolderUpdate(id: 'work', name: 'Field work')),
        () => folders.update(const FolderUpdate(id: 'work', icon: 'briefcase')),
        () => folders.overview('work'),
      ]) {
        await expectLater(asked(), refused(ConduitErrorCodes.connectionFailed));
      }
      // What it says of itself is kept.
      await expectLater(
        folders.update(const FolderUpdate(id: 'gone', name: 'Field work')),
        refused(ConduitErrorCodes.notFound),
      );
    });

    for (final (status, told) in [
      (403, refused(ConduitErrorCodes.serverError)),
      // It broke, and refused nothing.
      (500, throwsA(isA<DioException>())),
    ]) {
      test('a rename answered with $status is told as what it is', () async {
        final folders = settings(const <Folder>[
          Folder(id: 'work', name: 'Work'),
        ]);
        await container.read(activeServerProvider.future);
        listed.complete();
        api.answers = status;
        await expectLater(
          folders.update(const FolderUpdate(id: 'work', name: 'Field work')),
          told,
        );
      });
    }

    // The prompt the form shows, unchanged, goes as no prompt: another
    // writer's newer one stands.
    test('a models change leaves the prompt as it was saved', () async {
      final folders = settings(const <Folder>[
        Folder(
          id: 'work',
          name: 'Work',
          permission: 'write',
          data: <String, dynamic>{'system_prompt': 'Answer briefly.'},
        ),
      ]);
      await container.read(activeServerProvider.future);
      listed.complete();
      try {
        await folders.update(
          const FolderUpdate(
            id: 'work',
            systemPrompt: 'Answer briefly.',
            modelIds: <String>['first-model'],
          ),
        );
      } on RpcError {
        // Read back from a server this test does not run; the save is what
        // is checked.
      }
      expect(
        (container.read(foldersProvider.notifier) as _Folders).savedPrompts,
        <String?>[null],
      );
    });

    for (final (icon, saved) in [
      ('🔥', 'fire'),
      // Open WebUI has no name for it.
      ('👍🏽', '👍🏽'),
      ('briefcase', 'briefcase'),
      // As the folder has it, which is no change.
      ('🦊', null),
    ]) {
      test('a folder takes $icon as Open WebUI saves it', () async {
        final folders = settings(const <Folder>[
          Folder(id: 'work', name: 'Work', meta: {'icon': '🦊'}),
        ]);
        await container.read(activeServerProvider.future);
        listed.complete();
        await folders.update(FolderUpdate(id: 'work', icon: icon));
        expect(api.calls, [if (saved != null) 'icon of work to $saved']);
      });
    }

    // A rename still on its way when the icon changes: the name read
    // before it is not sent back over it.
    test('an icon-only change sends no name', () async {
      final folders = settings(const <Folder>[
        Folder(id: 'work', name: 'Work'),
      ]);
      await container.read(activeServerProvider.future);
      listed.complete();
      try {
        await folders.update(const FolderUpdate(id: 'work', icon: 'briefcase'));
      } on RpcError {
        // Read back from a server this test does not run; the update is
        // what is checked.
      }
      expect(api.calls, <String>['icon of work to briefcase']);
    });

    test('a new system prompt needs the right to edit prompts', () async {
      access = OpenWebUiChatSettingsAccess.denied;
      addTearDown(() => access = OpenWebUiChatSettingsAccess.all);
      final folders = settings(const <Folder>[
        Folder(id: 'work', name: 'Work', permission: 'write'),
      ]);
      await container.read(activeServerProvider.future);
      listed.complete();
      await expectLater(
        folders.update(
          const FolderUpdate(id: 'work', systemPrompt: 'Answer in French.'),
        ),
        refused(ConduitErrorCodes.unauthorized),
      );
    });
  });
}
