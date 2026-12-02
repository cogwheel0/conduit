import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/composer_drafts_dao.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Inserts a `local:` chat with [messageCount] messages straight into the db,
/// bypassing the pull path (these rows are local-only, pre-remap).
Future<void> seedLocalChat(
  AppDatabase db, {
  required String id,
  int messageCount = 2,
  String? folderId,
  bool dirty = true,
}) async {
  await db
      .into(db.chats)
      .insert(
        ChatsCompanion.insert(
          id: id,
          title: 'Title $id',
          folderId: Value(folderId),
          currentMessageId: Value('$id-m$messageCount'),
          createdAt: 100,
          updatedAt: 200,
          dirty: Value(dirty),
          bodySynced: const Value(false),
          blobMeta: Value(
            jsonEncode(<String, dynamic>{
              'v': 1,
              'blobHadTitle': true,
              'blobTitleValue': 'Title $id',
              'blobHadHistory': true,
              'historyHadMessages': true,
              'historyHadCurrentId': true,
              'historyExtra': <String, dynamic>{},
              'unmappableMessages': <String, dynamic>{},
            }),
          ),
        ),
      );
  for (var i = 1; i <= messageCount; i++) {
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: '$id-m$i',
            chatId: id,
            parentId: Value(i == 1 ? null : '$id-m${i - 1}'),
            role: i.isOdd ? 'user' : 'assistant',
            content: 'message $i of $id',
            createdAt: 1000 + i,
            orderIndex: i - 1,
            payload: jsonEncode(<String, dynamic>{
              'id': '$id-m$i',
              'role': i.isOdd ? 'user' : 'assistant',
              'content': 'message $i of $id',
            }),
            dirty: Value(dirty),
          ),
        );
  }
}

/// Inserts a raw outbox op (the OutboxDao is built concurrently; the remapper
/// only rewrites the `chat_id` column via raw SQL, so tests seed rows the same
/// way).
Future<int> seedOutbox(
  AppDatabase db, {
  required String kind,
  required String chatId,
  String status = 'pending',
  String? contentHash,
}) async {
  return db
      .into(db.outboxOps)
      .insert(
        OutboxOpsCompanion.insert(
          kind: kind,
          chatId: Value(chatId),
          status: Value(status),
          contentHash: Value(contentHash),
        ),
      );
}

Future<List<MessageRow>> messagesFor(AppDatabase db, String chatId) {
  return (db.select(db.messages)..where((t) => t.chatId.equals(chatId))).get();
}

Future<List<OutboxOp>> allOutbox(AppDatabase db) {
  return db.select(db.outboxOps).get();
}

