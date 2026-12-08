import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_api_client.dart'
    show SyncTerminalException;
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// A chat's task list (`GET /api/tasks/chat/{id}`) decides whether the chat's
/// stop may be asked: an empty one means no task runs. Only Open WebUI's own
/// answer, `{"task_ids": [...]}`, says so; anything else is no answer.
void main() {
  group('getChatTaskIdsRaw', () {
    for (final (label, body, contentType, tasks)
        in <(String, String, String, List<String>)>[
          ('none running', '{"task_ids": []}', 'application/json', []),
          (
            'one running',
            '{"task_ids": ["task-7"]}',
            'application/json',
            ['task-7'],
          ),
        ]) {
      test('reads $label', () async {
        final api = _api(_TaskListAdapter(body, contentType));
        check(await api.getChatTaskIdsRaw('chat-1')).deepEquals(tasks);
      });
    }

    for (final (label, body, contentType) in <(String, String, String)>[
      ('an empty object', '{}', 'application/json'),
      ('no list', '{"task_ids": null}', 'application/json'),
      ('a string', '{"task_ids": "task-7"}', 'application/json'),
      ('a page', '<html><body>Sign in</body></html>', 'text/html'),
    ]) {
      test('takes $label for no answer, not for no task', () async {
        final api = _api(_TaskListAdapter(body, contentType));
        await check(api.getChatTaskIdsRaw('chat-1')).throws<FormatException>();
      });
    }
  });

  // Open WebUI 0.14.0 calls a reply still running a run, and moved the list,
  // the chat's stop and the single stop under `/api/v1`.
  group('on Open WebUI 0.14.0', () {
    test('the list is the chat\'s runs', () async {
      final adapter = _TaskListAdapter(
        '{"run_ids": ["run-7"]}',
        'application/json',
        version: '0.14.0',
      );
      final api = _api(adapter);
      check(await api.getChatTaskIdsRaw('local:1')).deepEquals(['run-7']);
      check(await api.getTaskIdsByChat('chat-1')).deepEquals(['run-7']);
      check(adapter.asked).deepEquals([
        'GET /api/v1/chats/local%3A1/runs',
        'GET /api/v1/chats/chat-1/runs',
      ]);
    });

    test('the stops are run cancels', () async {
      final adapter = _TaskListAdapter(
        '{"status": true, "run_ids": []}',
        'application/json',
        version: '0.14.0',
      );
      final api = _api(adapter);
      // A stop goes by the version a request before it read.
      await api.getChatTaskIdsRaw('chat-1');
      await api.stopChatTasksRaw('chat-1');
      await api.stopTasksByChat('chat-1');
      await api.stopTaskRaw('run-7');
      check(adapter.asked).deepEquals([
        'GET /api/v1/chats/chat-1/runs',
        'POST /api/v1/chats/chat-1/runs/cancel',
        'POST /api/v1/chats/chat-1/runs/cancel',
        'POST /api/v1/runs/run-7/cancel',
      ]);
    });
  });

  test('an older server is asked for the chat\'s tasks', () async {
    final adapter = _TaskListAdapter(
      '{"task_ids": []}',
      'application/json',
      version: '0.13.5',
    );
    final api = _api(adapter);
    await api.getChatTaskIdsRaw('chat-1');
    await api.stopChatTasksRaw('chat-1');
    await api.stopTaskRaw('task-7');
    check(adapter.asked).deepEquals([
      'GET /api/tasks/chat/chat-1',
      'POST /api/tasks/chat/chat-1/stop',
      'POST /api/tasks/stop/task-7',
    ]);
  });

  // A resume the older route refuses is not asked again for a while, unless
  // the server turned out to have run routes while that request was out.
  test('a resume refused on the older route does not hold back the run '
      'route learned meanwhile', () async {
    late final ApiService api;
    final adapter = _ResumeAdapter(
      // The version is learned while the older route's refusal is on its
      // way.
      whileOlderResumeIsOut: () => api.servesMachines(),
    );
    api = _api(adapter);

    check(
      await api.resumeTemporaryChat('local:1', sessionId: 'session-1'),
    ).isNull();
    check(
      await api.resumeTemporaryChat('local:1', sessionId: 'session-1'),
    ).isNotNull();
    check(adapter.asked).deepEquals([
      'POST /api/tasks/chat/local%3A1/resume',
      'POST /api/v1/chats/local%3A1/runs/resume',
    ]);
  });

  // The same reading, for the task checks of the chat on screen.
  test('getTaskIdsByChat takes an answer with no list for no answer, not for '
      'no task', () async {
    final api = _api(_TaskListAdapter('{}', 'application/json'));
    await check(api.getTaskIdsByChat('chat-1')).throws<FormatException>();
  });

  // As the chat's stop and the other bound chat routes: a refusal of the
  // session still current is final, one of a session replaced meanwhile is
  // not.
  test('getChatTaskIdsRaw: a refusal of the session still current is '
      'final', () async {
    final api = _api(
      _TaskListAdapter(
        '{"detail": "Forbidden"}',
        'application/json',
        status: 403,
      ),
    );
    await check(
      api.getChatTaskIdsRaw('chat-1', authSnapshot: api.captureAuthSnapshot()),
    ).throws<SyncTerminalException>();
  });

  test('getChatTaskIdsRaw: a refusal of a session replaced since is asked '
      'again', () async {
    late final ApiService api;
    final adapter = _TaskListAdapter(
      '{"detail": "Forbidden"}',
      'application/json',
      status: 403,
      // The account signs in again while the check is out.
      onFetch: () => api.updateAuthToken('newer-session'),
    );
    api = _api(adapter);
    await check(
      api.getChatTaskIdsRaw('chat-1', authSnapshot: api.captureAuthSnapshot()),
    ).throws<DioException>();
  });
}

