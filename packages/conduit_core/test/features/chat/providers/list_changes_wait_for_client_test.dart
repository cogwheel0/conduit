import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'server-1',
  name: 'Garden server',
  url: 'https://garden.invalid',
);

/// Takes each change of the list, and notes it.
final class _Api extends ApiService {
  _Api() : super(serverConfig: _server, workerManager: WorkerManager());

  final sent = <String>[];

  @override
  Future<void> archiveConversation(String id, bool archived) async =>
      sent.add('archive $id');

  @override
  Future<void> deleteConversation(String id) async => sent.add('delete $id');

  @override
  Future<void> pinConversation(String id, bool pinned) async =>
      sent.add('pin $id');

  @override
  Future<void> updateConversation(
    String id, {
    String? title,
    String? systemPrompt,
    List<String>? models,
    ApiAuthSnapshot? authSnapshot,
  }) async => sent.add('rename $id');

  @override
  Future<Map<String, dynamic>> createFolder({
    ApiAuthSnapshot? authSnapshot,
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    sent.add('new folder $name');
    return {'id': 'made', 'name': name, 'parent_id': parentId};
  }

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    sent.add('rename folder $id');
    return null;
  }

  @override
  Future<void> updateFolderParent(
    String id,
    String? parentId, {
    ApiAuthSnapshot? authSnapshot,
  }) async => sent.add('move folder $id');

  @override
  Future<bool> deleteFolderRaw(
    String id, {
    bool deleteContents = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    sent.add('delete folder $id');
    return true;
  }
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

  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
}

void main() {
  late AppDatabase db;
  late _Api asked;
  late _Api rebuilt;
  late _Api? client;
  late Object session;
  late Completer<ServerConfig?> configRead;
  late ProviderContainer container;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    asked = _Api();
    addTearDown(asked.dispose);
    rebuilt = _Api();
    addTearDown(rebuilt.dispose);
    client = asked;
    session = Object();
    configRead = Completer()..complete(_server);
    await db.foldersDao.replaceServerFolders([
      for (final (id, parent) in [('work', null), ('q3', 'work')])
        {
          'id': id,
          'name': id,
          'parent_id': parent,
          'created_at': 1,
          'updated_at': 1,
        },
    ]);
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith(
          (ref) => ref.watch(apiServiceProvider) == null ? null : db,
        ),
        apiServiceProvider.overrideWith((ref) => client),
        activeServerProvider.overrideWith((ref) => configRead.future),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(null),
        foldersAvailableProvider.overrideWith(
          (ref) => ref.watch(apiServiceProvider) != null,
        ),
        primarySyncProvider.overrideWithValue(_Sync()),
        syncEngineProvider.overrideWith(_Engine.new),
      ],
    );
    addTearDown(container.dispose);
    // The list on screen.
    container.listen(foldersProvider, (_, _) {});
    await container.read(activeServerProvider.future);
    await container.read(foldersProvider.future);
  });

  void setClient(_Api? next) {
    client = next;
    container.invalidate(apiServiceProvider);
  }

  Folders folders() => container.read(foldersProvider.notifier);

  for (final (sent, change) in <(String, Future<Object?> Function())>[
    ('archive chat', () => archiveConversation(container, 'chat', true)),
    ('delete chat', () => deleteConversation(container, 'chat')),
    ('new folder Seeds', () => folders().createFolder('Seeds')),
    ('rename folder work', () => folders().renameFolder('work', 'Beds')),
    ('move folder q3', () => folders().moveFolder('q3', null)),
    ('delete folder work', () => folders().deleteFolder('work')),
  ]) {
    for (final accountChanges in [false, true]) {
      test('$sent, asked for while the connection is made again, '
          '${accountChanges ? 'is not sent as another account' : 'waits for it'}',
          () async {
        setClient(null);
        configRead = Completer();
        container.invalidate(activeServerProvider);

        Object? refused;
        final changing = change().then<void>(
          (_) {},
          onError: (Object error) => refused = error,
        );
        await pumpEventQueue();
        if (accountChanges) {
          session = Object();
          container.invalidate(openWebUiAuthSessionEpochProvider);
        }
        setClient(rebuilt);
        configRead.complete(_server);
        await changing;

        check(asked.sent).isEmpty();
        check(rebuilt.sent).deepEquals([if (!accountChanges) sent]);
        if (accountChanges) {
          check(refused).isA<OpenWebUiAccountChangedException>();
        } else {
          check(refused).isNull();
        }
      });
    }
  }

  test('a folder made while the connection is made again is listed', () async {
    setClient(null);
    configRead = Completer();
    container.invalidate(activeServerProvider);

    final making = folders().createFolder('Seeds', parentId: 'work');
    await pumpEventQueue();
    setClient(rebuilt);
    configRead.complete(_server);
    await making;

    final listed = await container.read(foldersProvider.future);
    check([for (final folder in listed) folder.name]).contains('Seeds');
  });

  for (final (sent, change) in <(String, Future<void> Function())>[
    ('archive', () => archiveConversation(container, 'local:new', true)),
    ('delete', () => deleteConversation(container, 'local:new')),
    ('pin', () => pinConversation(container, 'local:new', true)),
    (
      'rename',
      () => renameOpenWebUiConversation(container, 'local:new', 'Seeds'),
    ),
  ]) {
    test('a chat created on the server while its $sent waits for it is known '
        'there by its new id, and has that one\'s lock', () async {
      await db.chatsDao.upsertEnvelopeStub(
        id: 'local:new',
        title: 'New',
        createdAt: 1,
        updatedAt: 1,
      );
      final locks = container.read(chatLocksProvider);
      final created = Completer<void>();
      final pulled = Completer<void>();
      final creating = locks.runExclusive('local:new', () => created.future);
      final pulling = locks.runExclusive('srv-new', () => pulled.future);

      final changing = change();
      await pumpEventQueue();
      final remapper = IdRemapper(db);
      addTearDown(remapper.dispose);
      await remapper.remapChat(
        localId: 'local:new',
        serverId: 'srv-new',
        serverCreatedAt: 1,
        serverUpdatedAt: 1,
      );
      created.complete();
      await creating;
      await pumpEventQueue();
      // A pull still writes the chat under its new id.
      check(asked.sent).isEmpty();
      pulled.complete();
      await pulling;
      await changing;

      check(asked.sent).deepEquals(['$sent srv-new']);
    });
  }
}
