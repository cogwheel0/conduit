import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_tailscale_release.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/unsent_chat_deletes.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/features/chat/services/request_completion_runner.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/request_completion_runner_provider.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

const _chat = 'chat-heron';

class _TestClock implements SyncClock {
  @override
  int nowEpochSeconds() => clock.now().millisecondsSinceEpoch ~/ 1000;
}

/// Open WebUI over HTTP: what it does with each completion request is up to
/// the test.
class _Web implements HttpClientAdapter {
  _Web(this.server, this.version);

  final FakeOpenWebUiServer server;
  final String version;

  /// Each completion request, and what the server does with it: returns its
  /// answer, or null to drop the reply.
  int asked = 0;
  final List<Object?> answersAsked = [];
  Map<String, Object?>? Function(int request) onAsk = (_) => null;

  /// Holds back the server's reply to a request while set.
  Completer<void>? holdReply;

  /// How often the chat was read, by either client, and what a read gives: the server's copy,
  /// unless this throws or gives another.
  int reads = 0;
  Map<String, dynamic>? Function(Map<String, dynamic>? copy) onRead = _same;
  static Map<String, dynamic>? _same(Map<String, dynamic>? copy) => copy;

  /// Told as the running tasks are asked for, before they are listed.
  final List<RequestOptions> taskAsks = [];
  void Function() onTasks = () {};

  /// Told of every other request.
  void Function(RequestOptions options) onOther = (_) {};

  /// The stored message [id], as the server writes it.
  void write(String id, Map<String, Object?> fields) {
    final chat = server.getChatById(_chat)!['chat'] as Map<String, dynamic>;
    final history = Map<String, dynamic>.from(chat['history'] as Map);
    final messages = Map<String, dynamic>.from(history['messages'] as Map);
    messages[id] = {'id': id, ...?(messages[id] as Map?), ...fields};
    server.saveFromTask(_chat, {
      'history': {...history, 'messages': messages},
    });
  }

  Map<dynamic, dynamic> get messages =>
      (server.getChatById(_chat)!['chat']['history'] as Map)['messages'] as Map;

  void remove(String id) => server.deleteChatMessage(_chat, id);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    ResponseBody json(Object? body) => ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
    Never drop() => throw DioException.connectionError(
      requestOptions: options,
      reason: 'dropped',
    );
    switch (options.path) {
      case '/api/config':
        return json({'version': version});
      case '/api/chat/completions':
        answersAsked.add((options.data as Map)['id']);
        final answer = onAsk(++asked);
        await holdReply?.future;
        return answer == null ? drop() : json(answer);
      // An older server's send saves its turn itself.
      case '/api/v1/chats/$_chat':
        reads++;
        final copy = onRead(server.getChatById(_chat));
        return copy == null ? ResponseBody.fromString('{}', 404) : json(copy);
      case '/api/v1/chats/$_chat/runs' || '/api/tasks/chat/$_chat':
        taskAsks.add(options);
        onTasks();
        return json({'run_ids': server.getTaskIdsByChat(_chat)});
      default:
        onOther(options);
        return json(const {'ui': <String, Object?>{}});
    }
  }

  @override
  void close({bool force = false}) {}
}

/// The first request in the outbox used up its tries.
Future<void> _park(_App app) async =>
    app.db.outboxDao.markParked((await app.ops()).first.seq, error: 'timeout');

Never _dropped() => throw DioException.connectionError(
  requestOptions: RequestOptions(),
  reason: 'dropped',
);

class _Client extends FakeSyncApiClient {
  _Client(this.web) : super(web.server);

  final _Web web;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    web.reads++;
    return web.onRead(await super.getChatRaw(id));
  }
}

