import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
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
import 'package:conduit_core/sync/pull_sync.dart' show noteTaken;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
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

  /// Each answer keeps the mark this device pushed with its placeholder: the
  /// server writes its own words over the rest.
  bool keepsPushedMark = false;

  /// The chat is kept as a plain list of messages, with no history.
  bool plainList = false;

  /// The chat's copy has none of the answers yet.
  bool lacksAnswers = false;

  /// What one chat's task list does instead of [running].
  Map<String, bool?> runningIn = {};

  /// Each read is older than a change already pushed, and is not taken.
  bool stale = false;

  /// How long each request takes.
  Duration takes = Duration.zero;
  int readCount = 0;

  /// [change] happens [seconds] from now.
  void at(int seconds, void Function() change) =>
      Future<void>.delayed(Duration(seconds: seconds), change);

  @override
  Future<List<String>> getChatTaskIdsRaw(
    String chatId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    await Future<void>.delayed(takes);
    final runs = runningIn.containsKey(chatId) ? runningIn[chatId] : running;
    if (runs == null) throw StateError('no task list');
    return [if (runs) 'task-1'];
  }

  Future<Conversation?> read(String chatId) async {
    readCount += 1;
    await Future<void>.delayed(takes);
    if (reads == null) throw StateError('no chat');
    if (reads == false) return null;
    if (stale) {
      final stored = await _stored(chatId);
      noteTaken(stored);
      return stored;
    }
    Map<String, dynamic> message(
      String id,
      String? parent,
      Map<String, dynamic> rest,
    ) => {'id': id, 'parentId': parent, 'timestamp': 1, ...rest};
    final answers = lacksAnswers ? const <String, _Answer>{} : this.answers;
    final blob = <String, dynamic>{
      'title': 'Herons',
      if (plainList)
        'messages': [
          message('u1', null, {'role': 'user', 'content': 'Herons?'}),
          for (final MapEntry(:key, :value) in answers.entries)
            message(key, 'u1', {
              'role': 'assistant',
              'content': value.text,
              'done': ?value.done,
            }),
        ]
      else
        'history': <String, dynamic>{
          'currentId': elsewhere ? 'u2' : answers.keys.firstOrNull ?? 'u1',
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
                if (keepsPushedMark) 'isStreaming': true,
              }),
            if (elsewhere)
              'u2': message('u2', null, {
                'role': 'user',
                'content': 'Egrets?',
                'childrenIds': <String>[],
              }),
          },
        },
    };
    await db.chatsDao.mergeServerChat(
      refreshWhenClean: true,
      server: ChatBlobMapper.blobToRows(
        chatId: chatId,
        title: 'Herons',
        createdAt: 1,
        updatedAt: 1 + readCount,
        blob: blob,
      ),
    );
    final stored = await _stored(chatId);
    noteTaken(stored, {'chat': blob}, await db.messagesDao.getForChat(chatId));
    return stored;
  }

  Future<Conversation> _stored(String chatId) async => assembleConversation(
    (await db.chatsDao.getChat(chatId))!,
    await db.messagesDao.getForChat(chatId),
  );
}

class _Engine extends SyncEngine {
  _Engine(this.server, this.drainer);

  final _Server server;
  final OutboxDrainer Function() drainer;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<Conversation?> pullChatNow(String chatId) => server.read(chatId);

  /// Every drain asked for so far.
  Future<void> _drained = Future<void>.value();

  @override
  Future<void> drainOutbox() async {
    final drain = drainer().drain();
    _drained = Future.wait([_drained, drain]);
    await drain;
  }

  Timer? _wake;

  /// The drain the last wait ends in, or null when nothing waits.
  Future<void>? _next;

  /// Ends once nothing waits for a later drain; throws what a drain threw.
  Future<void> idle() async {
    await _drained;
    while (_next != null) {
      await _next;
    }
  }

  /// Drains again after [wait], as the app's engine does.
  void wakeIn(Duration? wait) {
    _wake?.cancel();
    _next = null;
    if (wait == null) return;
    final woken = Completer<void>();
    _next = woken.future;
    _wake = Timer(wait, () => woken.complete(drainOutbox()));
  }
}

