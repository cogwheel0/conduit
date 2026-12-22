import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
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
  Map<String, Object?>? Function(int request) onAsk = (_) => null;

  /// How often the chat was read, and whether that fails.
  int reads = 0;
  bool down = false;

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

  Map<String, dynamic> stored(String id) =>
      ((server.getChatById(_chat)!['chat']['history'] as Map)['messages']
              as Map)[id]
          as Map<String, dynamic>;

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
        final answer = onAsk(++asked);
        return answer == null ? drop() : json(answer);
      case '/api/v1/chats/$_chat':
        reads++;
        if (down) drop();
        return json(server.getChatById(_chat));
      case '/api/v1/chats/$_chat/runs' || '/api/tasks/chat/$_chat':
        return json({'run_ids': server.getTaskIdsByChat(_chat)});
      default:
        return json(const <String, Object?>{});
    }
  }

  @override
  void close({bool force = false}) {}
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
        syncApiClientProvider.overrideWith(
          (ref) => FakeSyncApiClient(web.server),
        ),
        syncClockProvider.overrideWithValue(_TestClock()),
        isOnlineProvider.overrideWith((ref) => true),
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

  /// Stores the question `q1` with an empty answer for each of [answers], and
  /// queues the chat's save and then the request, as a send does.
  Future<void> send(List<String> answers) async {
    await engine.pullChatNow(_chat);
    MessageRowData row(String id, String? parent, Map<String, Object?> rest) =>
        MessageRowData(
          id: id,
          chatId: _chat,
          parentId: parent,
          role: rest['role']! as String,
          content: rest['content']! as String,
          model: 'model-0',
          createdAt: 2,
          orderIndex: 0,
          payload: {'id': id, 'parentId': parent, 'timestamp': 2, ...rest},
        );
    await db.chatsDao.appendMessagesWithUpdateOp(
      chatId: _chat,
      messages: [
        row('q1', null, {
          'role': 'user',
          'content': 'Which herons nest here?',
          'childrenIds': answers,
        }),
        for (final id in answers)
          row(id, 'q1', {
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
        sessionIdOverride: 'session-1',
        comparison: answers.length < 2
            ? null
            : ComparisonGroupSnapshot(
                userMessageId: 'q1',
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
      final server = FakeOpenWebUiServer()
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

  const taken = {'done': false, 'role': 'assistant'};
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

  secondTry('while the chat cannot be read, nothing is asked', (
    app,
    web,
  ) async {
    web.onAsk = (_) {
      web.write('a1', taken);
      return null;
    };
    await app.send(['a1']);
    web.down = true;
    await app.engine.drainNow();
    check(web.asked).equals(1);
    check((await app.ops()).single.status).equals(OutboxStatus.pending);

    web
      ..down = false
      ..write('a1', finished);
    await app.again();
    check(web.asked).equals(1);
    check(await app.text('a1')).equals('Grey ones.');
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
                'since under an id of its own,' : ''} is not asked again',
      (app, web) async {
        web.onAsk = (_) {
          web.write('q1', {
            'meta': {'status': 'pending'},
          });
          return null;
        };
        await app.send(['a1']);
        if (answered) {
          web
            ..write('q1', {'meta': <String, Object?>{}})
            ..write('b1', {...finished, 'role': 'assistant', 'parentId': 'q1'});
        }
        await app.again();
        check(web.asked).equals(1);
        check(await app.db.messagesDao.getMessage(_chat, 'a1')).isNull();
        check(await app.text('q1')).equals('Which herons nest here?');
        if (!answered) return;
      await app.engine.pullChatNow(_chat);
      check(await app.text('b1')).equals('Grey ones.');
      },
    );
  }
}