class _App {
  _App(this.db, this.web) {
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'heron',
        name: 'Heron',
        url: 'https://example.com',
      ),
      workerManager: WorkerManager(),
    );
    api.dio.httpClientAdapter = web;
    api.dio.interceptors.clear();
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(
          const User(
            id: FakeOpenWebUiServer.userId,
            username: 'ada',
            email: 'ada@example.com',
            role: 'user',
          ),
        ),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWithValue(null),
        syncApiClientProvider.overrideWith((ref) => _Client(web)),
        syncClockProvider.overrideWithValue(_TestClock()),
        isOnlineProvider.overrideWith((ref) => true),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => _session),
        requestCompletionRunnerProvider.overrideWith(
          ChatRequestCompletionRunner.new,
        ),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
      ],
    );
    container.listen(syncEngineProvider, (_, _) {});
  }

  final AppDatabase db;
  final _Web web;
  late final ProviderContainer container;

  SyncEngine get engine => container.read(syncEngineProvider.notifier);

  Object _session = Object();

  void changeAccount() {
    _session = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
  }

  void open() => container
      .read(activeConversationProvider.notifier)
      .set(
        withChatStorageProvenance(
          Conversation(
            id: _chat,
            title: 'Herons',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
          ChatStorageKind.openWebUi,
        ),
      );

  /// Retry on answer [id], which shows Send Failed.
  Future<void> retry(String id) async {
    open();
    final info = container.listen(
      queuedCompletionInfoByMessageProvider.future,
      (_, _) {},
    );
    final failed = (await info.read())[id]!;
    info.close();
    await container.read(queuedCompletionActionsProvider).retry(failed);
  }

  /// Stores the question `q1` with an empty answer for each of [answers], and
  /// queues the chat's save and then the request, as a send does.
  Future<void> send(
    List<String> answers, {
    String? session = 'session-1',
    bool queue = false,
    String question = 'q1',
    String? after,
    String chat = _chat,
  }) async {
    await engine.pullChatNow(chat);
    web.reads = 0;
    MessageRowData row(String id, String? parent, Map<String, Object?> rest) =>
        MessageRowData(
          id: id,
          chatId: chat,
          parentId: parent,
          role: rest['role']! as String,
          content: rest['content']! as String,
          model: 'model-0',
          createdAt: 2,
          orderIndex: 0,
          payload: {'id': id, 'parentId': parent, 'timestamp': 2, ...rest},
        );
    await db.chatsDao.appendMessagesWithUpdateOp(
      chatId: chat,
      messages: [
        row(question, after, {
          'role': 'user',
          'content': 'Which herons nest here?',
          'childrenIds': answers,
        }),
        for (final id in answers)
          row(id, question, {
            'role': 'assistant',
            'content': '',
            'childrenIds': <String>[],
            'isStreaming': true,
          }),
      ],
      currentMessageId: answers.first,
      updatedAt: 2,
      enqueueCompletion: true,
      completion: RequestCompletionPayload(
        assistantMessageId: answers.first,
        model: 'model-0',
        // A comparison is sent only with a socket to answer it.
        sessionIdOverride: session,
        queue: queue,
        comparison: answers.length < 2
            ? null
            : ComparisonGroupSnapshot(
                userMessageId: question,
                slots: [
                  for (final (index, id) in answers.indexed)
                    ComparisonSlotSnapshot(
                      assistantMessageId: id,
                      model: 'model-$index',
                      modelIdx: index,
                    ),
                ],
              ),
      ),
    );
    await engine.drainOutbox();
  }

  /// Every wait over, the outbox runs again, as when the device comes online.
  Future<void> again() async {
    await engine.drainNow();
    await Future<void>.delayed(const Duration(minutes: 1));
  }

  Future<List<OutboxOp>> ops() => db.select(db.outboxOps).get();

  /// Whether the answers wait in sight: shown as queued, with Cancel.
  Future<bool> shown() async =>
      answerStates(await ops(), isOnline: true)[_chat]?['a1'] ==
      AnswerState.waiting;

  Future<String> text(String id) async =>
      (await db.messagesDao.getMessage(_chat, id))!.content;
}

