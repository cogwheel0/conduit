import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/refused_folder_changes.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import 'package:conduit_core/testing.dart';

class FakeSyncClock implements SyncClock {
  int now = 0;
  @override
  int nowEpochSeconds() => now;
}

class _FolderListClient extends FakeSyncApiClient {
  _FolderListClient(super.server);

  Future<void> Function()? afterList;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getFoldersRaw() async {
    final snapshot = await super.getFoldersRaw();
    await afterList?.call();
    return snapshot;
  }
}

/// Tells when a lock is asked for.
class _ToldLocks extends FolderLocks {
  Completer<void>? asked;

  @override
  Future<T> runExclusive<T>(String chatId, Future<T> Function() body) {
    final run = super.runExclusive(chatId, body);
    asked?.complete();
    asked = null;
    return run;
  }
}

class _RefusesPrompts extends FakeSyncApiClient implements FolderReads {
  _RefusesPrompts(super.server);

  final asked = <Object?>[];
  bool refuses = true;

  /// Runs once: as the folder is read, and as its next change is sent.
  Future<void> Function()? whileRead;
  Future<void> Function()? whileSent;

  @override
  Future<Map<String, dynamic>?> folderData(String id) async {
    final data =
        server.getFolders().singleWhere((f) => f['id'] == id)['data']
            as Map<String, dynamic>?;
    final run = whileRead;
    whileRead = null;
    await run?.call();
    return data;
  }

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    asked.add(data);
    final run = whileSent;
    whileSent = null;
    await run?.call();
    if (refuses) {
      throw const SyncTerminalException(statusCode: 403, message: 'refused');
    }
    return super.updateFolder(id, name: name, data: data, meta: meta);
  }
}

/// Seeds a server-origin folder row (clean) directly.
Future<void> seedServerFolderRow(
  AppDatabase db, {
  required String id,
  String name = 'F',
  String? parentId,
  int updatedAt = 100,
}) async {
  await db
      .into(db.folders)
      .insert(
        FoldersCompanion.insert(
          id: id,
          name: name,
          parentId: Value(parentId),
          createdAt: 50,
          updatedAt: updatedAt,
          serverUpdatedAt: Value(updatedAt),
          dirty: const Value(false),
          deleted: const Value(false),
        ),
      );
}

Map<String, dynamic> rawFolder(
  String id, {
  String name = 'F',
  int updatedAt = 100,
}) => <String, dynamic>{
  'id': id,
  'name': name,
  'parent_id': null,
  'created_at': 50,
  'updated_at': updatedAt,
};

