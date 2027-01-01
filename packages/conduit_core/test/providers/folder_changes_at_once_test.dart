import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/folders_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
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
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The folder routes, each answered when the test says so.
final class _Api extends ApiService {
  _Api(this.server)
    : super(
        serverConfig: const ServerConfig(
          id: 'server-a',
          name: 'Server A',
          url: 'https://server-a.example.test',
        ),
        workerManager: WorkerManager(),
      );

  final FakeOpenWebUiServer server;
  final asked = <Completer<void>>[];

  Future<T> _change<T>(T Function() make) async {
    final answer = Completer<void>();
    asked.add(answer);
    await answer.future;
    return make();
  }

  @override
  Future<Map<String, dynamic>> createFolder({
    ApiAuthSnapshot? authSnapshot,
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) => _change(() => _raw('made', name, parentId));

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) => _change(() {
    server.updateFolder(id, name: name, data: data, meta: meta);
    return null;
  });

  @override
  Future<void> updateFolderParent(
    String id,
    String? parentId, {
    ApiAuthSnapshot? authSnapshot,
  }) => _change(() => server.updateFolderParent(id, parentId));

  @override
  Future<bool> deleteFolderRaw(
    String id, {
    bool deleteContents = false,
    ApiAuthSnapshot? authSnapshot,
  }) => _change(() => server.deleteFolder(id, deleteContents: deleteContents));
}

final class _Sync implements PrimarySync {
  @override
  bool get canSync => true;

  @override
  Future<PullResult?> requestPull({required String reason}) async => null;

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
}

final class _Conversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];
}

Map<String, dynamic> _raw(String id, String name, [String? parentId]) => {
  'id': id,
  'name': name,
  'parent_id': parentId,
  'created_at': 1,
  'updated_at': 1,
};

/// The account in charge: its session and its store.
final class _Account extends Notifier<(Object, AppDatabase)> {
  _Account(this.first);

  final AppDatabase first;

  @override
  (Object, AppDatabase) build() => (Object(), first);

  void use(AppDatabase database) => state = (Object(), database);
}

final class _Sidebar {
  _Sidebar._(this.db, this.api, this.container, this._account) {
    container
      ..listen(foldersProvider, (_, _) => _drawn = _names())
      ..listen(foldersBeingMadeProvider, (_, _) => _drawn = _names());
  }

  static Future<_Sidebar> open() async {
    final db = AppDatabase(NativeDatabase.memory());
    final server = FakeOpenWebUiServer();
    for (final raw in _stored) {
      server.seedFolderRaw({...raw});
    }
    await db.foldersDao.replaceServerFolders(_stored);
    final api = _Api(server);
    final account = NotifierProvider<_Account, (Object, AppDatabase)>(
      () => _Account(db),
    );
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => ref.watch(account).$2),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(account).$1,
        ),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        foldersAvailableProvider.overrideWithValue(true),
        primarySyncProvider.overrideWithValue(_Sync()),
        syncEngineProvider.overrideWith(_Engine.new),
        conversationsProvider.overrideWith(_Conversations.new),
      ],
    );
    addTearDown(() async {
      container.dispose();
      api.dispose();
      await db.close();
    });
    final sidebar = _Sidebar._(db, api, container, account);
    await container.read(foldersProvider.future);
    return sidebar;
  }

  static final _stored = [
    _raw('home', 'Home'),
    _raw('work', 'Work'),
    _raw('q3', 'Quarter', 'work'),
  ];

  final AppDatabase db;
  final _Api api;
  final ProviderContainer container;
  final NotifierProvider<_Account, (Object, AppDatabase)> _account;
  String _drawn = '';

  void use(AppDatabase database) =>
      container.read(_account.notifier).use(database);

  Folders get folders => container.read(foldersProvider.notifier);

  /// A folder list asked for [before] is read, as the server has it with
  /// [changed] over it.
  Future<void> read({
    FoldersBeforePull? before,
    List<Map<String, dynamic>>? list,
  }) => db.foldersDao.replaceServerFolders(
    list ?? api.server.getFolders(),
    before: before,
  );

  /// What was drawn when something last said that the folders changed: each under
  /// those it is in, one being made in brackets.
  Future<String> drawn() async {
    await pumpEventQueue();
    return _drawn;
  }

  String _names() {
    final all = foldersWithThoseBeingMade(
      container.read(foldersProvider).value ?? const [],
      container.read(foldersBeingMadeProvider),
    );
    String path(Folder folder) {
      final above = all.where((f) => f.id == folder.parentId).firstOrNull;
      final name = [
        folderIsBeingMade(folder) ? '[${folder.name}]' : folder.name,
        ?folder.meta?['icon'],
      ].join('*');
      return above == null ? name : '${path(above)}/$name';
    }

    return all.map(path).join(', ');
  }
}