void main() {
  late AppDatabase db;
  late IdRemapper remapper;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    remapper = IdRemapper(db);
  });

  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  group('words the sync gave back to a chat\'s draft', () {
    test('follow a remapped chat, go with its draft, and only into a chat '
        'that is there', () async {
      const localId = 'local:herbs';
      const serverId = 'srv-herbs';
      await seedLocalChat(db, id: localId);
      await db.composerDraftsDao.saveDraft(
        scope: 'chat',
        chatId: localId,
        content: 'Typed here',
        updatedAt: 10,
      );
      await db.composerDraftsDao.appendRecovered(localId, 'And the basil?');

      await remapper.remapChat(
        localId: localId,
        serverId: serverId,
        serverCreatedAt: 500,
        serverUpdatedAt: 600,
      );

      // A host that cannot read the stored draft refuses to join: the words
      // stay apart, the draft as it was.
      Future<String?> open(String? Function(String?, String) join) async =>
          (await db.composerDraftsDao.readDraftOnOpen(
            'chat',
            serverId,
            join: join,
          )).content;
      check(await open((_, _) => null)).equals('Typed here');
      check(await open((draft, words) => '$draft|$words'))
          .equals('Typed here|And the basil?');
      // Joined once.
      check(await open((draft, words) => '$draft|$words'))
          .equals('Typed here|And the basil?');
      await db.composerDraftsDao.appendRecovered(serverId, 'And the mint?');
      await db.composerDraftsDao.deleteChatDraft(serverId);
      check(await db.select(db.composerDrafts).get()).isEmpty();
      await check(db.composerDraftsDao.appendRecovered('srv-gone', 'Lost?'))
          .throws<StateError>();
    });
  });

  for (final ending in ['', '  ', '\n']) {
    test('a save takes only the words its read offered, and only once it is '
        'stored (the words ending ${jsonEncode(ending)})', () async {
      const chatId = 'local:mint';
      await seedLocalChat(db, id: chatId);
      final store = ComposerDraftStore(db);
      Future<List<String>> waiting() async => [
        for (final row in await db.select(db.composerDrafts).get())
          if (row.scope == ComposerDraftsDao.recoveredChatScope) row.content,
      ];
      await db.composerDraftsDao.appendRecovered(
        chatId,
        'And the mint?$ending',
      );
      final offered = await store.read(
        'chat',
        chatId,
        joinRecovered: (_, words) => words,
      );
      // More given back after that read.
      await db.composerDraftsDao.appendRecovered(
        chatId,
        'And the sage?$ending',
      );
      // A save that fails takes nothing, and the next one still can.
      await (db.delete(db.chats)..where((c) => c.id.equals(chatId))).go();
      await check(store.save('chat', chatId, offered!, takesRecovered: true))
          .throws<StateError>();
      await seedLocalChat(db, id: chatId);
      await store.save('chat', chatId, offered, takesRecovered: true);

      check(await waiting()).deepEquals(['And the sage?']);
    });
  }

  group('IdRemapper.remapChat', () {
    test('rewrites chats.id, messages.chatId, and pending outbox.chatId in '
        'one tx', () async {
      const localId = 'local:abc';
      const serverId = 'srv-123';
      await seedLocalChat(db, id: localId, messageCount: 3);
      await db.composerDraftsDao.saveDraft(
        scope: 'chat',
        chatId: localId,
        content: 'An unsent gardening note',
        updatedAt: 10,
      );
      final createSeq = await seedOutbox(
        db,
        kind: 'createChat',
        chatId: localId,
        status: 'inFlight',
        contentHash: 'hash-1',
      );
      final updateSeq = await seedOutbox(
        db,
        kind: 'updateChat',
        chatId: localId,
      );

      await remapper.remapChat(
        localId: localId,
        serverId: serverId,
        serverCreatedAt: 500,
        serverUpdatedAt: 600,
      );

      expect(
        (await db.composerDraftsDao.readDraft('chat', serverId))?.content,
        'An unsent gardening note',
      );
      expect(
        (await db.select(db.composerDrafts).get()).single.chatId,
        serverId,
      );

      // Exactly one chat row, now at serverId, with server timestamps.
      final chat = await db.chatsDao.getChat(serverId);
      check(chat).isNotNull();
      check(chat!.createdAt).equals(500);
      check(chat.updatedAt).equals(600);
      check(chat.serverUpdatedAt).equals(600);
      check(await db.chatsDao.getChat(localId)).isNull();

      // Messages repointed to serverId; none left at localId.
      check((await messagesFor(db, serverId)).length).equals(3);
      check(await messagesFor(db, localId)).isEmpty();

      // Both outbox ops repointed.
      final ops = await allOutbox(db);
      check(ops.map((o) => o.chatId).toSet()).deepEquals({serverId});
      check(ops.firstWhere((o) => o.seq == createSeq).chatId).equals(serverId);
      check(ops.firstWhere((o) => o.seq == updateSeq).chatId).equals(serverId);

      // Recovery ownership is explicit and committed with the row rewrite.
      check(await db.syncMetaDao.getChatRemapTarget(localId)).equals(serverId);
    });

    test('emits a RemapEvent after commit', () async {
      const localId = 'local:evt';
      const serverId = 'srv-evt';
      await seedLocalChat(db, id: localId);
      final events = <RemapEvent>[];
      final sub = remapper.remapEvents.listen(events.add);

      await remapper.remapChat(
        localId: localId,
        serverId: serverId,
        serverCreatedAt: 1,
        serverUpdatedAt: 2,
      );
      // Let the broadcast deliver.
      await Future<void>.delayed(Duration.zero);

      check(events).length.equals(1);
      check(events.single.fromId).equals(localId);
      check(events.single.toId).equals(serverId);
      check(events.single.entityKind).equals('chat');
      await sub.cancel();
    });

    test(
      'missing source and destination fail closed without a phantom remap',
      () async {
        final events = <RemapEvent>[];
        final sub = remapper.remapEvents.listen(events.add);

        final result = await remapper.remapChat(
          localId: 'local:already-gone',
          serverId: 'srv-already-gone',
          serverCreatedAt: 1,
          serverUpdatedAt: 2,
        );
        await Future<void>.delayed(Duration.zero);

        check(result).equals(ChatRemapResult.sourceMissing);
        check(events).isEmpty();
        check(await db.syncMetaDao.getChatRemapTarget('local:already-gone'))
            .isNull();
        await sub.cancel();
      },
    );

    test(
      'missing source is idempotent only with exact proof and live target',
      () async {
        const localId = 'local:already-committed';
        const serverId = 'srv-already-committed';
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: serverId,
                title: 'survivor',
                createdAt: 1,
                updatedAt: 2,
                bodySynced: const Value(true),
              ),
            );
        await db.syncMetaDao.setChatRemapTarget(localId, serverId);

        final result = await remapper.remapChat(
          localId: localId,
          serverId: serverId,
          serverCreatedAt: 1,
          serverUpdatedAt: 2,
        );

        check(result).equals(ChatRemapResult.alreadyCommitted);
        check(await db.chatsDao.getChat(serverId)).isNotNull();
        check(await db.syncMetaDao.getChatRemapTarget(localId))
            .equals(serverId);
      },
    );

    test('conflicting remap proof rolls the whole row rewrite back', () async {
      const localId = 'local:conflict';
      const committedServerId = 'srv-first';
      const conflictingServerId = 'srv-second';
      await seedLocalChat(db, id: localId, messageCount: 2);
      await seedOutbox(db, kind: 'createChat', chatId: localId);
      await db.syncMetaDao.setChatRemapTarget(localId, committedServerId);

      await check(
        remapper.remapChat(
          localId: localId,
          serverId: conflictingServerId,
          serverCreatedAt: 500,
          serverUpdatedAt: 600,
        ),
      ).throws<StateError>();

      check(await db.chatsDao.getChat(localId)).isNotNull();
      check(await db.chatsDao.getChat(conflictingServerId)).isNull();
      check((await messagesFor(db, localId)).length).equals(2);
      check((await allOutbox(db)).map((op) => op.chatId).toSet())
          .deepEquals({localId});
      check(await db.syncMetaDao.getChatRemapTarget(localId))
          .equals(committedServerId);
    });

    test('crash-heal: server stub already present (0 messages) -> local rows '
        'win, no duplicate', () async {
      const localId = 'local:heal';
      const serverId = 'srv-heal';
      // A prior pull inserted a bodiless stub at serverId.
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: serverId,
              title: 'stub',
              createdAt: 10,
              updatedAt: 20,
              bodySynced: const Value(false),
            ),
          );
      await seedLocalChat(db, id: localId, messageCount: 2);

      await remapper.remapChat(
        localId: localId,
        serverId: serverId,
        serverCreatedAt: 500,
        serverUpdatedAt: 600,
      );

      // Exactly one row at serverId, carrying the local messages.
      final allChats = await db.select(db.chats).get();
      check(allChats.map((c) => c.id)).deepEquals([serverId]);
      check((await messagesFor(db, serverId)).length).equals(2);
      check(allChats.single.title).equals('Title $localId');
    });

    test(
      'different populated destination is preserved and remap rolls back',
      () async {
        const localId = 'local:dup';
        const serverId = 'srv-dup';
        // Server row already merged with messages (the authoritative copy).
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: serverId,
                title: 'server',
                createdAt: 10,
                updatedAt: 20,
                bodySynced: const Value(true),
              ),
            );
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                id: 'srv-m1',
                chatId: serverId,
                role: 'user',
                content: 'server msg',
                createdAt: 5,
                orderIndex: 0,
                payload: '{}',
              ),
            );
        await seedLocalChat(db, id: localId, messageCount: 2);
        await seedOutbox(db, kind: 'createChat', chatId: localId);

        await check(
          remapper.remapChat(
            localId: localId,
            serverId: serverId,
            serverCreatedAt: 500,
            serverUpdatedAt: 600,
          ),
        ).throws<StateError>();

        // Neither distinct conversation is discarded or redirected.
        final allChats = await db.select(db.chats).get();
        check(allChats.map((c) => c.id).toSet())
            .deepEquals({localId, serverId});
        check((await messagesFor(db, serverId)).map((m) => m.id))
            .deepEquals(['srv-m1']);
        check((await messagesFor(db, localId)).length).equals(2);
        check((await allOutbox(db)).map((o) => o.chatId).toSet())
            .deepEquals({localId});
        check(await db.syncMetaDao.getChatRemapTarget(localId)).isNull();
      },
    );

    test(
      'identical populated destination is a safe crash-heal collapse',
      () async {
        const localId = 'local:identical';
        const serverId = 'srv-identical';
        await seedLocalChat(db, id: localId, messageCount: 2);
        final local = (await db.chatsDao.getChat(localId))!;
        final localMessages = await messagesFor(db, localId);
        final blob = ChatBlobMapper.rowsToBlob(
          chatRowsFromDb(local, localMessages),
        );
        final serverRows = ChatBlobMapper.blobToRows(
          chatId: serverId,
          blob: blob,
          title: local.title,
          createdAt: 500,
          updatedAt: 600,
        );
        await db.chatsDao.upsertServerChat(rows: serverRows);
        await seedOutbox(db, kind: 'createChat', chatId: localId);

        final result = await remapper.remapChat(
          localId: localId,
          serverId: serverId,
          serverCreatedAt: 500,
          serverUpdatedAt: 600,
        );

        check(result).equals(ChatRemapResult.rewritten);
        check(await db.chatsDao.getChat(localId)).isNull();
        check(await db.chatsDao.getChat(serverId)).isNotNull();
        check((await messagesFor(db, serverId)).length).equals(2);
        check((await allOutbox(db)).map((op) => op.chatId).toSet())
            .deepEquals({serverId});
        check(await db.syncMetaDao.getChatRemapTarget(localId))
            .equals(serverId);
      },
    );

    test(
      'a fully-synced empty destination is never treated as a stub',
      () async {
        const localId = 'local:empty-collision';
        const serverId = 'srv:empty-collision';
        await seedLocalChat(db, id: localId, messageCount: 1);
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: serverId,
                title: 'Legitimate empty chat',
                createdAt: 10,
                updatedAt: 20,
                bodySynced: const Value(true),
              ),
            );

        await check(
          remapper.remapChat(
            localId: localId,
            serverId: serverId,
            serverCreatedAt: 500,
            serverUpdatedAt: 600,
          ),
        ).throws<StateError>();

        check(await db.chatsDao.getChat(localId)).isNotNull();
        check((await db.chatsDao.getChat(serverId))!.title)
            .equals('Legitimate empty chat');
        check(await db.syncMetaDao.getChatRemapTarget(localId)).isNull();
      },
    );

    test('a bodiless destination with queued work is not disposable', () async {
      const localId = 'local:stub-with-work';
      const serverId = 'srv:stub-with-work';
      await seedLocalChat(db, id: localId, messageCount: 1);
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: serverId,
              title: 'Owned stub',
              createdAt: 10,
              updatedAt: 20,
              bodySynced: const Value(false),
            ),
          );
      await seedOutbox(db, kind: 'updateChat', chatId: serverId);

      await check(
        remapper.remapChat(
          localId: localId,
          serverId: serverId,
          serverCreatedAt: 500,
          serverUpdatedAt: 600,
        ),
      ).throws<StateError>();

      check(await db.chatsDao.getChat(localId)).isNotNull();
      check(await db.chatsDao.getChat(serverId)).isNotNull();
      check((await allOutbox(db)).map((op) => op.chatId).toSet())
          .deepEquals({serverId});
    });

    test(
      'a bodiless destination with prior remap ownership is not reused',
      () async {
        const localId = 'local:new-owner';
        const priorLocalId = 'local:prior-owner';
        const serverId = 'srv:owned-stub';
        await seedLocalChat(db, id: localId, messageCount: 1);
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: serverId,
                title: 'Previously owned stub',
                createdAt: 10,
                updatedAt: 20,
                bodySynced: const Value(false),
              ),
            );
        await db.syncMetaDao.setChatRemapTarget(priorLocalId, serverId);

        await check(
          remapper.remapChat(
            localId: localId,
            serverId: serverId,
            serverCreatedAt: 500,
            serverUpdatedAt: 600,
          ),
        ).throws<StateError>();

        check(await db.chatsDao.getChat(localId)).isNotNull();
        check(await db.chatsDao.getChat(serverId)).isNotNull();
        check(await db.syncMetaDao.getChatRemapTarget(priorLocalId))
            .equals(serverId);
        check(await db.syncMetaDao.getChatRemapTarget(localId)).isNull();
      },
    );

    test('createChatContentHash heals: server blob hashes to the pending '
        'op contentHash', () async {
      // The pull builds rows from the SAME blob the create op fingerprinted;
      // both must hash identically so the pull adopts the remap, not a dup.
      final blob = <String, dynamic>{
        'title': 'Hashed',
        'models': ['llama3'],
        'history': {
          'messages': {
            'm1': {
              'id': 'm1',
              'parentId': null,
              'role': 'user',
              'content': 'hi',
            },
          },
          'currentId': 'm1',
        },
        // A volatile key the server rewrites: excluded from the hash.
        'timestamp': 111,
      };
      final localRows = ChatBlobMapper.blobToRows(
        chatId: 'local:hash',
        blob: blob,
        title: 'Hashed',
        createdAt: 1,
        updatedAt: 2,
      );
      // Same blob with a DIFFERENT timestamp, as the server would return.
      final serverRows = ChatBlobMapper.blobToRows(
        chatId: 'srv-hash',
        blob: {...blob, 'timestamp': 999},
        title: 'Hashed',
        createdAt: 50,
        updatedAt: 60,
      );

      check(createChatContentHash(localRows))
          .equals(createChatContentHash(serverRows));
    });

    test('localId == serverId is an idempotent no-op', () async {
      const id = 'srv-same';
      await seedLocalChat(db, id: id);
      await remapper.remapChat(
        localId: id,
        serverId: id,
        serverCreatedAt: 1,
        serverUpdatedAt: 2,
      );
      // Untouched (timestamps NOT overwritten to 1/2).
      final chat = await db.chatsDao.getChat(id);
      check(chat!.updatedAt).equals(200);
    });

    test('repoints message FTS rows to serverId (search finds remapped '
        'message content)', () async {
      const localId = 'local:fts';
      const serverId = 'srv-fts';
      // Build the FTS vtable + triggers so seeding messages indexes them.
      await db.buildFtsIfNeeded();
      // Seed a local chat whose message bodies are 'message N of local:fts'.
      await seedLocalChat(db, id: localId, messageCount: 2);

      // Pre-remap: content is searchable under the local id.
      final before = await db.searchDao.search('message');
      check(before.map((h) => h.chatId).toSet()).deepEquals({localId});

      await remapper.remapChat(
        localId: localId,
        serverId: serverId,
        serverCreatedAt: 500,
        serverUpdatedAt: 600,
      );

      // Post-remap: the SAME message content is searchable, now under the
      // serverId (the message FTS rows were repointed, not dropped). This is
      // the core regression: before the fix, trigger #6 ate the orphaned msg
      // FTS rows on _deleteChatRow(localId) and this returned [].
      final after = await db.searchDao.search('message');
      check(after.map((h) => h.chatId).toSet()).deepEquals({serverId});
      // The snippet (a message hit, not a title) confirms it is a body match.
      check(after.single.messageId).isNotNull();

      // No stale FTS rows linger at the local id.
      final orphaned = await db
          .customSelect(
            "SELECT COUNT(*) AS c FROM chat_fts WHERE chat_id = 'local:fts'",
          )
          .getSingle();
      check(orphaned.read<int>('c')).equals(0);

      // Exactly one title row + two msg rows survive at serverId (no dup
      // title from over-eager repointing).
      final srvRows = await db
          .customSelect(
            "SELECT kind, COUNT(*) AS c FROM chat_fts "
            "WHERE chat_id = 'srv-fts' GROUP BY kind ORDER BY kind",
          )
          .get();
      check(
        srvRows
            .map((r) => '${r.read<String>('kind')}:${r.read<int>('c')}')
            .toList(),
      ).deepEquals(['msg:2', 'title:1']);
    });

    test(
      'crash-heal stub branch repoints message FTS rows to serverId',
      () async {
        const localId = 'local:fts-stub';
        const serverId = 'srv-fts-stub';
        await db.buildFtsIfNeeded();
        // A prior pull inserted a bodiless stub at serverId (trigger #4 indexed
        // its title). The local chat carries the message body.
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: serverId,
                title: 'stub',
                createdAt: 10,
                updatedAt: 20,
                bodySynced: const Value(false),
              ),
            );
        await seedLocalChat(db, id: localId, messageCount: 1);

        await remapper.remapChat(
          localId: localId,
          serverId: serverId,
          serverCreatedAt: 500,
          serverUpdatedAt: 600,
        );

        final after = await db.searchDao.search('message');
        check(after.map((h) => h.chatId).toSet()).deepEquals({serverId});
        check(after.single.messageId).isNotNull();
      },
    );

    test('repoints terminal (failed) outbox ops for parked UI retry', () async {
      const localId = 'local:term';
      const serverId = 'srv-term';
      await seedLocalChat(db, id: localId);
      final parkedSeq = await seedOutbox(
        db,
        kind: 'requestCompletion',
        chatId: localId,
        status: 'failed',
      );

      await remapper.remapChat(
        localId: localId,
        serverId: serverId,
        serverCreatedAt: 1,
        serverUpdatedAt: 2,
      );

      final parked = (await allOutbox(db))
          .firstWhere((o) => o.seq == parkedSeq);
      // Parked ops remain terminal, but the UI watches by the surviving server
      // id after remap.
      check(parked.status).equals('failed');
      check(parked.chatId).equals(serverId);
    });
  });

  group('IdRemapper.remapFolder', () {
    test(
      'rewrites folders.id, chats.folderId, and pending outbox.chatId',
      () async {
        const localId = 'local:fold';
        const serverId = 'srv-fold';
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: localId,
                name: 'Work',
                createdAt: 100,
                updatedAt: 200,
                dirty: const Value(true),
              ),
            );
        // A chat lives in the local folder.
        await seedLocalChat(db, id: 'local:c1', folderId: localId);
        final upsertSeq = await seedOutbox(
          db,
          kind: 'folderUpsert',
          chatId: localId,
        );

        await remapper.remapFolder(
          localId: localId,
          serverId: serverId,
          serverUpdatedAt: 600,
        );

        check(await db.foldersDao.watchFolders().first)
            .which((it) => it.length.equals(1));
        final folders = await db.select(db.folders).get();
        check(folders.map((f) => f.id)).deepEquals([serverId]);
        check(folders.single.updatedAt).equals(600);

        // The chat's folderId repointed.
        final chat = await db.chatsDao.getChat('local:c1');
        check(chat!.folderId).equals(serverId);

        // Folder op repointed (chatId column holds folderId).
        final op = (await allOutbox(db)).firstWhere((o) => o.seq == upsertSeq);
        check(op.chatId).equals(serverId);
      },
    );

    test('emits a folder RemapEvent', () async {
      const localId = 'local:fe';
      const serverId = 'srv-fe';
      await db
          .into(db.folders)
          .insert(
            FoldersCompanion.insert(
              id: localId,
              name: 'F',
              createdAt: 1,
              updatedAt: 2,
            ),
          );
      final events = <RemapEvent>[];
      final sub = remapper.remapEvents.listen(events.add);

      await remapper.remapFolder(
        localId: localId,
        serverId: serverId,
        serverUpdatedAt: 3,
      );
      await Future<void>.delayed(Duration.zero);

      check(events.single.entityKind).equals('folder');
      check(events.single.toId).equals(serverId);
      await sub.cancel();
    });

    test(
      'does not emit a duplicate event when the local folder is already gone',
      () async {
        final events = <RemapEvent>[];
        final sub = remapper.remapEvents.listen(events.add);

        await remapper.remapFolder(
          localId: 'local:folder-gone',
          serverId: 'srv-folder-gone',
          serverUpdatedAt: 3,
        );
        await Future<void>.delayed(Duration.zero);

        check(events).isEmpty();
        await sub.cancel();
      },
    );
  });
}