void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late ConversationLocks chatLocks;
  late _ToldLocks folderLocks;
  late IdRemapper remapper;
  late FakeSyncClock clock;
  late PushSync push;

  setUp(() {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    chatLocks = ConversationLocks();
    folderLocks = _ToldLocks();
    remapper = IdRemapper(db);
    clock = FakeSyncClock()..now = 7000;
    push = PushSync(
      client: client,
      db: db,
      chatLocks: chatLocks,
      folderLocks: folderLocks,
      clock: clock,
      remapper: remapper,
    );
  });

  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  group('pull LWW is dirty-aware (§7.6)', () {
    test(
      'a delayed list cannot delete a folder created during the read',
      () async {
        await seedServerFolderRow(db, id: 'removed');
        server.seedFolder('listed');
        final delayed = _FolderListClient(server)
          ..afterList = () =>
              db.foldersDao.upsertServerFolder(rawFolder('new'));
        final pull = PullSync(client: delayed, db: db, locks: chatLocks);
        await pull.run();
        check(await db.foldersDao.getFolder('removed')).isNull();
        check(await db.foldersDao.getFolder('listed')).isNotNull();
        check(await db.foldersDao.getFolder('new')).isNotNull();

        // A later list is authoritative again.
        delayed.afterList = null;
        await pull.run();
        check(await db.foldersDao.getFolder('new')).isNull();
      },
    );

    test(
      'a dirty local folder edit is NOT clobbered by the server payload',
      () async {
        // Local edit pending push: name 'Local', dirty.
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: 'f1',
                name: 'Local',
                createdAt: 50,
                updatedAt: 100,
                serverUpdatedAt: const Value(100),
                dirty: const Value(true),
              ),
            );

        // Server still has the OLD name.
        await db.foldersDao.replaceServerFolders([
          rawFolder('f1', name: 'Server'),
        ]);

        final f1 = await db.foldersDao.getFolder('f1');
        check(f1!.name).equals('Local'); // local wins
        check(f1.dirty).isTrue();
      },
    );

    test(
      'a local tombstone is NOT resurrected by the server payload',
      () async {
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: 'f2',
                name: 'Gone',
                createdAt: 50,
                updatedAt: 100,
                deleted: const Value(true),
                dirty: const Value(true),
              ),
            );

        await db.foldersDao.replaceServerFolders([
          rawFolder('f2', name: 'Back'),
        ]);

        final f2 = await db.foldersDao.getFolder('f2');
        check(f2!.deleted).isTrue(); // not resurrected
        check(f2.name).equals('Gone');
      },
    );

    test(
      'a clean server-absent folder is purged (genuine server delete)',
      () async {
        await seedServerFolderRow(db, id: 'stale');
        // Payload no longer contains 'stale'.
        await db.foldersDao.replaceServerFolders([rawFolder('survivor')]);

        check(await db.foldersDao.getFolder('stale')).isNull();
        check(await db.foldersDao.getFolder('survivor')).isNotNull();
      },
    );

    test(
      'a dirty local-create absent from the server SURVIVES the purge',
      () async {
        // local:-create not yet pushed: dirty, absent from server.
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: 'local:new',
                name: 'Fresh',
                createdAt: 0,
                updatedAt: 0,
                serverUpdatedAt: const Value(null),
                dirty: const Value(true),
              ),
            );

        await db.foldersDao.replaceServerFolders([rawFolder('other')]);

        check(await db.foldersDao.getFolder('local:new')).isNotNull();
      },
    );

    test(
      'a clean server folder is upserted server-origin (dirty=false)',
      () async {
        await db.foldersDao.replaceServerFolders([rawFolder('s', name: 'Srv')]);
        final f = await db.foldersDao.getFolder('s');
        check(f!.name).equals('Srv');
        check(f.dirty).isFalse();
        check(f.serverUpdatedAt).equals(100);
      },
    );
  });

  group('FoldersDao local-mutation methods enqueue outbox ops', () {
    test(
      'upsertFolderWithOutbox (create) writes dirty row + folderUpsert op',
      () async {
        await folderLocks.runExclusive('local:fnew', () async {
          await db.foldersDao.upsertFolderWithOutbox(
            id: 'local:fnew',
            name: 'New Folder',
            createIfAbsent: true,
          );
        });

        final row = await db.foldersDao.getFolder('local:fnew');
        check(row!.dirty).isTrue();
        check(row.serverUpdatedAt).isNull();

        final ops = await db.outboxDao.pendingForChat('local:fnew');
        check(ops.length).equals(1);
        check(ops.single.kind).equals(OutboxKind.folderUpsert.name);
        final payload = jsonDecode(ops.single.payload) as Map<String, dynamic>;
        check(payload['createIfAbsent']).equals(true);
        check(payload['name']).equals('New Folder');
      },
    );

    test(
      'upsertFolderWithOutbox (edit) marks an existing folder dirty',
      () async {
        await seedServerFolderRow(db, id: 'f', name: 'Old');
        await folderLocks.runExclusive('f', () async {
          await db.foldersDao.upsertFolderWithOutbox(
            id: 'f',
            name: 'Renamed',
            createIfAbsent: false,
          );
        });
        final row = await db.foldersDao.getFolder('f');
        check(row!.name).equals('Renamed');
        check(row.dirty).isTrue();
        // serverUpdatedAt preserved (LWW gate keys off dirty, not the clock).
        check(row.serverUpdatedAt).equals(100);
      },
    );

    test(
      'upsertFolderWithOutbox preserves parent when edit omits parentId',
      () async {
        await seedServerFolderRow(db, id: 'f', name: 'Old', parentId: 'parent');
        await folderLocks.runExclusive('f', () async {
          await db.foldersDao.upsertFolderWithOutbox(
            id: 'f',
            name: 'Renamed',
            createIfAbsent: false,
          );
        });

        final row = await db.foldersDao.getFolder('f');
        check(row!.parentId).equals('parent');

        final ops = await db.outboxDao.pendingForChat('f');
        final payload = jsonDecode(ops.single.payload) as Map<String, dynamic>;
        check(payload.containsKey('parentId')).isFalse();
      },
    );

    test(
      'upsertFolderWithOutbox can explicitly move a folder to root',
      () async {
        await seedServerFolderRow(db, id: 'f', name: 'Old', parentId: 'parent');
        await folderLocks.runExclusive('f', () async {
          await db.foldersDao.upsertFolderWithOutbox(
            id: 'f',
            parentId: const Value(null),
            createIfAbsent: false,
          );
        });

        final row = await db.foldersDao.getFolder('f');
        check(row!.parentId).isNull();

        final ops = await db.outboxDao.pendingForChat('f');
        final payload = jsonDecode(ops.single.payload) as Map<String, dynamic>;
        check(payload.containsKey('parentId')).isTrue();
        check(payload['parentId']).isNull();
      },
    );

    test(
      'tombstoneFolderWithOutbox tombstones + enqueues folderDelete',
      () async {
        await seedServerFolderRow(db, id: 'f');
        await folderLocks.runExclusive('f', () async {
          await db.foldersDao.tombstoneFolderWithOutbox('f');
        });
        final row = await db.foldersDao.getFolder('f');
        check(row!.deleted).isTrue();
        check(row.dirty).isTrue();
        final ops = await db.outboxDao.pendingForChat('f');
        check(ops.single.kind).equals(OutboxKind.folderDelete.name);
      },
    );

    test(
      'tombstoneFolderWithOutbox drops an annihilated local create',
      () async {
        await folderLocks.runExclusive('local:fdelete', () async {
          await db.foldersDao.upsertFolderWithOutbox(
            id: 'local:fdelete',
            name: 'Delete Me',
            createIfAbsent: true,
          );
          check(
            (await db.outboxDao.pendingForChat('local:fdelete'))
                .map((op) => op.kind),
          ).deepEquals([OutboxKind.folderUpsert.name]);

          await db.foldersDao.tombstoneFolderWithOutbox('local:fdelete');
        });

        check(await db.foldersDao.getFolder('local:fdelete')).isNull();
        check(await db.outboxDao.pendingForChat('local:fdelete')).isEmpty();
      },
    );

    test('dropLocalFolder removes a local create + its pending ops', () async {
      await folderLocks.runExclusive('local:f', () async {
        await db.foldersDao.upsertFolderWithOutbox(
          id: 'local:f',
          name: 'X',
          createIfAbsent: true,
        );
      });
      await folderLocks.runExclusive('local:f', () async {
        await db.foldersDao.dropLocalFolder('local:f');
      });
      check(await db.foldersDao.getFolder('local:f')).isNull();
      check(await db.outboxDao.pendingForChat('local:f')).isEmpty();
    });

    test('a folder deleted while a create that reached the server waits to '
        'run again is deleted on the server too', () async {
      await folderLocks.runExclusive('local:fsent', () async {
        await db.foldersDao.upsertFolderWithOutbox(
          id: 'local:fsent',
          name: 'Seed trays',
          createIfAbsent: true,
        );
      });
      final create = (await db.outboxDao.pendingForChat('local:fsent')).single;
      // The create reaches the server and the folder takes its server id,
      // but the create's done mark is lost...
      await push.pushFolderUpsert(
        jsonDecode(create.payload) as Map<String, dynamic>,
      );
      final serverId =
          server.getFolders().singleWhere((f) => f['name'] == 'Seed trays')['id']
              as String;
      check(await db.foldersDao.getFolder(serverId)).isNotNull();
      // ...and the folder is deleted before the create runs again.
      await folderLocks.runExclusive(
        serverId,
        () => db.foldersDao.tombstoneFolderWithOutbox(serverId),
      );

      final pending = await db.outboxDao.pendingForChat(serverId);
      check(
        pending.map((op) => op.kind),
      ).deepEquals([OutboxKind.folderDelete.name]);
      await push.pushFolderDelete(serverId);
      await db.outboxDao.markDone(pending.single.seq);

      check(server.getFolders().where((f) => f['id'] == serverId)).isEmpty();
    });
  });

  group('pushFolderDelete uses delete_contents=false (§7.6 BINDING)', () {
    test('a contained chat is re-parented to root, NOT deleted', () async {
      server.seedFolder('folderX');
      server.seedChat(
        id: 'inside',
        blob: <String, dynamic>{'id': '', 'title': 'inside'},
        createdAt: 50,
        updatedAt: 100,
        folderId: 'folderX',
      );

      await folderLocks.runExclusive('folderX', () async {
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: 'folderX',
                name: 'X',
                createdAt: 50,
                updatedAt: 100,
                deleted: const Value(true),
                dirty: const Value(true),
              ),
            );
      });

      await push.pushFolderDelete('folderX');

      // The contained chat survives (re-parented to root), proving
      // delete_contents=false reached the server.
      final chat = server.getChatById('inside');
      check(chat).isNotNull();
      check(chat!['folder_id']).isNull();
      // Local folder row purged after confirm.
      check(await db.foldersDao.getFolder('folderX')).isNull();
    });
  });

  group('folder-before-chat ordering (§7.6 non-negotiable 6)', () {
    test('pushUpdateChat does NOT send a local:-prefixed folder id; leaves the '
        'chat dirty and lets the drainer back off the existing op', () async {
      // A server chat whose folderId points at a still-local folder.
      await db.foldersDao.upsertFolderWithOutbox(
        id: 'local:pendingFolder',
        name: 'Pending',
        createIfAbsent: true,
      );
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'chat1',
              title: 'Chat',
              folderId: const Value('local:pendingFolder'),
              createdAt: 50,
              updatedAt: 100,
              serverUpdatedAt: const Value(100),
              dirty: const Value(true),
              bodySynced: const Value(true),
              rawExtra: const Value('{}'),
              blobMeta: Value(
                jsonEncode(<String, dynamic>{
                  'v': 1,
                  'blobHadTitle': true,
                  'blobTitleValue': 'Chat',
                  'blobHadHistory': true,
                  'historyHadMessages': true,
                  'historyHadCurrentId': false,
                  'historyExtra': <String, dynamic>{},
                  'unmappableMessages': <String, dynamic>{},
                }),
              ),
            ),
          );
      // Register the chat server-side (so updateChat finds it) at root.
      server.seedChat(
        id: 'chat1',
        blob: <String, dynamic>{'id': '', 'title': 'Chat'},
        createdAt: 50,
        updatedAt: 100,
      );

      await check(
        push.pushUpdateChat(
          'chat1',
          edits: ChatUpdateEdits.decode('{"v":2,"folderEdit":true}'),
        ),
      ).throws<OutboxDeferralException>();

      // No server write/move happens while the folder id is still local.
      check(client.updateChatCalls).equals(0);
      check(server.getChatById('chat1')!['folder_id']).isNull();
      // Chat stays dirty; when run through OutboxDrainer, the same op backs
      // off instead of completing and enqueueing a fresh immediate retry.
      final chat = await db.chatsDao.getChat('chat1');
      check(chat!.dirty).isTrue();
      check(await db.outboxDao.pendingForChat('chat1')).isEmpty();
    });

    test(
      'after the folder is remapped to a server id, pushUpdateChat sends the '
      'real folder id and clears dirty',
      () async {
        // Seed a real server folder + a server chat at root.
        server.seedFolder('serverFolder');
        server.seedChat(
          id: 'chat2',
          blob: <String, dynamic>{'id': '', 'title': 'Chat2'},
          createdAt: 50,
          updatedAt: 100,
        );
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: 'chat2',
                title: 'Chat2',
                folderId: const Value('local:atlas'),
                createdAt: 50,
                updatedAt: 100,
                serverUpdatedAt: const Value(100),
                dirty: const Value(true),
                bodySynced: const Value(true),
                rawExtra: const Value('{}'),
                blobMeta: Value(
                  jsonEncode(<String, dynamic>{
                    'v': 1,
                    'blobHadTitle': true,
                    'blobTitleValue': 'Chat2',
                    'blobHadHistory': true,
                    'historyHadMessages': true,
                    'historyHadCurrentId': false,
                    'historyExtra': <String, dynamic>{},
                    'unmappableMessages': <String, dynamic>{},
                  }),
                ),
              ),
            );

        await remapper.remapFolder(
          localId: 'local:atlas',
          serverId: 'serverFolder',
          serverUpdatedAt: 101,
        );
        final update = (await db.outboxDao.pendingForChat('chat2')).single;
        expect(jsonDecode(update.payload), {'v': 2, 'folderEdit': true});
        await push.pushUpdateChat('chat2');

        // The real folder id reached the server.
        check(server.getChatById('chat2')!['folder_id']).equals('serverFolder');
        final chat = await db.chatsDao.getChat('chat2');
        check(chat!.dirty).isFalse();
      },
    );
  });

  group('a project edit drains as a key-by-key patch (§7.6)', () {
    test('a refused change is told with what was written, leaves the folder '
        'as the server has it, and holds up no later one', () async {
      server.seedFolderRaw({
        ...rawFolder('p', name: 'Project'),
        'data': {
          'system_prompt': 'As it was',
          'model_ids': ['m-a'],
        },
      });
      await db.foldersDao.replaceServerFolders(server.getFolders());
      final refusing = _RefusesPrompts(server);
      final told = <FolderRefusal>[];
      var session = Object();
      OutboxDrainer drainer({bool settles = true}) => OutboxDrainer(
        db: db,
        clock: clock,
        backoff: Backoff(jitter: () => 0.0),
        isOnline: () => true,
        completion: _NoCompletion(),
        adapters: [
          ChatAdapter(
            pull: PullSync(
              client: refusing,
              db: db,
              locks: ConversationLocks(),
            ),
            push: PushSync(
              client: refusing,
              db: db,
              chatLocks: chatLocks,
              folderLocks: folderLocks,
              clock: clock,
              remapper: remapper,
            ),
            refusedFolders: settles
                ? RefusedFolderChanges(
                    db: db,
                    locks: folderLocks,
                    client: refusing,
                    session: () => session,
                    tell: told.add,
                  )
                : null,
          ),
        ],
      );
      Future<void> save(String key, Object value) => folderLocks.runExclusive(
        'p',
        () => db.foldersDao.patchFolderDataWithOutbox(
          id: 'p',
          dataPatch: {key: value},
        ),
      );
      Future<Map<String, dynamic>> data() async =>
          folderFromRow((await db.foldersDao.getFolder('p'))!).data!;
      Future<Object?> prompt() async => (await data())['system_prompt'];

      // Set aside by a version that didn't know what to do with it.
      await save('system_prompt', 'Refused');
      await drainer(settles: false).drain();
      check(await prompt()).equals('Refused');

      // Another session comes into use while the folder's lock is waited for.
      final settling = drainer();
      final lock = Completer<void>();
      final waiting = Completer<void>();
      refusing.whileRead = () async {
        unawaited(folderLocks.runExclusive('p', () => lock.future));
        folderLocks.asked = waiting;
      };
      final draining = settling.drain();
      await waiting.future;
      session = Object();
      lock.complete();
      await draining;
      check(await prompt()).equals('Refused');
      check(told).isEmpty();
      check(await db.select(db.outboxOps).get()).length.equals(1);

      // The models are changed here before the refusal is settled.
      clock.now += 3600;
      refusing.whileRead = () async {
        await save('model_ids', ['m-b']);
        refusing.refuses = false;
        refusing.whileSent = () async {
          check(await data()).deepEquals({
            'system_prompt': 'As it was',
            'model_ids': ['m-b'],
          });
          check((await db.foldersDao.getFolder('p'))!.dirty).isTrue();
        };
      };
      await settling.drain();
      check(refusing.whileSent).isNull();
      check(refusing.asked.last).isA<Map<String, dynamic>>().deepEquals({
        'model_ids': ['m-b'],
      });
      check(await prompt()).equals('As it was');
      check((await db.foldersDao.getFolder('p'))!.dirty).isFalse();
      check(told.single.name).equals('Project');
      check(told.single.data).deepEquals({'system_prompt': 'Refused'});

      await save('system_prompt', 'Taken');
      await settling.drain();
      check(await prompt()).equals('Taken');
      check(server.getFolders().single['data'])
          .isA<Map<String, dynamic>>()
          .deepEquals({
            'system_prompt': 'Taken',
            'model_ids': ['m-b'],
          });
      check(told).length.equals(1);
    });

    test('keys another client changed meanwhile survive the push', () async {
      const files = [
        {'type': 'collection', 'id': 'kb-1', 'name': 'Docs'},
      ];
      server.seedFolderRaw(<String, dynamic>{
        'id': 'p',
        'name': 'Project',
        'created_at': 50,
        'updated_at': 100,
        'data': {
          'system_prompt': 'Be brief',
          'files': files,
          'custom': {'k': 1},
        },
      });
      await db.foldersDao.replaceServerFolders(server.getFolders());

      // Another client edits the prompt after this device last synced, then
      // this device saves the default models offline and later drains.
      server.updateFolder(
        'p',
        data: {'system_prompt': 'Changed on the other client'},
      );
      await folderLocks.runExclusive('p', () async {
        await db.foldersDao.patchFolderDataWithOutbox(
          id: 'p',
          dataPatch: {
            'model_ids': ['m-a', 'm-b'],
          },
        );
      });
      final op = (await db.outboxDao.pendingForChat('p')).single;
      await push.pushFolderUpsert(
        jsonDecode(op.payload) as Map<String, dynamic>,
      );

      check(server.getFolders().single['data'])
          .isA<Map<String, dynamic>>()
          .deepEquals({
            'system_prompt': 'Changed on the other client',
            'files': files,
            'custom': {'k': 1},
            'model_ids': ['m-a', 'm-b'],
          });
      check((await db.foldersDao.getFolder('p'))!.dirty).isFalse();
    });
  });

  group('a folder the user opens or closes is kept on the server', () {
    // As the sidebar saves it: at once, without the folder lock.
    Future<bool> tap(String id, bool isExpanded) => db.foldersDao
        .setFolderExpandedWithOutbox(id: id, isExpanded: isExpanded);

    Future<bool> expandedHere(String id) async =>
        folderFromRow((await db.foldersDao.getFolder(id))!).isExpanded;

    Future<void> drainOnce(String id) async {
      final op = (await db.outboxDao.pendingForChat(id)).single;
      await push.pushFolderUpsert(
        jsonDecode(op.payload) as Map<String, dynamic>,
      );
      await db.outboxDao.markDone(op.seq);
    }

    OutboxDrainer drainer(
      AppDatabase database,
      PushSync databasePush, {
      bool Function()? isOnline,
    }) => OutboxDrainer(
      db: database,
      clock: clock,
      backoff: Backoff(jitter: () => 0.0),
      isOnline: isOnline ?? () => true,
      completion: _NoCompletion(),
      adapters: [
        ChatAdapter(
          pull: PullSync(
            client: client,
            db: database,
            locks: ConversationLocks(),
          ),
          push: databasePush,
        ),
      ],
    );

    test('a tap is kept on the row and queued with only that choice', () async {
      await seedServerFolderRow(db, id: 'f');

      check(await tap('f', true)).isTrue();

      // Not dirty: that would hold back the folder's other server changes,
      // its project defaults among them, until the push lands.
      check((await db.foldersDao.getFolder('f'))!.dirty).isFalse();
      check(await expandedHere('f')).isTrue();
      final op = (await db.outboxDao.pendingForChat('f')).single;
      check(op.kind).equals(OutboxKind.folderUpsert.name);
      check(jsonDecode(op.payload) as Map<String, dynamic>).deepEquals({
        'folderId': 'f',
        'createIfAbsent': false,
        'isExpanded': true,
      });
    });

    // An op holding only the expanded flag matched no branch of the push, and
    // was marked done without a request.
    test('repeated taps send the last one, once', () async {
      server.seedFolderRaw(rawFolder('f')..['is_expanded'] = false);
      await db.foldersDao.replaceServerFolders(server.getFolders());

      await tap('f', true);
      await tap('f', false);
      await tap('f', true);
      check(await db.outboxDao.pendingForChat('f')).length.equals(1);
      await drainOnce('f');

      check(client.updateFolderExpandedStarts).deepEquals(['f']);
      check(server.getFolders().single['is_expanded']).equals(true);
    });

    test('a pull does not undo a tap still to be sent, and brings the rest',
        () async {
      server.seedFolderRaw(rawFolder('f')..['is_expanded'] = false);
      await db.foldersDao.replaceServerFolders(server.getFolders());
      await tap('f', true);
      server.updateFolder('f', name: 'Renamed on the web');

      await db.foldersDao.replaceServerFolders(server.getFolders());
      check(await expandedHere('f')).isTrue();
      check((await db.foldersDao.getFolder('f'))!.name)
          .equals('Renamed on the web');

      final before = await db.foldersDao.beforePull();
      final was = [
        for (final raw in server.getFolders()) {...raw},
      ];
      await drainOnce('f');
      // One asked for before it was sent comes only now.
      await db.foldersDao.replaceServerFolders(was, before: before);
      check(await expandedHere('f')).isTrue();
      await db.foldersDao.replaceServerFolders(server.getFolders());
      check(await expandedHere('f')).isTrue();
    });

    test('nor does a server copy of the folder saved after another edit',
        () async {
      await seedServerFolderRow(db, id: 'f');
      await tap('f', true);

      await db.foldersDao.upsertServerFolder(
        rawFolder('f', name: 'Renamed')..['is_expanded'] = false,
      );

      check(await expandedHere('f')).isTrue();
      check((await db.foldersDao.getFolder('f'))!.name).equals('Renamed');
    });

    // A push holds the folder lock until its request ends; a tap made then
    // waited behind it, and was lost if the app was closed meanwhile.
    test('a tap made while the last one is sent is kept, then sent after it',
        () async {
      server.seedFolderRaw(rawFolder('f')..['is_expanded'] = false);
      await db.foldersDao.replaceServerFolders(server.getFolders());
      final gate = Completer<void>();
      client.updateFolderExpandedGate = gate.future;
      await tap('f', true);
      final sending = drainer(db, push);
      final drained = sending.drain();
      final starts = client.updateFolderExpandedStarts;
      for (var i = 0; i < 100 && starts.isEmpty; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      check(starts).deepEquals(['f']);

      check(await tap('f', false)).isTrue();
      check(await expandedHere('f')).isFalse();

      gate.complete();
      await drained;
      await sending.drain();
      check(starts).deepEquals(['f', 'f']);
      check(server.getFolders().single['is_expanded']).equals(false);
      check(await db.outboxDao.pendingForChat('f')).isEmpty();
    });

    test('a folder gone from the server is dropped, as for its other edits',
        () async {
      await seedServerFolderRow(db, id: 'gone');
      await tap('gone', true);

      await drainOnce('gone');

      check(await db.foldersDao.getFolder('gone')).isNull();
      check(await db.outboxDao.pendingForChat('gone')).isEmpty();
    });

    // The server keeps only the owner's choice, and answers anyone else's
    // without saving it.
    test('a folder shared with this account stays as it is here', () async {
      await db.foldersDao.replaceServerFolders([
        {...rawFolder('s'), 'shared': true, 'is_expanded': false},
      ]);

      check(await tap('s', true)).isFalse();

      check(await expandedHere('s')).isFalse();
      check(await db.outboxDao.pendingForChat('s')).isEmpty();
    });

    test('a folder not created on the server yet is not queued', () async {
      await folderLocks.runExclusive('local:new', () async {
        await db.foldersDao.upsertFolderWithOutbox(
          id: 'local:new',
          name: 'New',
          createIfAbsent: true,
        );
      });

      check(await tap('local:new', true)).isFalse();

      final op = (await db.outboxDao.pendingForChat('local:new')).single;
      check(jsonDecode(op.payload) as Map<String, dynamic>)
          .not((it) => it.containsKey('isExpanded'));
    });

    test('a tap made offline survives a restart and is sent once online',
        () async {
      final dir = await Directory.systemTemp.createTemp('folder-expanded');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/server.sqlite');
      var online = false;
      server.seedFolderRaw(rawFolder('f')..['is_expanded'] = false);

      // A launch of the app: the same database file, opened afresh.
      Future<void> drainFresh() async {
        final database = AppDatabase(NativeDatabase(file));
        final drainRemapper = IdRemapper(database);
        final drainPush = PushSync(
          client: client,
          db: database,
          chatLocks: ConversationLocks(),
          folderLocks: FolderLocks(),
          clock: clock,
          remapper: drainRemapper,
        );
        try {
          await drainer(database, drainPush, isOnline: () => online).drain();
        } finally {
          await drainRemapper.dispose();
          await database.close();
        }
      }

      final before = AppDatabase(NativeDatabase(file));
      await before.foldersDao.replaceServerFolders(server.getFolders());
      await before.foldersDao.setFolderExpandedWithOutbox(
        id: 'f',
        isExpanded: true,
      );
      await before.close();

      // Offline, nothing is sent; the app is then closed and opened again.
      await drainFresh();
      check(client.updateFolderExpandedStarts).isEmpty();

      // Back online, a send that fails is tried again, as for other edits.
      online = true;
      client.failWriteIds.add('f');
      clock.now += 10;
      await drainFresh();
      check(server.getFolders().single['is_expanded']).equals(false);

      client.failWriteIds.clear();
      clock.now += 120;
      await drainFresh();
      check(server.getFolders().single['is_expanded']).equals(true);

      final after = AppDatabase(NativeDatabase(file));
      addTearDown(after.close);
      check(await after.outboxDao.pendingForChat('f')).isEmpty();
    });
  });
}

final class _NoCompletion implements RequestCompletionRunner {
  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) => throw StateError('no completion is queued by a folder edit');
}
