import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show MessageRowData;
import 'package:conduit_core/features/direct_connections/services/direct_local_document_service.dart'
    show kDirectDocumentTextKey;
import 'package:conduit_core/models/answer_failure.dart' show kAnswerFailureKey;
import 'package:conduit_core/models/chat_comparison.dart'
    show kSettledHereMetadataKey, kStoppedHereMetadataKey;
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart' show TimedOutboxDeferral;
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

const _chatId = 'srv-kiln';

/// Of an Open WebUI that may be an old one again by now ([rolledBack]): what a
/// save leaves out is gone there.
class _Client extends FakeSyncApiClient {
  _Client(super.server);

  bool rolledBack = false;

  @override
  Future<bool> keepsAnswersLeftOut({bool again = false}) async =>
      !(again && rolledBack) && keepsLeftOut;

  void Function()? _beforeSave;
  var _reads = 0;

  /// Runs once, after the next push has read the chat and before its save arrives,
  /// or before the chat is read again where there is nothing to save.
  set beforeSave(void Function() run) {
    _beforeSave = run;
    _reads = 0;
  }

  void _saves() {
    final run = _beforeSave;
    _beforeSave = null;
    run?.call();
  }

  /// Runs once the chat was read for a push whose stop the server has taken.
  void Function()? onReadAfterStop;

  /// Runs as the server takes the stop.
  void Function()? onStop;

  @override
  Future<void> stopChatTasks(String chatId) async {
    await super.stopChatTasks(chatId);
    onStop?.call();
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    if (++_reads == 2) _saves();
    final read = await super.getChatRaw(id);
    if (server.chatStops.isNotEmpty) {
      onReadAfterStop?.call();
      onReadAfterStop = null;
    }
    return read;
  }

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    _saves();
    final response = await super.updateChat(id, fullBlob);
    if (!rolledBack) return response;
    final blob = server.getChatById(id)!['chat'] as Map<String, dynamic>;
    final sent = (fullBlob['history'] as Map)['messages'] as Map;
    ((blob['history'] as Map)['messages'] as Map).removeWhere(
      (key, _) => !sent.containsKey(key),
    );
    server.seedChat(id: id, blob: blob, createdAt: 100, updatedAt: 7000);
    return server.getChatById(id);
  }
}

