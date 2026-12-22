import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/chat_message.dart'
    show kCompletionViaTetherKey;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

const _chatId = 'chat-heron';

/// An answer's text, and its `done` mark: null for a server that writes none.
typedef _Answer = ({String text, bool? done});

/// The chat as Open WebUI holds it, which a test changes as time passes.
class _Server extends ApiService {
  _Server(this.db)
    : super(
        serverConfig: const ServerConfig(
          id: 'landing',
          name: 'Landing',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  final AppDatabase db;

  /// The answers to one question, each its own model's.
  Map<String, _Answer> answers = {};

  /// Another client made a different question the chat's current branch.
  bool elsewhere = false;

  /// Whether the account's task list for the chat has one; null fails it.
  bool? running = false;

  /// What a read of the chat does: true stores it, false reads nothing (an
  /// engine not ready), null fails.
  bool? reads = true;

  /// How long each request takes.
  Duration takes = Duration.zero;
  int readCount = 0;

  /// [change] happens [seconds] from now.
  void at(int seconds, void Function() change) =>
      Future<void>.delayed(Duration(seconds: seconds), change);

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async {
    await Future<void>.delayed(takes);
    if (running == null) throw StateError('no task list');
    return [if (running!) 'task-1'];
  }

  Future<Conversation?> read(String chatId) async {
    readCount += 1;
    await Future<void>.delayed(takes);
    if (reads == null) throw StateError('no chat');
    if (reads == false) return null;
    Map<String, dynamic> message(
      String id,
      String? parent,
      Map<String, dynamic> rest,
    ) => {'id': id, 'parentId': parent, 'timestamp': 1, ...rest};
    await db.chatsDao.mergeServerChat(
      refreshWhenClean: true,
      server: ChatBlobMapper.blobToRows(
        chatId: chatId,
        title: 'Herons',
        createdAt: 1,
        updatedAt: 1 + readCount,
        blob: <String, dynamic>{
          'title': 'Herons',
          'history': <String, dynamic>{
            'currentId': elsewhere ? 'u2' : answers.keys.first,
            'messages': <String, dynamic>{
              'u1': message('u1', null, {
                'role': 'user',
                'content': 'Herons?',
                'childrenIds': answers.keys.toList(),
              }),
              for (final (slot, MapEntry(:key, :value))
                  in answers.entries.indexed)
                key: message(key, 'u1', {
                  'role': 'assistant',
                  'content': value.text,
                  'childrenIds': <String>[],
                  'model': 'model-$slot',
                  'modelIdx': slot,
                  'done': ?value.done,
                }),
              if (elsewhere)
                'u2': message('u2', null, {
                  'role': 'user',
                  'content': 'Egrets?',
                  'childrenIds': <String>[],
                }),
            },
          },
        },
      ),
    );
    return assembleConversation(
      (await db.chatsDao.getChat(chatId))!,
      await db.messagesDao.getForChat(chatId),
    );
  }
}

class _Engine extends SyncEngine {
  _Engine(this.server, this.drainer);

  final _Server server;
  final OutboxDrainer Function() drainer;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<Conversation?> pullChatNow(String chatId) => server.read(chatId);

  @override
  Future<void> drainOutbox() => drainer().drain();
}

/// The seconds of the test's own time.
class _TestClock implements SyncClock {
  @override
  int nowEpochSeconds() => clock.now().millisecondsSinceEpoch ~/ 1000;
}

/// Collects accepted answers as the app's runner does, and notes when any
/// other request ran.
class _Runner implements RequestCompletionRunner {
  _Runner(this.container, this.others);

  final ProviderContainer container;
  final List<DateTime> others;

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    if (payload['submitted'] != true) {
      others.add(clock.now());
      return;
    }
    final owner = captureOpenWebUiCompletionOwner(container, chatId: chatId);
    final ids = (payload['ids'] as List).cast<String>();
    if (payload['compared'] == true) {
      await recoverSubmittedOpenWebUiComparison(
        container,
        owner: owner,
        assistantMessageIds: ids,
      );
    } else {
      await recoverSubmittedOpenWebUiCompletion(
        container,
        owner: owner,
        assistantMessageId: ids.single,
      );
    }
  }
}

/// The app on [db], with the outbox's own drainer.
class _Landing {
  _Landing(this.server, this.db) {
    _start();
  }

  final _Server server;
  final AppDatabase db;
  final List<DateTime> others = [];
  late ProviderContainer container;