final class _TaskListAdapter implements HttpClientAdapter {
  _TaskListAdapter(
    this.body,
    this.contentType, {
    this.status = 200,
    this.onFetch,
    this.version,
  });

  final String body;
  final String contentType;
  final int status;
  final void Function()? onFetch;

  /// What `/api/config` reports; without one it answers as any other route.
  final String? version;

  /// Every request but those for `/api/config`.
  final List<String> asked = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path == '/api/config' && version != null) {
      return ResponseBody(
        Stream.value(utf8.encode(jsonEncode({'version': version}))),
        200,
        headers: {
          'content-type': ['application/json'],
        },
      );
    }
    asked.add('${options.method} ${options.path}');
    onFetch?.call();
    return ResponseBody(
      Stream.value(Uint8List.fromList(utf8.encode(body))),
      status,
      headers: {
        'content-type': [contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// A 0.14.0 server whose first answer to `/api/config` carries no version.
final class _ResumeAdapter implements HttpClientAdapter {
  _ResumeAdapter({required this.whileOlderResumeIsOut});

  final Future<void> Function() whileOlderResumeIsOut;
  final List<String> asked = [];
  var _configReads = 0;

  ResponseBody _json(Object body, [int status = 200]) => ResponseBody(
    Stream.value(utf8.encode(jsonEncode(body))),
    status,
    headers: {
      'content-type': ['application/json'],
    },
  );

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path == '/api/config') {
      return _json(_configReads++ == 0 ? {} : {'version': '0.14.0'});
    }
    asked.add('${options.method} ${options.path}');
    if (options.path.startsWith('/api/tasks/')) {
      await whileOlderResumeIsOut();
      return _json({'detail': 'Method Not Allowed'}, 405);
    }
    return _json({'run_ids': <String>[], 'streams': <Object>[]});
  }

  @override
  void close({bool force = false}) {}
}

ApiService _api(HttpClientAdapter adapter) {
  final service = ApiService(
    serverConfig: const ServerConfig(
      id: 'test',
      name: 'Test',
      url: 'http://localhost:0',
    ),
    workerManager: WorkerManager(),
    authToken: 'original-session',
  );
  service.dio.httpClientAdapter = adapter;
  service.dio.interceptors.clear();
  return service;
}
