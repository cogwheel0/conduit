import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_sent_creates.dart';
import 'package:conduit_core/database/daos/unsent_chat_deletes.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/direct_connections/services/direct_local_document_service.dart'
    show kDirectDocumentTextKey;
import 'package:conduit_core/models/chat_comparison.dart'
    show
        kCompletionHeldMetadataKey,
        kSettledHereMetadataKey,
        kStoppedHereMetadataKey;
import 'package:conduit_core/models/chat_message.dart'
    show kCompletionViaTetherKey, kTetherRelayErrorKey;
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/server_print.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

const _chatId = 'srv-kiln';

void main() {
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late PushSync push;
  late PullSync pull;

  setUp(() {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final locks = ConversationLocks();
    final remapper = IdRemapper(db);
    push = PushSync(
      client: client,
      db: db,
      chatLocks: locks,
      folderLocks: FolderLocks(),
      clock: _Clock(),
      remapper: remapper,
    );
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
  });

  const ids = ['q1', 'a1', 'q2', 'a2'];

  Map<String, dynamic> message(String id) {
    final at = ids.indexOf(id);
    final asks = id.startsWith('q');
    return {
      'id': id,
      'parentId': at == 0 ? null : ids[at - 1],
      'childrenIds': [if (at + 1 < ids.length) ids[at + 1]],
      'role': asks ? 'user' : 'assistant',
      'content': 'Said in $id',
      'timestamp': 100 + at,
      if (!asks) ...{'model': 'kettle-model', 'done': true},
    };
  }

  /// A chat of two turns on the server, pulled here.
  Future<void> seed() async {
    server.seedChat(
      id: _chatId,
      blob: {
        'title': 'Kiln',
        'history': {
          'messages': {for (final id in ids) id: message(id)},
          'currentId': 'a2',
        },
      },
      createdAt: 100,
      updatedAt: 6000,
    );
    await pull.pullChat(_chatId);
  }

  Future<List<MessageRow>> rows([String chatId = _chatId]) =>
      db.messagesDao.getForChat(chatId);

  /// The messages stored here that say something else than the server's copy,
  /// as far as it is known.
  Future<Set<String>> changed([String chatId = _chatId]) async {
    final stored = await rows(chatId);
    final prints = storedMessagePrints(stored.map(storedMessage).toList());
    return {
      for (final row in stored)
        if (row.serverPrint == null || row.serverPrint != prints[row.id])
          row.id,
    };
  }

  Future<Set<String>> unknown([String chatId = _chatId]) async => {
    for (final row in await rows(chatId))
      if (row.serverPrint == null) row.id,
  };

  Future<void> edit(String text) => db.chatsDao.saveAnswerTextWithOutbox(
    _chatId,
    'a1',
    text: text,
    updatedAt: 7000,
  );

  group('a pull', () {
    test('knows what the server has of each message', () async {
      await seed();
      check(await unknown()).isEmpty();
      check(await changed()).isEmpty();
    });

    test('that fails while it is stored leaves what was known', () async {
      await seed();
      final before = [for (final row in await rows()) row.serverPrint];
      final blob = server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
      final messages = (blob['history'] as Map)['messages'] as Map;
      (messages['a1'] as Map)['content'] = 'Said again';
      server.seedChat(id: _chatId, blob: blob, createdAt: 100, updatedAt: 6500);
      await db.customStatement(
        'CREATE TRIGGER full BEFORE UPDATE OF server_print ON messages '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      await check(pull.pullChat(_chatId)).throws<Object>();
      check([for (final row in await rows()) row.serverPrint])
          .deepEquals(before);
      check((await db.messagesDao.getMessage(_chatId, 'a1'))!.content)
          .equals('Said in a1');
    });

    test('keeps an edit made here apart from the copy it brings', () async {
      await seed();
      await edit('Edited here');
      final blob = server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
      final messages = (blob['history'] as Map)['messages'] as Map;
      (messages['q2'] as Map)['content'] = 'Asked elsewhere';
      server.seedChat(id: _chatId, blob: blob, createdAt: 100, updatedAt: 6500);
      await pull.pullChat(_chatId);
      check(await unknown()).isEmpty();
      check(await changed()).deepEquals({'a1'});
    });
  });

  group('a save', () {
    test('knows what the server took', () async {
      await seed();
      await edit('Edited here');
      check(await changed()).deepEquals({'a1'});
      await push.pushUpdateChat(_chatId);
      check(await changed()).isEmpty();
    });

    test('that fails knows nothing of what it was to change', () async {
      await seed();
      await edit('Edited here');
      // It reached the server, and its answer never came.
      client.onUpdateChat = (id, blob) {
        server.updateChat(id, blob);
        throw StateError('connection reset');
      };
      await check(push.pushUpdateChat(_chatId)).throws<StateError>();
      check(await unknown()).deepEquals({'a1'});
      // Back to what the server had before: it has the edit by now.
      await edit('Said in a1');
      check(await changed()).contains('a1');
    });

    test('knows nothing of a message the server holds otherwise', () async {
      await seed();
      await edit('Edited here');
      client.onUpdateChat = (_, blob) {
        final messages = (blob['history'] as Map)['messages'] as Map;
        messages['a1'] = {...messages['a1'] as Map, 'content': 'Cut'};
      };
      await push.pushUpdateChat(_chatId);
      check(await unknown()).deepEquals({'a1'});
    });

    test('that lands but for its pin knows nothing of the edit', () async {
      await seed();
      await edit('Edited here');
      final failing = PushSync(
        client: _StopsAfterTheSave(server),
        db: db,
        chatLocks: ConversationLocks(),
        folderLocks: FolderLocks(),
        clock: _Clock(),
        remapper: IdRemapper(db),
      );
      await db.chatsDao.updateEnvelopeWithOutbox(
        _chatId,
        pinned: const Value(true),
        enqueue: true,
      );
      await check(failing.pushUpdateChat(_chatId)).throws<StateError>();
      check(await unknown()).deepEquals({'a1'});
    });
  });

  // An answer's end is stored with its question, as shown, and stored again as
  // its follow-ups come, seconds later. Another device then changes the chat
  // before the save made here has landed.
  group('what is still to be saved, once its turn is stored again,', () {
    const followUps = {
      'followUps': ['And the kiln?'],
    };

    Future<void> storeTurn(Map<String, dynamic> answer) async {
      final chat = (await db.chatsDao.getChat(_chatId))!;
      final shown = chatRowsFromDb(chat, await rows()).messages;
      final question = shown[shown.length - 2];
      final last = shown.last;
      last.payload.addAll(answer);
      await db.messagesDao.upsertLocalEchoTurn(
        chatId: _chatId,
        user: question,
        assistant: last,
      );
    }

    /// The server's copy of [id] with [change], newer than the one read here.
    void onServer(String id, Map<String, dynamic> change) {
      final chat = server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
      final messages = (chat['history'] as Map)['messages'] as Map;
      (messages[id] as Map).addAll(change);
      server.seedChat(id: _chatId, blob: chat, createdAt: 100, updatedAt: 6500);
    }

    Map<dynamic, dynamic> there(String id) =>
        (((server.getChatById(_chatId)!['chat'] as Map)['history']
                as Map)['messages'] as Map)[id]
            as Map;

    Future<void> readAndSave() async {
      await pull.pullChat(_chatId);
      await push.pushUpdateChat(_chatId);
    }

    for (final (name, again) in [
      ('follow-ups', () => storeTurn(followUps)),
      (
        'the record of whose model it was',
        () => db.messagesDao.recordAnswerViaTether(
          chatId: _chatId,
          messageId: 'a2',
        ),
      ),
    ]) {
      test('an edit of the answer outlasts $name', () async {
        await seed();
        await db.chatsDao.saveAnswerTextWithOutbox(
          _chatId,
          'a2',
          text: 'Edited here',
          updatedAt: 7000,
        );
        await again();
        onServer('a2', followUps);

        await readAndSave();

        check((await db.messagesDao.getMessage(_chatId, 'a2'))!.content)
            .equals('Edited here');
        check(there('a2')['content']).equals('Edited here');
      });
    }

    test('the record of a call stays on its question', () async {
      await seed();
      await db.chatsDao.patchMessageVoice(
        _chatId,
        'q2',
        voice: {'duration': 4},
        updatedAt: 7000,
        enqueueUpdate: true,
      );
      await storeTurn(followUps);
      onServer('a2', followUps);

      await readAndSave();

      check(there('q2')['meta'] as Map?).isNotNull()['voice'].isNotNull();
    });

    test('an answer that has just ended still gives way to the '
        "server's", () async {
      await seed();
      await db.chatsDao.appendMessagesWithUpdateOp(
        chatId: _chatId,
        messages: [
          _row('q3', parent: 'a2'),
          _row('a3', parent: 'q3'),
        ],
        currentMessageId: 'a3',
        enqueueCompletion: false,
      );
      server.updateChat(_chatId, {
        'history': {
          'messages': {
            'q3': _row('q3', parent: 'a2').payload,
            'a3': _row('a3', parent: 'q3').payload,
          },
          'currentId': 'a3',
        },
      });
      await storeTurn({'done': true});
      onServer('a3', {'content': 'In full', 'done': true});

      await readAndSave();

      check((await db.messagesDao.getMessage(_chatId, 'a3'))!.content)
          .equals('In full');
      check(there('a3')['content']).equals('In full');
    });
  });

  /// Stores [id] with [change] made to its JSON, as no write that marks it.
  Future<void> store(String id, Map<String, dynamic> change) async {
    final row = (await db.messagesDao.getMessage(_chatId, id))!;
    await (db.update(db.messages)..where((t) => t.id.equals(id))).write(
      MessagesCompanion(
        payload: Value(
          jsonEncode({
            ...jsonDecode(row.payload) as Map<String, dynamic>,
            ...change,
          }),
        ),
      ),
    );
  }

  test('what a pull keeps of this device\'s own is no change', () async {
    await seed();
    await store('a1', {
      'metadata': {kCompletionViaTetherKey: true},
      'error': {'content': 'Offline', kTetherRelayErrorKey: 'unavailable'},
    });
    final chat = server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
    final messages = (chat['history'] as Map)['messages'] as Map;
    (messages['a1'] as Map)['error'] = {'content': 'Offline'};
    server.seedChat(id: _chatId, blob: chat, createdAt: 100, updatedAt: 6500);
    await pull.pullChat(_chatId);

    final row = (await db.messagesDao.getMessage(_chatId, 'a1'))!;
    check(row.payload).contains(kCompletionViaTetherKey);
    check(row.payload).contains('"$kTetherRelayErrorKey"');
    check(await changed()).isEmpty();
  });

  test('an answer a save takes up from the server is known as taken', () async {
    await seed();
    await store('a1', {'content': '', 'done': false});
    await store('a2', {
      'metadata': {kSettledHereMetadataKey: true},
    });
    await push.pushUpdateChat(_chatId);
    check((await db.messagesDao.getMessage(_chatId, 'a1'))!.content)
        .equals('Said in a1');
    check(await changed()).isEmpty();
  });

  group('what the server may have otherwise is not known', () {
    /// Changes the server's copy as another device does.
    void elsewhere(void Function(Map<String, dynamic> messages) change) {
      final chat = server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
      change((chat['history'] as Map)['messages'] as Map<String, dynamic>);
      server.seedChat(id: _chatId, blob: chat, createdAt: 100, updatedAt: 6500);
    }

    // The answer before it waits for its turn on the server and is left out:
    // the question goes out behind the one before.
    for (final answered in [true, false]) {
      test('after a message went out in another place, '
          '${answered ? 'answered' : 'and nothing came back'}', () async {
        await seed();
        await store('a1', {
          'metadata': {kCompletionHeldMetadataKey: true},
        });
        await store('q2', {'content': 'Asked again'});
        await db.customStatement("UPDATE messages SET dirty = 1 WHERE id = 'q2'");
        late Map<dynamic, dynamic> sent;
        client.onUpdateChat = (id, blob) {
          sent = (blob['history'] as Map)['messages'] as Map;
          if (answered) return;
          server.updateChat(id, blob);
          throw StateError('connection reset');
        };
        final save = push.pushUpdateChat(_chatId);
        answered ? await save : await check(save).throws<StateError>();
        check((sent['q2'] as Map)['parentId']).equals('q1');
        check(await unknown()).contains('q2');
      });
    }

    test('after a Stop whose answer was lost', () async {
      await seed();
      elsewhere((messages) => (messages['a2'] as Map)['done'] = false);
      await store('a2', {
        'metadata': {
          kStoppedHereMetadataKey: true,
          kSettledHereMetadataKey: true,
        },
      });
      check(await unknown()).isEmpty();
      client.failChatStopIds.add(_chatId);
      await check(push.pushUpdateChat(_chatId)).throws<StateError>();
      check(await unknown()).deepEquals(ids.toSet());
    });

    test('after a save the server answers with another text', () async {
      await seed();
      elsewhere((messages) => (messages['a1'] as Map)['content'] = 'Newer');
      // It takes no save of this one, as of another person's answer.
      client.onUpdateChat = (_, blob) =>
          ((blob['history'] as Map)['messages'] as Map).remove('a1');
      await edit('Edited here');
      await push.pushUpdateChat(_chatId);
      check(await unknown()).deepEquals({'a1'});
    });
  });

  group('a new chat', () {
    Future<void> insert() async {
      final built = ChatBlobMapper.blobToRows(
        chatId: 'local:kiln',
        blob: {
          'title': 'Kiln',
          'history': {
            'messages': {for (final id in ids) id: message(id)},
            'currentId': 'a2',
          },
        },
        title: 'Kiln',
        createdAt: 100,
        updatedAt: 100,
      );
      await db.chatsDao.insertLocalChatWithCreateOp(
        chat: built.chat,
        messages: built.messages,
        blobRows: built,
        contentHash: createChatContentHash(built),
      );
    }

    test('knows what the server took once it is made', () async {
      await insert();
      check(await unknown('local:kiln')).deepEquals(ids.toSet());
      final create = (await db.outboxDao.waitingCreations()).single;
      final id = await push.pushCreateChat('local:kiln', seq: create.seq);
      check(await rows(id!)).length.equals(ids.length);
      check(await changed(id)).isEmpty();
    });

    test('knows nothing while it is not', () async {
      await insert();
      client.failCreateChats = 1;
      await check(push.pushCreateChat('local:kiln')).throws<StateError>();
      check(await unknown('local:kiln')).deepEquals(ids.toSet());
    });
  });

  test(
    'a change no write marked is counted, and nothing else is said',
    () async {
      await seed();
      final logged = <String>[];
      Future<void> save() => push.pushUpdateChat(_chatId);
      DebugLogger.sink = _Lines(logged);
      addTearDown(() => DebugLogger.sink = const NullLogSink());
      await edit('Edited here');
      await save();
      check(logged.where((line) => line.contains('unmarked'))).isEmpty();

      await edit('Edited again');
      await db.customStatement("UPDATE messages SET dirty = 0 WHERE id = 'a1'");
      await save();
      final line = logged.where((line) => line.contains('unmarked')).single;
      check(line)
        ..contains('count=1')
        ..not((it) => it.contains('a1'))
        ..not((it) => it.contains(_chatId))
        ..not((it) => it.contains('Edited'));
    },
  );

  // Every write of a message, and which messages it leaves saying something
  // else than the server's copy.
  final writes = <String, (Future<void> Function() run, Set<String> says)>{
    'nothing': (() async {}, {}),
    'a title': (
      () => db.chatsDao.updateEnvelopeWithOutbox(
        _chatId,
        title: const Value('Glaze'),
        enqueue: true,
      ),
      {},
    ),
    'a branch chosen': (
      () => db.chatsDao.patchChatCurrentMessageWithOutbox(
        _chatId,
        'a1',
        updatedAt: 7000,
      ),
      {},
    ),
    'a turn sent': (
      () => db.chatsDao.appendMessagesWithUpdateOp(
        chatId: _chatId,
        messages: [
          _row('q3', parent: 'a2'),
          _row('a3', parent: 'q3'),
        ],
        currentMessageId: 'a3',
        enqueueCompletion: false,
      ),
      {'q3', 'a3'},
    ),
    'a turn stored without a save': (
      () => db.chatsDao.appendMessagesWithUpdateOp(
        chatId: _chatId,
        messages: [_row('q3', parent: 'a2')],
        enqueueUpdate: false,
        enqueueCompletion: false,
      ),
      {'q3'},
    ),
    'an answer edited': (() => edit('Edited here'), {'a1'}),
    'an answer saved as a copy': (
      () => db.chatsDao.insertAnswerCopyWithOutbox(
        _chatId,
        'a2',
        copyId: 'a4',
        text: 'Another',
        updatedAt: 7000,
      ),
      {'a4'},
    ),
    'a message pair': (
      () => db.chatsDao.insertMessagePairWithOutbox(
        _chatId,
        questionId: 'q3',
        answerId: 'a3',
        text: 'Next',
        model: 'kettle-model',
        updatedAt: 7000,
      ),
      {'q3', 'a3'},
    ),
    'a merged answer': (
      () => db.chatsDao.patchMessageMergedWithOutbox(
        _chatId,
        'a2',
        merged: {'content': 'Both', 'status': true},
        updatedAt: 7000,
      ),
      {'a2'},
    ),
    'a call': (
      () => db.chatsDao.patchMessageVoice(
        _chatId,
        'a2',
        voice: {'duration': 4},
        updatedAt: 7000,
        enqueueUpdate: true,
      ),
      {'a2'},
    ),
    'a finished turn': (
      () => db.messagesDao.upsertLocalEchoTurn(
        chatId: _chatId,
        user: _row('q3', parent: 'a2'),
        assistant: _row('a3', parent: 'q3'),
      ),
      {'q3', 'a3'},
    ),
    'an answer stored anew': (
      () => db.messagesDao.upsertLocalEcho(_row('a2', parent: 'q2')),
      {'a2'},
    ),
    'an answer stopped': (
      () => db.messagesDao.endAnswersUnsent(_chatId, {'a2'}),
      // Its mark is this device's own; that it is no longer streaming is not.
      {'a2'},
    ),
    'an answer refused': (
      () => db.messagesDao.markAssistantCompletionRecoveryFailed(
        chatId: _chatId,
        messageId: 'a2',
        error: 'No model',
      ),
      {'a2'},
    ),
    'an answer deleted': (
      () => db.chatsDao.deleteMessagesHere(
        _chatId,
        const ['q2'],
        shown: const {'q2', 'a2'},
      ),
      {},
    ),
    'a question deleted above others': (
      () => db.chatsDao.deleteMessagesHere(
        _chatId,
        const ['q1'],
        shown: const {'q1', 'a1'},
      ),
      {'q2'},
    ),
    'a summary the server wrote': (
      () => db.chatsDao.adoptContextSummaries(_chatId, {'a1': 'In short'}),
      // Until the pull that brings it says so.
      {'a1'},
    ),
    'text of a document': (
      () async => db.messagesDao.keepDeviceText(_chatId, [
        await _withDocumentText(db, 'q1'),
      ]),
      {},
    ),
    "this device's own mark": (
      () async {
        final row = (await db.messagesDao.getMessage(_chatId, 'a1'))!;
        await db.customStatement(
          "UPDATE messages SET payload = ? WHERE id = 'a1'",
          [
            jsonEncode({
              ...jsonDecode(row.payload) as Map,
              'metadata': {kSettledHereMetadataKey: true},
            }),
          ],
        );
      },
      {},
    ),
    'a write past every function here': (
      () => db.customStatement(
        "UPDATE messages SET payload = replace(payload, 'Said', 'Told') "
        "WHERE id = 'q1'",
      ),
      {'q1'},
    ),
  };
  // Of the first, those a save names. The others were the server's before, are
  // its own, or go once its answer shows them to be missing.
  const marks = {
    'a turn sent': {'q3', 'a3'},
    'an answer edited': {'a1'},
    'an answer saved as a copy': {'a4'},
    'a message pair': {'q3', 'a3'},
    'a merged answer': {'a2'},
    'a call': {'a2'},
    'an answer stopped': {'a2'},
  };
  test('the marks are of writes in the table', () {
    check(writes.keys).containsEqualInOrder(marks.keys);
  });
  for (final MapEntry(key: name, value: (run, says)) in writes.entries) {
    test('$name leaves ${says.isEmpty ? 'nothing' : says} to say', () async {
      await seed();
      await run();
      check(await changed()).deepEquals(says);
      check({
        for (final row in await rows())
          if (row.dirty) row.id,
      }).deepEquals(marks[name] ?? const {});
    });
  }

  test('every write of messages is known', () {
    // A new one belongs in the table above: count it here once it is there.
    final write = RegExp(
      r'\b(?:into|update|delete)\(\s*(?:\w+\.)*messages\s*,?\s*\)'
      r'|\.(?:insert|update|delete|replace)\w*(?:<[^>]*>)?'
      r'\(\s*(?:\w+\.)*messages\s*,'
      r'''|['"](?:UPDATE|INSERT INTO|REPLACE INTO|DELETE FROM) messages\b''',
    );
    final comment = RegExp(r'^\s*//.*$', multiLine: true);
    final found = {
      for (final file in Directory('lib').listSync(recursive: true))
        if (file is File &&
            file.path.endsWith('.dart') &&
            !file.path.endsWith('.g.dart'))
          file.uri.pathSegments.last: write
              .allMatches(file.readAsStringSync().replaceAll(comment, ''))
              .length,
    }..removeWhere((_, writes) => writes == 0);
    check(found).deepEquals({
      // An upgrade's, which looped_chats_sync_test.dart runs.
      'app_database.dart': 1,
      'chats_dao.dart': 18,
      'messages_dao.dart': 5,
      'server_prints.dart': 3,
      'unsent_chat_deletes.dart': 2,
      'id_remapper.dart': 4,
      'push_sync.dart': 3,
    });
  });
}

MessageRowData _row(String id, {required String parent}) => MessageRowData(
  id: id,
  chatId: _chatId,
  parentId: parent,
  role: id.startsWith('q') ? 'user' : 'assistant',
  content: 'New in $id',
  createdAt: 200,
  orderIndex: 0,
  payload: {
    'id': id,
    'parentId': parent,
    'childrenIds': const <String>[],
    'role': id.startsWith('q') ? 'user' : 'assistant',
    'content': 'New in $id',
    'timestamp': 200,
  },
);

Future<MessageRowData> _withDocumentText(AppDatabase db, String id) async {
  final chat = (await db.chatsDao.getChat(_chatId))!;
  final row = (await db.messagesDao.getMessage(_chatId, id))!;
  final stored = chatRowsFromDb(chat, [row]).messages.single;
  return MessageRowData(
    id: stored.id,
    chatId: stored.chatId,
    parentId: stored.parentId,
    role: stored.role,
    content: stored.content,
    model: stored.model,
    createdAt: stored.createdAt,
    orderIndex: stored.orderIndex,
    payload: {
      ...stored.payload,
      'files': [
        {'id': 'direct-local:tides', kDirectDocumentTextKey: 'High at noon'},
      ],
    },
  );
}

/// The save lands, and the pin after it does not.
class _StopsAfterTheSave extends FakeSyncApiClient {
  _StopsAfterTheSave(super.server);

  @override
  Future<bool> getChatPinned(String id) async =>
      throw StateError('connection reset');
}

class _Lines implements LogSink {
  _Lines(this.lines);

  final List<String> lines;

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => lines.add(message);
}