  void _start() {
    late final OutboxDrainer drainer;
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        apiServiceProvider.overrideWithValue(server),
        syncEngineProvider.overrideWith(() => _Engine(server, () => drainer)),
        syncClockProvider.overrideWithValue(_TestClock()),
      ],
    );
    drainer = OutboxDrainer(
      db: db,
      clock: _TestClock(),
      backoff: const Backoff(jitter: _noJitter),
      isOnline: () => true,
      completion: _Runner(container, others),
      adapters: const [],
    );
  }

  static double _noJitter() => 0;

  /// The app closed and open again: only what is stored is left.
  void restart() {
    container.dispose();
    _start();
  }

  void drain() =>
      unawaited(container.read(syncEngineProvider.notifier).drainOutbox());

  Future<void> queue(
    List<String> ids, {
    bool compared = false,
    String chatId = _chatId,
  }) => db.outboxDao.enqueue(
    kind: OutboxKind.requestCompletion,
    chatId: chatId,
    payload: {
      ...RequestCompletionPayload(
        assistantMessageId: ids.first,
        model: 'model-0',
      ).toJson(),
      'ids': ids,
      'compared': compared,
      'submitted': true,
    },
  );

  Future<void> other(String chatId) => db.outboxDao.enqueue(
    kind: OutboxKind.requestCompletion,
    chatId: chatId,
    payload: const RequestCompletionPayload(
      assistantMessageId: 'other',
      model: 'model-0',
    ).toJson(),
  );

  Future<List<OutboxOp>> ops() => db.select(db.outboxOps).get();

  Future<void> emptied() async {
    while ((await ops()).isNotEmpty) {
      await _seconds(1);
    }
  }

  /// Has the outbox collect the accepted answers [ids], and says how long it
  /// kept coming back to them.
  Future<Duration> collect([
    List<String> ids = const ['a1'],
    bool compared = false,
  ]) async {
    final watch = clock.stopwatch()..start();
    await queue(ids, compared: compared);
    drain();
    await emptied();
    return watch.elapsed;
  }

  Future<String> text(String id, {String chatId = _chatId}) async =>
      (await db.messagesDao.getMessage(chatId, id))!.content;

  /// The answers settled as never recovered.
  Future<List<String>> failed() async => [
    for (final row in await db.messagesDao.getForChat(_chatId))
      if (row.payload.contains('could not confirm')) row.id,
  ];
}

Future<void> _seconds(int seconds) =>
    Future<void>.delayed(Duration(seconds: seconds));