/// The server writes the rest of an answer finished here after a save of the
/// chat has read it, and before that save arrives.
void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late PushSync push;
  late PullSync pull;

  setUp(() {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    client = _Client(server);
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

  Map<String, dynamic> message(
    String id, {
    String? parent,
    List<String> children = const [],
    String content = '',
    bool? done,
  }) => {
    'id': id,
    'parentId': parent,
    'childrenIds': children,
    'role': parent == null ? 'user' : 'assistant',
    'content': content,
    'timestamp': 100 + ['q1', 'a1', 'a2'].indexOf(id),
    if (parent != null) 'model': 'kettle-model',
    'done': ?done,
  };

  Map<String, dynamic> stored() =>
      ((server.getChatById(_chatId)!['chat'] as Map)['history']
              as Map)['messages']
          as Map<String, dynamic>;

  /// A comparison on the server, pulled here: its first answer as [content]
  /// and [done], its second finished.
  Future<void> seed({
    String content = '',
    required bool done,
    Map<String, dynamic> beside = const {},
  }) async {
    server.seedChat(
      id: _chatId,
      blob: {
        'title': 'Kiln',
        'history': {
          'messages': {
            'q1': message(
              'q1',
              children: ['a1', 'a2'],
              content: 'Which glaze?',
            ),
            'a1': {
              ...message('a1', parent: 'q1', content: content, done: done),
              ...beside,
            },
            'a2': message('a2', parent: 'q1', content: 'Celadon.', done: true),
          },
          'currentId': 'a2',
        },
      },
      createdAt: 100,
      updatedAt: 6000,
    );
    await pull.pullChat(_chatId);
  }

  /// The first answer finished here with [text]: [stopped], or cut off.
  Future<void> finishHere(
    String text, {
    required bool stopped,
    Map<String, dynamic> beside = const {},
  }) async {
    final row = (await db.messagesDao.getMessage(_chatId, 'a1'))!;
    await db.chatsDao.appendMessagesWithUpdateOp(
      chatId: _chatId,
      messages: [
        MessageRowData(
          id: 'a1',
          chatId: _chatId,
          parentId: 'q1',
          role: 'assistant',
          content: text,
          model: row.model,
          createdAt: row.createdAt,
          orderIndex: row.orderIndex,
          payload: {
            ...jsonDecode(row.payload) as Map<String, dynamic>,
            'content': text,
            'done': true,
            ...beside,
            'metadata': {
              if (stopped) kStoppedHereMetadataKey: true,
              kSettledHereMetadataKey: true,
            },
          },
        ),
      ],
      updatedAt: 7000,
      enqueueCompletion: false,
    );
  }

  void serverWrites(String text, {String to = 'a1'}) {
    final blob = server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
    (((blob['history'] as Map)['messages'] as Map)[to] as Map).addAll(
      <String, Object>{'content': text, 'done': true},
    );
    server.saveFromTask(_chatId, blob);
  }

  /// The server finishes the first answer with [text] as the next save is on
  /// its way.
  void serverWritesBeforeTheSave(String text) =>
      client.beforeSave = () => serverWrites(text);

  /// The comparison as it was, but for the first answer's [text].
  void checkKept(String text) {
    final messages = stored();
    check(messages.keys).deepEquals(['q1', 'a1', 'a2']);
    check(messages['q1'] as Map)
        .has((it) => it['childrenIds'], 'childrenIds')
        .isA<List<Object?>>()
        .deepEquals(['a1', 'a2']);
    check(messages['a1'] as Map)
      ..has((it) => it['content'], 'content').equals(text)
      ..has((it) => it['done'], 'done').equals(true);
    check(messages['a2'] as Map)
        .has((it) => it['content'], 'content')
        .equals('Celadon.');
  }

  for (final (name, done, stopped, here) in [
    ('stopped here, finished on the server before', true, true, ''),
    ('cut off here, still written there', false, false, 'Tenmoku'),
  ]) {
    test('an answer $name keeps the words the server saves meanwhile, there '
        'and here', () async {
      await seed(done: done);
      await finishHere(here, stopped: stopped);
      serverWritesBeforeTheSave('Tenmoku, reduced.');

      await push.pushUpdateChat(_chatId);

      checkKept('Tenmoku, reduced.');
      await pull.pullChat(_chatId);
      check((await db.messagesDao.getMessage(_chatId, 'a1'))!.content)
          .equals('Tenmoku, reduced.');
    });
  }

  // Open WebUI with Redis lists no run any more, and has answered the Stop,
  // before it saves the stopped answer. That save comes at any later moment.
  for (final stopped in [true, false]) {
    for (final keepsLeftOut in [true, false]) {
      for (final late in [
        'as this push reads the chat after its own stop',
        'once this push is over',
        'never',
      ]) {
        test('an answer ${stopped ? 'stopped' : 'cut off'} here, which the '
            'push\'s stop finishes with less, keeps the most of it when the '
            'server saves the rest $late'
            '${keepsLeftOut ? '' : ', of an older server'}', () async {
          client.keepsLeftOut = keepsLeftOut;
          const rest = 'Tenmoku, reduced.';
          await seed(done: false);
          await finishHere('Tenmoku', stopped: stopped);
          client.onReadAfterStop = () {
            if (late.startsWith('as')) serverWrites(rest);
          };

          await push
              .pushUpdateChat(_chatId)
              .onError<TimedOutboxDeferral>((_, _) {});
          if (late.startsWith('once')) serverWrites(rest);
          await push.pushUpdateChat(_chatId);

          final kept = late == 'never' ? 'Tenmoku' : rest;
          checkKept(kept);
          await pull.pullChat(_chatId);
          check((await db.messagesDao.getMessage(_chatId, 'a1'))!.content)
              .equals(kept);
        });
      }
    }
  }

  // As it was saved while it streamed.
  const noWordOnDone = {'done': null};

  test('an answer stopped here waits for the rest also where the server\'s '
      'copy does not say whether it is done, and only once', () async {
    await seed(done: false, beside: noWordOnDone);
    await finishHere('Tenmoku', stopped: true);
    await check(push.pushUpdateChat(_chatId)).throws<TimedOutboxDeferral>();
    serverWrites('Tenmoku, reduced.');
    await push.pushUpdateChat(_chatId);
    checkKept('Tenmoku, reduced.');
  });

  test('an answer another device finishes while the stop is asked is that '
      'device\'s, also where the server\'s copy did not say it was not done',
      () async {
    const text = 'Tenmoku, reduced.';
    await seed(done: false, content: text, beside: noWordOnDone);
    await finishHere(
      'Tenmoku',
      stopped: true,
      beside: {
        'error': {'content': 'Cut off here.'},
      },
    );
    client.onStop = () => serverWrites(text);
    await push
        .pushUpdateChat(_chatId)
        .onError<TimedOutboxDeferral>((_, _) {});
    await push.pushUpdateChat(_chatId);

    checkKept(text);
    check((stored()['a1'] as Map)['error']).isNull();
  });

  test(
    'every answer is named to a server that may drop one left out',
    () async {
      client.keepsLeftOut = false;
      await seed(done: true);
      await finishHere('', stopped: true);
      final named = <Object?>[];
      client.onUpdateChat = (_, blob) =>
          named.addAll(((blob['history'] as Map)['messages'] as Map).keys);

      await push.pushUpdateChat(_chatId);

      check(named).unorderedEquals(['q1', 'a1', 'a2']);
    },
  );

  for (final before in [true, false]) {
    test('words the server saved ${before ? 'as' : 'after'} the chat was saved '
        'outlast a new title saved before any pull', () async {
      await seed(done: true);
      await finishHere('', stopped: true);
      if (before) serverWritesBeforeTheSave('Tenmoku, reduced.');
      await push.pushUpdateChat(_chatId);
      if (!before) serverWrites('Tenmoku, reduced.');

      await db.chatsDao.updateEnvelopeWithOutbox(
        _chatId,
        title: const Value('Glazes'),
        enqueue: true,
      );
      await push.pushUpdateChat(_chatId);

      check(server.getChatById(_chatId)!['title']).equals('Glazes');
      checkKept('Tenmoku, reduced.');
      // Read here, it is an answer like any other.
      await pull.pullChat(_chatId);
      final row = (await db.messagesDao.getMessage(_chatId, 'a1'))!;
      check(row.content).equals('Tenmoku, reduced.');
      check(row.payload).not((it) => it.contains(kSettledHereMetadataKey));
    });
  }

  test('an answer with fewer sources here than on the server takes none of '
      'them away', () async {
    const kiln = {
      'source': {'id': 'kiln', 'name': 'Kiln log'},
    };
    const clay = {
      'source': {'id': 'clay', 'name': 'Clay notes'},
    };
    await seed(
      content: 'Tenmoku.',
      done: true,
      beside: {
        'sources': [kiln, clay],
      },
    );
    await finishHere(
      'Tenmoku.',
      stopped: true,
      beside: {
        'sources': [kiln],
      },
    );

    await push.pushUpdateChat(_chatId);

    check((stored()['a1'] as Map)['sources'] as List).length.equals(2);
  });

  const busy = {'content': 'The model is busy.'};
  const reason = {
    'content': '',
    kAnswerFailureKey: {'code': 'other'},
  };
  const pdf = {
    'type': 'file',
    'id': 'f1',
    'name': 'glazes.pdf',
    'source': 'direct_local',
  };
  for (final (what, there, here) in [
    (
      'why it failed, beside the server\'s own error',
      {'error': busy},
      {
        'error': {...reason, ...busy},
      },
    ),
    (
      'why it failed, and no other error',
      <String, Object>{},
      {'error': reason},
    ),
    (
      'the text of its file',
      {
        'files': [pdf],
      },
      {
        'files': [
          {...pdf, kDirectDocumentTextKey: 'Celadon, 1280 °C'},
        ],
      },
    ),
  ]) {
    test('an answer of which only this device has $what has nothing to '
        'send', () async {
      await seed(done: true, beside: there);
      await finishHere('', stopped: false, beside: here);
      serverWritesBeforeTheSave('Tenmoku, reduced.');

      await push.pushUpdateChat(_chatId);

      checkKept('Tenmoku, reduced.');
      check(jsonEncode((stored()['a1'] as Map)['error']))
          .equals(jsonEncode(there['error']));
    });
  }

  test('an answer cut off here that holds more than the server finishes '
      'meanwhile goes to it after all', () async {
    await seed(done: false);
    await finishHere('Tenmoku, reduced.', stopped: false);
    serverWritesBeforeTheSave('Tenmoku');

    await push.pushUpdateChat(_chatId);

    checkKept('Tenmoku, reduced.');
  });

  test('an answer sent after all takes no words from another one the server '
      'goes on with', () async {
    await seed(done: false);
    await finishHere('Tenmoku, reduced.', stopped: false);
    client.beforeSave = () {
      serverWrites('Tenmoku');
      client.onUpdateChat = (_, _) {
        client.onUpdateChat = null;
        serverWrites('Celadon, thinly.', to: 'a2');
      };
    };

    await push.pushUpdateChat(_chatId);

    check(client.onUpdateChat).isNull();
    check((stored()['a1'] as Map)['content']).equals('Tenmoku, reduced.');
    check((stored()['a2'] as Map)['content']).equals('Celadon, thinly.');
  });

  test('an answer left out goes at once to a server that dropped it: it was '
      'taken back to an old version while the app ran', () async {
    client.rolledBack = true;
    await seed(content: 'Tenmoku, reduced.', done: true);
    await finishHere('Tenmoku', stopped: true);

    await push.pushUpdateChat(_chatId);

    check(stored().keys).unorderedEquals(['q1', 'a1', 'a2']);
    check((stored()['a1'] as Map)['content']).equals('Tenmoku, reduced.');
  });

  test('a server taken back to an old version before an answer is sent after '
      'all gets the whole chat again', () async {
    await seed(done: false);
    await finishHere('Tenmoku, reduced.', stopped: false);
    client.beforeSave = () {
      serverWrites('Tenmoku');
      client.onUpdateChat = (_, _) => client.rolledBack = true;
    };

    await push.pushUpdateChat(_chatId);

    check(stored().keys).unorderedEquals(['q1', 'a1', 'a2']);
    check((stored()['a1'] as Map)['content']).equals('Tenmoku, reduced.');
    check((stored()['a2'] as Map)['content']).equals('Celadon.');
  });

  test('a chat of answers alone goes again to a server that dropped them '
      'all', () async {
    client.rolledBack = true;
    server.seedChat(
      id: _chatId,
      blob: {
        'title': 'Kiln',
        'history': {
          'messages': {
            'a1': {
              ...message('a1', content: 'Tenmoku.', done: true),
              'role': 'assistant',
            },
          },
          'currentId': 'a1',
        },
      },
      createdAt: 100,
      updatedAt: 6000,
    );
    await pull.pullChat(_chatId);
    await finishHere('Tenmoku.', stopped: true);

    await push.pushUpdateChat(_chatId);

    check((stored()['a1'] as Map?)?['content']).equals('Tenmoku.');
  });

  test('an answer sent after all leaves the answer shown on another device '
      'since', () async {
    await seed(done: false);
    await finishHere('Tenmoku, reduced.', stopped: false);
    client.beforeSave = () {
      serverWrites('Tenmoku');
      client.onUpdateChat = (_, _) {
        client.onUpdateChat = null;
        final chat =
            server.getChatById(_chatId)!['chat'] as Map<String, dynamic>;
        (chat['history'] as Map)['currentId'] = 'a1';
        server.saveFromTask(_chatId, chat);
      };
    };

    await push.pushUpdateChat(_chatId);

    final chat = server.getChatById(_chatId)!['chat'] as Map;
    check((chat['history'] as Map)['currentId']).equals('a1');
    check((stored()['a1'] as Map)['content']).equals('Tenmoku, reduced.');
  });

  test('what only this device has beside an answer goes with the longer text '
      'the server finished it with, but no error of the shorter one', () async {
    const kiln = {
      'source': {'id': 'kiln', 'name': 'Kiln log'},
    };
    await seed(done: false);
    await finishHere(
      'Tenmoku',
      stopped: false,
      beside: {
        'sources': [kiln],
        'annotation': {'rating': 1},
        'error': {'content': 'Connection lost.'},
      },
    );
    serverWritesBeforeTheSave('Tenmoku, reduced.');

    await push.pushUpdateChat(_chatId);

    checkKept('Tenmoku, reduced.');
    check(stored()['a1'] as Map)
      ..has(
        (it) => jsonEncode(it['sources']),
        'sources',
      ).equals(jsonEncode([kiln]))
      ..has(
        (it) => jsonEncode(it['annotation']),
        'annotation',
      ).equals('{"rating":1}')
      ..has((it) => it['error'], 'error').isNull();
  });
}
