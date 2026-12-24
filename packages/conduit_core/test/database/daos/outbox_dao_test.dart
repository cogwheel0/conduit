import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
  late AppDatabase db;
  late OutboxDao dao;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    dao = db.outboxDao;
  });

  tearDown(() async {
    await db.close();
  });

  // enqueue methods MUST run inside an open transaction (REQ §7.2.1). The DAO
  // helper mirrors how the extended ChatsDao mutation methods will call it.
  Future<int> enqueue({
    required OutboxKind kind,
    String? chatId,
    Map<String, dynamic> payload = const {},
    String? contentHash,
  }) {
    return db.transaction(
      () => dao.enqueue(
        kind: kind,
        chatId: chatId,
        payload: payload,
        contentHash: contentHash,
      ),
    );
  }

  ChatRows chatRows(String id, String content) {
    return ChatBlobMapper.blobToRows(
      chatId: id,
      title: content,
      createdAt: 1,
      updatedAt: 1,
      blob: <String, dynamic>{
        'id': '',
        'title': content,
        'history': <String, dynamic>{
          'currentId': 'a1',
          'messages': <String, dynamic>{
            'u1': <String, dynamic>{
              'id': 'u1',
              'parentId': null,
              'childrenIds': <String>['a1'],
              'role': 'user',
              'content': content,
              'timestamp': 1,
            },
            'a1': <String, dynamic>{
              'id': 'a1',
              'parentId': 'u1',
              'childrenIds': <String>[],
              'role': 'assistant',
              'content': 'answer $content',
              'timestamp': 2,
            },
          },
        },
      },
    );
  }

  group('OutboxKind', () {
    test('round-trips every kind name', () {
      for (final kind in OutboxKind.values) {
        check(OutboxKind.fromName(kind.name)).equals(kind);
      }
    });

    test('returns null for an unknown name', () {
      check(OutboxKind.fromName('garbage')).isNull();
    });
  });

  group('RequestCompletionPayload', () {
    test('round-trips voice mode through persisted completion JSON', () {
      final json = const RequestCompletionPayload(
        assistantMessageId: 'assistant-voice',
        model: 'voice-model',
        isVoiceMode: true,
      ).toJson();

      check(json['isVoiceMode'] as bool).isTrue();
      check(RequestCompletionPayload.fromJson(json).isVoiceMode).isTrue();
    });

    test('defaults legacy completion JSON to non-voice mode', () {
      final payload = RequestCompletionPayload.fromJson({
        'assistantMessageId': 'assistant-legacy',
        'model': 'legacy-model',
      });

      check(payload.isVoiceMode).isFalse();
    });

    test('an op queued before chat settings existed has no snapshot', () {
      final legacy = RequestCompletionPayload.fromJson({
        'assistantMessageId': 'a-old',
        'model': 'm',
        'toolIds': <String>[],
      });

      check(legacy.chatSettings).isNull();
      check(legacy.toJson().containsKey('chatSettings')).isFalse();
    });

    test(
      'a snapshot survives the persisted JSON round trip, params and all',
      () {
        final json = jsonDecode(
          jsonEncode(
            RequestCompletionPayload(
              assistantMessageId: 'a-new',
              model: 'm',
              chatSettings: OpenWebUiChatSettingsSnapshot(
                params: {
                  'system': '',
                  'temperature': 0.4,
                  'custom_params': {'k': 'v'},
                },
                reasoningEffort: 'high',
              ),
            ).toJson(),
          ),
        ) as Map<String, dynamic>;

        final restored = RequestCompletionPayload.fromJson(json).chatSettings;
        check(restored).isNotNull();
        check(restored!.params).deepEquals({
          'system': '',
          'temperature': 0.4,
          'custom_params': {'k': 'v'},
        });
        check(restored.reasoningEffort).equals('high');
      },
    );

    test('an intentionally empty snapshot stays distinct from no snapshot', () {
      final json = RequestCompletionPayload(
        assistantMessageId: 'a-empty',
        model: 'm',
        chatSettings: OpenWebUiChatSettingsSnapshot(),
      ).toJson();

      final restored = RequestCompletionPayload.fromJson(json).chatSettings;
      check(restored).isNotNull();
      check(restored!.params).isEmpty();
    });

    test('a snapshot from a newer build reads as no snapshot, not a crash', () {
      final payload = RequestCompletionPayload.fromJson({
        'assistantMessageId': 'a-future',
        'model': 'm',
        'chatSettings': {
          'v': 3,
          'params': {'x': 1},
        },
      });

      check(payload.chatSettings).isNull();
      check(payload.assistantMessageId).equals('a-future');
    });

    test('a version 1 snapshot queued by an earlier build still replays', () {
      final payload = RequestCompletionPayload.fromJson({
        'assistantMessageId': 'a-v1',
        'model': 'm',
        'chatSettings': {
          'v': 1,
          'params': {'seed': 4},
        },
      });

      check(payload.chatSettings).isNotNull();
      check(payload.chatSettings!.params).deepEquals({'seed': 4});
      check(payload.chatSettings!.baseline).isNull();
    });

    test('the admitted baseline survives the persisted payload', () {
      final json = jsonDecode(
        jsonEncode(
          RequestCompletionPayload(
            assistantMessageId: 'a-base',
            model: 'm',
            chatSettings: OpenWebUiChatSettingsSnapshot(
              baseline: OpenWebUiAdmittedBaseline(
                globalParams: {'temperature': 0.2},
                systemMessage: '',
              ),
            ),
          ).toJson(),
        ),
      ) as Map<String, dynamic>;

      final baseline = RequestCompletionPayload.fromJson(
        json,
      ).chatSettings!.baseline;
      check(baseline!.globalParams).deepEquals({'temperature': 0.2});
      check(baseline.systemMessage).equals('');
    });

    test(
      'the enqueue validator still accepts a payload carrying a snapshot',
      () async {
        await check(
          enqueue(
            kind: OutboxKind.requestCompletion,
            chatId: 'c1',
            payload: RequestCompletionPayload(
              assistantMessageId: 'a1',
              model: 'm',
              chatSettings: OpenWebUiChatSettingsSnapshot(params: {'seed': 1}),
            ).toJson(),
          ),
        ).completes();
      },
    );
  });

  group('enqueue payload validation (A1)', () {
    test('createChat requires empty payload + contentHash', () async {
      await check(
        enqueue(
          kind: OutboxKind.createChat,
          chatId: 'local:a',
          contentHash: 'h',
        ),
      ).completes();

      await check(
        enqueue(
          kind: OutboxKind.createChat,
          chatId: 'local:b',
          payload: {'x': 1},
          contentHash: 'h',
        ),
      ).throws<ArgumentError>();

      await check(enqueue(kind: OutboxKind.createChat, chatId: 'local:c'))
          .throws<ArgumentError>();
    });

    test('updateChat/deleteChat reject unknown keys', () async {
      await check(
        enqueue(kind: OutboxKind.updateChat, chatId: 'c1', payload: {'x': 1}),
      ).throws<ArgumentError>();
      await check(
        enqueue(kind: OutboxKind.deleteChat, chatId: 'c1', payload: {'x': 1}),
      ).throws<ArgumentError>();
    });

    test('updateChat edit flags must be true, at version 2', () async {
      for (final payload in [
        for (final version in [1, 2.0, '2', null, 3]) {'v': version},
        for (final key in kUpdateChatEditFlagKeys) {key: false},
        {kUpdateChatParamsEditKey: true, 'x': 1},
      ]) {
        await check(
          enqueue(kind: OutboxKind.updateChat, chatId: 'c0', payload: payload),
        ).throws<ArgumentError>();
      }
      await check(
        enqueue(
          kind: OutboxKind.updateChat,
          chatId: 'c1',
          payload: {kUpdateChatParamsEditKey: true},
        ),
      ).completes();
      await check(
        enqueue(
          kind: OutboxKind.deleteChat,
          chatId: 'c4',
          payload: {kUpdateChatParamsEditKey: true},
        ),
      ).throws<ArgumentError>();
    });

    test('updateChat may add the branch-edit flag, alone or with params', () async {
      await check(
        enqueue(
          kind: OutboxKind.updateChat,
          chatId: 'c1',
          payload: {kUpdateChatBranchEditKey: true},
        ),
      ).completes();
      await check(
        enqueue(
          kind: OutboxKind.updateChat,
          chatId: 'c2',
          payload: {
            kUpdateChatParamsEditKey: true,
            kUpdateChatBranchEditKey: true,
          },
        ),
      ).completes();
      await check(
        enqueue(
          kind: OutboxKind.updateChat,
          chatId: 'c3',
          payload: {kUpdateChatBranchEditKey: false},
        ),
      ).throws<ArgumentError>();
      await check(
        enqueue(
          kind: OutboxKind.updateChat,
          chatId: 'c4',
          payload: {kUpdateChatBranchEditKey: true, 'x': 1},
        ),
      ).throws<ArgumentError>();
      await check(
        enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'c5',
          payload: {kUpdateChatBranchEditKey: true},
        ),
      ).throws<ArgumentError>();
    });

    test('noteCreate requires empty payload + contentHash', () async {
      await check(
        enqueue(
          kind: OutboxKind.noteCreate,
          chatId: 'local:n',
          contentHash: 'note-hash',
        ),
      ).completes();

      await check(
        enqueue(
          kind: OutboxKind.noteCreate,
          chatId: 'local:n-payload',
          payload: {'title': 'x'},
          contentHash: 'note-hash',
        ),
      ).throws<ArgumentError>();

      await check(
        enqueue(kind: OutboxKind.noteCreate, chatId: 'local:n-missing-hash'),
      ).throws<ArgumentError>();
    });

    test('requestCompletion requires the typed fields', () async {
      await check(
        enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'c1',
          payload: {'model': 'm', 'toolIds': <String>[]},
        ),
      ).throws<ArgumentError>(); // missing assistantMessageId

      await check(
        enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'c1',
          payload: {
            'assistantMessageId': 'a1',
            'model': 'gpt',
            'toolIds': <String>[],
            'filterIds': null,
            'systemPrompt': null,
            'sessionIdOverride': null,
          },
        ),
      ).completes();
    });

    test('folderUpsert/folderDelete require folderId', () async {
      await check(
        enqueue(
          kind: OutboxKind.folderUpsert,
          chatId: 'f1',
          payload: {'createIfAbsent': true},
        ),
      ).throws<ArgumentError>();
      await check(
        enqueue(kind: OutboxKind.folderDelete, chatId: 'f1', payload: {}),
      ).throws<ArgumentError>();
    });
  });

  group('basic enqueue + readback', () {
    test('inserts pending op with attempts=0, no nextAttemptAt', () async {
      final seq = await enqueue(kind: OutboxKind.deleteChat, chatId: 'c1');
      final pending = await dao.pendingForChat('c1');
      check(pending).length.equals(1);
      check(pending.single.seq).equals(seq);
      check(pending.single.kind).equals('deleteChat');
      check(pending.single.status).equals('pending');
      check(pending.single.attempts).equals(0);
      check(pending.single.nextAttemptAt).isNull();
    });

    test(
      'watchQueuedCompletionsForChat returns request completions only',
      () async {
        await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
        final pendingCompletion = await enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'c1',
          payload: const RequestCompletionPayload(
            assistantMessageId: 'a1',
            model: 'gpt',
          ).toJson(),
        );
        final failedCompletion = await enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'c1',
          payload: const RequestCompletionPayload(
            assistantMessageId: 'a2',
            model: 'gpt',
          ).toJson(),
        );
        await enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'c2',
          payload: const RequestCompletionPayload(
            assistantMessageId: 'a3',
            model: 'gpt',
          ).toJson(),
        );
        await dao.markParked(failedCompletion, error: 'boom');

        final queued = await dao.watchQueuedCompletionsForChat('c1').first;

        check(queued.map((op) => op.seq).toList())
            .deepEquals([pendingCompletion, failedCompletion]);
        check(queued.map((op) => op.kind).toSet())
            .deepEquals({OutboxKind.requestCompletion.name});
      },
    );

    test('watchChatQueuesWithCompletions returns the live ops of chats with a '
        'queued completion', () async {
      final update = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      final completion = await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: const RequestCompletionPayload(
          assistantMessageId: 'a1',
          model: 'gpt',
        ).toJson(),
      );
      final otherUpdate = await enqueue(
        kind: OutboxKind.updateChat,
        chatId: 'c2',
      );
      final otherCompletion = await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c2',
        payload: const RequestCompletionPayload(
          assistantMessageId: 'a2',
          model: 'gpt',
        ).toJson(),
      );
      // No completion waits in c3: its update is not part of any queue.
      await enqueue(kind: OutboxKind.updateChat, chatId: 'c3');
      await dao.markParked(otherCompletion, error: 'boom');

      final all = await dao.watchChatQueuesWithCompletions().first;
      final one = await dao.watchChatQueuesWithCompletions(chatId: 'c1').first;

      check(all.map((op) => op.seq).toList())
          .deepEquals([update, completion, otherUpdate, otherCompletion]);
      check(one.map((op) => op.seq).toList()).deepEquals([update, completion]);
    });
  });

  group('coalescing (A3)', () {
    test('createChat + updateChat collapses into the create', () async {
      final create = await enqueue(
        kind: OutboxKind.createChat,
        chatId: 'local:x',
        contentHash: 'h',
      );
      final surviving = await enqueue(
        kind: OutboxKind.updateChat,
        chatId: 'local:x',
      );
      // The update collapses; the create is the survivor.
      check(surviving).equals(create);
      final pending = await dao.pendingForChat('local:x');
      check(pending).length.equals(1);
      check(pending.single.kind).equals('createChat');
    });

    test(
      'createChat + updateChat refreshes the create crash-heal hash',
      () async {
        const localId = 'local:hash-refresh';
        final initialRows = chatRows(localId, 'before edit');
        await db.chatsDao.insertLocalChatWithCreateOp(
          chat: initialRows.chat,
          messages: initialRows.messages,
          blobRows: initialRows,
          contentHash: createChatContentHash(initialRows),
        );

        final editedRows = chatRows(localId, 'after edit');
        await db.chatsDao.upsertServerChat(rows: editedRows);

        final surviving = await enqueue(
          kind: OutboxKind.updateChat,
          chatId: localId,
        );

        final pending = await dao.pendingForChat(localId);
        check(pending).length.equals(1);
        check(pending.single.seq).equals(surviving);
        check(pending.single.kind).equals('createChat');
        check(pending.single.contentHash)
            .equals(createChatContentHash(editedRows));
      },
    );

    test(
      'consecutive updateChat collapse to the single pending update',
      () async {
        final first = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
        final second = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
        final third = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
        check(second).equals(first);
        check(third).equals(first);
        final pending = await dao.pendingForChat('c1');
        check(pending).length.equals(1);
        check(pending.single.seq).equals(first);
      },
    );

    test(
      'a title-only update after a params edit keeps the params-edit evidence',
      () async {
        final first = await enqueue(
          kind: OutboxKind.updateChat,
          chatId: 'c1',
          payload: {kUpdateChatParamsEditKey: true},
        );
        final second = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');

        check(second).equals(first);
        check(await dao.hasPendingParamsEdit('c1')).isTrue();
      },
    );

    test('a params edit after a title-only update adds the evidence', () async {
      final first = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      check(await dao.hasPendingParamsEdit('c1')).isFalse();

      final second = await enqueue(
        kind: OutboxKind.updateChat,
        chatId: 'c1',
        payload: {kUpdateChatParamsEditKey: true},
      );

      check(second).equals(first);
      check(await dao.hasPendingParamsEdit('c1')).isTrue();
    });

    test(
      'params-edit evidence is per chat and outlives a parked failure',
      () async {
        final seq = await enqueue(
          kind: OutboxKind.updateChat,
          chatId: 'c1',
          payload: {kUpdateChatParamsEditKey: true},
        );
        await enqueue(kind: OutboxKind.updateChat, chatId: 'c2');
        await dao.markParked(seq, error: 'boom');

        check(await dao.hasPendingParamsEdit('c1')).isTrue();
        check(await dao.hasPendingParamsEdit('c2')).isFalse();
        check(await dao.hasPendingParamsEdit('absent')).isFalse();
      },
    );

    test('branch-edit evidence survives a later title-only update', () async {
      final first = await enqueue(
        kind: OutboxKind.updateChat,
        chatId: 'c1',
        payload: {kUpdateChatBranchEditKey: true},
      );
      final second = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');

      check(second).equals(first);
      check(await dao.hasPendingBranchEdit('c1')).isTrue();
      check(await dao.hasPendingParamsEdit('c1')).isFalse();
    });

    test('branch and params evidence are independent and merge', () async {
      final first = await enqueue(
        kind: OutboxKind.updateChat,
        chatId: 'c1',
        payload: {kUpdateChatParamsEditKey: true},
      );
      check(await dao.hasPendingBranchEdit('c1')).isFalse();

      final second = await enqueue(
        kind: OutboxKind.updateChat,
        chatId: 'c1',
        payload: {kUpdateChatBranchEditKey: true},
      );

      check(second).equals(first);
      check(await dao.hasPendingBranchEdit('c1')).isTrue();
      check(await dao.hasPendingParamsEdit('c1')).isTrue();
    });

    test('branch-edit evidence is per chat and outlives a parked failure', () async {
      final seq = await enqueue(
        kind: OutboxKind.updateChat,
        chatId: 'c1',
        payload: {kUpdateChatBranchEditKey: true},
      );
      await enqueue(kind: OutboxKind.updateChat, chatId: 'c2');
      await dao.markParked(seq, error: 'boom');

      check(await dao.hasPendingBranchEdit('c1')).isTrue();
      check(await dao.hasPendingBranchEdit('c2')).isFalse();
      check(await dao.hasPendingBranchEdit('absent')).isFalse();
      await dao.markDone(seq);
      check(await dao.hasPendingBranchEdit('c1')).isFalse();
    });

    test('deleteChat over a pending create is a pure local drop', () async {
      await enqueue(
        kind: OutboxKind.createChat,
        chatId: 'local:x',
        contentHash: 'h',
      );
      await enqueue(kind: OutboxKind.updateChat, chatId: 'local:x');
      final survivor = await enqueue(
        kind: OutboxKind.deleteChat,
        chatId: 'local:x',
      );
      // No remote op survives — the chat never reached the server.
      check(survivor).equals(-1);
      check(await dao.pendingForChat('local:x')).isEmpty();
    });

    test('deleteChat annihilates earlier ops but keeps a delete for a '
        'server chat', () async {
      await enqueue(kind: OutboxKind.updateChat, chatId: 'srv1');
      await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'srv1',
        payload: {
          'assistantMessageId': 'a',
          'model': 'm',
          'toolIds': <String>[],
        },
      );
      final del = await enqueue(kind: OutboxKind.deleteChat, chatId: 'srv1');
      final pending = await dao.pendingForChat('srv1');
      check(pending).length.equals(1);
      check(pending.single.seq).equals(del);
      check(pending.single.kind).equals('deleteChat');
    });

    test('deleteChat collapses into an existing pending deleteChat', () async {
      final firstDelete = await enqueue(
        kind: OutboxKind.deleteChat,
        chatId: 'srv1',
      );
      await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'srv1',
        payload: {
          'assistantMessageId': 'a',
          'model': 'm',
          'toolIds': <String>[],
        },
      );
      final secondDelete = await enqueue(
        kind: OutboxKind.deleteChat,
        chatId: 'srv1',
      );

      check(secondDelete).equals(firstDelete);
      final pending = await dao.pendingForChat('srv1');
      check(pending).length.equals(1);
      check(pending.single.seq).equals(firstDelete);
      check(pending.single.kind).equals('deleteChat');
    });

    test('requestCompletion is never coalesced', () async {
      Map<String, dynamic> rc(String id) => {
        'assistantMessageId': id,
        'model': 'm',
        'toolIds': <String>[],
      };
      final a = await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: rc('a'),
      );
      final b = await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: rc('b'),
      );
      check(b).isGreaterThan(a);
      check(await dao.pendingForChat('c1')).length.equals(2);
    });

    test(
      'folderUpsert collapses to newest; folderDelete drops a local create',
      () async {
        Map<String, dynamic> up(String id, {bool create = true}) => {
          'folderId': id,
          'name': 'n',
          'parentId': null,
          'data': null,
          'meta': null,
          'createIfAbsent': create,
        };

        final first = await enqueue(
          kind: OutboxKind.folderUpsert,
          chatId: 'local:f',
          payload: up('local:f'),
        );
        final second = await enqueue(
          kind: OutboxKind.folderUpsert,
          chatId: 'local:f',
          payload: {
            ...up('local:f', create: false),
            'name': 'n2',
            'meta': {'color': 'red'},
          },
        );
        check(second).equals(first);
        final pendingUpserts = await dao.pendingForChat('local:f');
        check(pendingUpserts).length.equals(1);
        final mergedPayload =
            jsonDecode(pendingUpserts.single.payload) as Map<String, dynamic>;
        check(mergedPayload['name']).equals('n2');
        check(mergedPayload['meta'])
            .isA<Map<String, dynamic>>()
            .deepEquals({'color': 'red'});
        check(mergedPayload['createIfAbsent']).equals(true);

        // folderDelete over a brand-new local folder create drops both.
        final del = await enqueue(
          kind: OutboxKind.folderDelete,
          chatId: 'local:f',
          payload: {'folderId': 'local:f'},
        );
        check(del).equals(-1);
        check(await dao.pendingForChat('local:f')).isEmpty();
      },
    );

    test(
      'folderUpsert coalescing preserves explicit parent root moves',
      () async {
        final first = await enqueue(
          kind: OutboxKind.folderUpsert,
          chatId: 'srvf',
          payload: {'folderId': 'srvf', 'name': 'Old', 'createIfAbsent': false},
        );
        final second = await enqueue(
          kind: OutboxKind.folderUpsert,
          chatId: 'srvf',
          payload: {
            'folderId': 'srvf',
            'parentId': null,
            'createIfAbsent': false,
          },
        );

        check(second).equals(first);
        final pending = await dao.pendingForChat('srvf');
        check(pending).length.equals(1);
        final payload =
            jsonDecode(pending.single.payload) as Map<String, dynamic>;
        check(payload['name']).equals('Old');
        check(payload.containsKey('parentId')).isTrue();
        check(payload['parentId']).isNull();
      },
    );

    test('folderDelete over a server folder keeps the delete and drops '
        'pending upserts', () async {
      await enqueue(
        kind: OutboxKind.folderUpsert,
        chatId: 'srvf',
        payload: {
          'folderId': 'srvf',
          'name': 'n',
          'parentId': null,
          'data': null,
          'meta': null,
          'createIfAbsent': false,
        },
      );
      final del = await enqueue(
        kind: OutboxKind.folderDelete,
        chatId: 'srvf',
        payload: {'folderId': 'srvf'},
      );
      final pending = await dao.pendingForChat('srvf');
      check(pending).length.equals(1);
      check(pending.single.seq).equals(del);
      check(pending.single.kind).equals('folderDelete');
    });

    test(
      'folderDelete collapses into an existing pending folderDelete',
      () async {
        final firstDelete = await enqueue(
          kind: OutboxKind.folderDelete,
          chatId: 'srvf',
          payload: {'folderId': 'srvf'},
        );
        await enqueue(
          kind: OutboxKind.folderUpsert,
          chatId: 'srvf',
          payload: {
            'folderId': 'srvf',
            'name': 'n',
            'parentId': null,
            'data': null,
            'meta': null,
            'createIfAbsent': false,
          },
        );
        final secondDelete = await enqueue(
          kind: OutboxKind.folderDelete,
          chatId: 'srvf',
          payload: {'folderId': 'srvf'},
        );

        check(secondDelete).equals(firstDelete);
        final pending = await dao.pendingForChat('srvf');
        check(pending).length.equals(1);
        check(pending.single.seq).equals(firstDelete);
        check(pending.single.kind).equals('folderDelete');
      },
    );

    test('noteDelete collapses into an existing pending noteDelete', () async {
      await enqueue(
        kind: OutboxKind.noteUpdate,
        chatId: 'n1',
        payload: {'title': 'draft'},
      );
      final firstDelete = await enqueue(
        kind: OutboxKind.noteDelete,
        chatId: 'n1',
      );
      final secondDelete = await enqueue(
        kind: OutboxKind.noteDelete,
        chatId: 'n1',
      );

      check(secondDelete).equals(firstDelete);
      final pending = await dao.pendingForChat('n1');
      check(pending).length.equals(1);
      check(pending.single.seq).equals(firstDelete);
      check(pending.single.kind).equals('noteDelete');
    });

    test('notePin is dropped behind a pending noteDelete', () async {
      final deleteSeq = await enqueue(
        kind: OutboxKind.noteDelete,
        chatId: 'n1',
      );
      final pinSeq = await enqueue(
        kind: OutboxKind.notePin,
        chatId: 'n1',
        payload: {'desired': true},
      );

      check(pinSeq).equals(-1);
      final pending = await dao.pendingForChat('n1');
      check(pending).length.equals(1);
      check(pending.single.seq).equals(deleteSeq);
      check(pending.single.kind).equals('noteDelete');
    });

    test('chat coalescing does not delete same-id note ops', () async {
      await enqueue(
        kind: OutboxKind.noteUpdate,
        chatId: 'shared-id',
        payload: {'title': 'note edit'},
      );
      await enqueue(kind: OutboxKind.deleteChat, chatId: 'shared-id');

      final pending = await dao.pendingForChat('shared-id');
      check(pending.map((op) => op.kind).toList())
          .deepEquals(['noteUpdate', 'deleteChat']);
    });

    test(
      'noteUpdate coalescing drops stale data when dirtyData is clean',
      () async {
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                id: 'n-clean',
                title: 'Server clean',
                data: const Value('{"content":{"md":"server"}}'),
                createdAt: 1,
                updatedAt: 1,
                dirtyData: const Value(false),
              ),
            );

        final first = await enqueue(
          kind: OutboxKind.noteUpdate,
          chatId: 'n-clean',
          payload: {
            'title': 'Old title',
            'data': {
              'content': {'md': 'already merged'},
            },
          },
        );
        final second = await enqueue(
          kind: OutboxKind.noteUpdate,
          chatId: 'n-clean',
          payload: {'title': 'Title only'},
        );

        check(second).equals(first);
        final pending = await dao.pendingForChat('n-clean');
        final payload =
            jsonDecode(pending.single.payload) as Map<String, dynamic>;
        check(payload['title']).equals('Title only');
        check(payload.containsKey('data')).isFalse();
      },
    );

    test('noteUpdate is dropped behind a pending noteDelete', () async {
      final deleteSeq = await enqueue(
        kind: OutboxKind.noteDelete,
        chatId: 'n-delete',
      );
      final updateSeq = await enqueue(
        kind: OutboxKind.noteUpdate,
        chatId: 'n-delete',
        payload: {'title': 'stale edit'},
      );

      check(updateSeq).equals(-1);
      final pending = await dao.pendingForChat('n-delete');
      check(pending.single.seq).equals(deleteSeq);
      check(pending.single.kind).equals(OutboxKind.noteDelete.name);
    });
  });

  group('claimNextRunnable (A2)', () {
    test('per-chat FIFO: only the head of each chat is claimable', () async {
      // chat c1: seq1 update, seq2 requestCompletion (must wait for seq1).
      final s1 = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: {
          'assistantMessageId': 'a',
          'model': 'm',
          'toolIds': <String>[],
        },
      );

      final first = await dao.claimNextRunnable(
        nowEpochSeconds: 100,
        busyChatIds: {},
      );
      check(first!.seq).equals(s1);
      check(first.status).equals('inFlight');

      // c1 head is now inFlight ⇒ nothing else claimable for c1.
      final none = await dao.claimNextRunnable(
        nowEpochSeconds: 100,
        busyChatIds: {},
      );
      check(none).isNull();

      // After the head completes, the requestCompletion becomes the head.
      await dao.markDone(s1);
      final second = await dao.claimNextRunnable(
        nowEpochSeconds: 100,
        busyChatIds: {},
      );
      check(second!.kind).equals('requestCompletion');
    });

    test(
      'busy domain keys exclude an op already held by another worker',
      () async {
        await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
        final s2 = await enqueue(kind: OutboxKind.updateChat, chatId: 'c2');

        // c1's chat-domain key is busy, so claim must skip to c2's head.
        final claimed = await dao.claimNextRunnable(
          nowEpochSeconds: 100,
          busyChatIds: {OutboxDao.busyKeyForKind(OutboxKind.updateChat, 'c1')},
        );
        check(claimed!.seq).equals(s2);
        check(claimed.chatId).equals('c2');
      },
    );

    test('same id in different domains can run independently', () async {
      await enqueue(
        kind: OutboxKind.folderUpsert,
        chatId: 'shared-id',
        payload: {
          'folderId': 'shared-id',
          'name': 'folder',
          'createIfAbsent': false,
        },
      );
      final noteSeq = await enqueue(
        kind: OutboxKind.noteUpdate,
        chatId: 'shared-id',
        payload: {'title': 'note edit'},
      );

      final first = await dao.claimNextRunnable(
        nowEpochSeconds: 100,
        busyChatIds: {},
      );
      check(first!.kind).equals('folderUpsert');

      final second = await dao.claimNextRunnable(
        nowEpochSeconds: 100,
        busyChatIds: {},
      );
      check(second!.seq).equals(noteSeq);
      check(second.kind).equals('noteUpdate');
    });

    test('nextAttemptAt in the future is not runnable until due', () async {
      final seq = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      await dao.markFailedRetryable(seq, error: 'boom', nextAttemptAt: 200);

      check(await dao.claimNextRunnable(nowEpochSeconds: 150, busyChatIds: {}))
          .isNull();

      final due = await dao.claimNextRunnable(
        nowEpochSeconds: 200,
        busyChatIds: {},
      );
      check(due!.seq).equals(seq);
      check(due.attempts).equals(1);
    });

    test('lowest seq across independent chats is claimed first', () async {
      final s1 = await enqueue(kind: OutboxKind.updateChat, chatId: 'cA');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'cB');
      final claimed = await dao.claimNextRunnable(
        nowEpochSeconds: 100,
        busyChatIds: {},
      );
      check(claimed!.seq).equals(s1);
    });

    test(
      'scans due ops in bounded batches without missing later runnable ops',
      () async {
        final busy = <String>{};
        for (var i = 0; i < 130; i++) {
          final chatId = 'c$i';
          await enqueue(kind: OutboxKind.updateChat, chatId: chatId);
          if (i < 128) {
            busy.add(OutboxDao.busyKeyForKind(OutboxKind.updateChat, chatId));
          }
        }

        final claimed = await dao.claimNextRunnable(
          nowEpochSeconds: 100,
          busyChatIds: busy,
        );

        check(claimed).isNotNull();
        check(claimed!.chatId).equals('c128');
      },
    );
  });

  group('mark* + requeue (A2)', () {
    test('markDone removes the op', () async {
      final seq = await enqueue(kind: OutboxKind.deleteChat, chatId: 'c1');
      await dao.markDone(seq);
      check(await dao.pendingForChat('c1')).isEmpty();
    });

    test('markFailedRetryable keeps it pending, bumps attempts', () async {
      final seq = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      await dao.markFailedRetryable(seq, error: 'e1', nextAttemptAt: 50);
      await dao.markFailedRetryable(seq, error: 'e2', nextAttemptAt: 60);
      final pending = await dao.pendingForChat('c1');
      check(pending.single.status).equals('pending');
      check(pending.single.attempts).equals(2);
      check(pending.single.lastError).equals('e2');
      check(pending.single.nextAttemptAt).equals(60);
    });

    test('markParked moves to failed, clears nextAttemptAt', () async {
      final seq = await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: {
          'assistantMessageId': 'a',
          'model': 'm',
          'toolIds': <String>[],
        },
      );
      await dao.markParked(seq, error: 'parked');
      check(await dao.pendingForChat('c1')).isEmpty();
      final parked = await db.outboxDao.watchParkedForChat('c1').first;
      check(parked).length.equals(1);
      check(parked.single.status).equals('failed');
      check(parked.single.nextAttemptAt).isNull();
    });

    test('requeueParked re-arms with attempts reset to 0', () async {
      final seq = await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: {
          'assistantMessageId': 'a',
          'model': 'm',
          'toolIds': <String>[],
        },
      );
      await dao.markParked(seq, error: 'p');
      await dao.markParked(seq, error: 'p2'); // attempts now 2
      await dao.requeueParked(seq, nowEpochSeconds: 999);
      final pending = await dao.pendingForChat('c1');
      check(pending.single.status).equals('pending');
      check(pending.single.attempts).equals(0);
      check(pending.single.nextAttemptAt).equals(999);
      check(pending.single.lastError).isNull();
    });

    test('requeueParked cannot overwrite a non-parked row', () async {
      final seq = await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: {
          'assistantMessageId': 'a',
          'model': 'm',
          'toolIds': <String>[],
        },
      );
      await dao.markOfflineDeferred(seq, nextAttemptAt: 42);
      final before = (await db.select(db.outboxOps).get()).single;

      await dao.requeueParked(seq, nowEpochSeconds: 999);

      check((await db.select(db.outboxOps).get()).single).equals(before);
    });

    test(
      'freezeAutomaticReasoningEffort freezes automatic into a snapshot',
      () async {
        // Issue #779 recovery: a plain re-arm replays the settings snapshot
        // verbatim, and deleting the saved value would let the admitted
        // global default ride again for a model that advertises support —
        // so an explicit automatic is frozen in.
        final snapshot = OpenWebUiChatSettingsSnapshot(
          params: <String, dynamic>{
            'reasoning_effort': 'high',
            'temperature': 0.5,
          },
          reasoningEffort: 'high',
          baseline: OpenWebUiAdmittedBaseline(
            globalParams: <String, dynamic>{'reasoning_effort': 'medium'},
            systemMessage: null,
          ),
        );
        final seq = await enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'c1',
          payload: <String, dynamic>{
            'assistantMessageId': 'a',
            'model': 'm',
            'toolIds': <String>[],
            'chatSettings': snapshot.toJson(),
          },
        );

        check(
          await dao.freezeAutomaticReasoningEffortOnCompletion(seq),
        ).isTrue();

        final row = (await db.select(db.outboxOps).get()).single;
        final decoded = RequestCompletionPayload.fromJson(
          jsonDecode(row.payload) as Map<String, dynamic>,
        );
        check(decoded.chatSettings?.params['reasoning_effort'])
            .equals('automatic');
        check(decoded.chatSettings?.params['temperature']).equals(0.5);
        check(decoded.chatSettings?.reasoningEffort).isNull();
        // The admitted baseline stays frozen for everything else it froze.
        check(decoded.chatSettings?.baseline?.globalParams)
            .isNotNull()
            .deepEquals({'reasoning_effort': 'medium'});
      },
    );

    test(
      'freeze seeds a missing snapshot from the chat\'s live params',
      () async {
        // A payload without a snapshot replays from the chat's stored
        // params; the frozen copy keeps those and replaces the effort with
        // the explicit automatic.
        await db.into(db.chats).insert(
          ChatsCompanion.insert(
            id: 'c1',
            title: 'c',
            createdAt: 1,
            updatedAt: 1,
            rawExtra: const Value(
              '{"params":{"temperature":0.5,"reasoning_effort":"high"}}',
            ),
            bodySynced: const Value(true),
          ),
        );
        final seq = await enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'c1',
          payload: {
            'assistantMessageId': 'a',
            'model': 'm',
            'toolIds': <String>[],
          },
        );

        check(
          await dao.freezeAutomaticReasoningEffortOnCompletion(seq),
        ).isTrue();

        final row = (await db.select(db.outboxOps).get()).single;
        final decoded = RequestCompletionPayload.fromJson(
          jsonDecode(row.payload) as Map<String, dynamic>,
        );
        check(decoded.chatSettings?.params)
            .isNotNull()
            .deepEquals({'temperature': 0.5, 'reasoning_effort': 'automatic'});
        check(decoded.chatSettings?.reasoningEffort).isNull();
      },
    );

    test('freeze refuses ops that are not completions', () async {
      final seq = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');

      check(
        await dao.freezeAutomaticReasoningEffortOnCompletion(seq),
      ).isFalse();
    });

    test('resetBackoffForPending arms every pending op to now', () async {
      final a = await enqueue(kind: OutboxKind.updateChat, chatId: 'cA');
      final b = await enqueue(kind: OutboxKind.updateChat, chatId: 'cB');
      await dao.markFailedRetryable(a, error: 'e', nextAttemptAt: 9999);
      await dao.markFailedRetryable(b, error: 'e', nextAttemptAt: 9999);
      await dao.resetBackoffForPending(nowEpochSeconds: 42);
      final pa = await dao.pendingForChat('cA');
      final pb = await dao.pendingForChat('cB');
      check(pa.single.nextAttemptAt).equals(42);
      check(pb.single.nextAttemptAt).equals(42);
    });
  });

  group('rewriteChatId (§7.3)', () {
    test('rewrites live and parked ops from local to server id', () async {
      await enqueue(
        kind: OutboxKind.createChat,
        chatId: 'local:x',
        contentHash: 'h',
      );
      final parkedSeq = await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'local:x',
        payload: {
          'assistantMessageId': 'a',
          'model': 'm',
          'toolIds': <String>[],
        },
      );
      await dao.markParked(parkedSeq, error: 'terminal');

      await dao.rewriteChatId(fromChatId: 'local:x', toChatId: 'srv-1');
      check(await dao.pendingForChat('local:x')).isEmpty();
      check(await dao.pendingForChat('srv-1')).length.equals(1);
      check(await dao.watchParkedForChat('local:x').first).isEmpty();
      final parked = await dao.watchParkedForChat('srv-1').first;
      check(parked).length.equals(1);
      check(parked.single.seq).equals(parkedSeq);
    });
  });

  group('resetInFlightToPending (crash recovery §7.2/§11)', () {
    test('reclaims a stranded inFlight op back to pending, attempts intact', () async {
      final seq = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      await dao.markFailedRetryable(seq, error: 'e', nextAttemptAt: 7);
      // Simulate a kill mid-push: the op was flipped to inFlight by a claim.
      final claimed = await dao.claimNextRunnable(
        nowEpochSeconds: 99,
        busyChatIds: {},
      );
      check(claimed!.status).equals('inFlight');

      final reclaimed = await dao.resetInFlightToPending();
      check(reclaimed).equals(1);
      final pending = await dao.pendingForChat('c1');
      check(pending.single.status).equals('pending');
      // attempts/nextAttemptAt preserved so backoff/N=5 survive process death.
      check(pending.single.attempts).equals(1);
      check(pending.single.nextAttemptAt).equals(7);
    });

    test('a stranded inFlight op no longer blocks its chat head after reset', () async {
      // createChat (will be stranded inFlight) then a dependent completion.
      await enqueue(
        kind: OutboxKind.createChat,
        chatId: 'local:c',
        contentHash: 'h',
      );
      await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'local:c',
        payload: {
          'assistantMessageId': 'a',
          'model': 'm',
          'toolIds': <String>[],
        },
      );
      // Claim the create -> inFlight. The completion is now blocked behind it.
      final create = await dao.claimNextRunnable(
        nowEpochSeconds: 1,
        busyChatIds: {},
      );
      check(OutboxKind.fromName(create!.kind)).equals(OutboxKind.createChat);
      // Without reset, the inFlight create blocks the completion forever.
      check(await dao.claimNextRunnable(nowEpochSeconds: 1, busyChatIds: {}))
          .isNull();

      await dao.resetInFlightToPending();
      // Now the create is the claimable head again (not the completion).
      final head = await dao.claimNextRunnable(
        nowEpochSeconds: 1,
        busyChatIds: {},
      );
      check(OutboxKind.fromName(head!.kind)).equals(OutboxKind.createChat);
    });
  });

  group('pendingCreateForHash (§7.3 crash heal)', () {
    test('matches a pending createChat op by contentHash', () async {
      await enqueue(
        kind: OutboxKind.createChat,
        chatId: 'local:c',
        contentHash: 'hash-A',
      );
      final hit = await dao.pendingCreateForHash('hash-A');
      check(hit!.chatId).equals('local:c');
      check(await dao.pendingCreateForHash('hash-B')).isNull();
    });

    test('can target noteCreate hashes without matching createChat', () async {
      await enqueue(
        kind: OutboxKind.createChat,
        chatId: 'local:c',
        contentHash: 'same-hash',
      );
      await enqueue(
        kind: OutboxKind.noteCreate,
        chatId: 'local:n',
        contentHash: 'note-hash',
      );
      await db.customUpdate('UPDATE outbox_ops SET attempts = 1');

      final noteHit = await dao.pendingCreateForHash(
        'note-hash',
        kind: OutboxKind.noteCreate,
      );
      check(noteHit!.chatId).equals('local:n');
      check(
        await dao.pendingCreateForHash(
          'same-hash',
          kind: OutboxKind.noteCreate,
        ),
      ).isNull();
    });

    test(
      'does NOT match an inFlight create (owned by a live worker)',
      () async {
        await enqueue(
          kind: OutboxKind.createChat,
          chatId: 'local:c',
          contentHash: 'hash-A',
        );
        await dao.claimNextRunnable(nowEpochSeconds: 1, busyChatIds: {});
        check(await dao.pendingCreateForHash('hash-A')).isNull();
      },
    );

    test('claimPendingCreateForHash marks the create inFlight', () async {
      await enqueue(
        kind: OutboxKind.createChat,
        chatId: 'local:c',
        contentHash: 'hash-A',
      );

      final claimed = await dao.claimPendingCreateForHash('hash-A');
      check(claimed!.chatId).equals('local:c');
      check(claimed.status).equals('inFlight');
      check(await dao.pendingCreateForHash('hash-A')).isNull();
      check(await dao.hasPendingCreateContentHashes()).isFalse();

      final live = await (db.select(
        db.outboxOps,
      )..where((t) => t.seq.equals(claimed.seq))).getSingle();
      check(live.status).equals('inFlight');
    });

    test('claimPendingCreateForHash can target noteCreate', () async {
      await enqueue(
        kind: OutboxKind.createChat,
        chatId: 'local:c',
        contentHash: 'same-hash',
      );
      await enqueue(
        kind: OutboxKind.noteCreate,
        chatId: 'local:n',
        contentHash: 'same-hash',
      );
      await db.customUpdate('UPDATE outbox_ops SET attempts = 1');

      final claimed = await dao.claimPendingCreateForHash(
        'same-hash',
        kind: OutboxKind.noteCreate,
      );
      check(claimed!.chatId).equals('local:n');
      check(claimed.kind).equals('noteCreate');

      final chatHit = await dao.pendingCreateForHash('same-hash');
      check(chatHit!.chatId).equals('local:c');
    });

    test('claimPendingCreateForHash ignores worker-owned creates', () async {
      await enqueue(
        kind: OutboxKind.createChat,
        chatId: 'local:c',
        contentHash: 'hash-A',
      );
      await dao.claimNextRunnable(nowEpochSeconds: 1, busyChatIds: {});

      check(await dao.claimPendingCreateForHash('hash-A')).isNull();
    });

    test('hasPendingCreateContentHashes is a cheap preflight', () async {
      check(await dao.hasPendingCreateContentHashes()).isFalse();
      await enqueue(
        kind: OutboxKind.createChat,
        chatId: 'local:c',
        contentHash: 'hash-A',
      );
      check(await dao.hasPendingCreateContentHashes()).isTrue();
      await dao.claimNextRunnable(nowEpochSeconds: 1, busyChatIds: {});
      check(await dao.hasPendingCreateContentHashes()).isFalse();
    });

    test('hasPendingCreateContentHashes can preflight noteCreate', () async {
      check(
        await dao.hasPendingCreateContentHashes(kind: OutboxKind.noteCreate),
      ).isFalse();
      await enqueue(
        kind: OutboxKind.noteCreate,
        chatId: 'local:n',
        contentHash: 'note-hash',
      );
      const note = OutboxKind.noteCreate;
      check(await dao.hasPendingCreateContentHashes(kind: note)).isFalse();
      await db.customUpdate('UPDATE outbox_ops SET attempts = 1');
      check(await dao.hasPendingCreateContentHashes(kind: note)).isTrue();
    });
  });

  group('markOfflineDeferred (Finding 7)', () {
    test('reschedules without bumping attempts', () async {
      final seq = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      await dao.markOfflineDeferred(seq, nextAttemptAt: 30);
      await dao.markOfflineDeferred(seq, nextAttemptAt: 40);
      final pending = await dao.pendingForChat('c1');
      check(pending.single.status).equals('pending');
      check(pending.single.attempts).equals(0);
      check(pending.single.lastError).equals('offline');
      check(pending.single.nextAttemptAt).equals(40);
    });
  });

  group('parked predecessor blocks dependents (§7.2, Finding 8)', () {
    test(
      'a failed (parked) create blocks its trailing requestCompletion',
      () async {
        final createSeq = await enqueue(
          kind: OutboxKind.createChat,
          chatId: 'local:c',
          contentHash: 'h',
        );
        await enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'local:c',
          payload: {
            'assistantMessageId': 'a',
            'model': 'm',
            'toolIds': <String>[],
          },
        );
        // Park the create (terminal 401/403 in the real drainer).
        await dao.markParked(createSeq, error: '403');
        // The completion must NOT become claimable while its predecessor is parked.
        check(await dao.claimNextRunnable(nowEpochSeconds: 1, busyChatIds: {}))
            .isNull();

        // Manual retry re-arms the create as the head; it (not the completion)
        // is claimed next.
        await dao.requeueParked(createSeq, nowEpochSeconds: 1);
        final head = await dao.claimNextRunnable(
          nowEpochSeconds: 1,
          busyChatIds: {},
        );
        check(OutboxKind.fromName(head!.kind)).equals(OutboxKind.createChat);
      },
    );

    test('deleteChat can overtake a parked requestCompletion', () async {
      final completionSeq = await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c-delete',
        payload: {
          'assistantMessageId': 'a',
          'model': 'm',
          'toolIds': <String>[],
        },
      );
      await dao.markParked(completionSeq, error: 'terminal');
      final deleteSeq = await enqueue(
        kind: OutboxKind.deleteChat,
        chatId: 'c-delete',
      );

      final claimed = await dao.claimNextRunnable(
        nowEpochSeconds: 1,
        busyChatIds: {},
      );

      check(claimed).isNotNull();
      check(claimed!.seq).equals(deleteSeq);
      check(claimed.kind).equals(OutboxKind.deleteChat.name);
    });
  });

  group('watchWaitingToBeSent', () {
    // Ops held up behind a parked op pile up through a long offline spell;
    // every change to the outbox reads them again.
    test('reads the outbox once and one op per queue, however many wait '
        'behind a parked head', () async {
      final reads = _ReadCounter();
      final counted = AppDatabase(NativeDatabase.memory().interceptWith(reads));
      addTearDown(counted.close);
      final outbox = counted.outboxDao;
      Future<int> completion(String answerId) => counted.transaction(
        () => outbox.enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'chat-1',
          payload: {
            'assistantMessageId': answerId,
            'model': 'tide-model',
            'toolIds': <String>[],
          },
        ),
      );
      await outbox.markParked(
        await completion('answer-0'),
        error: 'not the owner',
      );
      for (var i = 1; i <= 50; i++) {
        await completion('answer-$i');
      }

      reads.selects = 0;
      check(await outbox.watchWaitingToBeSent().first).isFalse();
      check(reads.selects).equals(2);
    });
  });

  group('watchPendingCount', () {
    test('counts pending + inFlight only', () async {
      check(await dao.watchPendingCount().first).equals(0);
      await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      check(await dao.watchPendingCount().first).equals(1);
      final seq = await dao.claimNextRunnable(
        nowEpochSeconds: 1,
        busyChatIds: {},
      );
      // inFlight still counted.
      check(await dao.watchPendingCount().first).equals(1);
      await dao.markDone(seq!.seq);
      check(await dao.watchPendingCount().first).equals(0);
    });
  });
}

/// Counts the reads that reach the database.
class _ReadCounter extends QueryInterceptor {
  int selects = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    selects += 1;
    return executor.runSelect(statement, args);
  }
}