void main() {
  /// [body] on fake time, with each of [chats] stored as it is once its
  /// question was sent: each of [rows] an answer with no words, or the words
  /// this device had streamed itself.
  void landing(
    String name,
    Future<void> Function(_Landing l) body, {
    Map<String, String> rows = const {'a1': ''},
    List<String> chats = const [_chatId],
  }) {
    test(
      name,
      () => onFakeTime(() async {
        final db = AppDatabase(NativeDatabase.memory());
        for (final chatId in chats) {
          await db
              .into(db.chats)
              .insert(
                ChatsCompanion.insert(
                  id: chatId,
                  title: 'Herons',
                  createdAt: 1,
                  updatedAt: 1,
                  bodySynced: const Value(true),
                ),
              );
          for (final MapEntry(key: id, value: text) in rows.entries) {
            await db
                .into(db.messages)
                .insert(
                  MessagesCompanion.insert(
                    id: id,
                    chatId: chatId,
                    role: 'assistant',
                    content: text,
                    createdAt: 1,
                    orderIndex: 1,
                    payload: jsonEncode(<String, dynamic>{
                      'id': id,
                      'role': 'assistant',
                      'content': text,
                      'timestamp': 1,
                      'isStreaming': true,
                    }),
                  ),
                );
          }
        }
        final l = _Landing(_Server(db), db);
        try {
          await body(l);
        } finally {
          l.container.dispose();
          await db.close();
        }
      }),
    );
  }

  const written = {'a1': (text: 'Gr', done: false)};
  const wordless = {'a1': (text: '', done: false)};
  const done = {'a1': (text: 'Grey.', done: true)};

  /// The server finishes the answer, and its task, [seconds] from now.
  void finishes(_Server server, int seconds) => server.at(seconds, () {
    server
      ..answers = done
      ..running = false;
  });

  for (final (name, first, tasks, then, reads, failed)
      in <(String, _Answer, bool?, _Answer?, int, bool)>[
        ('is done', (text: 'Grey.', done: true), true, null, 1, false),
        (
          'has no mark (before 0.9)',
          (text: 'Grey.', done: null),
          true,
          null,
          1,
          false,
        ),
        (
          'ended between its copy and the task list',
          (text: 'Gr', done: false),
          false,
          (text: 'Grey.', done: true),
          2,
          false,
        ),
        (
          'was cut off by a restart, and never says done',
          (text: 'Gr', done: false),
          false,
          null,
          2,
          false,
        ),
        ('ended with nothing', (text: '', done: false), false, null, 6, true),
      ]) {
    landing('an accepted answer that $name', (l) async {
      final server = l.server
        ..answers = {'a1': first}
        ..running = tasks;
      if (then != null) server.at(1, () => server.answers = {'a1': then});
      await l.collect();
      check(await l.failed()).deepEquals([if (failed) 'a1']);
      check(await l.text('a1')).equals((then ?? first).text);
      check(server.readCount).equals(reads);
    });
  }

  landing('an answer with no words for a minute is waited for', (l) async {
    l.server
      ..answers = wordless
      ..running = true;
    finishes(l.server, 60);
    await l.collect();
    check(await l.failed()).isEmpty();
    check(await l.text('a1')).equals('Grey.');
  });

  for (final (name, tasks) in [
    ('still being written', true),
    ('marked unfinished, its tasks never readable,', null),
  ]) {
    landing('an answer $name is left as it is after five minutes, however '
        'long each request takes', (l) async {
      l.server
        ..answers = written
        ..running = tasks
        ..takes = const Duration(seconds: 5);
      final took = await l.collect();
      check(await l.failed()).isEmpty();
      check(await l.text('a1')).equals('Gr');
      check(took).isGreaterOrEqual(const Duration(minutes: 5));
      // A pause and a look may have begun just before the limit.
      check(took).isLessOrEqual(const Duration(minutes: 6, seconds: 45));
    });
  }

  landing('a long wait reads the chat a few times a minute', (l) async {
    l.server
      ..answers = written
      ..running = true;
    await l.collect();
    check(l.server.readCount).isLessOrEqual(30);
  });

  landing(
    'answers still being written leave the outbox free for another chat, and '
    'hold up only their own',
    chats: ['chat-heron', 'chat-egret', 'chat-gull'],
    (l) async {
      l.server
        ..answers = written
        ..running = true;
      finishes(l.server, 60);
      final start = clock.now();
      await l.queue(['a1']);
      await l.queue(['a1'], chatId: 'chat-egret');
      await l.other('chat-heron');
      l.drain();
      await _seconds(20);
      check(l.others).isEmpty();
      await l.other('chat-gull');
      l.drain();
      await _seconds(1);
      check(l.others.length).equals(1);
      await l.emptied();
      check(l.others.length).equals(2);
      check(l.others.last.difference(start))
          .isGreaterOrEqual(const Duration(seconds: 60));
      check(await l.text('a1')).equals('Grey.');
      check(await l.text('a1', chatId: 'chat-egret')).equals('Grey.');
    },
  );

  landing('an answer still being written when the app is closed is collected '
      'once it is open again', (l) async {
    l.server
      ..answers = written
      ..running = true;
    finishes(l.server, 60);
    await l.queue(['a1']);
    l.drain();
    await _seconds(10);
    l.restart();
    await _seconds(90);
    check((await l.ops()).length).equals(1);
    l.drain();
    await l.emptied();
    check(await l.failed()).isEmpty();
    check(await l.text('a1')).equals('Grey.');
  });

  landing('Stop leaves the answer the server has begun, and its request only '
      'settles it', (l) async {
    l.server
      ..answers = wordless
      ..running = true;
    await l.queue(['a1']);
    l.drain();
    await _seconds(1);
    check(await l.db.chatsDao.cancelPendingCompletion(_chatId)).equals(0);
    check(await l.text('a1')).equals('');
    final op = (await l.ops()).single;
    check(
      jsonDecode(op.payload) as Map<String, dynamic>,
    )['stopped'].equals(true);
  });

  landing('a task that shows up after a first look found none is waited '
      'for', (l) async {
    l.server
      ..answers = wordless
      ..at(7, () => l.server.running = true);
    finishes(l.server, 60);
    await l.collect();
    check(await l.failed()).isEmpty();
    check(await l.text('a1')).equals('Grey.');
  });

  for (final (how, reads) in [('fail', null), ('read nothing', false)]) {
    for (final ids in [
      ['a1'],
      ['a1', 'a2'],
    ]) {
      landing(
        '${ids.length} answers are not failed while a task runs, though all '
        'reads $how',
        rows: {'a1': '', 'a2': ''},
        (l) async {
          l.server
            ..running = true
            ..reads = reads;
          await l.collect(ids, ids.length > 1);
          check(await l.failed()).isEmpty();
        },
      );
    }
  }

  // No mark, no words: only what the server said of its task is known.
  landing('a task list that fails for a minute does not end the wait for a '
      'task it had shown running', (l) async {
    l.server
      ..answers = {'a1': (text: '', done: null)}
      ..running = true
      ..at(1, () => l.server.running = null);
    finishes(l.server, 65);
    await l.collect();
    check(await l.failed()).isEmpty();
    check(await l.text('a1')).equals('Grey.');
  });

  landing('an answer that finishes is taken while another turn still runs', (
    l,
  ) async {
    l.server
      ..answers = written
      ..running = true
      ..at(20, () => l.server.answers = done);
    final took = await l.collect();
    check(await l.text('a1')).equals('Grey.');
    check(took).isLessOrEqual(const Duration(seconds: 40));
  });

  landing('words read before the server stopped writing are neither the '
      'answer nor a failure until the chat is read again', (l) async {
    l.server
      ..answers = written
      ..at(1, () => l.server.reads = null)
      ..at(60, () {
        l.server
          ..answers = done
          ..reads = true;
      });
    await l.queue(['a1']);
    l.drain();
    await _seconds(40);
    check((await l.ops()).length).equals(1);
    check(await l.failed()).isEmpty();
    await l.emptied();
    check(await l.text('a1')).equals('Grey.');
  });

  landing('a finished answer is found on a branch the chat no longer shows', (
    l,
  ) async {
    l.server
      ..answers = written
      ..running = true
      ..at(9, () => l.server.elsewhere = true);
    finishes(l.server, 9);
    await l.collect();
    check(await l.failed()).isEmpty();
    check(await l.text('a1')).equals('Grey.');
  });

  landing(
    'a comparison keeps the answer it has when another client leaves the '
    'branch while the other is written',
    rows: {'a1': '', 'a2': ''},
    (l) async {
      l.server
        ..answers = {
          'a1': (text: 'Grey.', done: true),
          'a2': (text: '', done: false),
        }
        ..running = true
        ..at(3, () => l.server.elsewhere = true)
        // The other never gets a word: only it failed.
        ..at(9, () => l.server.running = false);
      await l.collect(['a1', 'a2'], true);
      check(await l.failed()).deepEquals(['a2']);
    },
  );

  landing('one answer left of a comparison is waited for as any other', (
    l,
  ) async {
    l.server
      ..answers = written
      ..running = true;
    finishes(l.server, 9);
    await l.collect(['a1'], true);
    check(await l.text('a1')).equals('Grey.');
  });

  landing(
    'words this device streamed itself are not taken for the answer when the '
    'server cannot be read',
    rows: {'a1': 'Gr'},
    (l) async {
      l.server
        ..reads = null
        ..running = null;
      await l.collect();
      check(await l.failed()).deepEquals(['a1']);
    },
  );

  // An inline send has no row until a pull writes one, and does not wait for
  // a long answer.
  landing(
    'an inline answer asked of a device keeps that record when its first copy '
    'is unfinished',
    rows: const {},
    (l) async {
      l.server
        ..answers = {'a1': (text: 'Gr', done: false)}
        ..running = true;
      final watch = clock.stopwatch()..start();
      await finishSubmittedOpenWebUiCompletionHeadlesslyForTest(
        l.container,
        session: ChatCompletionSession.taskSocket(
          messageId: 'a1',
          sessionId: 'session-1',
          conversationId: _chatId,
          taskId: 'task-1',
        ),
        chatId: _chatId,
        assistantMessageId: 'a1',
        recoveryAttempts: 6,
        recoveryDelay: const Duration(seconds: 2),
        requireDurableSubmittedMarker: false,
        viaTether: true,
      );
      check(watch.elapsed).isLessOrEqual(const Duration(seconds: 10));
      final row = (await l.db.messagesDao.getMessage(_chatId, 'a1'))!;
      final metadata =
          (jsonDecode(row.payload) as Map<String, dynamic>)['metadata'];
      check(metadata)
          .isA<Map<String, dynamic>>()[kCompletionViaTetherKey]
          .equals(true);
      check(await l.failed()).isEmpty();
    },
  );
}
