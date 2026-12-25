import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/server_prints.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/models/chat_comparison.dart'
    show kStoppedHereMetadataKey;
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

const _chatId = 'srv-harbour';

class _Clock implements SyncClock {
  int now = 7000;

  @override
  int nowEpochSeconds() => now;
}

Map<String, dynamic> _message(String id, String? parent, String content) => {
  'id': id,
  'parentId': parent,
  'childrenIds': <String>[],
  'role': id.startsWith('q') ? 'user' : 'assistant',
  'content': content,
  'timestamp': 100,
  if (id.startsWith('a')) ...{'model': 'kettle-model', 'done': true},
};

/// A server that can be one before 0.12: a save replaces the chat's messages.
class _Chats extends FakeOpenWebUiServer {
  _Chats(this._now) : super(nowEpochSeconds: _now);

  final int Function() _now;

  bool replaces = false;

  /// The messages a save has taken from the chat.
  final lost = <String>{};

  @override
  Map<String, dynamic>? updateChat(String id, Map<String, dynamic> blob) {
    Map<String, dynamic> messages(Map<String, dynamic> chat) =>
        (chat['history'] as Map)['messages'] as Map<String, dynamic>;
    final before = getChatById(id);
    if (before == null) return null;
    final taken = super.updateChat(id, blob);
    if (!replaces || blob['history'] == null) return taken;
    final sent = messages(blob);
    lost.addAll(
      messages(before['chat'] as Map<String, dynamic>).keys
          .where((message) => !sent.containsKey(message)),
    );
    seedChat(
      id: id,
      blob: {...before['chat'] as Map<String, dynamic>, ...blob},
      createdAt: before['created_at'] as int,
      updatedAt: _now(),
    );
    return getChatById(id);
  }
}

/// Answers as Open WebUI does (`insert_chat_turn`, 0.13.5 to 0.14.3): a
/// question it has keeps the parent it has, a new one needs a parent the chat
/// has, or the request is refused.
class _Server implements RequestCompletionRunner {
  _Server(this.server, this.db, this.clock);

  final FakeOpenWebUiServer server;
  final AppDatabase db;
  final _Clock clock;

  /// Reads the chat, as the app does for an answer it has asked for.
  late final Future<void> Function() collect;

  /// The answers it refuses before the request goes, for good.
  final unsendable = <String>{};

  /// The answers whose question it holds under a reply another device runs.
  final held = <String>{};

  /// Every answer it was asked for.
  final asked = <String>[];

  /// The words of each question asked, and of all before it.
  final heard = <List<String>>[];

  Map<String, dynamic> messages() => {
    ...((server.getChatById(_chatId)!['chat'] as Map)['history']
            as Map)['messages']
        as Map<String, dynamic>,
  };

  void store(Map<String, dynamic> messages, String currentId) =>
      server.saveFromTask(_chatId, {
        'history': {'messages': messages, 'currentId': currentId},
      });

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    final answerId = payload['assistantMessageId'] as String;
    asked.add(answerId);
    if (unsendable.contains(answerId)) {
      throw const SyncTerminalException(statusCode: 400, message: 'no model');
    }
    final row = (await db.messagesDao.getMessage(chatId, answerId))!;
    final question = (await db.messagesDao.getMessage(chatId, row.parentId!))!;
    await db.outboxDao.takeQueueAsk(chatId, answerId);
    final has = messages();
    if (held.contains(answerId)) {
      has['q9'] = _message('q9', 'a1', 'Asked elsewhere');
      has['a9'] = _message('a9', 'q9', 'Coming')..['done'] = false;
      has[question.id] = _message(question.id, 'a9', question.content)
        ..['meta'] = {'status': 'pending'};
      clock.now += 2;
      store(has, question.id);
      await db.chatsDao.recordHeldTurn(
        chatId,
        questionId: question.id,
        assistantMessageIds: [answerId],
      );
      await db.chatsDao.settleHeldTurn(
        chatId,
        questionId: question.id,
        assistantMessageIds: [answerId],
      );
      return collect();
    }
    final stored =
        has[question.id] as Map<String, dynamic>? ??
        _message(question.id, question.parentId, question.content);
    final parent = stored['parentId'];
    if (parent != null && !has.containsKey(parent)) {
      throw const SyncTerminalException(
        statusCode: 409,
        message: 'Parent message no longer exists.',
      );
    }
    has[question.id] = stored;
    heard.add(
      [
        for (
          Map<String, dynamic>? at = stored;
          at != null;
          at = has[at['parentId']] as Map<String, dynamic>?
        )
          '${at['content']}',
      ].reversed.toList(),
    );
    has[answerId] = _message(answerId, question.id, 'Reply to ${question.id}');
    clock.now += 2;
    store(has, answerId);
    await collect();
  }
}

