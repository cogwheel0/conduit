import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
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
    final asked =
        has[question.id] as Map<String, dynamic>? ??
        _message(question.id, question.parentId, question.content);
    final parent = asked['parentId'];
    if (parent != null && !has.containsKey(parent)) {
      throw const SyncTerminalException(
        statusCode: 409,
        message: 'Parent message no longer exists.',
      );
    }
    has[question.id] = asked;
    heard.add(
      [
        for (
          Map<String, dynamic>? at = asked;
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
  late FakeOpenWebUiServer server;
  late _Server answers;
  late PullSync pull;
  late OutboxDrainer outbox;
  late _Clock clock;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    clock = _Clock();
    server = FakeOpenWebUiServer(nowEpochSeconds: () => clock.now);
    answers = _Server(server, db, clock);
    final client = FakeSyncApiClient(server);
    final locks = ConversationLocks();
    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    answers.collect = () => pull.pullChat(_chatId);
    outbox = OutboxDrainer(
      db: db,
      clock: clock,
      backoff: Backoff(jitter: () => 0),
      isOnline: () => true,
      completion: answers,
      adapters: [
        ChatAdapter(
          pull: pull,
          push: PushSync(
            client: client,
            db: db,
            chatLocks: locks,
            folderLocks: FolderLocks(),
            clock: clock,
            remapper: remapper,
          ),
        ),
      ],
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

  /// What the save alone leaves on the server, the first answer not asked for.
  Future<void> savedAlone() async {
    answers.unsendable.add('a2');
    await outbox.drain();
    check(parentsOnServer()).deepEquals({'q1': null, 'a1': 'q1', 'q2': 'a1'});
  }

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