// Open WebUI takes a request, and its reply is lost on the way: the request
// must not be made again, or the question is answered twice.
void main() {
  void secondTry(
    String name,
    Future<void> Function(_App app, _Web web) body, {
    String version = '0.14.3',
  }) => test(
    name,
    () => onFakeTime(() async {
      final server =
          FakeOpenWebUiServer(nowEpochSeconds: _TestClock().nowEpochSeconds)
            ..seedChat(
              id: _chat,
              blob: const {
                'title': 'Herons',
                'history': {'messages': <String, dynamic>{}, 'currentId': null},
              },
              createdAt: 1,
              updatedAt: 1,
            );
      final db = AppDatabase(NativeDatabase.memory());
      final app = _App(db, _Web(server, version));
      try {
        await body(app, app.web);
      } finally {
        app.container.dispose();
        await Future<void>.delayed(Duration.zero);
        await db.close();
      }
    }),
  );

  // An answer as the server marks it when it takes the request, with the run
  // that writes it; and as one before 0.12.5 does.
  const begun = {'done': false, 'role': 'assistant'};
  const taken = {
    ...begun,
    'meta': {'run_id': 'run-1'},
  };
  const finished = {'done': true, 'content': 'Grey ones.'};

  for (final (name, version, start, later) in [
    ('has finished since', '0.14.3', taken, finished),
    (
      'failed at since',
      '0.14.3',
      taken,
      {
        'done': true,
        'error': {'content': 'No such model'},
      },
    ),
    (
      'finished, on a server that marks no answer',
      '0.8.12',
      <String, Object?>{},
      {'content': 'Grey ones.'},
    ),
    (
      'gave a file and no words, on a server that marks no answer',
      '0.8.12',
      <String, Object?>{},
      {
        'files': [
          {'type': 'image', 'url': '/heron.png'},
        ],
      },
    ),
  ]) {
    secondTry('an answer the server $name is read, not asked for again', (
      app,
      web,
    ) async {
      web.onAsk = (_) {
        web.write('a1', start);
        return null;
      };
      await app.send(['a1']);
      check(web.asked).equals(1);
      web.write('a1', later);

      await app.again();
      check(web.asked).equals(1);
      check(await app.ops()).isEmpty();
      check(await app.text('a1')).equals('${later['content'] ?? ''}');
    }, version: version);
  }

  secondTry('an answer the server still writes is waited for', (
    app,
    web,
  ) async {
    web.onAsk = (_) {
      web
        ..write('a1', taken)
        ..server.runTask(_chat, 'run-1');
      return null;
    };
    await app.send(['a1']);
    await app.engine.drainNow();
    check(web.asked).equals(1);
    check((await app.ops()).length).equals(1);

    web
      ..write('a1', finished)
      ..server.endTask(_chat, 'run-1');
    await app.again();
    check(web.asked).equals(1);
    check(await app.ops()).isEmpty();
    check(await app.text('a1')).equals('Grey ones.');
  });

  for (final (name, onFirst) in <(String, void Function(_Web))>[
    ('never took', (_) {}),
    (
      'took, and lost in a restart before a word',
      (web) => web.write('a1', taken),
    ),
  ]) {
    secondTry('a request the server $name is made again, for the same '
        'messages', (app, web) async {
      web.onAsk = (request) {
        if (request == 1) {
          onFirst(web);
          return null;
        }
        web.write('a1', finished);
        return {
          'status': true,
          'run_ids': ['run-2'],
          'chat_id': _chat,
        };
      };
      await app.send(['a1']);
      await app.again();
      check(web.asked).equals(2);
      check(await app.ops()).isEmpty();
      check(await app.text('a1')).equals('Grey ones.');
      final messages =
          (web.server.getChatById(_chat)!['chat']['history'] as Map)['messages']
              as Map;
      check(messages.keys.toSet()).deepEquals({'q1', 'a1'});
    });
  }

  // Deleted while the reply is on its way, the message the question follows,
  // and whether the server still has the deleted one when the request is made
  // again.
  for (final (name, deleted, after, stays) in [
    ('it is answered from is gone from the server', 'q0', 'q0', false),
    ('above an entry without a role is gone too', 'q0', 'ghost', false),
    ('after it holds it up in no way', 'q2', 'q0', true),
  ]) {
    secondTry('when a request is made again, a message deleted meanwhile '
        '$name', (app, web) async {
      web
        ..write('q0', {
          'role': 'user',
          'content': 'My address',
          'parentId': null,
          'childrenIds': <String>[after == 'q0' ? 'q1' : after],
        })
        ..holdReply = Completer<void>();
      if (after == 'ghost') {
        web.write('ghost', {
          'parentId': 'q0',
          'childrenIds': <String>['q1'],
        });
      }
      final asked = Completer<void>();
      final atAsk = <bool>[];
      web.onAsk = (request) {
        atAsk.add(web.messages.containsKey(deleted));
        if (request == 1) {
          asked.complete();
          return null;
        }
        web.write('a1', finished);
        return {
          'status': true,
          'run_ids': ['run-2'],
          'chat_id': _chat,
        };
      };
      final sending = app.send(['a1'], after: after);
      await asked.future;
      if (deleted == 'q2') {
        web.write('q2', {'role': 'user', 'content': 'And egrets?', 'parentId': 'a1'});
        await app.db.into(app.db.messages).insert(
          MessagesCompanion.insert(
            id: 'q2',
            chatId: _chat,
            parentId: const Value('a1'),
            role: 'user',
            content: 'And egrets?',
            createdAt: 3,
            orderIndex: 9,
            payload: '{"id": "q2", "parentId": "a1", "role": "user"}',
          ),
        );
      }
      await app.db.chatsDao.deleteMessagesHere(
        _chat,
        [deleted],
        shown: {deleted},
      );
      web.holdReply!.complete();
      web.holdReply = null;
      await sending;

      await app.again();
      await app.again();
      check(atAsk.last).equals(stays);
      check(atAsk).length.equals(2);
      check(await app.ops()).isEmpty();
      check(await app.text('a1')).equals('Grey ones.');
    });
  }

  // Each delete names the children its message had then: made after one that
  // moved a child, and sent before it, it would take what follows that child.
  secondTry('when a request is made again, the deletes of its chat go in the '
      'order they were made', (app, web) async {
    for (final (id, parent, children) in [
      ('A', null, ['B', 'x']),
      ('B', 'A', ['C']),
      ('C', 'B', ['D']),
      ('D', 'C', ['E']),
      ('E', 'D', <String>[]),
      ('x', 'A', ['q1']),
    ]) {
      web.write(id, {
        'role': const {'A', 'C', 'E'}.contains(id) ? 'user' : 'assistant',
        'content': 'Text of $id',
        'done': true,
        'parentId': parent,
        'childrenIds': children,
      });
    }
    web.holdReply = Completer<void>();
    final asked = Completer<void>();
    web.onAsk = (request) {
      if (request == 1) {
        asked.complete();
        return null;
      }
      check(web.messages).not((it) => it.containsKey('A'));
      web.write('a1', finished);
      return {
        'status': true,
        'run_ids': ['run-2'],
        'chat_id': _chat,
      };
    };
    final sending = app.send(['a1'], after: 'x');
    await asked.future;
    for (final id in ['B', 'A']) {
      await app.db.chatsDao.deleteMessagesHere(_chat, [id], shown: {id});
    }
    final left = await app.db.messagesDao.idsForChat(_chat);
    check(left).contains('E');
    web.holdReply!.complete();
    web.holdReply = null;
    await sending;

    for (var i = 0; i < 4; i++) {
      await app.again();
    }
    check(web.asked).equals(2);
    check(await app.ops()).isEmpty();
    check(web.messages.keys.toSet()).deepEquals(left);
  });

  secondTry('the first try reads nothing, and a second one reads the chat '
      'once before it asks', (app, web) async {
    final readsAtAsk = <int>[];
    web.onAsk = (_) {
      readsAtAsk.add(web.reads);
      return null;
    };
    await app.send(['a1']);
    await app.engine.drainNow();
    check(readsAtAsk).deepEquals([0, 1]);
  });

  secondTry('an answer that ends between the two looks is read', (
    app,
    web,
  ) async {
    web.onAsk = (_) {
      web
        ..write('a1', taken)
        ..server.runTask(_chat, 'run-1');
      return null;
    };
    web.onTasks = () {
      if (web.server.getTaskIdsByChat(_chat).isEmpty) return;
      web
        ..write('a1', finished)
        ..server.endTask(_chat, 'run-1');
    };
    await app.send(['a1']);
    await app.again();
    check(web.asked).equals(1);
    check(await app.text('a1')).equals('Grey ones.');
    // As the sign-in that sent it, whoever is signed in by then.
    check(
      web.taskAsks.every(
        (ask) => ask.extra.containsKey(ApiAuthInterceptor.authSnapshotExtraKey),
      ),
    ).isTrue();
  });

  for (final (name, version, mark) in <(String, String, Map<String, Object?>?)>[
    ('no mark, on a server that makes none', '0.8.12', null),
    ('a mark that names no run', '0.9.0', begun),
  ]) {
    secondTry('while another reply runs, an answer with $name is waited for in '
        'sight, and asked for once that ends', (app, web) async {
      web.onAsk = (request) {
        if (request > 1) {
          web.write('a1', finished);
          return {'status': true, 'task_ids': <String>[], 'chat_id': _chat};
        }
        if (mark != null) web.write('a1', mark);
        web.server.runTask(_chat, 'other');
        return null;
      };
      await app.send(['a1']);
      await app.engine.drainNow();
      await Future<void>.delayed(const Duration(minutes: 4));
      check(web.asked).equals(1);
      check(await app.shown()).isTrue();

      web.server.endTask(_chat, 'other');
      await app.again();
      check(web.asked).equals(2);
      check(await app.text('a1')).equals('Grey ones.');
    }, version: version);
  }

  secondTry(
    'another reply running does not hold up one whose own run is over',
    (app, web) async {
      web.onAsk = (_) {
        web
          ..write('a1', taken)
          ..server.runTask(_chat, 'other');
        return null;
      };
      await app.send(['a1']);
      await app.again();
      check(web.asked).isGreaterThan(1);
    },
  );

  secondTry('while the chat cannot be read, nothing is asked, no try is '
      'spent, and the answer shows as queued', (app, web) async {
    web.onAsk = (_) {
      web.write('a1', taken);
      return null;
    };
    await app.send(['a1']);
    web.onRead = (_) => _dropped();
    await app.engine.drainNow();
    await Future<void>.delayed(const Duration(minutes: 20));
    check(web.asked).equals(1);
    final op = (await app.ops()).single;
    check(op.status).equals(OutboxStatus.pending);
    check(op.attempts).equals(1);
    check(await app.shown()).isTrue();
    // Retry while it only waits looks again, and does not send blindly.
    await app.retry('a1');
    check(web.asked).equals(1);

    web
      ..onRead = _Web._same
      ..write('a1', finished);
    await app.again();
    check(web.asked).equals(1);
    check(await app.text('a1')).equals('Grey ones.');
  });

  // Open WebUI 0.9 with Redis keeps a task a crash left for good.
  void leftTask(_Web web) {
    if (web.server.getTaskIdsByChat(_chat).isEmpty) {
      web.server.runTask(_chat, 'left');
    }
  }

  for (final (name, onRead)
      in <(String, Map<String, dynamic>? Function(Map<String, dynamic>? copy))>[
        ('answers that there is no such chat', (_) => null),
        ('lists a task it does not say is whose', _Web._same),
        (
          'refuses the read',
          (_) => throw DioException.badResponse(
            statusCode: 401,
            requestOptions: RequestOptions(),
            response: Response(
              requestOptions: RequestOptions(),
              statusCode: 401,
            ),
          ),
        ),
        (
          'gives a chat with no messages to read',
          (copy) => {
            ...?copy,
            'chat': {'title': 'Herons'},
          },
        ),
      ]) {
    secondTry('a server that $name for five minutes fails the send in sight, '
        'and Retry sends it once, after a restart too', (app, web) async {
      // An answer from before stays as it was, whatever the server gives.
      web.write('q0', {'role': 'user', 'content': 'Any herons?'});
      await app.send(['a1']);
      web
        ..onRead = onRead
        ..write('a1', begun);
      leftTask(web);
      await app.engine.drainNow();
      await Future<void>.delayed(const Duration(minutes: 4));
      check(web.asked).equals(1);
      check((await app.ops()).single.status).equals(OutboxStatus.pending);
      check(await app.shown()).isTrue();

      await Future<void>.delayed(const Duration(minutes: 2));
      check(web.asked).equals(1);
      check((await app.ops()).single.status).equals(OutboxStatus.failed);
      check(await app.text('q0')).equals('Any herons?');

      final restarted = _App(app.db, web);
      try {
        await restarted.retry('a1');
        check(web.asked).equals(2);
        // That reply is lost as well: Retry was for the one.
        await restarted.engine.drainNow();
        await Future<void>.delayed(const Duration(minutes: 1));
        check(web.asked).equals(2);
      } finally {
        restarted.container.dispose();
      }
    });
  }

  // Retry looks once more, and sends only where that does not tell.
  for (final (why, fail, retried)
      in <(String, Future<void> Function(_App), String)>[
        (
          'after five minutes untold',
          (app) async {
            app.web.onRead = (_) => null;
            await app.engine.drainNow();
            await Future<void>.delayed(const Duration(minutes: 6));
          },
          'a1',
        ),
        ('with its tries used up', _park, 'a1'),
        (
          'in front of the one retried',
          (app) async {
            await _park(app);
            await app.send(['b1'], question: 'q2');
          },
          'b1',
        ),
      ]) {
    for (final (found, onRetry, asked, status)
        in <(String, void Function(_Web), int, String?)>[
          ('is answered', (web) => web.write('a1', finished), 1, null),
          (
            'is held',
            (web) => web.write('q1', {
              'meta': {'status': 'pending'},
            }),
            1,
            null,
          ),
          ('never arrived', (_) {}, 2, OutboxStatus.pending),
          (
            'cannot be told',
            (web) => web.onRead = (_) => null,
            2,
            OutboxStatus.pending,
          ),
          (
            'is out of reach',
            (web) => web.onRead = (_) => _dropped(),
            1,
            OutboxStatus.pending,
          ),
        ]) {
      secondTry('Retry on a request that failed $why, and $found, makes it '
          '${asked == 1 ? 'no second time' : 'once more'}', (app, web) async {
        await app.send(['a1']);
        await fail(app);
        check((await app.ops()).first.status).equals(OutboxStatus.failed);
        web.onRead = _Web._same;
        onRetry(web);

        await app.retry(retried);
        int asks() => web.answersAsked.where((id) => id == 'a1').length;
        check(asks()).equals(asked);
        final left = (await app.ops())
            .where((op) => op.payload.contains('"assistantMessageId":"a1"'))
            .firstOrNull;
        check(left?.status).equals(status);
        if (status == null || found == 'never arrived') return;

        // The person's word was for one request: from here it is looked for.
        web.onRead = (_) => null;
        await app.engine.drainNow();
        await Future<void>.delayed(const Duration(minutes: 1));
        check(asks()).equals(2);
      });
    }
  }

  for (final (name, saved) in <(String, Map<String, Object?>)>[
    ('finished', finished),
    (
      'ended in an error',
      {
        'done': true,
        'error': {'content': 'No such model'},
      },
    ),
  ]) {
    secondTry('a failed request whose answer a pull brings ($name) is settled '
        'with it, and what waited behind it goes', (app, web) async {
      await app.send(['a1']);
      await _park(app);
      await app.send(['b1'], question: 'q2');
      check(web.answersAsked).deepEquals(['a1']);

      await Future<void>.delayed(const Duration(minutes: 1));
      web.write('a1', saved);
      await app.engine.pullChatNow(_chat);
      await Future<void>.delayed(const Duration(seconds: 1));

      check(
        (await app.ops()).map((op) => op.payload),
      ).not((it) => it.any((op) => op.contains('"assistantMessageId":"a1"')));
      check(await app.text('a1')).equals('${saved['content'] ?? ''}');
      check(web.answersAsked).deepEquals(['a1', 'b1']);
    });
  }

  secondTry('what waited behind an answer a pull brings goes at once, while a '
      'long reply runs in another chat', (app, web) async {
    await app.send(['a1']);
    await _park(app);
    await app.send(['b1'], question: 'q2');
    web.server.seedChat(
      id: 'chat-owl',
      blob: const {
        'title': 'Owls',
        'history': {'messages': <String, dynamic>{}, 'currentId': null},
      },
      createdAt: 1,
      updatedAt: 1,
    );
    final reply = web.holdReply = Completer<void>();
    unawaited(app.send(['o1'], question: 'q3', chat: 'chat-owl'));
    await Future<void>.delayed(const Duration(minutes: 1));
    check(web.answersAsked).deepEquals(['a1', 'o1']);
    web.holdReply = null;

    web.write('a1', finished);
    await app.engine.pullChatNow(_chat);
    await Future<void>.delayed(const Duration(seconds: 1));
    check(web.answersAsked).deepEquals(['a1', 'o1', 'b1']);
    reply.complete();
    await Future<void>.delayed(const Duration(seconds: 1));
  });

  secondTry('a finished answer of a comparison is stored though the one before '
      'it is not finished', (app, web) async {
    await app.send(['a1', 'a2']);
    await _park(app);
    await Future<void>.delayed(const Duration(minutes: 1));
    web
      ..write('a1', begun)
      ..write('a2', {...begun, 'content': 'White'});
    await app.engine.pullChatNow(_chat);
    web.write('a2', {'done': true, 'content': 'White ones.'});
    await app.engine.requestPull(reason: 'test');
    check(await app.text('a2')).equals('White ones.');
    check((await app.ops()).map((op) => op.status))
        .contains(OutboxStatus.failed);
  });

  secondTry('a comparison of which another answer has started by the last read '
      'is not made again', (app, web) async {
    web.onAsk = (_) {
      web.write('a1', taken);
      return null;
    };
    await app.send(['a1', 'a2']);
    final before = web.reads;
    web.onRead = (copy) {
      if (web.reads != before + 2) return copy;
      web.write('a2', begun);
      return web.server.getChatById(_chat);
    };
    await app.engine.drainNow();
    check(web.asked).equals(1);
  });

  secondTry('Cancel pressed as the answer comes takes nothing away', (
    app,
    web,
  ) async {
    await app.send(['a1']);
    await _park(app);
    app.open();
    final info = app.container.listen(
      queuedCompletionInfoByMessageProvider.future,
      (_, _) {},
    );
    final failed = (await info.read())['a1']!;
    web.write('a1', finished);
    await app.engine.pullChatNow(_chat);

    await app.container.read(queuedCompletionActionsProvider).cancel(failed);
    info.close();
    check(await app.ops()).isEmpty();
    check(await app.text('a1')).equals('Grey ones.');
    check(web.messages.keys).contains('a1');
  });

  secondTry('an answer a pull stores during the last try settles the request, '
      'though that try then fails', (app, web) async {
    await app.send(['a1']);
    final op = (await app.ops()).single;
    await app.db.update(app.db.outboxOps).replace(op.copyWith(attempts: 4));
    await app.send(['b1'], question: 'q2');

    // It comes due, and the server's reply to it is held back.
    final reply = web.holdReply = Completer<void>();
    await Future<void>.delayed(const Duration(seconds: 20));
    check(web.answersAsked).deepEquals(['a1', 'a1']);
    check((await app.ops()).first.status).equals(OutboxStatus.inFlight);
    web.write('a1', finished);
    await app.engine.pullChatNow(_chat);
    web.holdReply = null;
    reply.complete();
    await Future<void>.delayed(const Duration(seconds: 1));
    check(await app.text('a1')).equals('Grey ones.');
    check(web.answersAsked).deepEquals(['a1', 'a1', 'b1']);
    check((await app.ops()).where((op) => op.status == OutboxStatus.failed))
        .isEmpty();
  });

  for (final (name, dirtyChat, edited) in [
    ('takes it, and ends its request', false, false),
    ('takes it with another edit waiting', true, false),
    ('keeps an edit of its own, and the request', true, true),
  ]) {
    secondTry('of an answer finished within the second of the last copy, the '
        'device $name', (app, web) async {
      await app.send(['a1']);
      await _park(app);
      await Future<void>.delayed(const Duration(minutes: 1));
      web.write('a1', {...taken, 'content': 'Grey'});
      await app.engine.pullChatNow(_chat);
      await (app.db.update(app.db.chats)..where((t) => t.id.equals(_chat)))
          .write(ChatsCompanion(dirty: Value(dirtyChat)));
      await (app.db.update(app.db.messages)..where((t) => t.id.equals('a1')))
          .write(MessagesCompanion(dirty: Value(edited)));
      web.write('a1', finished);
      // As a sync does, which leaves a chat dated as the last copy alone.
      await app.engine.requestPull(reason: 'test');
      check(await app.text('a1')).equals(edited ? 'Grey' : 'Grey ones.');
      check((await app.ops()).map((op) => op.kind)).which(
        (it) => edited
            ? it.contains(OutboxKind.requestCompletion.name)
            : it.not((it) => it.contains(OutboxKind.requestCompletion.name)),
      );
    });
  }

  for (final (name, version, saved) in [
    ('still being written', '0.14.3', {...taken, 'content': 'Grey'}),
    ('with nothing in it yet', '0.8.12', {'content': null}),
    // Its words may still be growing: Retry asks its tasks first.
    ('in words with no mark', '0.8.12', {'content': 'Grey'}),
  ]) {
    secondTry('an answer $name leaves its failed request', (app, web) async {
      await app.send(['a1']);
      await _park(app);
      await Future<void>.delayed(const Duration(minutes: 1));
      web.write('a1', saved);
      await app.engine.pullChatNow(_chat);
      check((await app.ops()).single.status).equals(OutboxStatus.failed);
    }, version: version);
  }

  secondTry('a copy of the chat older than the device\'s does not tell that a '
      'request never arrived', (app, web) async {
    web.onAsk = (_) {
      web
        ..write('a1', taken)
        ..server.runTask(_chat, 'run-1');
      return null;
    };
    final before = <String, dynamic>{};
    web.onRead = (copy) {
      before.addAll(copy!);
      return copy;
    };
    await app.send(['a1']);
    web.onRead = (_) => {...before, 'updated_at': -1};
    await app.engine.drainNow();
    check(web.asked).equals(1);
    check(await app.shown()).isTrue();
  });

  for (final (name, version, saved) in <(String, String, Map<String, Object?>)>[
    (
      'an error',
      '0.14.3',
      {
        'done': true,
        'error': {'content': 'No such model'},
      },
    ),
    (
      'an answer a server marks nothing on',
      '0.8.12',
      {'content': 'Grey ones.'},
    ),
  ]) {
    secondTry('$name the look stored stays, though the next read fails', (
      app,
      web,
    ) async {
      web.onAsk = (_) {
        web.write('a1', saved);
        return null;
      };
      await app.send(['a1']);
      web.onRead = (copy) => web.reads > 1 ? _dropped() : copy;
      await app.again();
      check(web.asked).equals(1);
      final row = (await app.db.messagesDao.getMessage(_chat, 'a1'))!;
      final payload = jsonDecode(row.payload) as Map;
      check(payload['content']).equals(saved['content'] ?? '');
      check(payload['error']).isA<Map?>().which(
        (it) => saved['error'] == null
            ? it.isNull()
            : it.isNotNull().deepEquals(saved['error']! as Map),
      );
    }, version: version);
  }

  secondTry('a request ruled out leaves nothing to hold back the one after '
      'it', (app, web) async {
    web.onAsk = (request) {
      if (request == 2) web.write('a1', taken);
      return null;
    };
    await app.send(['a1'], session: null);
    final op = (await app.ops()).single;
    await app.db
        .update(app.db.outboxOps)
        .replace(
          op.copyWith(
            payload: jsonEncode({
              ...jsonDecode(op.payload) as Map<String, dynamic>,
              'sessionIdOverride': 'session-1',
            }),
          ),
        );
    await app.engine.drainNow();
    check(web.asked).equals(2);
    // Lost in a restart, with no run: the second had a session to list one.
    await app.engine.drainNow();
    check(web.asked).equals(3);
  });

  secondTry('a server that gives the chat but no tasks for five minutes fails '
      'the send in sight', (app, web) async {
    await app.send(['a1']);
    web
      ..write('a1', begun)
      ..onTasks = () => throw DioException.badResponse(
        statusCode: 503,
        requestOptions: RequestOptions(),
        response: Response<void>(
          requestOptions: RequestOptions(),
          statusCode: 503,
        ),
      );
    await app.engine.drainNow();
    await Future<void>.delayed(const Duration(minutes: 4));
    check((await app.ops()).single.status).equals(OutboxStatus.pending);
    await Future<void>.delayed(const Duration(minutes: 2));
    check((await app.ops()).single.status).equals(OutboxStatus.failed);
    check(web.asked).equals(1);
  });

  secondTry('a server out of reach in between does not use up the five '
      'minutes', (app, web) async {
    await app.send(['a1']);
    Future<void> reads(
      Map<String, dynamic>? Function(Map<String, dynamic>? copy) onRead,
      int minutes,
    ) async {
      web.onRead = onRead;
      await app.engine.drainNow();
      await Future<void>.delayed(Duration(minutes: minutes));
    }

    for (final away in [
      () => _dropped(),
      () => throw const TailscaleRouteRefused(TailscaleRefusalReason.off),
    ]) {
      await reads((_) => null, 2);
      await reads((_) => away(), 10);
      await app.db.outboxDao.releaseTailscaleRefused(
        nowEpochSeconds: _TestClock().nowEpochSeconds(),
      );
      await reads((_) => null, 2);
      check((await app.ops()).single.status).equals(OutboxStatus.pending);
      await reads((_) => _dropped(), 1);
    }
    check(web.asked).equals(1);
  });

  secondTry('the five minutes start anew once the chat was read', (
    app,
    web,
  ) async {
    await app.send(['a1']);
    for (final asked in [1, 2]) {
      check(web.asked).equals(asked);
      web.onRead = (_) => null;
      await app.engine.drainNow();
      await Future<void>.delayed(const Duration(minutes: 4));
      check((await app.ops()).single.status).equals(OutboxStatus.pending);
      web.onRead = _Web._same;
      await app.engine.drainNow();
    }
  });

  for (final (name, tried) in [
    ('that keeps no word of its tries', null),
    ('that says only that it was tried', true),
  ]) {
    secondTry('a failed request from an earlier version, $name, looks first', (
      app,
      web,
    ) async {
      web.onAsk = (_) {
        web.write('a1', finished);
        return null;
      };
      await app.send(['a1']);
      final op = (await app.ops()).single;
      final payload = jsonDecode(op.payload) as Map<String, dynamic>
        ..remove('tried');
      await app.db
          .update(app.db.outboxOps)
          .replace(
            op.copyWith(payload: jsonEncode({...payload, 'tried': ?tried})),
          );
      await app.again();
      check(web.asked).equals(1);
      check(await app.text('a1')).equals('Grey ones.');
    });
  }

  secondTry('a chat Tailscale keeps out of reach waits for Tailscale', (
    app,
    web,
  ) async {
    await app.send(['a1']);
    web.onRead = (_) =>
        throw const TailscaleRouteRefused(TailscaleRefusalReason.off);
    await app.engine.drainNow();
    check(web.asked).equals(1);
    check(isTailscaleHeld((await app.ops()).single.lastError)).isTrue();
  });

  secondTry('a run that starts after both looks is not run beside', (
    app,
    web,
  ) async {
    web.onAsk = (_) {
      web.write('a1', begun);
      return null;
    };
    web.onTasks = () {
      if (web.taskAsks.length != 2) return;
      scheduleMicrotask(
        () => web
          ..write('a1', taken)
          ..server.runTask(_chat, 'run-1'),
      );
    };
    await app.send(['a1']);
    await app.engine.drainNow();
    check(web.asked).equals(1);
    check(requestCompletionSubmitted((await app.ops()).single.payload))
        .isTrue();
  });

  secondTry('once another account is in charge, a held question\'s chat is not '
      'read again', (app, web) async {
    web.onAsk = (_) {
      web.write('q1', {
        'meta': {'status': 'pending'},
      });
      return null;
    };
    await app.send(['a1'], queue: true);
    // As its empty answer is deleted on the server.
    int? before;
    web.onOther = (options) {
      if (options.method != 'DELETE') return;
      before = web.reads;
      app.changeAccount();
    };
    await app.engine.drainNow();
    check(web.reads).equals(before!);
  });

  secondTry('a request sent with no session is listed nowhere, so its answer '
      'is waited for', (app, web) async {
    web.onAsk = (_) {
      web.write('a1', begun);
      return null;
    };
    await app.send(['a1'], session: null);
    await app.engine.drainNow();
    await Future<void>.delayed(const Duration(minutes: 2));
    check(web.asked).equals(1);
    check(await app.shown()).isTrue();

    web.write('a1', finished);
    await app.again();
    check(web.asked).equals(1);
    check(await app.text('a1')).equals('Grey ones.');
  });

  secondTry('a try that ends before its request goes is none', (
    app,
    web,
  ) async {
    // With no socket a comparison is not sent.
    await app.send(['a1', 'a2'], session: null);
    web.reads = 0;
    await app.engine.drainNow();
    check(web.asked).equals(0);
    check(web.reads).equals(0);
    check((await app.ops()).single.status).equals(OutboxStatus.pending);
  });

  secondTry('a request the app was closed on counts as made', (app, web) async {
    web.onAsk = (_) {
      web.write('a1', finished);
      return null;
    };
    await app.send(['a1']);
    // As a kill leaves it: in flight, with no attempt counted.
    final op = (await app.ops()).single;
    await app.db
        .update(app.db.outboxOps)
        .replace(op.copyWith(status: OutboxStatus.pending, attempts: 0));

    await app.again();
    check(web.asked).equals(1);
    check(await app.text('a1')).equals('Grey ones.');
  });

  secondTry('a comparison the server took is read whole, not asked for again', (
    app,
    web,
  ) async {
    web.onAsk = (_) {
      web
        ..write('a1', taken)
        ..write('a2', taken)
        ..server.runTask(_chat, 'run-2');
      return null;
    };
    await app.send(['a1', 'a2']);
    web.write('a1', finished);
    await app.engine.drainNow();
    check(web.asked).equals(1);

    web
      ..write('a2', {'done': true, 'content': 'White ones.'})
      ..server.endTask(_chat, 'run-2');
    await app.again();
    check(web.asked).equals(1);
    check(await app.ops()).isEmpty();
    check(await app.text('a1')).equals('Grey ones.');
    check(await app.text('a2')).equals('White ones.');
  });

  for (final answered in [false, true]) {
    secondTry(
      'a question the server holds${answered ? ', and has answered '
                'since as one of its own,' : ''} is not asked again',
      (app, web) async {
        web.onAsk = (_) {
          // The save left out the answer, as the request asks to be held.
          check(web.messages.keys).not((it) => it.contains('a1'));
          web.write('q1', {
            'meta': {'status': 'pending'},
          });
          return null;
        };
        await app.send(['a1'], queue: true);
        if (answered) {
          // Open WebUI replaces the held question by a copy, and answers that.
          web
            ..remove('q1')
            ..write('q2', {
              'role': 'user',
              'content': 'Which herons nest here?',
              'parentId': null,
              'childrenIds': ['b1'],
            })
            ..write('b1', {...finished, 'role': 'assistant', 'parentId': 'q2'});
        }
        await app.again();
        check(web.asked).equals(1);
        check(await app.db.messagesDao.getMessage(_chat, 'a1')).isNull();
        if (!answered) {
          check(await app.text('q1')).equals('Which herons nest here?');
          return;
        }
        check(await app.db.messagesDao.getMessage(_chat, 'q1')).isNull();
        check(await app.text('b1')).equals('Grey ones.');
      },
    );
  }
}