/// Messages sent one after the other while the server was away, in a chat it
/// has: each asks Open WebUI 0.13.5 and later to hold it under a reply still
/// running, and so its answer goes with no save.
void main() {
  late AppDatabase db;
  late _Chats server;
  late FakeSyncApiClient client;
  late _Server answers;
  late PullSync pull;
  late PushSync push;
  late OutboxDrainer outbox;
  late _Clock clock;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    clock = _Clock();
    server = _Chats(() => clock.now);
    answers = _Server(server, db, clock);
    client = FakeSyncApiClient(server);
    final locks = ConversationLocks();
    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    answers.collect = () => pull.pullChat(_chatId);
    push = PushSync(
      client: client,
      db: db,
      chatLocks: locks,
      folderLocks: FolderLocks(),
      clock: clock,
      remapper: remapper,
    );
    outbox = OutboxDrainer(
      db: db,
      clock: clock,
      backoff: Backoff(jitter: () => 0),
      isOnline: () => true,
      completion: answers,
      adapters: [ChatAdapter(pull: pull, push: push)],
    );
    server.seedChat(
      id: _chatId,
      blob: {
        'title': 'Harbour',
        'history': {
          'messages': {
            'q1': _message('q1', null, 'Is the net dry?'),
            'a1': _message('a1', 'q1', 'It is.'),
          },
          'currentId': 'a1',
        },
      },
      createdAt: 100,
      updatedAt: 6000,
    );
    await pull.pullChat(_chatId);
  });

  MessageRowData row(Map<String, dynamic> message) => MessageRowData(
    id: message['id'] as String,
    chatId: _chatId,
    parentId: message['parentId'] as String?,
    role: message['role'] as String,
    content: message['content'] as String,
    createdAt: 100,
    orderIndex: 0,
    payload: message,
  );

  /// Question [n], sent after the answer to the one before it.
  Future<void> send(int n) => db.chatsDao.appendMessagesWithUpdateOp(
    chatId: _chatId,
    messages: [
      row(_message('q$n', 'a${n - 1}', 'Question $n')),
      row({..._message('a$n', 'q$n', '')..remove('done')}),
    ],
    currentMessageId: 'a$n',
    updatedAt: clock.now,
    enqueueCompletion: true,
    completion: RequestCompletionPayload(
      assistantMessageId: 'a$n',
      model: 'kettle-model',
      queue: true,
    ),
  );

  /// Question [n] with other words, sent again as an edit is: beside the old
  /// one, and never to be held.
  Future<void> edit(int n) => db.chatsDao.appendMessagesWithUpdateOp(
    chatId: _chatId,
    messages: [
      row(_message('q${n}b', 'a${n - 1}', 'Question $n, edited')),
      row({..._message('a${n}b', 'q${n}b', '')..remove('done')}),
    ],
    currentMessageId: 'a${n}b',
    updatedAt: clock.now,
    enqueueCompletion: true,
    completion: RequestCompletionPayload(
      assistantMessageId: 'a${n}b',
      model: 'kettle-model',
    ),
  );

  Future<void> sync() async {
    for (var i = 0; i < 4; i++) {
      await outbox.drain();
      clock.now += 1000;
      await pull.pullChat(_chatId);
    }
  }

  Map<String, String?> parentsOnServer() => {
    for (final MapEntry(:key, :value) in answers.messages().entries)
      key: (value as Map)['parentId'] as String?,
  };

  Future<Map<String, String?>> parentsHere() async => {
    for (final message in await db.messagesDao.getForChat(_chatId))
      message.id: message.parentId,
  };

  const inARow = {
    'q1': null,
    'a1': 'q1',
    'q2': 'a1',
    'a2': 'q2',
    'q3': 'a2',
    'a3': 'q3',
    'q4': 'a3',
    'a4': 'q4',
  };

  test(
    'each follow the answer to the one before, which the model hears',
    () async {
      for (final n in [2, 3, 4]) {
        await send(n);
      }
      await sync();

      check(parentsOnServer()).deepEquals(inARow);
      check(await parentsHere()).deepEquals(inARow);
      check((await db.chatsDao.getChat(_chatId))!.currentMessageId)
          .equals('a4');
      check(answers.heard.last).deepEquals([
        'Is the net dry?',
        'It is.',
        'Question 2',
        'Reply to q2',
        'Question 3',
        'Reply to q3',
        'Question 4',
      ]);
      check(await db.select(db.outboxOps).get()).isEmpty();
      check((await db.messagesDao.getForChat(_chatId)).where((m) => m.dirty))
          .isEmpty();
    },
  );

  for (final later in [false, true]) {
    test(
      'take nothing from the chat of a server that replaces it with each '
      'save${later ? ', put in the place of a newer one meanwhile' : ''}',
      () async {
        void older() {
          client.keepsLeftOut = false;
          server.replaces = true;
        }

        if (!later) older();
        for (final n in [2, 3, 4]) {
          await send(n);
        }
        if (later) {
          // The save goes to the newer server, and the turns to the older one.
          final asking = answers.unsendable..add('a2');
          await outbox.drain();
          check(server.lost).isEmpty();
          older();
          client.rememberedAsKeeping = true;
          asking.clear();
          for (final op in await db.select(db.outboxOps).get()) {
            await db.outboxDao.requeueParked(
              op.seq,
              nowEpochSeconds: clock.now,
            );
          }
        }
        await sync();

        check(server.lost).isEmpty();
        check(parentsOnServer()).deepEquals(inARow);
        check(await parentsHere()).deepEquals(inARow);
        for (final (n, content) in [(2, 'Reply to q2'), (3, 'Reply to q3')]) {
          check((answers.messages()['a$n'] as Map)['content']).equals(content);
        }
        check(await db.select(db.outboxOps).get()).isEmpty();
      },
    );
  }

  test('stay on such a server where an earlier save put them there', () async {
    client.keepsLeftOut = false;
    server.replaces = true;
    await send(2);
    await send(3);
    answers.store({
      ...answers.messages(),
      'q3': _message('q3', 'a1', 'Question 3'),
    }, 'q3');
    answers.unsendable.add('a2');
    await outbox.drain();

    check(server.lost).isEmpty();
    check(parentsOnServer()).containsKey('q3');
  });

  test('wait beside the one they edit, for the answer both follow', () async {
    await send(2);
    await send(3);
    await edit(3);
    await sync();

    final parents = {...inARow, 'q3b': 'a2', 'a3b': 'q3b'}
      ..removeWhere((id, _) => id == 'q4' || id == 'a4');
    check(parentsOnServer()).deepEquals(parents);
    check(await parentsHere()).deepEquals(parents);
    check(answers.heard.last).deepEquals([
      'Is the net dry?',
      'It is.',
      'Question 2',
      'Reply to q2',
      'Question 3, edited',
    ]);
  });

  /// What the save alone leaves on the server, the first answer not asked for.
  Future<void> savedAlone() async {
    answers.unsendable.add('a2');
    await outbox.drain();
    check(parentsOnServer()).deepEquals({'q1': null, 'a1': 'q1', 'q2': 'a1'});
  }

  test('are not asked for when the chat goes as they are saved', () async {
    await send(2);
    await send(3);
    client.onUpdateChat = (id, blob) {
      final named = ((blob['history'] as Map)['messages'] as Map).keys;
      if (named.contains('q3')) server.deleteChat(id);
    };
    await outbox.drain();

    check(answers.asked).deepEquals(['a2']);
    check((await db.messagesDao.getMessage(_chatId, 'q3'))!.dirty).isTrue();
    check(await db.select(db.outboxOps).get())
        .any((op) => op.has((it) => it.lastError, 'error').isNotNull());
  });

  test('leave a stopped answer above them as the server finished it, whatever '
      'this device knows of it', () async {
    await send(2);
    await send(3);
    await savedAlone();
    // The server wrote on to the end; here the Stop took what was shown.
    answers.store({
      ...answers.messages(),
      'a2': _message('a2', 'q2', 'Reply to the end'),
    }, 'a2');
    final here = (await db.messagesDao.getMessage(_chatId, 'a2'))!;
    await (db.update(db.messages)..where((t) => t.id.equals('a2'))).write(
      MessagesCompanion(
        content: const Value('Reply'),
        payload: Value(
          jsonEncode({
            ...jsonDecode(here.payload) as Map<String, dynamic>,
            'content': 'Reply',
            'done': true,
            kStoppedHereMetadataKey: true,
          }),
        ),
      ),
    );
    await db.messagesDao.forgetServerCopy(_chatId);

    await push.pushWaitingQuestion(_chatId, 'a3');

    check(answers.messages()['q3'] as Map)
        .has((it) => it['parentId'], 'parent')
        .equals('a2');
    check(answers.messages()['a2'] as Map)
        .has((it) => it['content'], 'content')
        .equals('Reply to the end');
  });

  test('stay on this device while the answer they follow is to come, '
      'whatever a pull brings', () async {
    await send(2);
    await send(3);
    await savedAlone();
    clock.now += 1000;
    answers.store({
      ...answers.messages(),
      'q9': _message('q9', 'a1', 'Asked elsewhere'),
    }, 'q9');
    clock.now += 1000;
    await pull.pullChat(_chatId);

    check(await parentsHere()).deepEquals(
      {...inARow, 'q9': 'a1'}..removeWhere((id, _) => id == 'q4' || id == 'a4'),
    );
    check((await db.chatsDao.getChat(_chatId))!.currentMessageId).equals('a3');
  });

  test('follow the question before, once the server holds that one under a '
      'reply another device runs', () async {
    answers.held.add('a2');
    await send(2);
    await send(3);
    await sync();

    const parents = {'q2': 'a9', 'q3': 'q2', 'a3': 'q3'};
    final there = parentsOnServer();
    final here = await parentsHere();
    for (final MapEntry(key: id, value: parent) in parents.entries) {
      check(because: 'there', there[id]).equals(parent);
      check(because: 'here', here[id]).equals(parent);
    }
    check(await db.select(db.outboxOps).get()).isEmpty();
  });

  test('are listed under that question once its own answer goes', () async {
    await send(2);
    await send(3);
    await db.chatsDao.settleHeldTurn(
      _chatId,
      questionId: 'q2',
      assistantMessageIds: ['a2'],
    );

    final question = (await db.messagesDao.getMessage(_chatId, 'q2'))!;
    check((jsonDecode(question.payload) as Map)['childrenIds'])
        .isA<List>()
        .deepEquals(['q3']);
    check((await parentsHere())['q3']).equals('q2');
  });

  for (final (how, take) in <(String, Future<void> Function())>[
    (
      'removed',
      () =>
          db.chatsDao.cancelQueuedCompletion(_chatId, assistantMessageId: 'a2'),
    ),
    (
      'asked for again',
      () async {
        answers.unsendable.clear();
        final parked = await db.select(db.outboxOps).get();
        for (final op in parked) {
          await db.outboxDao.requeueParked(op.seq, nowEpochSeconds: clock.now);
        }
      },
    ),
  ]) {
    test('go on once the one before, given up on, is $how', () async {
      await send(2);
      await send(3);
      await savedAlone();
      await sync();
      check(answers.heard).isEmpty();

      await take();
      await sync();
      check(parentsOnServer()).deepEquals(
        {...inARow}..removeWhere((id, _) => id == 'q4' || id == 'a4'),
      );
      check(answers.heard.last.last).equals('Question 3');
      check(await db.select(db.outboxOps).get()).isEmpty();
    });
  }
}