/// [change], refused or not, whose failure the test does not look at.
Future<bool> _made(Future<Object?> change) =>
    change.then((_) => true, onError: (Object _) => false);

const _asStored = 'Home, Work/Quarter, Work';

void main() {
  for (final (name, change, shown, after) in [
    (
      'rename',
      (_Sidebar s) => s.folders.renameFolder('work', 'Field'),
      'Field, Home, Field/Quarter',
      'Field, Home, Field/Quarter',
    ),
    (
      'edit of name and icon',
      (_Sidebar s) => s.folders.editFolder('work', name: 'Field', icon: 'fire'),
      'Field*fire, Home, Field*fire/Quarter',
      'Field*fire, Home, Field*fire/Quarter',
    ),
    (
      'move',
      (_Sidebar s) => s.folders.moveFolder('q3', 'home'),
      'Home, Home/Quarter, Work',
      'Home, Home/Quarter, Work',
    ),
    ('delete', (_Sidebar s) => s.folders.deleteFolder('work'), 'Home', 'Home'),
    (
      'new',
      (_Sidebar s) => s.folders.createFolder('Field', parentId: 'home'),
      'Home/[Field], Home, Work/Quarter, Work',
      'Home/Field, Home, Work/Quarter, Work',
    ),
  ]) {
    test('$name shows before the server answers, through any list read, and '
        'stays once it is made', () async {
      final sidebar = await _Sidebar.open();
      final before = await sidebar.db.foldersDao.beforePull();
      final was = [...sidebar.api.server.getFolders()];

      final made = _made(change(sidebar));
      check(await sidebar.drawn()).equals(shown);
      // The list asked for before is read, and one asked for meanwhile.
      await sidebar.read(before: before, list: was);
      check(await sidebar.drawn()).equals(shown);
      await sidebar.read(before: await sidebar.db.foldersDao.beforePull());
      check(await sidebar.drawn()).equals(shown);

      sidebar.api.asked.single.complete();
      check(await made).isTrue();
      check(await sidebar.drawn()).equals(after);
      // One asked for before it was made comes only now.
      await sidebar.read(before: before, list: was);
      check(await sidebar.drawn()).equals(after);

      // One asked for since is as the server has it, whoever changed it.
      final since = await sidebar.db.foldersDao.beforePull();
      await sidebar.read(before: since, list: _Sidebar._stored);
      check(await sidebar.drawn()).equals(_asStored);
    });

    test('$name refused is as it was, with what another device changed '
        'meanwhile', () async {
      final sidebar = await _Sidebar.open();
      final made = _made(change(sidebar));
      check(await sidebar.drawn()).equals(shown);
      final server = sidebar.api.server;
      server.updateFolder('q3', name: 'Named elsewhere');
      await sidebar.read();

      sidebar.api.asked.single.completeError(StateError('refused'));
      check(await made).isFalse();
      check(await sidebar.drawn()).equals('Home, Work/Named elsewhere, Work');
    });
  }

  test('only what was changed of a folder is sent, and nothing if that is '
      'nothing', () async {
    final sidebar = await _Sidebar.open();
    final asked = sidebar.api.asked;
    final icon = sidebar.folders.editFolder('work', name: 'Work', icon: 'fire');
    await pumpEventQueue();
    // Named elsewhere since the form was filled in.
    sidebar.api.server.updateFolder('work', name: 'Field');
    asked.single.complete();
    check(await icon).isTrue();
    await sidebar.read();
    check(await sidebar.drawn()).equals('Field*fire, Home, Field*fire/Quarter');
    check(
      await sidebar.folders.editFolder('work', name: 'Field', icon: 'fire'),
    ).isFalse();
    check(asked).length.equals(1);
  });

  test('two renames go out one after the other, and a refused one takes only '
      'itself back', () async {
    for (final (firstMade, secondMade, name) in [
      (true, true, 'Second'),
      (false, true, 'Second'),
      (true, false, 'First'),
      (false, false, 'Work'),
    ]) {
      final sidebar = await _Sidebar.open();
      final asked = sidebar.api.asked;
      final first = _made(sidebar.folders.renameFolder('work', 'First'));
      await pumpEventQueue();
      final second = _made(sidebar.folders.renameFolder('work', 'Second'));
      await pumpEventQueue();
      // A move of it waits for neither.
      final move = _made(sidebar.folders.moveFolder('work', 'home'));
      check(await sidebar.drawn())
          .equals('Home, Home/Second/Quarter, Home/Second');
      check(asked).length.equals(2);
      asked[1].completeError(StateError('refused'));
      check(await move).isFalse();

      void answer(Completer<void> asked, bool made) =>
          made ? asked.complete() : asked.completeError(StateError('refused'));
      answer(asked[0], firstMade);
      check(await first).equals(firstMade);
      check(await sidebar.drawn()).equals('Home, Second/Quarter, Second');
      answer(asked[2], secondMade);
      check(await second).equals(secondMade);
      check((await sidebar.drawn()).split(', '))
          .unorderedEquals(['Home', '$name/Quarter', name]);
    }
  });

  test('a folder read before the server says that it made it stands there '
      'once', () async {
    final sidebar = await _Sidebar.open();
    final made = _made(sidebar.folders.createFolder('Field'));
    check(await sidebar.drawn()).equals('[Field], Home, Work/Quarter, Work');
    // One of that name in another place is another folder, and so is one that
    // somebody else shares.
    final others = [
      ...sidebar.api.server.getFolders(),
      _raw('other', 'Field', 'home'),
      {..._raw('theirs', 'Field'), 'shared': true},
    ];
    await sidebar.read(list: others);
    check((await sidebar.drawn()).split(', ')).unorderedEquals([
      '[Field]',
      'Field',
      'Home/Field',
      'Home',
      'Work/Quarter',
      'Work',
    ]);
    await sidebar.read(
      list: [...sidebar.api.server.getFolders(), _raw('made', 'FIELD')],
    );
    check(await sidebar.drawn()).equals('FIELD, Home, Work/Quarter, Work');
    sidebar.api.asked.single.completeError(StateError('refused'));
    check(await made).isFalse();
    check(await sidebar.drawn()).equals('FIELD, Home, Work/Quarter, Work');
  });

  for (final (name, change, after) in [
    (
      'renamed',
      (_Sidebar s) => s.folders.renameFolder('made', 'Shed'),
      'Home, Work/Quarter, Shed, Work',
    ),
    (
      'moved',
      (_Sidebar s) => s.folders.moveFolder('made', 'home'),
      'Home/Field, Home, Work/Quarter, Work',
    ),
    ('deleted', (_Sidebar s) => s.folders.deleteFolder('made'), _asStored),
  ]) {
    test('a folder read before the answer and $name then is not there twice, '
        'and stays so', () async {
      final sidebar = await _Sidebar.open();
      final made = _made(sidebar.folders.createFolder('Field'));
      await sidebar.drawn();
      sidebar.api.server.seedFolderRaw(_raw('made', 'Field'));
      await sidebar.read();
      check(await sidebar.drawn()).equals('Field, Home, Work/Quarter, Work');

      final changed = _made(change(sidebar));
      check(await sidebar.drawn()).equals(after);
      sidebar.api.asked.last.complete();
      check(await changed).isTrue();
      check(await sidebar.drawn()).equals(after);
      sidebar.api.asked.first.complete();
      check(await made).isTrue();
      check(await sidebar.drawn()).equals(after);
    });
  }

  for (final (name, moved, target, deleted, whenMoved, whenNot) in [
    (
      'into it',
      'home',
      'work',
      'work',
      (shown: '', chats: [null, null]),
      (shown: 'Home', chats: ['home', null]),
    ),
    (
      'out of it',
      'q3',
      'home',
      'work',
      (shown: 'Home, Home/Quarter', chats: ['home', 'q3']),
      (shown: 'Home', chats: ['home', null]),
    ),
  ]) {
    for (final taken in [true, false]) {
      test(
        'a delete waits for a move $name, and with that '
        '${taken ? 'made' : 'refused'} clears what the server deletes',
        () async {
          final sidebar = await _Sidebar.open();
          for (final folder in ['home', 'q3']) {
            await sidebar.db.chatsDao.upsertEnvelopeStub(
              id: 'chat-$folder',
              title: 'Tides',
              folderId: Value(folder),
              createdAt: 1,
              updatedAt: 1,
            );
          }
          final asked = sidebar.api.asked;
          final move = _made(sidebar.folders.moveFolder(moved, target));
          await pumpEventQueue();
          final delete = _made(sidebar.folders.deleteFolder(deleted));
          check(await sidebar.drawn()).equals(whenMoved.shown);
          check(asked).length.equals(1);

          taken
              ? asked[0].complete()
              : asked[0].completeError(StateError('no'));
          check(await move).equals(taken);
          final after = taken ? whenMoved : whenNot;
          check(await sidebar.drawn()).equals(after.shown);
          check(asked).length.equals(2);
          asked[1].complete();
          check(await delete).isTrue();
          check(await sidebar.drawn()).equals(after.shown);
          check(
            sidebar.api.server.getFolders().map((f) => f['id']),
          ).unorderedEquals([
            for (final row in await sidebar.db.select(sidebar.db.folders).get())
              row.id,
          ]);
          check([
            for (final folder in ['home', 'q3'])
              (await sidebar.db.chatsDao.getChat('chat-$folder'))!.folderId,
          ]).deepEquals(after.chats);
        },
      );
    }
  }

  test('a folder whose rename is on its way is not the new one of its old '
      'name', () async {
    final sidebar = await _Sidebar.open();
    final asked = sidebar.api.asked;
    final rename = _made(sidebar.folders.renameFolder('home', 'Field'));
    await pumpEventQueue();
    final made = _made(sidebar.folders.createFolder('Home'));
    // Another change shows the list again.
    final other = _made(sidebar.folders.renameFolder('q3', 'Year'));
    check((await sidebar.drawn()).split(', '))
        .unorderedEquals(['Field', '[Home]', 'Work/Year', 'Work']);
    asked[0].complete();
    check(await rename).isTrue();
    asked[1].complete();
    check(await made).isTrue();
    asked[2].complete();
    check(await other).isTrue();
    check((await sidebar.drawn()).split(', '))
        .unorderedEquals(['Field', 'Home', 'Work/Year', 'Work']);
  });

  test('two asked for with one name stand there once', () async {
    final sidebar = await _Sidebar.open();
    final both = [
      for (final name in ['Field', 'field'])
        _made(sidebar.folders.createFolder(name)),
    ];
    check(await sidebar.drawn()).equals('[Field], Home, Work/Quarter, Work');
    for (final asked in sidebar.api.asked) {
      asked.completeError(StateError('refused'));
    }
    check(await Future.wait(both)).deepEquals([false, false]);
    check(await sidebar.drawn()).equals(_asStored);
  });

  test('a folder being made is among no folders that can be opened or '
      'filled', () async {
    final sidebar = await _Sidebar.open();
    final made = _made(sidebar.folders.createFolder('Field'));
    await sidebar.drawn();
    check(sidebar.container.read(foldersProvider).value!.map((f) => f.name))
        .deepEquals(['Home', 'Quarter', 'Work']);
    check(await sidebar.db.select(sidebar.db.folders).get()).length.equals(3);
    sidebar.api.asked.single.complete();
    check(await made).isTrue();
  });

  test(
    'what is refused once the account is back is gone from its list',
    () async {
      for (final (change, shown) in [
        (
          (_Sidebar s) => s.folders.renameFolder('work', 'Field'),
          'Field, Home, Field/Quarter',
        ),
        ((_Sidebar s) => s.folders.deleteFolder('work'), 'Home'),
        (
          (_Sidebar s) => s.folders.createFolder('Field'),
          '[Field], Home, Work/Quarter, Work',
        ),
      ]) {
        final sidebar = await _Sidebar.open();
        final made = _made(change(sidebar));
        await sidebar.drawn();
        final other = AppDatabase(NativeDatabase.memory());
        addTearDown(other.close);
        sidebar.use(other);
        await sidebar.drawn();
        sidebar.use(sidebar.db);
        check(await sidebar.drawn()).equals(shown);
        sidebar.api.asked.single.completeError(StateError('refused'));
        check(await made).isFalse();
        check(await sidebar.drawn()).equals(_asStored);
      }
    },
  );

  test('another account shows nothing of it, whatever the answer', () async {
    for (final answered in [true, false]) {
      final sidebar = await _Sidebar.open();
      final rename = _made(sidebar.folders.renameFolder('work', 'Field'));
      await pumpEventQueue();
      final again = _made(sidebar.folders.renameFolder('work', 'Again'));
      final create = _made(sidebar.folders.createFolder('Shed'));
      await sidebar.drawn();
      check(sidebar.api.asked).length.equals(2);

      final other = AppDatabase(NativeDatabase.memory());
      addTearDown(other.close);
      await other.foldersDao.replaceServerFolders(_Sidebar._stored);
      sidebar.use(other);
      check(await sidebar.drawn()).equals(_asStored);
      for (final asked in sidebar.api.asked.toList()) {
        answered
            ? asked.complete()
            : asked.completeError(StateError('refused'));
      }
      await Future.wait([rename, create]);
      check(await again).isFalse();
      check(await sidebar.drawn()).equals(_asStored);
      check(sidebar.api.asked).length.equals(2);
      check((await other.foldersDao.getFolder('work'))!.name).equals('Work');
    }
  });
}