/// Takes a fifth of a second to read one op, as the drainer does before it
/// works out when an op put off is due.
class _SlowOutbox extends QueryInterceptor {
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('FROM "outbox_ops" WHERE "seq" = ?') ||
        statement.contains('"outbox_ops"."seq" = ?')) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return executor.runSelect(statement, args);
  }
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
    final db = container.read(appDatabaseProvider)!;
    final ids = [
      for (final id in (payload['ids'] as List).cast<String>())
        if (!(await db.messagesDao.getMessage(
          chatId,
          id,
        ))!.payload.contains('"done":true'))
          id,
    ];
    if (ids.isEmpty) return;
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
  _Engine? engine;

  void _start() {
    late final OutboxDrainer drainer;
    engine?.wakeIn(null);
    final next = engine = _Engine(server, () => drainer);
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        apiServiceProvider.overrideWithValue(server),
        syncEngineProvider.overrideWith(() => next),
        syncClockProvider.overrideWithValue(_TestClock()),
      ],
    );
    drainer = OutboxDrainer(
      db: db,
      clock: _TestClock(),
      backoff: const Backoff(jitter: _noJitter),
      isOnline: () => true,
      completion: _Runner(container, others),
      onWait: ({timed, retry}) => next.wakeIn(
        timed == null
            ? null
            : Duration(seconds: max(1, timed - _TestClock().nowEpochSeconds())),
      ),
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

  /// The outbox has come back to its requests until it was done with them.
  Future<void> emptied() async {
    await engine!.idle();
    check([for (final op in await ops()) op.lastError]).isEmpty();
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

  /// Collects the answer `a1` of a request with no operation, as an inline
  /// send does once its chat was left.
  Future<Duration> inline({bool viaTether = false}) async {
    final watch = clock.stopwatch()..start();
    await finishSubmittedOpenWebUiCompletionHeadlesslyForTest(
      container,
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
      viaTether: viaTether,
    );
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
    QueryInterceptor? interceptor,
  }) {
    test(
      name,
      () => onFakeTime(() async {
        final memory = NativeDatabase.memory();
        final db = AppDatabase(
          interceptor == null ? memory : memory.interceptWith(interceptor),
        );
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
                  blobMeta: const Value(
                    '{"blobHadHistory":true,"historyHadMessages":true}',
                  ),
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
          l.engine?.wakeIn(null);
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
          'has no mark (before 0.9), and no task',
          (text: 'Grey.', done: null),
          false,
          null,
          2,
          false,
        ),
        (
          'has no mark, its tasks never readable',
          (text: 'Grey.', done: null),
          null,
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

  landing('words with no mark are not the answer while a task runs', (l) async {
    l.server
      ..answers = {'a1': (text: 'Gr', done: null)}
      ..running = true
      ..at(60, () {
        l.server
          ..answers = {'a1': (text: 'Grey.', done: null)}
          ..running = false;
      });
    await l.collect();
    check(await l.text('a1')).equals('Grey.');
  });

  for (final (name, mark) in [('cut off', false), ('with no mark', null)]) {
    landing('an answer $name that keeps the mark this device pushed with its '
        'placeholder is not failed', (l) async {
      l.server
        ..answers = {'a1': (text: 'Grey.', done: mark)}
        ..keepsPushedMark = true;
      await l.collect();
      check(await l.failed()).isEmpty();
      check(await l.text('a1')).equals('Grey.');
    });
  }

  landing(
    'an answer in a chat kept as a plain list, which stores no rows, is found '
    'in the copy just read',
    rows: const {},
    (l) async {
      l.server
        ..answers = done
        ..plainList = true;
      await l.inline();
      check(l.server.readCount).isLessOrEqual(2);
    },
  );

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

  // The clock says whole seconds: put off at .9 and timed after the next
  // second began, the op is due later than its pause.
  landing(
    'an answer put off late in a second is looked for again',
    interceptor: _SlowOutbox(),
    (l) async {
      l.server
        ..answers = written
        ..running = true;
      finishes(l.server, 60);
      final into = clock.now().millisecondsSinceEpoch % 1000;
      await Future<void>.delayed(Duration(milliseconds: 1900 - into));
      final took = await l.collect();
      check(took).isLessOrEqual(const Duration(seconds: 80));
      check(await l.text('a1')).equals('Grey.');
    },
  );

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

  // A question the server held back begins once the turn before it has ended:
  // for a moment no task runs.
  landing('first words written just after a look found no task are not the '
      'answer', (l) async {
    l.server
      ..answers = wordless
      ..at(1, () {
        l.server
          ..answers = written
          ..running = true;
      });
    finishes(l.server, 60);
    await l.collect();
    check(await l.failed()).isEmpty();
    check(await l.text('a1')).equals('Grey.');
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

  landing('a copy older than what is stored does not make the words read '
      'before the server stopped the answer', (l) async {
    l.server
      ..answers = written
      ..at(1, () => l.server.stale = true)
      ..at(40, () {
        l.server
          ..answers = done
          ..stale = false;
      });
    await l.collect();
    check(await l.text('a1')).equals('Grey.');
  });

  landing('that the server had stopped is known at the next look, so one more '
      'read is enough', (l) async {
    var before = 0;
    l.server
      ..answers = written
      ..at(1, () => l.server.reads = null)
      // Between two looks.
      ..at(24, () {
        before = l.server.readCount;
        l.server.reads = true;
      });
    await l.collect();
    check(await l.text('a1')).equals('Gr');
    check(l.server.readCount - before).equals(1);
  });

  landing('a task list that cannot be read does not say the server had stopped '
      'when the words were read', (l) async {
    l.server
      ..answers = written
      ..at(1, () => l.server.running = null);
    finishes(l.server, 60);
    await l.collect();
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

  landing(
    'a comparison is come back to for five minutes in all, whichever of its '
    'answers land meanwhile',
    rows: {'a1': '', 'a2': ''},
    (l) async {
      const other = (text: 'Wh', done: false);
      l.server
        ..answers = {'a1': (text: 'Gr', done: false), 'a2': other}
        ..running = true
        ..at(240, () {
          l.server.answers = {'a1': (text: 'Grey.', done: true), 'a2': other};
        });
      final took = await l.collect(['a1', 'a2'], true);
      check(await l.failed()).isEmpty();
      check(took).isLessOrEqual(const Duration(minutes: 5, seconds: 20));
    },
  );

  landing('a comparison with no answer left to collect is done', (l) async {
    await recoverSubmittedOpenWebUiComparison(
      l.container,
      owner: captureOpenWebUiCompletionOwner(l.container, chatId: _chatId),
      assistantMessageIds: const [],
    );
    check(l.server.readCount).equals(0);
  });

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

  landing(
    'words this device streamed itself are not taken for the answer when the '
    'copy read has no such answer',
    rows: {'a1': 'Gr'},
    (l) async {
      l.server
        ..answers = written
        ..lacksAnswers = true
        ..running = null;
      await l.collect();
      check(await l.failed()).deepEquals(['a1']);
    },
  );

  landing(
    'what is known of an answer in one chat is not taken for the same id in '
    'another',
    chats: ['chat-heron', 'chat-egret'],
    (l) async {
      l.server
        ..answers = {'a1': (text: '', done: null)}
        ..runningIn = {'chat-heron': true, 'chat-egret': null};
      await l.queue(['a1']);
      l.drain();
      await _seconds(1);
      await l.queue(['a1'], chatId: 'chat-egret');
      l.drain();
      await _seconds(60);
      // Nothing says the server is at work in the second.
      check((await l.ops()).map((op) => op.chatId)).deepEquals([_chatId]);
    },
  );

  // An answer that long is read on a worker.
  for (final compared in [false, true]) {
    landing('a long answer is taken${compared ? ' in a comparison' : ''}', (
      l,
    ) async {
      final long = 'Grey. ' * (kLocalConversationWorkerPayloadThreshold ~/ 5);
      l.server.answers = {'a1': (text: long, done: true)};
      await l.collect(['a1'], compared);
      check(await l.text('a1')).equals(long);
    });
  }

  landing(
    'a finished answer in a chat kept as a plain list is taken when first '
    'read',
    rows: const {},
    (l) async {
      l.server
        ..answers = done
        ..plainList = true
        ..at(1, () => l.server.reads = null);
      await l.inline();
      check(l.server.readCount).equals(1);
    },
  );

  for (final (name, payload, failed) in [
    (
      'already marked done is taken',
      '{"id":"a1","role":"assistant","content":"Grey.","done":true}',
      false,
    ),
    ('whose row cannot be read counts as unmarked', '[', true),
  ]) {
    landing('an answer $name, though every read fails', rows: {'a1': 'Grey.'}, (
      l,
    ) async {
      await (l.db.update(l.db.messages)..where((t) => t.id.equals('a1'))).write(
        MessagesCompanion(payload: Value(payload)),
      );
      l.server.reads = null;
      await recoverSubmittedOpenWebUiCompletion(
        l.container,
        owner: captureOpenWebUiCompletionOwner(l.container, chatId: _chatId),
        assistantMessageId: 'a1',
      );
      check(await l.failed()).deepEquals([if (failed) 'a1']);
    });
  }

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
      final took = await l.inline(viaTether: true);
      check(took).isLessOrEqual(const Duration(seconds: 10));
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
