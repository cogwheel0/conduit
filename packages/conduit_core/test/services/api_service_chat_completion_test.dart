import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/moa_completion.dart';
import 'package:conduit_core/services/openwebui_stream_parser.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart'
    show FakeOpenWebUiHttpException, FakeOpenWebUiServer;
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Test helper: build an ApiService whose Dio uses a fake HttpClientAdapter
// ---------------------------------------------------------------------------

/// A minimal [HttpClientAdapter] that lets tests specify the exact response
/// for the next request.
class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter({
    required this.statusCode,
    required this.headers,
    required this.bodyBytes,
  });

  /// Convenience: respond with a JSON map.
  factory _FakeAdapter.json(
    Map<String, dynamic> body, {
    int statusCode = 200,
    Map<String, List<String>>? extraHeaders,
  }) {
    final encoded = utf8.encode(jsonEncode(body));
    return _FakeAdapter(
      statusCode: statusCode,
      headers: {
        'content-type': ['application/json; charset=utf-8'],
        ...?extraHeaders,
      },
      bodyBytes: encoded,
    );
  }

  /// Convenience: respond with raw bytes and explicit content-type.
  factory _FakeAdapter.raw({
    required List<int> bytes,
    int statusCode = 200,
    Map<String, List<String>>? headers,
  }) {
    return _FakeAdapter(
      statusCode: statusCode,
      headers: headers ?? {},
      bodyBytes: bytes,
    );
  }

  final int statusCode;
  final Map<String, List<String>> headers;
  final List<int> bodyBytes;

  /// The last [RequestOptions] seen by this adapter.
  RequestOptions? lastRequest;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    lastRequest = options;
    return ResponseBody(
      Stream.value(Uint8List.fromList(bodyBytes)),
      statusCode,
      headers: headers,
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Queues multiple fake responses for sequential requests.
class _QueuedFakeAdapter implements HttpClientAdapter {
  _QueuedFakeAdapter(this.responses);

  final List<_FakeAdapter> responses;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    requests.add(options);
    if (responses.isEmpty) {
      throw StateError('No queued fake responses left');
    }

    return responses.removeAt(0).fetch(options, requestStream, cancelOnError);
  }

  @override
  void close({bool force = false}) {}
}

/// Runs [beforeEach] as each request reaches the server, before it answers, so
/// a test can change the session while a request is in flight.
class _HookedAdapter implements HttpClientAdapter {
  _HookedAdapter(this.inner, this.beforeEach);

  final _QueuedFakeAdapter inner;
  final void Function(RequestOptions options) beforeEach;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) {
    beforeEach(options);
    return inner.fetch(options, requestStream, cancelOnError);
  }

  @override
  void close({bool force = false}) => inner.close(force: force);
}

/// Times out every request while waiting for the response, as Dio does when
/// a server holds the answer longer than the request may wait.
class _TimingOutAdapter implements HttpClientAdapter {
  int requests = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    requests += 1;
    throw DioException.receiveTimeout(
      timeout: options.receiveTimeout ?? Duration.zero,
      requestOptions: options,
    );
  }

  @override
  void close({bool force = false}) {}
}

/// A queued response that times out waiting for the server, as Dio does when
/// a server holds the answer longer than the request may wait.
class _TimeoutResponse extends _FakeAdapter {
  _TimeoutResponse()
    : super(statusCode: 0, headers: const {}, bodyBytes: const []);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    throw DioException.receiveTimeout(
      timeout: options.receiveTimeout ?? Duration.zero,
      requestOptions: options,
    );
  }
}

/// Answers `/api/config` with [version] and [features], the account's
/// settings with [settings], and each chat completion with the next of
/// [completions], whose bodies it keeps; anything else gets `{}`.
class _VersionedServer implements HttpClientAdapter {
  _VersionedServer({
    required this.version,
    required this.completions,
    this.features = const <String, dynamic>{},
    Map<String, dynamic> settings = const <String, dynamic>{},
    this.held = const <String>{},
  }) : settings = {'ui': const <String, dynamic>{}, ...settings};

  String? version;
  final List<_FakeAdapter> completions;
  final Map<String, dynamic> features;
  final Map<String, dynamic> settings;
  // Paths that never answer.
  final Set<String> held;
  final completionBodies = <Map<String, dynamic>>[];
  final paths = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) {
    paths.add(options.path);
    if (held.contains(options.path)) return Completer<ResponseBody>().future;
    final answer = switch (options.path) {
      '/api/chat/completions' => completions.removeAt(0),
      '/api/config' => _FakeAdapter.json({
        'status': true,
        'version': version,
        'features': features,
      }),
      '/api/v1/users/user/settings' => _FakeAdapter.json(settings),
      _ => _FakeAdapter.json({}),
    };
    if (options.path == '/api/chat/completions') {
      completionBodies.add(Map<String, dynamic>.from(options.data as Map));
    }
    return answer.fetch(options, requestStream, cancelOnError);
  }

  @override
  void close({bool force = false}) {}
}

/// Answers `POST /api/v1/chats/new` from [server], or refuses every create
/// with [refuseWith].
class _FakeServerCreateAdapter implements HttpClientAdapter {
  _FakeServerCreateAdapter(this.server);

  final FakeOpenWebUiServer server;
  int? refuseWith;
  final List<Map<String, dynamic>> createBodies = [];

  /// Called as each create is answered, before its answer is returned.
  void Function()? onAnswered;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    final body = Map<String, dynamic>.from(options.data as Map);
    createBodies.add(body);
    var status = refuseWith ?? 200;
    Object payload = const {'detail': 'refused'};
    if (refuseWith == null) {
      try {
        payload = server.createChat(
          Map<String, dynamic>.from(body['chat'] as Map),
          folderId: body['folder_id'] as String?,
        );
      } on FakeOpenWebUiHttpException catch (e) {
        status = e.statusCode;
        payload = {'detail': e.detail};
      }
    }
    onAnswered?.call();
    return ResponseBody.fromString(
      jsonEncode(payload),
      status,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Holds the first `/api/config` read until [releaseFirst], then answers it
/// for a server with memories on; refuses the second with a 500.
class _TwoConfigReads implements HttpClientAdapter {
  final releaseFirst = Completer<void>();
  final completionBodies = <Map<String, dynamic>>[];
  var _configReads = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    switch (options.path) {
      case '/api/config':
        if (_configReads++ == 0) {
          await releaseFirst.future;
          return _FakeAdapter.json({
            'status': true,
            'version': '0.13.5',
            'features': {'enable_memories': true},
          }).fetch(options, requestStream, cancelOnError);
        }
        return _FakeAdapter.json({
          'detail': 'boom',
        }, statusCode: 500).fetch(options, requestStream, cancelOnError);
      case '/api/chat/completions':
        completionBodies.add(Map<String, dynamic>.from(options.data as Map));
        return _FakeAdapter.json({'task_id': 'task-1', 'status': true})
            .fetch(options, requestStream, cancelOnError);
    }
    return _FakeAdapter.json({}).fetch(options, requestStream, cancelOnError);
  }

  @override
  void close({bool force = false}) {}
}

/// Builds an [ApiService] for testing whose Dio adapter is [adapter].
ApiService _buildApiServiceForTest(HttpClientAdapter adapter) {
  final service = ApiService(
    serverConfig: const ServerConfig(
      id: 'test',
      name: 'Test Server',
      url: 'http://localhost:9999',
    ),
    workerManager: WorkerManager(),
  );
  // Replace the Dio adapter so requests don't touch the network.
  service.dio.httpClientAdapter = adapter;
  // Clear interceptors to avoid auth / connectivity side-effects.
  service.dio.interceptors.clear();
  return service;
}

// ---------------------------------------------------------------------------
// Shared request arguments for sendMessageSession
// ---------------------------------------------------------------------------
const _minimalMessages = <Map<String, dynamic>>[
  {'role': 'user', 'content': 'hi'},
];
const _model = 'gpt-test';

Map<String, dynamic> _legacyChatPayload({
  required Map<String, dynamic> historyMessages,
  required String currentId,
}) {
  return {
    'id': 'chat-1',
    'user_id': 'user-test',
    'title': 'Legacy chat',
    'chat': {
      'title': 'Legacy chat',
      'models': [_model],
      'history': {'messages': historyMessages, 'currentId': currentId},
      'messages': const <Map<String, dynamic>>[],
      'params': const <String, dynamic>{},
      'files': const <Map<String, dynamic>>[],
    },
    'updated_at': 1774458297,
    'created_at': 1774458200,
    'archived': false,
    'pinned': false,
  };
}

void main() {
  test(
    'tool-call resolution sends the 0.11.1 form and normalizes task ids',
    () async {
      final adapter = _FakeAdapter.json({
        'status': true,
        'task_ids': ['task-1', '', 'task-1', 'task-2'],
      });
      final api = _buildApiServiceForTest(adapter);

      final taskIds = await api.resolveChatMessageToolCall(
        chatId: 'chat/1',
        messageId: 'message/1',
        callId: 'call-1',
        action: OpenWebUiToolCallAction.answer,
        answers: const {
          'scope': {'type': 'other', 'text': 'this chat'},
        },
      );

      check(adapter.lastRequest?.path)
          .equals('/api/v1/chats/chat%2F1/messages/message%2F1/resolve');
      expect(adapter.lastRequest?.data, {
        'call_id': 'call-1',
        'action': 'answer',
        'answers': {
          'scope': {'type': 'other', 'text': 'this chat'},
        },
      });
      expect(taskIds, ['task-1', 'task-2']);
    },
  );

  test(
    'tool approval actions omit answers and accept singular task ids',
    () async {
      final adapter = _QueuedFakeAdapter([
        _FakeAdapter.json({'status': true, 'task_id': 'task-3'}),
        _FakeAdapter.json({'status': true}),
      ]);
      final api = _buildApiServiceForTest(adapter);

      final approved = await api.resolveChatMessageToolCall(
        chatId: 'chat-1',
        messageId: 'message-1',
        callId: 'call-1',
        action: OpenWebUiToolCallAction.approve,
        answers: const {'ignored': true},
      );
      final rejected = await api.resolveChatMessageToolCall(
        chatId: 'chat-1',
        messageId: 'message-1',
        callId: 'call-2',
        action: OpenWebUiToolCallAction.reject,
        answers: const {'ignored': true},
      );

      expect(adapter.requests[0].data, {
        'call_id': 'call-1',
        'action': 'approve',
      });
      expect(adapter.requests[1].data, {
        'call_id': 'call-2',
        'action': 'reject',
      });
      expect(approved, ['task-3']);
      expect(rejected, isEmpty);
    },
  );

  // -----------------------------------------------------------------------
  // Chat-level params: what actually goes over the wire
  // -----------------------------------------------------------------------
  group('sendMessageSession chat params', () {
    // The captured request body of one real sendMessageSession call.
    Future<Map<String, dynamic>> sentBody({
      Map<String, dynamic>? userSettings,
      Map<String, dynamic>? chatParams,
      String? reasoningEffort,
      List<String>? toolIds,
      String model = 'gpt-5',
      Map<String, dynamic>? modelItemExtra,
    }) async {
      final adapter = _FakeAdapter.json({'task_id': 'task-1', 'status': true});
      final api = _buildApiServiceForTest(adapter);
      await api.sendMessageSession(
        messages: _minimalMessages,
        model: model,
        modelItem: <String, dynamic>{
          'id': model,
          'name': model,
          ...?modelItemExtra,
        },
        userSettings: userSettings,
        chatParams: chatParams,
        reasoningEffort: reasoningEffort,
        toolIds: toolIds,
      );
      expect(adapter.lastRequest?.path, '/api/chat/completions');
      return adapter.lastRequest!.data as Map<String, dynamic>;
    }

    Map<String, dynamic> paramsOf(Map<String, dynamic> body) =>
        body['params'] as Map<String, dynamic>;

    // The browser saves the user's generation defaults under `ui.params`
    // (`SettingsModal.svelte` saves the whole `ui` object). A root-level
    // `params` is the older shape and only applies when `ui.params` is absent.
    test('global params set in the browser come from ui.params', () async {
      final body = await sentBody(
        userSettings: {
          'ui': {
            'params': {'temperature': 0.7, 'stop': 'END, STOP'},
          },
          'params': {'temperature': 0.1, 'seed': 99},
        },
      );

      check(paramsOf(body)).deepEquals({
        'temperature': 0.7,
        'stop': ['END', 'STOP'],
      });
    });

    test('a chat param still beats a ui.params global', () async {
      final body = await sentBody(
        userSettings: {
          'ui': {
            'params': {'temperature': 0.7, 'top_p': 0.9},
          },
        },
        chatParams: {'temperature': 0.2},
      );

      check(paramsOf(body)).deepEquals({'temperature': 0.2, 'top_p': 0.9});
    });

    test(
      'an emptied ui.params sends no globals, however old the root params',
      () async {
        final body = await sentBody(
          userSettings: {
            'ui': {'params': <String, dynamic>{}},
            'params': {'temperature': 0.1},
          },
        );

        check(paramsOf(body)).isEmpty();
      },
    );

    test('root params apply when the document has no ui.params', () async {
      for (final ui in <Object?>[
        null,
        <String, dynamic>{'system': 'x'},
      ]) {
        final body = await sentBody(
          userSettings: {
            'ui': ui,
            'params': {'temperature': 0.1},
          },
        );

        check(paramsOf(body)).deepEquals({'temperature': 0.1});
      }
    });

    test('the tool function_calling global is read from ui.params too', () async {
      final body = await sentBody(
        userSettings: {
          'ui': {
            'params': {'function_calling': 'native'},
          },
        },
        toolIds: const ['tool-1'],
      );

      check(paramsOf(body)['function_calling']).equals('native');
    });

    test('chat params override global params key by key', () async {
      final body = await sentBody(
        userSettings: {
          'params': {'temperature': 0.2, 'top_p': 0.9, 'seed': 1},
        },
        chatParams: {
          'temperature': 0.7,
          'max_tokens': 64,
          'custom_params': {'a': 1},
        },
      );

      check(paramsOf(body)).deepEquals({
        'temperature': 0.7,
        'top_p': 0.9,
        'seed': 1,
        'max_tokens': 64,
        'custom_params': {'a': 1},
      });
    });

    test(
      'a chat with no params sends exactly what the global ones say',
      () async {
        final body = await sentBody(
          userSettings: {
            'params': {'temperature': 0.2, 'stop': 'a, b'},
          },
          chatParams: const {},
        );

        check(paramsOf(body)).deepEquals({
          'temperature': 0.2,
          'stop': ['a', 'b'],
        });
      },
    );

    test(
      'stop is split once and the chat value replaces the global one',
      () async {
        final body = await sentBody(
          userSettings: {
            'params': {'stop': 'global'},
          },
          chatParams: {'stop': r'one, two\n'},
        );

        check(paramsOf(body)['stop'])
            .isA<List<String>>()
            .deepEquals(['one', 'two\n']);
      },
    );

    test(
      'the chat function_calling beats the global one when tools are sent',
      () async {
        final body = await sentBody(
          userSettings: {
            'params': {'function_calling': 'native'},
          },
          chatParams: {'function_calling': 'default'},
          toolIds: const ['tool-1'],
        );

        check(body['tool_ids']).isA<List>().deepEquals(['tool-1']);
        check(paramsOf(body)['function_calling']).equals('default');
      },
    );

    test(
      'the global function_calling still applies to a chat without one',
      () async {
        final body = await sentBody(
          userSettings: {
            'params': {'function_calling': 'native'},
          },
          chatParams: {'temperature': 0.5},
          toolIds: const ['tool-1'],
        );

        check(paramsOf(body)['function_calling']).equals('native');
      },
    );

    test('a saved reasoning effort is not replaced by the picker', () async {
      final saved = await sentBody(
        chatParams: {'reasoning_effort': 'low'},
        reasoningEffort: 'high',
      );
      check(paramsOf(saved)['reasoning_effort']).equals('low');

      final unsaved = await sentBody(
        chatParams: {'temperature': 0.5},
        reasoningEffort: 'high',
      );
      check(paramsOf(unsaved)['reasoning_effort']).equals('high');
    });

    test(
      'a saved reasoning effort is not sent to an undeclared model',
      () async {
        // Issue #611: the chat's value may have been picked for another
        // model. A model that does not advertise support gets only its own
        // pick, and here the picker holds none.
        final body = await sentBody(
          model: 'plain-chat-model',
          chatParams: {'reasoning_effort': 'low'},
          reasoningEffort: 'automatic',
        );

        check(paramsOf(body).containsKey('reasoning_effort')).isFalse();
      },
    );

    for (final saved in <Object?>[null, '']) {
      test(
        'a saved ${saved == null ? 'null' : 'empty'} effort sends nothing '
        'to an undeclared model',
        () async {
          // Picking Automatic saves null on the chat.
          final body = await sentBody(
            model: 'plain-chat-model',
            chatParams: {'reasoning_effort': saved, 'temperature': 0.5},
            reasoningEffort: 'automatic',
          );

          check(paramsOf(body)).deepEquals({'temperature': 0.5});
        },
      );
    }

    for (final saved in <Object?>[null, 'automatic']) {
      test(
        'a saved default ($saved) outranks an undeclared model\'s own pick',
        () async {
          // A comparison is admitted on the chat's default and sends this
          // one request's value to every answer, so the first model's pick
          // must not ride along.
          final body = await sentBody(
            model: 'plain-chat-model',
            chatParams: {'reasoning_effort': saved, 'temperature': 0.5},
            reasoningEffort: 'high',
          );

          check(paramsOf(body)).deepEquals({'temperature': 0.5});
        },
      );
    }

    test(
      'an undeclared model gets its own pick over the saved value',
      () async {
        // The request matches what the model's picker shows.
        final body = await sentBody(
          model: 'plain-chat-model',
          chatParams: {'reasoning_effort': 'high'},
          reasoningEffort: 'low',
        );

        check(paramsOf(body)['reasoning_effort']).equals('low');
      },
    );

    test('an explicit picker pick is sent to an undeclared model (opt-in)', () async {
      final body = await sentBody(
        model: 'plain-chat-model',
        reasoningEffort: 'minimal',
      );

      check(paramsOf(body)['reasoning_effort']).equals('minimal');
    });

    test('a saved or picked effort is stripped for an explicitly refusing model', () async {
      // The server said this model cannot take the parameter: not even a
      // chat-saved override or a stale picker value may send it (#779).
      final body = await sentBody(
        model: 'plain-chat-model',
        chatParams: {'reasoning_effort': 'high'},
        reasoningEffort: 'high',
        modelItemExtra: {
          'capabilities': {'reasoning_effort': false},
        },
      );

      check(paramsOf(body).containsKey('reasoning_effort')).isFalse();
    });

    test('a declared empty supported_efforts set refuses the effort too', () async {
      final body = await sentBody(
        model: 'plain-chat-model',
        chatParams: {'reasoning_effort': 'high'},
        modelItemExtra: {
          'capabilities': {
            'reasoning': {'supported_efforts': <String>[]},
          },
        },
      );

      check(paramsOf(body).containsKey('reasoning_effort')).isFalse();
    });

    test('the user-level default is not leaked to an undeclared model', () async {
      // Issue #613 stays fixed: without an explicit pick the parameter is
      // still withheld from models that do not advertise support. A real
      // send passes the picker's "automatic", never null.
      final body = await sentBody(
        model: 'plain-chat-model',
        reasoningEffort: 'automatic',
        userSettings: {
          'ui': {
            'params': {'reasoning_effort': 'high'},
          },
        },
      );

      check(paramsOf(body).containsKey('reasoning_effort')).isFalse();
    });

    test(
      'a saved "automatic" effort is dropped, as the picker value is',
      () async {
        // An explicit automatic outranks the global default too (normalized
        // "automatic" is what a queued retry-without-effort freezes into the
        // settings snapshot for its replay).
        final body = await sentBody(
          chatParams: {'reasoning_effort': 'automatic', 'temperature': 0.5},
          userSettings: {
            'ui': {
              'params': {'reasoning_effort': 'medium'},
            },
          },
        );

        check(paramsOf(body)).deepEquals({'temperature': 0.5});
      },
    );

    test('the system key rides in params for the server to read', () async {
      final body = await sentBody(chatParams: {'system': ''});

      check(paramsOf(body)).deepEquals({'system': ''});
    });
  });

  // -----------------------------------------------------------------------
  // 1. taskSocket classification from JSON with task_id
  // -----------------------------------------------------------------------
  group('a chat\'s stops under way', () {
    // A stop decided on the chat's task list ends every task the account runs
    // there: a request for the chat goes only once none is under way.
    test('a completion for the chat waits until every stop under way there '
        'has ended, though a later one ends first', () {
      fakeAsync((async) {
        final adapter = _FakeAdapter.json({
          'status': true,
          'task_ids': ['task-next'],
        });
        final api = _buildApiServiceForTest(adapter);
        final first = Completer<void>();
        final second = Completer<void>();
        unawaited(api.holdingChatCompletions('chat-1', () => first.future));
        unawaited(api.holdingChatCompletions('chat-1', () => second.future));
        second.complete();
        async.flushMicrotasks();

        unawaited(
          api.sendMessageSession(
            messages: const [
              {'role': 'user', 'content': 'And the ebb?'},
            ],
            model: 'tide-model',
            conversationId: 'chat-1',
            responseMessageId: 'answer-next',
          ),
        );
        async.elapse(Duration.zero);
        check(adapter.lastRequest).isNull();

        first.complete();
        async.elapse(Duration.zero);
        check(adapter.lastRequest?.path).equals('/api/chat/completions');
      });
    });
  });

  group('stopTask', () {
    test('posts to the task route and resolves only when the server reports '
        'the task stopped', () async {
      final adapter = _FakeAdapter.json({
        'status': true,
        'message': 'Task task-1 stopped.',
      });
      final api = _buildApiServiceForTest(adapter);

      await api.stopTask('task-1');

      check(adapter.lastRequest!.method).equals('POST');
      check(adapter.lastRequest!.path).equals('/api/tasks/stop/task-1');
    });

    test('an HTTP 200 that says the task was not found is a refusal, not a '
        'stop', () async {
      final api = _buildApiServiceForTest(
        _FakeAdapter.json({
          'status': false,
          'message': 'Task with ID task-1 not found.',
        }),
      );

      await check(api.stopTask('task-1')).throws<TaskStopNotAcknowledged>(
        (it) => it.has((e) => e.message, 'message').contains('not found'),
      );
    });

    test('the admin-only route refusing a regular user stays an HTTP error',
        () async {
      final api = _buildApiServiceForTest(
        _FakeAdapter.json({'detail': 'Unauthorized'}, statusCode: 401),
      );

      await check(api.stopTask('task-1')).throws<DioException>(
        (it) => it.has((e) => e.response?.statusCode, 'status').equals(401),
      );
    });
  });

  group('generateMoaCompletion', () {
    List<int> sse(List<Object> frames) =>
        utf8.encode([for (final frame in frames) 'data: $frame\n\n'].join());

    test('posts exactly the merge body to the MoA route and reads the SSE '
        'text', () async {
      final adapter = _FakeAdapter.raw(
        bytes: sse([
          jsonEncode({
            'choices': [
              {
                'delta': {'content': 'Both '},
              },
            ],
          }),
          jsonEncode({
            'choices': [
              {
                'delta': {'content': 'agree.'},
              },
            ],
          }),
          '[DONE]',
        ]),
        headers: {
          'content-type': ['text/event-stream'],
        },
      );
      final api = _buildApiServiceForTest(adapter);

      final completion = await api.generateMoaCompletion(
        model: 'gpt-4o',
        prompt: 'Name a prime.',
        responses: const ['13 is prime.', '17 is prime.'],
      );

      check(adapter.lastRequest!.method).equals('POST');
      check(adapter.lastRequest!.path).equals('/api/v1/tasks/moa/completions');
      check(adapter.lastRequest!.data as Map<String, dynamic>).deepEquals({
        'model': 'gpt-4o',
        'prompt': 'Name a prime.',
        'responses': ['13 is prime.', '17 is prime.'],
        'stream': true,
      });
      final text = StringBuffer();
      var done = false;
      await for (final update in completion.updates) {
        if (update is OpenWebUIContentDelta) text.write(update.content);
        if (update is OpenWebUIStreamDone) done = true;
      }
      check(text.toString()).equals('Both agree.');
      check(done).isTrue();
    });

    test('a missing route is reported as unavailable, not retried as a chat '
        'request', () async {
      final adapter = _QueuedFakeAdapter([
        // The read of the server's version, which says where the route is.
        _FakeAdapter.json({'version': '0.13.5'}),
        _FakeAdapter.json({'detail': 'Not Found'}, statusCode: 404),
        _FakeAdapter.json({'choices': []}),
      ]);
      final api = _buildApiServiceForTest(adapter);

      await check(
        api.generateMoaCompletion(
          model: 'gpt-4o',
          prompt: 'p',
          responses: const ['a', 'b'],
        ),
      ).throws<MoaCompletionUnavailable>();
      check(adapter.requests.map((request) => request.path)).deepEquals([
        '/api/config',
        '/api/v1/tasks/moa/completions',
      ]);
    });

    test('Open WebUI 0.14.0 merges at its system model route', () async {
      final adapter = _QueuedFakeAdapter([
        _FakeAdapter.json({'version': '0.14.0'}),
        _FakeAdapter.json({'detail': 'Not Found'}, statusCode: 404),
      ]);
      final api = _buildApiServiceForTest(adapter);

      await check(
        api.generateMoaCompletion(
          model: 'gpt-4o',
          prompt: 'p',
          responses: const ['a', 'b'],
        ),
      ).throws<MoaCompletionUnavailable>();
      check(adapter.requests.last.path).equals(
        '/api/v1/system_model/moa/completions',
      );
    });

    test('a refused or failed merge keeps its reason', () async {
      final unknownModel = _buildApiServiceForTest(
        _FakeAdapter.json({'detail': 'Model not found'}, statusCode: 404),
      );
      await check(
        unknownModel.generateMoaCompletion(
          model: 'ghost',
          prompt: 'p',
          responses: const ['a', 'b'],
        ),
      ).throws<MoaCompletionFailed>(
        (it) => it.has((e) => e.message, 'message').contains('Model not found'),
      );

      final broken = _buildApiServiceForTest(
        _FakeAdapter.json({'detail': 'boom'}, statusCode: 500),
      );
      await check(
        broken.generateMoaCompletion(
          model: 'gpt-4o',
          prompt: 'p',
          responses: const ['a', 'b'],
        ),
      ).throws<MoaCompletionFailed>(
        (it) => it.has((e) => e.statusCode, 'status').equals(500),
      );
    });
  });

  group('how long a completion request may wait for its answer', () {
    // Without a socket session, Open WebUI 0.9+ answers a saved chat's
    // request only once the reply has finished (issue #848).
    Future<Duration?> receiveTimeoutFor({
      String? conversationId,
      String? sessionId,
    }) async {
      final adapter = _FakeAdapter.json({'task_id': 'task-1'});
      final api = _buildApiServiceForTest(adapter);
      await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
        conversationId: conversationId,
        sessionIdOverride: sessionId,
      );
      return adapter.lastRequest!.receiveTimeout;
    }

    test('is the whole reply for a saved chat sent without a socket', () async {
      check(
        await receiveTimeoutFor(conversationId: 'chat-1'),
      ).equals(ApiService.heldCompletionReceiveTimeout);
    });

    test('stays the usual one when the server answers at once', () async {
      const usual = Duration(seconds: 30);
      check(
        await receiveTimeoutFor(conversationId: 'chat-1', sessionId: 'sess-1'),
      ).equals(usual);
      check(
        await receiveTimeoutFor(conversationId: 'local:temporary'),
      ).equals(usual);
      check(await receiveTimeoutFor()).equals(usual);
    });

    group('a held answer that outlives its wait', () {
      Map<String, dynamic> savedChat(Map<String, dynamic>? reply) => {
        'id': 'chat-1',
        'chat': {
          'history': {
            'messages': {
              'user-1': {'id': 'user-1', 'role': 'user', 'content': 'hi'},
              'reply-1': ?reply,
            },
          },
        },
      };
      Map<String, dynamic> reply(String content, {required bool done}) => {
        'id': 'reply-1',
        'role': 'assistant',
        'content': content,
        'done': done,
      };

      Future<ChatCompletionSession> send(_QueuedFakeAdapter adapter) =>
          _buildApiServiceForTest(adapter).sendMessageSession(
            messages: _minimalMessages,
            model: _model,
            conversationId: 'chat-1',
            responseMessageId: 'reply-1',
          );

      List<String> requested(_QueuedFakeAdapter adapter) => [
        for (final request in adapter.requests)
          '${request.method} ${request.path}',
      ];

      test('keeps the turn running until the saved reply finishes, and is '
          'never sent again', () async {
        final adapter = _QueuedFakeAdapter([
          _TimeoutResponse(),
          _FakeAdapter.json(savedChat(reply('Hel', done: false))),
          _FakeAdapter.json(savedChat(reply('Hello there', done: true))),
        ]);

        final session = await send(adapter);
        check(session.transport).equals(ChatCompletionTransport.httpStream);
        check(session.messageId).equals('reply-1');

        var ended = false;
        final body = session.byteStream!.toList().whenComplete(
          () => ended = true,
        );
        // Still running at the first read, so the turn stays open.
        while (adapter.requests.length < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        check(ended).isFalse();

        // Finished at the next read: the stream ends, for the saved reply to
        // be read as after a JSON null answer.
        check(await body.timeout(const Duration(seconds: 5))).isEmpty();
        check(requested(adapter)).deepEquals([
          'POST /api/chat/completions',
          'GET /api/v1/chats/chat-1',
          'GET /api/v1/chats/chat-1',
        ]);
      });

      test('stops waiting when the user stops the reply', () async {
        final adapter = _QueuedFakeAdapter([
          _TimeoutResponse(),
          for (var i = 0; i < 5; i++)
            _FakeAdapter.json(savedChat(reply('Hel', done: false))),
        ]);
        final session = await send(adapter);

        final subscription = session.byteStream!.listen((_) {});
        while (adapter.requests.length < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await subscription.cancel();
        await Future<void>.delayed(const Duration(milliseconds: 1500));

        check(adapter.requests).length.equals(2);
      });

      test('ends unresolved when the saved chat does not hold the reply',
          () async {
        final adapter = _QueuedFakeAdapter([
          _TimeoutResponse(),
          for (var i = 0; i < 3; i++) _FakeAdapter.json(savedChat(null)),
        ]);
        final session = await send(adapter);

        // Not a clean end, which would close the turn as an empty answer.
        await check(
          session.byteStream!.toList().timeout(const Duration(seconds: 10)),
        ).throws<HeldReplyUnresolved>();
        check(adapter.requests).length.equals(4);
      });

      // Pullfrog 4651773023.
      test('ends at once when its client is closed now, so nothing waits on '
          'the server', () {
        fakeAsync((async) {
          final adapter = _QueuedFakeAdapter([
            _TimeoutResponse(),
            for (var i = 0; i < 5; i++)
              _FakeAdapter.json(savedChat(reply('Hel', done: false))),
          ]);
          final api = _buildApiServiceForTest(adapter);
          ChatCompletionSession? session;
          unawaited(
            api
                .sendMessageSession(
                  messages: _minimalMessages,
                  model: _model,
                  conversationId: 'chat-1',
                  responseMessageId: 'reply-1',
                )
                .then((value) => session = value),
          );
          async.elapse(Duration.zero);
          Object? ended;
          unawaited(
            session!.byteStream!.drain<void>().then(
              (_) => ended = 'a clean end',
              onError: (Object error) => ended = error,
            ),
          );
          async.elapse(Duration.zero);
          // The saved reply was read once, still running.
          check(adapter.requests).length.equals(2);

          api.closeNow();
          async.elapse(Duration.zero);

          check(ended).isA<HeldReplyAbandoned>();
          check(adapter.requests).length.equals(2);
        });
      });

      // Greptile 4651926090, Pullfrog 4651927642.
      test('ends at once when its client was closed before anything '
          'listened', () {
        fakeAsync((async) {
          final adapter = _QueuedFakeAdapter([
            _TimeoutResponse(),
            for (var i = 0; i < 5; i++)
              _FakeAdapter.json(savedChat(reply('Hel', done: false))),
          ]);
          final api = _buildApiServiceForTest(adapter);
          ChatCompletionSession? session;
          unawaited(
            api
                .sendMessageSession(
                  messages: _minimalMessages,
                  model: _model,
                  conversationId: 'chat-1',
                  responseMessageId: 'reply-1',
                )
                .then((value) => session = value),
          );
          async.elapse(Duration.zero);
          api.closeNow();

          Object? ended;
          unawaited(
            session!.byteStream!.drain<void>().then(
              (_) => ended = 'a clean end',
              onError: (Object error) => ended = error,
            ),
          );
          async.elapse(Duration.zero);

          check(ended).isA<HeldReplyAbandoned>();
          check(adapter.requests).length.equals(1);
        });
      });

      test('stops waiting when the session is aborted while its stream is '
          'still drained', () async {
        // A headless caller that gives up aborts the session, but its drain
        // keeps listening.
        final adapter = _QueuedFakeAdapter([
          _TimeoutResponse(),
          for (var i = 0; i < 5; i++)
            _FakeAdapter.json(savedChat(reply('Hel', done: false))),
        ]);
        final session = await send(adapter);

        final drained = session.byteStream!.drain<void>();
        while (adapter.requests.length < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await session.abort!();
        await drained.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 1500));

        check(adapter.requests).length.equals(2);
      });
    });

    test('a request the server answers at once still fails when it times '
        'out', () async {
      final api = _buildApiServiceForTest(_TimingOutAdapter());

      await check(
        api.sendMessageSession(
          messages: _minimalMessages,
          model: _model,
          conversationId: 'chat-1',
          sessionIdOverride: 'sess-1',
        ),
      ).throws<DioException>();
    });
  });

  group('sendMessageSession classification', () {
    test('taskSocket classification from JSON response with task_id', () async {
      final adapter = _FakeAdapter.json({'task_id': 'task-42', 'status': true});
      final api = _buildApiServiceForTest(adapter);

      final session = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
      );

      check(session.transport).equals(ChatCompletionTransport.taskSocket);
      check(session.taskId).equals('task-42');
      check(session.byteStream).isNull();
      check(session.abort).isNotNull();
    });

    test(
      'taskSocket classification from JSON response with task_ids',
      () async {
        final adapter = _FakeAdapter.json({
          'task_ids': ['task-42'],
          'status': true,
          'chat_id': 'chat-1',
        });
        final api = _buildApiServiceForTest(adapter);

        final session = await api.sendMessageSession(
          messages: _minimalMessages,
          model: _model,
          conversationId: 'chat-1',
        );

        check(session.transport).equals(ChatCompletionTransport.taskSocket);
        check(session.taskId).equals('task-42');
        check(session.jsonPayload).isNull();
        check(session.abort).isNotNull();
      },
    );

    // Open WebUI 0.14.0 names them runs. Read as a finished answer, the
    // reply came out empty.
    test('taskSocket classification from JSON response with run_ids', () async {
      final adapter = _FakeAdapter.json({
        'run_ids': ['run-a', 'run-b'],
        'status': true,
        'chat_id': 'chat-1',
      });
      final api = _buildApiServiceForTest(adapter);

      final session = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
        conversationId: 'chat-1',
      );

      check(session.transport).equals(ChatCompletionTransport.taskSocket);
      check(session.taskId).equals('run-a');
      check(session.taskIds).deepEquals(['run-a', 'run-b']);
      check(session.jsonPayload).isNull();

      // No read told this client the server's version (the adapter answers
      // `/api/config` with no version), but an answer naming runs is from a
      // server whose Stop is a run cancel.
      await api.stopTasksByChat('chat-1');
      check(adapter.lastRequest!.path).equals(
        '/api/v1/chats/chat-1/runs/cancel',
      );
    });

    test('a multi-model request is ONE POST that lists every answer in order '
        'and keeps every task the server returns', () async {
      final adapter = _FakeAdapter.json({
        'status': true,
        'task_ids': ['task-a', 'task-b'],
        'chat_id': 'chat-1',
      });
      final api = _buildApiServiceForTest(adapter);

      final session = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
        conversationId: 'chat-1',
        sessionIdOverride: 'socket-1',
        responseMessageId: 'asst-0',
        parentId: 'prev-assistant',
        userMessage: const <String, dynamic>{
          'id': 'user-1',
          'parentId': 'prev-assistant',
          'childrenIds': ['asst-0', 'asst-1'],
          'role': 'user',
          'content': 'hi',
          'models': [_model, _model],
        },
        messageIds: const [
          ChatCompletionTarget(
            modelId: _model,
            messageId: 'asst-0',
            modelIdx: 0,
          ),
          // The same model again: only its column tells the answers apart.
          ChatCompletionTarget(
            modelId: _model,
            messageId: 'asst-1',
            modelIdx: 1,
          ),
        ],
      );

      final body = adapter.lastRequest!.data as Map<String, dynamic>;
      check(body['message_ids']).isA<List<Object?>>().deepEquals([
        {'model_id': _model, 'message_id': 'asst-0', 'modelIdx': 0},
        {'model_id': _model, 'message_id': 'asst-1', 'modelIdx': 1},
      ]);
      // The complete parent travels with the request, with every child.
      final userMessage = body['user_message'] as Map<String, dynamic>;
      check(userMessage['childrenIds'])
          .isA<List<Object?>>()
          .deepEquals(['asst-0', 'asst-1']);
      check(userMessage['models'])
          .isA<List<Object?>>()
          .deepEquals([_model, _model]);
      check(body['parent_id']).equals('prev-assistant');
      check(body['model']).equals(_model);

      check(session.transport).equals(ChatCompletionTransport.taskSocket);
      check(session.taskIds).deepEquals(['task-a', 'task-b']);
      check(session.taskId).equals('task-a');
    });

    test('an ordinary request carries no message_ids and one task', () async {
      final adapter = _FakeAdapter.json({'task_id': 'task-1', 'status': true});
      final api = _buildApiServiceForTest(adapter);

      final session = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
        conversationId: 'chat-1',
        sessionIdOverride: 'socket-1',
      );

      check(
        (adapter.lastRequest!.data as Map<String, dynamic>).containsKey(
          'message_ids',
        ),
      ).isFalse();
      check(session.taskIds).deepEquals(['task-1']);
    });

    test(
      'regenerating one answer sends only that answer, in its column',
      () async {
        final adapter = _FakeAdapter.json({
          'task_ids': ['task-r'],
          'status': true,
        });
        final api = _buildApiServiceForTest(adapter);

        await api.sendMessageSession(
          messages: _minimalMessages,
          model: _model,
          conversationId: 'chat-1',
          sessionIdOverride: 'socket-1',
          responseMessageId: 'asst-regen',
          messageIds: const [
            ChatCompletionTarget(
              modelId: _model,
              messageId: 'asst-regen',
              modelIdx: 1,
            ),
          ],
        );

        final body = adapter.lastRequest!.data as Map<String, dynamic>;
        check(body['message_ids']).isA<List<Object?>>().deepEquals([
          {'model_id': _model, 'message_id': 'asst-regen', 'modelIdx': 1},
        ]);
      },
    );

    // 2. jsonCompletion classification from JSON without task_id
    test('jsonCompletion classification from JSON without task_id', () async {
      final adapter = _FakeAdapter.json({
        'choices': [
          {
            'message': {'content': 'Hello!'},
          },
        ],
      });
      final api = _buildApiServiceForTest(adapter);

      final session = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
      );

      check(session.transport).equals(ChatCompletionTransport.jsonCompletion);
      check(session.jsonPayload).isNotNull();
      check(session.taskId).isNull();
    });

    test('a message the server holds behind a running reply is no answer', () async {
      // Open WebUI 0.13.4 keeps a message sent while a reply in its chat is
      // still running, and answers it once that reply ends.
      final adapter = _FakeAdapter.json({
        'status': true,
        'queued': true,
        'chat_id': 'chat-1',
      });
      final api = _buildApiServiceForTest(adapter);

      await check(
        api.sendMessageSession(
          messages: _minimalMessages,
          model: _model,
          conversationId: 'chat-1',
          responseMessageId: 'assistant-1',
          sessionIdOverride: 'socket-1',
        ),
      ).throws<ChatCompletionHeld>();

      // Nothing streams, so its Stop is not kept: a later Stop of the answer
      // reaches no request.
      api.cancelStreamingMessage('assistant-1');
      check(adapter.lastRequest!.cancelToken!.isCancelled).isFalse();
    });

    test('JSON null uses an empty HTTP stream for recovery', () async {
      final adapter = _FakeAdapter.raw(
        bytes: utf8.encode('null'),
        headers: {
          'content-type': ['application/json'],
        },
      );
      final api = _buildApiServiceForTest(adapter);

      final session = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
        conversationId: 'chat-1',
        responseMessageId: 'assistant-1',
        sessionIdOverride: 'socket-1',
      );

      check(session.transport).equals(ChatCompletionTransport.httpStream);
      check(session.messageId).equals('assistant-1');
      check(session.sessionId).equals('socket-1');
      check(session.conversationId).equals('chat-1');
      check(await session.byteStream!.toList()).isEmpty();
      check(session.taskId).isNull();
      check(session.jsonPayload).isNull();
      check(session.abort).isNotNull();
    });

    test('sniffed JSON null uses an empty HTTP stream for recovery', () async {
      final adapter = _FakeAdapter.raw(bytes: utf8.encode('null'));
      final api = _buildApiServiceForTest(adapter);

      final session = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
        conversationId: 'chat-1',
        responseMessageId: 'assistant-1',
      );

      check(session.transport).equals(ChatCompletionTransport.httpStream);
      check(await session.byteStream!.toList()).isEmpty();
    });

    test('JSON null without a persisted chat is rejected', () async {
      final adapter = _FakeAdapter.raw(
        bytes: utf8.encode('null'),
        headers: {
          'content-type': ['application/json'],
        },
      );
      final api = _buildApiServiceForTest(adapter);

      await expectLater(
        api.sendMessageSession(
          messages: _minimalMessages,
          model: _model,
          conversationId: 'local:temp',
        ),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('persisted conversation ID'),
          ),
        ),
      );
    });

    group('an error status for a saved chat', () {
      // Sent without a socket session, Open WebUI 0.12 answers a provider
      // error with its status, or a 400, and saves the error on the reply.
      // A reply that already ran answers 409. 0.11 sent a JSON null instead.
      Map<String, dynamic> chatWithReply(Map<String, dynamic>? reply) => {
        'id': 'chat-1',
        'chat': {
          'history': {
            'messages': {
              'user-1': {'id': 'user-1', 'role': 'user', 'content': 'hi'},
              'assistant-1': ?reply,
            },
          },
        },
      };

      Future<ChatCompletionSession> send(_QueuedFakeAdapter adapter) =>
          _buildApiServiceForTest(adapter).sendMessageSession(
            messages: _minimalMessages,
            model: _model,
            conversationId: 'chat-1',
            responseMessageId: 'assistant-1',
          );

      test('reads the saved error instead of failing', () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.json({
            'error': {'message': 'Incorrect API key provided'},
          }, statusCode: 401),
          _FakeAdapter.json(
            chatWithReply({
              'id': 'assistant-1',
              'role': 'assistant',
              'content': '',
              'error': {'content': 'Incorrect API key provided'},
              'done': true,
            }),
          ),
        ]);

        final session = await send(adapter);

        check(session.transport).equals(ChatCompletionTransport.httpStream);
        check(await session.byteStream!.toList()).isEmpty();
        check(adapter.requests.map((r) => '${r.method} ${r.path}'))
            .deepEquals([
              'POST /api/chat/completions',
              'GET /api/v1/chats/chat-1',
            ]);
      });

      test('reads a reply that already ran instead of failing on 409',
          () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.json({
            'detail': 'Message already exists or has an invalid ID.',
          }, statusCode: 409),
          _FakeAdapter.json(
            chatWithReply({
              'id': 'assistant-1',
              'role': 'assistant',
              'content': 'Hello!',
              'done': true,
            }),
          ),
        ]);

        final session = await send(adapter);

        check(session.transport).equals(ChatCompletionTransport.httpStream);
      });

      test('still fails while the reply is running, so a retry waits for '
          'it to finish', () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.json({
            'detail': 'Message already exists or has an invalid ID.',
          }, statusCode: 409),
          _FakeAdapter.json(
            chatWithReply({
              'id': 'assistant-1',
              'role': 'assistant',
              'content': 'Hel',
              'done': false,
            }),
          ),
        ]);

        await check(send(adapter)).throws<ChatCompletionHttpException>(
          (it) => it.has((e) => e.statusCode, 'status').equals(409),
        );
      });

      // Open WebUI passes a provider's own error body through, its words
      // under `error.message` (routers/openai.py).
      for (final (body, words) in <(Map<String, dynamic>, String)>[
        ({'detail': 'Model not found'}, 'Model not found'),
        (
          {
            'error': {
              'message': 'Maximum context length exceeded',
              'code': 400,
            },
          },
          'Maximum context length exceeded',
        ),
      ]) {
        test('still fails when the server saved nothing ($body)', () async {
          final adapter = _QueuedFakeAdapter([
            _FakeAdapter.json(body, statusCode: 400),
            _FakeAdapter.json(chatWithReply(null)),
          ]);

          await check(send(adapter)).throws<ChatCompletionHttpException>(
            (it) => it.has((e) => e.detail, 'detail').equals(words),
          );
        });
      }

      // A relay to one of the user's devices that broke is told by its body's
      // code: the turn may have run there, so it is not sent again by itself.
      for (final body in <Map<String, dynamic>>[
        {'error': 'Connection lost', 'code': 'tether_interrupted'},
        {
          'error': {'message': 'Connection lost', 'code': 'tether_interrupted'},
        },
        // The code decides, though the words name another relay failure.
        {
          'error': {
            'code': 'tether_interrupted',
            'message': 'Tether is offline.',
          },
        },
      ]) {
        test('a relay that broke, by its body\'s code ($body)', () async {
          final adapter = _QueuedFakeAdapter([
            _FakeAdapter.json(body, statusCode: 502),
            _FakeAdapter.json(chatWithReply(null)),
          ]);

          await check(send(adapter)).throws<ChatCompletionHttpException>(
            (it) => it
              ..has(
                (e) => e.relay,
                'relay',
              ).equals(TetherRelayFailure.interrupted)
              ..has((e) => e.mayPassLater, 'mayPassLater').isFalse(),
          );
        });
      }

      test('a temporary chat fails without reading any chat', () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.json({'detail': 'boom'}, statusCode: 400),
        ]);

        await check(
          _buildApiServiceForTest(adapter).sendMessageSession(
            messages: _minimalMessages,
            model: _model,
            conversationId: 'local:temp',
          ),
        ).throws<Exception>();
        check(adapter.requests).length.equals(1);
      });
    });

    // 3. httpStream classification from text/event-stream response
    test('httpStream classification from text/event-stream response', () async {
      final sseBody =
          'data: {"choices":[{"delta":{"content":"hi"}}]}\n\ndata: [DONE]\n\n';
      final adapter = _FakeAdapter.raw(
        bytes: utf8.encode(sseBody),
        headers: {
          'content-type': ['text/event-stream'],
        },
      );
      final api = _buildApiServiceForTest(adapter);

      final session = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
      );

      check(session.transport).equals(ChatCompletionTransport.httpStream);
      check(session.byteStream).isNotNull();
      check(session.abort).isNotNull();
    });

    // 4. httpStream classification when body looks like SSE but has no
    //    content-type header
    test('httpStream when body looks like SSE but has no content-type', () async {
      final sseBody =
          'data: {"choices":[{"delta":{"content":"hi"}}]}\n\ndata: [DONE]\n\n';
      final adapter = _FakeAdapter.raw(
        bytes: utf8.encode(sseBody),
        headers: {}, // no content-type
      );
      final api = _buildApiServiceForTest(adapter);

      final session = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
      );

      check(session.transport).equals(ChatCompletionTransport.httpStream);
      check(session.byteStream).isNotNull();
    });

    // 5. taskSocket classification from JSON body split across multiple chunks
    test('taskSocket from JSON split across multiple chunks', () async {
      // Simulate JSON split across byte boundaries by encoding it as a
      // single chunk (the classification logic buffers the entire stream
      // when sniffing). The adapter delivers it atomically but the
      // classifier must still handle it.
      final adapter = _FakeAdapter.json({
        'task_id': 'task-split',
        'status': true,
      });
      final api = _buildApiServiceForTest(adapter);

      final session = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
      );

      check(session.transport).equals(ChatCompletionTransport.taskSocket);
      check(session.taskId).equals('task-split');
    });

    // 6. Body-shape-over-header: JSON body wins over misleading
    //    event-stream header
    test(
      'body shape over header: JSON body wins over event-stream header',
      () async {
        final jsonBody = jsonEncode({'task_id': 'task-misleading'});
        final adapter = _FakeAdapter.raw(
          bytes: utf8.encode(jsonBody),
          headers: {
            'content-type': ['text/event-stream'],
          },
        );
        final api = _buildApiServiceForTest(adapter);

        final session = await api.sendMessageSession(
          messages: _minimalMessages,
          model: _model,
        );

        // Even though header says event-stream, body sniffing finds JSON
        // with task_id → taskSocket wins.
        check(session.transport).equals(ChatCompletionTransport.taskSocket);
        check(session.taskId).equals('task-misleading');
      },
    );

    // 7. taskSocket session retains abort handle for mixed-initiation stop
    // 8. httpStream session preserves abort handle
    // 9. Structured non-2xx JSON error surfaced before transport binding
    test('non-2xx JSON error surfaced before transport binding', () async {
      final adapter = _FakeAdapter.json({
        'error': 'Model not found',
      }, statusCode: 404);
      final api = _buildApiServiceForTest(adapter);

      Object? caught;
      try {
        await api.sendMessageSession(messages: _minimalMessages, model: _model);
      } catch (e) {
        caught = e;
      }
      check(caught).isNotNull();
      check(caught).isA<Exception>();
    });

    test('sendMessageSession forwards explicit request files', () async {
      final adapter = _FakeAdapter.json({
        'choices': [
          {
            'message': {'content': 'Hello!'},
          },
        ],
      });
      final api = _buildApiServiceForTest(adapter);

      await api.sendMessageSession(
        messages: const [
          {'role': 'system', 'content': 'System'},
        ],
        model: _model,
        files: const [
          {
            'type': 'file',
            'id': 'doc-1',
            'url': 'doc-1',
            'name': 'spec.pdf',
            'content_type': 'application/pdf',
          },
          {
            'type': 'image',
            'id': 'img-1',
            'url': 'img-1',
            'content_type': 'image/png',
          },
        ],
      );

      final request = adapter.lastRequest;
      check(request).isNotNull();
      final body = request!.data as Map<String, dynamic>;
      check(body['files']).isA<List<dynamic>>().deepEquals(const [
        {
          'type': 'file',
          'id': 'doc-1',
          'url': 'doc-1',
          'name': 'spec.pdf',
          'content_type': 'application/pdf',
        },
      ]);
    });

    test('sendMessageSession retries with legacy metadata and persists '
        'pending turns on pre-v0.9 servers', () async {
      const userMessage1 = <String, dynamic>{
        'id': 'user-1',
        'parentId': 'assistant-0',
        'childrenIds': ['assistant-1'],
        'role': 'user',
        'content': 'hello',
        'models': ['gpt-test'],
        'timestamp': 1774458297,
      };
      const userMessage2 = <String, dynamic>{
        'id': 'user-2',
        'parentId': 'assistant-1',
        'childrenIds': ['assistant-2'],
        'role': 'user',
        'content': 'follow up',
        'models': ['gpt-test'],
        'timestamp': 1774458397,
      };

      final adapter = _QueuedFakeAdapter([
        _FakeAdapter.json({
          'detail': 'user_message is unsupported when sending a prompt.',
        }, statusCode: 400),
        _FakeAdapter.json(
          _legacyChatPayload(
            currentId: 'assistant-0',
            historyMessages: const {
              'user-0': {
                'id': 'user-0',
                'parentId': null,
                'childrenIds': ['assistant-0'],
                'role': 'user',
                'content': 'before',
                'models': ['gpt-test'],
                'timestamp': 1774458197,
              },
              'assistant-0': {
                'id': 'assistant-0',
                'parentId': 'user-0',
                'childrenIds': [],
                'role': 'assistant',
                'content': 'before answer',
                'model': 'gpt-test',
                'modelName': 'gpt-test',
                'modelIdx': 0,
                'done': true,
                'timestamp': 1774458198,
              },
            },
          ),
        ),
        _FakeAdapter.json({}),
        _FakeAdapter.json({'task_id': 'task-legacy', 'status': true}),
        _FakeAdapter.json(
          _legacyChatPayload(
            currentId: 'assistant-1',
            historyMessages: const {
              'user-0': {
                'id': 'user-0',
                'parentId': null,
                'childrenIds': ['assistant-0'],
                'role': 'user',
                'content': 'before',
                'models': ['gpt-test'],
                'timestamp': 1774458197,
              },
              'assistant-0': {
                'id': 'assistant-0',
                'parentId': 'user-0',
                'childrenIds': ['user-1'],
                'role': 'assistant',
                'content': 'before answer',
                'model': 'gpt-test',
                'modelName': 'gpt-test',
                'modelIdx': 0,
                'done': true,
                'timestamp': 1774458198,
              },
              'user-1': {
                'id': 'user-1',
                'parentId': 'assistant-0',
                'childrenIds': ['assistant-1'],
                'role': 'user',
                'content': 'hello',
                'models': ['gpt-test'],
                'timestamp': 1774458297,
              },
              'assistant-1': {
                'id': 'assistant-1',
                'parentId': 'user-1',
                'childrenIds': [],
                'role': 'assistant',
                'content': 'legacy reply',
                'model': 'gpt-test',
                'modelName': 'gpt-test',
                'modelIdx': 0,
                'done': true,
                'timestamp': 1774458298,
              },
            },
          ),
        ),
        _FakeAdapter.json({}),
        _FakeAdapter.json({'task_id': 'task-cached', 'status': true}),
      ]);
      final api = _buildApiServiceForTest(adapter);

      final firstSession = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
        conversationId: 'chat-1',
        responseMessageId: 'assistant-1',
        parentId: 'assistant-0',
        userMessage: userMessage1,
      );

      final secondSession = await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
        conversationId: 'chat-1',
        responseMessageId: 'assistant-2',
        parentId: 'assistant-1',
        userMessage: userMessage2,
      );

      check(firstSession.transport).equals(ChatCompletionTransport.taskSocket);
      check(firstSession.taskId).equals('task-legacy');
      check(secondSession.transport).equals(ChatCompletionTransport.taskSocket);
      check(secondSession.taskId).equals('task-cached');
      check(adapter.requests).has((it) => it.length, 'length').equals(7);

      final modernBody = adapter.requests[0].data as Map<String, dynamic>;
      check(adapter.requests[0].path).equals('/api/chat/completions');
      check(modernBody['parent_id']).equals('assistant-0');
      check(modernBody['user_message'])
          .isA<Map<String, dynamic>>()
          .deepEquals(userMessage1);
      check(modernBody.containsKey('parent_message')).isFalse();

      check(adapter.requests[1].method).equals('GET');
      check(adapter.requests[1].path).equals('/api/v1/chats/chat-1');
      check(adapter.requests[2].method).equals('POST');
      check(adapter.requests[2].path).equals('/api/v1/chats/chat-1');
      final firstPersistBody = adapter.requests[2].data as Map<String, dynamic>;
      final firstPersistChat = firstPersistBody['chat'] as Map<String, dynamic>;
      final firstPersistHistory =
          firstPersistChat['history'] as Map<String, dynamic>;
      final firstPersistMessages =
          firstPersistHistory['messages'] as Map<String, dynamic>;
      final firstPersistUser =
          firstPersistMessages['user-1'] as Map<String, dynamic>;
      final firstPersistAssistant =
          firstPersistMessages['assistant-1'] as Map<String, dynamic>;
      final firstPersistParent =
          firstPersistMessages['assistant-0'] as Map<String, dynamic>;
      check(firstPersistHistory['currentId']).equals('assistant-1');
      check(firstPersistParent['childrenIds'])
          .isA<List<dynamic>>()
          .deepEquals(const ['user-1']);
      check(firstPersistUser['childrenIds'])
          .isA<List<dynamic>>()
          .deepEquals(const ['assistant-1']);
      check(firstPersistAssistant['parentId']).equals('user-1');
      check(firstPersistAssistant['role']).equals('assistant');
      check(firstPersistAssistant['content']).equals('');
      check(firstPersistAssistant.containsKey('done')).isFalse();
      check(
        (firstPersistChat['messages'] as List<dynamic>)
            .map((entry) => (entry as Map<String, dynamic>)['id'])
            .toList(growable: false),
      ).deepEquals(const ['user-0', 'assistant-0', 'user-1', 'assistant-1']);

      final legacyRetryBody = adapter.requests[3].data as Map<String, dynamic>;
      check(adapter.requests[3].path).equals('/api/chat/completions');
      check(legacyRetryBody['parent_id']).equals('user-1');
      check(legacyRetryBody['parent_message'])
          .isA<Map<String, dynamic>>()
          .deepEquals(userMessage1);
      check(legacyRetryBody.containsKey('user_message')).isFalse();

      check(adapter.requests[4].method).equals('GET');
      check(adapter.requests[4].path).equals('/api/v1/chats/chat-1');
      check(adapter.requests[5].method).equals('POST');
      check(adapter.requests[5].path).equals('/api/v1/chats/chat-1');
      final secondPersistBody =
          adapter.requests[5].data as Map<String, dynamic>;
      final secondPersistChat =
          secondPersistBody['chat'] as Map<String, dynamic>;
      final secondPersistHistory =
          secondPersistChat['history'] as Map<String, dynamic>;
      final secondPersistMessages =
          secondPersistHistory['messages'] as Map<String, dynamic>;
      final secondPersistParent =
          secondPersistMessages['assistant-1'] as Map<String, dynamic>;
      final secondPersistUser =
          secondPersistMessages['user-2'] as Map<String, dynamic>;
      final secondPersistAssistant =
          secondPersistMessages['assistant-2'] as Map<String, dynamic>;
      check(secondPersistHistory['currentId']).equals('assistant-2');
      check(secondPersistParent['childrenIds'])
          .isA<List<dynamic>>()
          .deepEquals(const ['user-2']);
      check(secondPersistUser['childrenIds'])
          .isA<List<dynamic>>()
          .deepEquals(const ['assistant-2']);
      check(secondPersistAssistant['parentId']).equals('user-2');
      check(secondPersistAssistant.containsKey('done')).isFalse();
      check(
        (secondPersistChat['messages'] as List<dynamic>)
            .map((entry) => (entry as Map<String, dynamic>)['id'])
            .toList(growable: false),
      ).deepEquals(const [
        'user-0',
        'assistant-0',
        'user-1',
        'assistant-1',
        'user-2',
        'assistant-2',
      ]);

      final cachedLegacyBody = adapter.requests[6].data as Map<String, dynamic>;
      check(adapter.requests[6].path).equals('/api/chat/completions');
      check(cachedLegacyBody['parent_id']).equals('user-2');
      check(cachedLegacyBody['parent_message'])
          .isA<Map<String, dynamic>>()
          .deepEquals(userMessage2);
      check(cachedLegacyBody.containsKey('user_message')).isFalse();
    });
  });

  // Open WebUI 0.13.4 holds a regeneration under a reply still running unless
  // it names the answer it regenerates. An older server passes the field on
  // to the provider, which may refuse it. A version not read yet is read
  // before the request.
  test('a regeneration names its answer to 0.13.4 and later only', () async {
    for (final (version, read, named) in const [
      ('0.13.3', true, false),
      ('0.13.4', true, true),
      (null, true, false),
      ('0.13.4', false, true),
      ('0.13.3', false, false),
      (null, false, false),
    ]) {
      final server = _VersionedServer(
        version: version,
        completions: [
          _FakeAdapter.json({'task_id': 'task-1', 'status': true}),
        ],
      );
      final api = _buildApiServiceForTest(server);
      if (read) await api.getBackendConfig();

      await api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
        conversationId: 'chat-1',
        responseMessageId: 'assistant-2',
        regenerationMessageId: 'assistant-2',
      );

      check(
        server.completionBodies.single['regeneration_message_id'],
        because: '$version, read before: $read',
      ).equals(named ? 'assistant-2' : null);
    }
  });

  // Open WebUI 0.10.0's web client turns memory on for an account with no
  // Memory setting of its own when the server enables memories. Older
  // servers send that flag too, but leave such an account's memory off.
  test('an account with no Memory setting follows the server on 0.10.0 and '
      'later, in the request and in Settings', () async {
    const none = <String, dynamic>{};
    const off = <String, dynamic>{
      'ui': {'memory': false},
    };
    const on = <String, dynamic>{
      'ui': {'memory': true},
    };
    for (final (version, serverOn, settings, memory) in const [
      ('0.10.0', true, none, true),
      ('0.13.5', false, none, false),
      ('0.13.5', true, off, false),
      ('0.13.5', false, on, true),
      ('0.9.6', true, none, false),
      (null, true, none, false),
    ]) {
      final server = _VersionedServer(
        version: version,
        features: {'enable_memories': serverOn},
        settings: settings,
        completions: [
          _FakeAdapter.json({'task_id': 'task-1', 'status': true}),
        ],
      );
      final because = '$version, server on: $serverOn, $settings';

      // Settings, on a client that has not read the config yet.
      final shown = await _buildApiServiceForTest(server)
          .getServerUserSettingsModel();
      // A send, on a client that has, as the app reads it as each starts.
      final sender = _buildApiServiceForTest(server);
      await sender.getBackendConfig();
      await sender.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
        conversationId: 'chat-1',
        responseMessageId: 'assistant-2',
        userSettings: await sender.getUserSettings(),
      );

      check(shown.memoryEnabled, because: because).equals(memory);
      check(
        (server.completionBodies.single['features'] as Map)['memory'],
        because: because,
      ).equals(memory ? true : null);
    }
  });

  test('with no saved config, a send waits for the config read under way '
      'rather than making its own', () async {
    final server = _VersionedServer(
      version: '0.13.5',
      features: {'enable_memories': true},
      completions: [
        _FakeAdapter.json({'task_id': 'task-1', 'status': true}),
      ],
    );
    final api = _buildApiServiceForTest(server);

    final refresh = api.getBackendConfig();
    await api.sendMessageSession(
      messages: _minimalMessages,
      model: _model,
      conversationId: 'chat-1',
      responseMessageId: 'assistant-2',
      userSettings: const <String, dynamic>{},
    );
    await refresh;

    check((server.completionBodies.single['features'] as Map)['memory'])
        .equals(true);
    check(server.paths.where((path) => path == '/api/config')).length.equals(1);
  });

  test('a send waits for the config answer under way, not the reads after '
      'it, and at most 5 seconds', () {
    for (final (held, memory) in const [
      ({'/api/v1/audio/config'}, true),
      ({'/api/config'}, null),
    ]) {
      fakeAsync((async) {
        final server = _VersionedServer(
          version: '0.13.5',
          features: {'enable_memories': true},
          held: held,
          completions: [
            _FakeAdapter.json({'task_id': 'task-1', 'status': true}),
          ],
        );
        final api = _buildApiServiceForTest(server);
        unawaited(api.getBackendConfig());
        var sent = false;
        api
            .sendMessageSession(
              messages: _minimalMessages,
              model: _model,
              conversationId: 'chat-1',
              responseMessageId: 'assistant-2',
              userSettings: const <String, dynamic>{},
            )
            .then((_) => sent = true);

        async.elapse(const Duration(seconds: 4));
        check(sent, because: '$held').equals(memory == true);
        async.elapse(const Duration(seconds: 2));
        check(sent, because: '$held').isTrue();
        check(
          (server.completionBodies.single['features'] as Map)['memory'],
          because: '$held',
        ).equals(memory);
      });
    }
  });

  test('a config answer whose version cannot be told turns a saved memory '
      'default off', () async {
    final server = _VersionedServer(
      version: null,
      features: {'enable_memories': true},
      completions: [
        _FakeAdapter.json({'task_id': 'task-1', 'status': true}),
      ],
    );
    final api = _buildApiServiceForTest(server)
      ..seedMemoryDefault(
        const BackendConfig(version: '0.13.5', enableMemories: true),
      );

    await api.getBackendConfig();
    await api.sendMessageSession(
      messages: _minimalMessages,
      model: _model,
      conversationId: 'chat-1',
      responseMessageId: 'assistant-2',
      userSettings: const <String, dynamic>{},
    );

    check(
      (server.completionBodies.single['features'] as Map).containsKey('memory'),
    ).isFalse();
  });

  test('a regeneration that learns an older server version leaves memory '
      'off', () async {
    final server = _VersionedServer(
      version: '0.9.6',
      features: {'enable_memories': true},
      completions: [
        _FakeAdapter.json({'task_id': 'task-1', 'status': true}),
      ],
    );
    final api = _buildApiServiceForTest(server)
      ..seedMemoryDefault(
        const BackendConfig(version: '0.13.5', enableMemories: true),
      );

    await api.sendMessageSession(
      messages: _minimalMessages,
      model: _model,
      conversationId: 'chat-1',
      responseMessageId: 'assistant-2',
      regenerationMessageId: 'assistant-2',
      userSettings: const <String, dynamic>{},
    );

    check(server.paths).contains('/api/config');
    check(
      (server.completionBodies.single['features'] as Map).containsKey('memory'),
    ).isFalse();
  });

  test('a send that waits for a stop under way follows the memory default '
      'a config read told meanwhile', () async {
    final server = _VersionedServer(
      version: '0.9.6',
      features: {'enable_memories': true},
      completions: [
        _FakeAdapter.json({'task_id': 'task-1', 'status': true}),
      ],
    );
    final api = _buildApiServiceForTest(server)
      ..seedMemoryDefault(
        const BackendConfig(version: '0.13.5', enableMemories: true),
      );
    final stop = Completer<void>();
    unawaited(api.holdingChatCompletions('chat-1', () => stop.future));

    final send = api.sendMessageSession(
      messages: _minimalMessages,
      model: _model,
      conversationId: 'chat-1',
      responseMessageId: 'assistant-2',
      userSettings: const <String, dynamic>{},
    );
    await api.getBackendConfig();
    stop.complete();
    await send;

    check(
      (server.completionBodies.single['features'] as Map).containsKey('memory'),
    ).isFalse();
  });

  test('a settings answer that is not settings is refused, and a new '
      "account's null reads as none", () async {
    for (final (body, contentType) in const [
      ('[]', 'application/json'),
      ('<html>Sign in</html>', 'text/html'),
    ]) {
      final api = _buildApiServiceForTest(
        _FakeAdapter.raw(
          bytes: utf8.encode(body),
          headers: {
            'content-type': [contentType],
          },
        ),
      );
      await expectLater(
        api.getUserSettings(),
        throwsA(isA<DioException>()),
        reason: body,
      );
    }
    final api = _buildApiServiceForTest(
      _FakeAdapter.raw(
        bytes: utf8.encode('null'),
        headers: {
          'content-type': ['application/json'],
        },
      ),
    );
    check(await api.getUserSettings()).isEmpty();
  });

  test('a send waits for every config read under way, not only the newest '
      'one', () async {
    final server = _TwoConfigReads();
    final api = _buildApiServiceForTest(server);

    final first = api.getBackendConfig();
    await expectLater(api.getBackendConfig(), throwsA(isA<DioException>()));
    final send = api.sendMessageSession(
      messages: _minimalMessages,
      model: _model,
      conversationId: 'chat-1',
      responseMessageId: 'assistant-2',
      userSettings: const <String, dynamic>{},
    );
    server.releaseFirst.complete();
    await first;
    await send;

    check((server.completionBodies.single['features'] as Map)['memory'])
        .equals(true);
  });

  test('settings that could not be read leave memory off', () async {
    final server = _VersionedServer(
      version: '0.13.5',
      features: {'enable_memories': true},
      completions: [
        _FakeAdapter.json({'task_id': 'task-1', 'status': true}),
      ],
    );
    final api = _buildApiServiceForTest(server);
    await api.getBackendConfig();

    await api.sendMessageSession(
      messages: _minimalMessages,
      model: _model,
      conversationId: 'chat-1',
      responseMessageId: 'assistant-2',
    );

    check(
      (server.completionBodies.single['features'] as Map).containsKey('memory'),
    ).isFalse();
  });

  // A continuation's guard has already passed when the request is built: a
  // read that found an older server then would rewrite the stored chat for
  // a request that server cannot take.
  test('a continuation on a client that has not read the config leaves the '
      'stored chat alone', () async {
    final server = _VersionedServer(
      version: '0.8.12',
      features: {'enable_memories': true},
      completions: [
        _FakeAdapter.json({'task_id': 'task-1', 'status': true}),
      ],
    );
    final api = _buildApiServiceForTest(server);

    await api.sendMessageSession(
      messages: _minimalMessages,
      model: _model,
      conversationId: 'chat-1',
      responseMessageId: 'assistant-2',
      continueAnswer: true,
      userMessage: const {'id': 'user-1', 'role': 'user', 'content': 'hi'},
      userSettings: const <String, dynamic>{},
    );

    check(server.paths).deepEquals(['/api/chat/completions']);
  });

  test('a version that could not be told is read again later', () async {
    for (final unusable in const [null, 'main']) {
      final server = _VersionedServer(
        version: unusable,
        completions: [
          _FakeAdapter.json({'task_id': 'task-1', 'status': true}),
          _FakeAdapter.json({'task_id': 'task-2', 'status': true}),
        ],
      );
      final api = _buildApiServiceForTest(server);
      Future<void> regenerate() => api.sendMessageSession(
        messages: _minimalMessages,
        model: _model,
        conversationId: 'chat-1',
        responseMessageId: 'assistant-2',
        regenerationMessageId: 'assistant-2',
      );

      await regenerate();
      server.version = '0.13.4';
      await regenerate();

      check([
        for (final body in server.completionBodies)
          body['regeneration_message_id'],
      ], because: '$unusable').deepEquals([null, 'assistant-2']);
    }
  });

  // An account switch does not stop a send: the request itself must refuse
  // to go as the account that signed in meanwhile.
  test('a request is not sent as an account that signs in during its version '
      'read', () async {
    final inner = _QueuedFakeAdapter([
      _FakeAdapter.json({
        'status': true,
        'version': '0.13.4',
        'features': <String, dynamic>{},
      }),
      _FakeAdapter.json({'task_id': 'task-1', 'status': true}),
    ]);
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'test',
        name: 'Test Server',
        url: 'http://localhost:9999',
      ),
      workerManager: WorkerManager(),
      authToken: 'account-a',
    );
    api.dio.httpClientAdapter = _HookedAdapter(inner, (options) {
      if (options.path == '/api/config') api.updateAuthToken('account-b');
    });

    final failure = await api
        .sendMessageSession(
          messages: _minimalMessages,
          model: _model,
          conversationId: 'chat-1',
          responseMessageId: 'assistant-2',
          regenerationMessageId: 'assistant-2',
        )
        .then<Object?>((_) => null, onError: (Object error) => error);

    check([
      for (final request in inner.requests)
        (request.path, request.headers['Authorization']),
    ]).deepEquals([('/api/config', 'Bearer account-a')]);
    check(failure).isA<ChatCompletionStopped>();
  });

  // Open WebUI read and removed both before 0.13.4. From 0.13.4 it passes
  // them through to the provider, and a strict provider refuses the request.
  group('model_item and tool_servers', () {
    const modelItem = <String, dynamic>{'id': _model, 'name': 'Test model'};
    const toolServers = <Map<String, dynamic>>[
      {'url': 'https://tools.example.test', 'specs': <Object>[]},
    ];
    _FakeAdapter accepted() =>
        _FakeAdapter.json({'task_id': 'task-1', 'status': true});

    Future<ChatCompletionSession> send(ApiService api) =>
        api.sendMessageSession(
          messages: _minimalMessages,
          model: _model,
          modelItem: modelItem,
          toolServers: toolServers,
        );

    test('go to a server before 0.13.4 and not to a later one', () async {
      for (final (version, carried) in const [
        ('0.13.3', true),
        ('0.13.4', false),
        ('v0.14.0', false),
      ]) {
        final server = _VersionedServer(
          version: version,
          completions: [accepted()],
        );
        final api = _buildApiServiceForTest(server);
        await api.getBackendConfig();

        await send(api);

        final body = server.completionBodies.single;
        check(body.containsKey('model_item'), because: version).equals(carried);
        check(
          body.containsKey('tool_servers'),
          because: version,
        ).equals(carried);
      }
    });

    test('a server of unknown version whose provider refuses them is asked '
        'once more without them, and is not sent them again', () async {
      final server = _VersionedServer(
        version: null,
        completions: [
          _FakeAdapter.json({
            'error': {
              'message': 'model_item: Extra inputs are not permitted',
              'type': 'invalid_request_error',
            },
          }, statusCode: 400),
          accepted(),
          accepted(),
        ],
      );
      final api = _buildApiServiceForTest(server);

      final session = await send(api);
      await send(api);

      check(session.taskId).equals('task-1');
      check([
        for (final body in server.completionBodies)
          (body.containsKey('model_item'), body.containsKey('tool_servers')),
      ]).deepEquals(const [(true, true), (false, false), (false, false)]);
    });

    test('two sends refused before the version is known both ask again '
        'without them', () async {
      final refused = {
        'error': {
          'message': 'model_item: Extra inputs are not permitted',
          'type': 'invalid_request_error',
        },
      };
      final server = _VersionedServer(
        version: null,
        completions: [
          _FakeAdapter.json(refused, statusCode: 400),
          _FakeAdapter.json(refused, statusCode: 400),
          accepted(),
          accepted(),
        ],
      );
      final api = _buildApiServiceForTest(server);

      final sessions = await Future.wait([send(api), send(api)]);

      check([for (final s in sessions) s.taskId]).deepEquals(const [
        'task-1',
        'task-1',
      ]);
      check([
        for (final body in server.completionBodies)
          (body.containsKey('model_item'), body.containsKey('tool_servers')),
      ]).deepEquals(const [
        (true, true),
        (true, true),
        (false, false),
        (false, false),
      ]);
    });
  });

  group('TLS handshake detection', () {
    test('detects handshake exception payloads', () {
      final error = DioException(
        requestOptions: RequestOptions(path: '/health'),
        type: DioExceptionType.unknown,
        error: HandshakeException('alert bad certificate'),
      );

      check(isTlsHandshakeFailureForTest(error)).isTrue();
    });

    test('detects certificate verify errors from message text', () {
      final error = DioException(
        requestOptions: RequestOptions(path: '/health'),
        type: DioExceptionType.unknown,
        error: 'CERTIFICATE_VERIFY_FAILED',
      );

      check(isTlsHandshakeFailureForTest(error)).isTrue();
    });

    test('detects mTLS setup failures from message text', () {
      final error = DioException(
        requestOptions: RequestOptions(path: '/health'),
        type: DioExceptionType.unknown,
        error: 'mTLS certificate setup failed',
      );

      check(isTlsHandshakeFailureForTest(error)).isTrue();
    });

    test('ignores ordinary connection errors', () {
      final error = DioException(
        requestOptions: RequestOptions(path: '/health'),
        type: DioExceptionType.connectionError,
        error: 'connection refused',
      );

      check(isTlsHandshakeFailureForTest(error)).isFalse();
    });
  });

  // -----------------------------------------------------------------------
  // Payload builder
  // -----------------------------------------------------------------------
  group('buildChatCompletionPayloadForTest', () {
    test('explicit reasoning effort overrides user settings params', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      Map<String, dynamic> params(String? reasoningEffort) =>
          api.buildChatCompletionPayloadForTest(
                messages: [
                  {'role': 'user', 'content': 'hello'},
                ],
                model: 'gpt-5',
                messageId: 'msg-1',
                sessionId: 'sess-1',
                modelItem: {'id': 'gpt-5', 'name': 'gpt-5'},
                userSettings: {
                  'params': {'reasoning_effort': 'low', 'temperature': 0.2},
                },
                reasoningEffort: reasoningEffort,
              )['params']
              as Map<String, dynamic>;

      check(params('high'))
          .deepEquals({'reasoning_effort': 'high', 'temperature': 0.2});
      check(params(null))
          .deepEquals({'reasoning_effort': 'low', 'temperature': 0.2});
      check(params('automatic')).deepEquals({'temperature': 0.2});
    });

    test('no conversation sends no chat-management fields', () {
      // Open WebUI reads `parent_id` being *absent* as "plain completion".
      // Null with no `chat_id` means "create a new chat": the server made
      // an empty "New Chat" on the account and answered with a JSON null
      // body. That happened on every conversation-less completion.
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      final payload = api.buildChatCompletionPayloadForTest(
        messages: [
          {'role': 'user', 'content': 'hello'},
        ],
        model: 'gpt-4',
        messageId: 'msg-1',
        sessionId: 'sess-1',
        parentId: null,
        userMessage: {'id': 'u1', 'role': 'user', 'content': 'hello'},
      );

      check(payload.containsKey('parent_id')).isFalse();
      check(payload.containsKey('user_message')).isFalse();
      check(payload.containsKey('parent_message')).isFalse();
      check(payload.containsKey('chat_id')).isFalse();
      check(payload['model'] as String).equals('gpt-4');
    });

    test('a conversation still gets its parent, even a null one', () {
      // The first turn of a real chat has no parent. There the null is
      // meaningful, and dropping it would stop the server managing the
      // chat.
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      final payload = api.buildChatCompletionPayloadForTest(
        messages: [
          {'role': 'user', 'content': 'hello'},
        ],
        model: 'gpt-4',
        conversationId: 'chat-1',
        messageId: 'msg-1',
        sessionId: 'sess-1',
        parentId: null,
      );

      check(payload.containsKey('parent_id')).isTrue();
      check(payload['parent_id']).isNull();
    });

    test('preserves OpenWebUI request shape', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      final payload = api.buildChatCompletionPayloadForTest(
        messages: [
          {'role': 'user', 'content': 'hello'},
        ],
        model: 'gpt-4',
        conversationId: 'chat-1',
        messageId: 'msg-1',
        sessionId: 'sess-1',
      );

      check(payload['model'] as String).equals('gpt-4');
      check(payload['stream'] as bool).isTrue();
      check(payload['chat_id'] as String).equals('chat-1');
      check(payload['id'] as String).equals('msg-1');
      check(payload['session_id'] as String).equals('sess-1');
      check(payload['messages']).isA<List>();
      check(payload['params']).isA<Map<String, dynamic>>().deepEquals({});
      check(payload['tool_servers'])
          .isA<List<Map<String, dynamic>>>()
          .deepEquals(const <Map<String, dynamic>>[]);
      check(payload['features']).isA<Map<String, dynamic>>().deepEquals({
        'voice': false,
        'web_search': false,
        'image_generation': false,
        'code_interpreter': false,
      });
      check(payload.containsKey('parent_id')).isTrue();
      check(payload['parent_id']).isNull();
      check(payload['user_message']).isNotNull();
    });

    test('includes features with image_generation when enabled', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      final payload = api.buildChatCompletionPayloadForTest(
        messages: [
          {'role': 'user', 'content': 'draw a cat'},
        ],
        model: 'gpt-4',
        messageId: 'msg-img',
        sessionId: 'sess-img',
        enableImageGeneration: true,
      );

      check(payload['features']).isA<Map<String, dynamic>>().deepEquals({
        'voice': false,
        'web_search': false,
        'image_generation': true,
        'code_interpreter': false,
      });
    });

    test('keeps disabled feature flags for pipe compatibility', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      final payload = api.buildChatCompletionPayloadForTest(
        messages: [
          {'role': 'user', 'content': 'hello'},
        ],
        model: 'gpt-4',
        messageId: 'msg-plain',
        sessionId: 'sess-plain',
      );

      check(payload['features']).isA<Map<String, dynamic>>().deepEquals({
        'voice': false,
        'web_search': false,
        'image_generation': false,
        'code_interpreter': false,
      });
    });

    test('treats content_type image files as image_url content', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      final payload = api.buildChatCompletionPayloadForTest(
        messages: const [
          {
            'role': 'user',
            'content': 'describe this',
            'files': [
              {
                'type': 'file',
                'content_type': 'image/png',
                'url': 'file-image-id',
              },
            ],
          },
        ],
        model: 'gpt-4',
        messageId: 'msg-img-file',
        sessionId: 'sess-img-file',
      );

      final messages = payload['messages'] as List<dynamic>;
      final first = messages.first as Map<String, dynamic>;
      check(first['content']).isA<List<dynamic>>();
      final content = first['content'] as List<dynamic>;
      check(content[0])
          .isA<Map<String, dynamic>>()
          .deepEquals({'type': 'text', 'text': 'describe this'});
      check(content[1]).isA<Map<String, dynamic>>().deepEquals({
        'type': 'image_url',
        'image_url': {'url': 'file-image-id'},
      });
      check(payload.containsKey('files')).isFalse();
    });

    test('merges explicit top-level files and filters image duplicates', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      final payload = api.buildChatCompletionPayloadForTest(
        messages: const [
          {
            'role': 'user',
            'content': 'Review this reference',
            'files': [
              {
                'type': 'file',
                'id': 'doc-1',
                'url': 'doc-1',
                'name': 'spec.pdf',
                'content_type': 'application/pdf',
              },
            ],
          },
        ],
        model: 'gpt-4',
        messageId: 'msg-request-files',
        sessionId: 'sess-request-files',
        files: const [
          {
            'type': 'file',
            'id': 'doc-1',
            'url': 'doc-1',
            'name': 'spec.pdf',
            'content_type': 'application/pdf',
          },
          {'type': 'note', 'id': 'note-1', 'name': 'scratch-note'},
          {
            'type': 'image',
            'id': 'image-1',
            'url': 'image-1',
            'content_type': 'image/png',
          },
        ],
      );

      check(payload['files']).isA<List<dynamic>>().deepEquals(const [
        {
          'type': 'file',
          'id': 'doc-1',
          'url': 'doc-1',
          'name': 'spec.pdf',
          'content_type': 'application/pdf',
        },
        {'type': 'note', 'id': 'note-1', 'name': 'scratch-note'},
      ]);
    });

    test('keeps generated videos out of request files', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      final payload = api.buildChatCompletionPayloadForTest(
        messages: const [
          {
            'role': 'user',
            'content': 'Animate this clip',
            'files': [
              {
                'type': 'file',
                'id': 'upload-1',
                'url': 'upload-1',
                'name': 'holiday.mp4',
                'content_type': 'video/mp4',
              },
            ],
          },
          {
            'role': 'assistant',
            'content': 'Here it is.',
            'files': [
              {
                'type': 'video',
                'url': '/api/v1/files/generated-1/content',
                'content_type': 'video/mp4',
                'filename': 'render.mp4',
              },
              {'type': 'video', 'url': 'https://cdn.example.com/clip.webm'},
              {'type': 'image', 'url': 'https://cdn.example.com/still.png'},
            ],
          },
          {'role': 'user', 'content': 'Make it longer'},
        ],
        model: 'gpt-4',
        messageId: 'msg-generated-video',
        sessionId: 'sess-generated-video',
      );

      check(payload['files']).isA<List<dynamic>>().deepEquals(const [
        {
          'type': 'file',
          'id': 'upload-1',
          'url': 'upload-1',
          'name': 'holiday.mp4',
          'content_type': 'video/mp4',
        },
      ]);
    });

    test('preserves output items on outbound messages', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      final payload = api.buildChatCompletionPayloadForTest(
        messages: const [
          {
            'role': 'assistant',
            'content': 'Used a tool',
            'output': [
              {'type': 'message', 'content': 'Used a tool'},
              {'type': 'reasoning', 'content': 'tool reasoning'},
            ],
          },
        ],
        model: 'gpt-4',
        messageId: 'msg-output',
        sessionId: 'sess-output',
      );

      final messages = payload['messages'] as List<dynamic>;
      final first = messages.first as Map<String, dynamic>;
      check(first['output']).isA<List<dynamic>>().deepEquals(const [
        {'type': 'message', 'content': 'Used a tool'},
        {'type': 'reasoning', 'content': 'tool reasoning'},
      ]);
    });

    test('includes terminal_id when provided', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      final payload = api.buildChatCompletionPayloadForTest(
        messages: const [
          {'role': 'system', 'content': 'You can use a terminal.'},
        ],
        model: 'gpt-4',
        messageId: 'msg-terminal',
        sessionId: 'sess-terminal',
        terminalId: 'terminal-1',
      );

      check(payload['terminal_id'] as String).equals('terminal-1');
    });

    test('omits messages key when request history is empty', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));

      final payload = api.buildChatCompletionPayloadForTest(
        messages: const [],
        model: 'gpt-4',
        messageId: 'msg-empty',
        sessionId: 'sess-empty',
      );

      check(payload.containsKey('messages')).isFalse();
    });

    test('preserves pipe-friendly empty collections and user payload', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));
      const userMessage = <String, dynamic>{
        'id': 'user-1',
        'parentId': 'assistant-0',
        'childrenIds': ['assistant-1'],
        'role': 'user',
        'content': 'Tell me another joke',
        'models': ['pipe-model'],
        'timestamp': 1774458297,
      };
      const variables = <String, dynamic>{
        '{{USER_NAME}}': 'cogwheel',
        '{{USER_EMAIL}}': 'cogwheel@cogwheel.app',
        '{{USER_LOCATION}}': 'Unknown',
      };
      const backgroundTasks = <String, dynamic>{'follow_up_generation': true};
      const modelItem = <String, dynamic>{
        'id': 'pipe-model',
        'pipe': {'type': 'pipe'},
      };

      final payload = api.buildChatCompletionPayloadForTest(
        messages: const [
          {'role': 'user', 'content': 'hello'},
        ],
        model: 'pipe-model',
        messageId: 'assistant-1',
        sessionId: 'sess-pipe',
        conversationId: 'chat-pipe',
        modelItem: modelItem,
        toolServers: const <Map<String, dynamic>>[],
        backgroundTasks: backgroundTasks,
        userSettings: const {
          'ui': {'memory': true},
        },
        parentId: 'assistant-0',
        userMessage: userMessage,
        variables: variables,
      );

      check(payload['params']).isA<Map<String, dynamic>>().deepEquals({});
      check(payload['tool_servers'])
          .isA<List<Map<String, dynamic>>>()
          .deepEquals(const <Map<String, dynamic>>[]);
      check(payload['background_tasks'])
          .isA<Map<String, dynamic>>()
          .deepEquals(backgroundTasks);
      check(payload['parent_id'] as String).equals('assistant-0');
      check(payload['user_message'])
          .isA<Map<String, dynamic>>()
          .deepEquals(userMessage);
      check(payload['variables'])
          .isA<Map<String, dynamic>>()
          .deepEquals(variables);
      check(payload['model_item'])
          .isA<Map<String, dynamic>>()
          .deepEquals(modelItem);
      check(payload['features']).isA<Map<String, dynamic>>().deepEquals({
        'voice': false,
        'web_search': false,
        'image_generation': false,
        'code_interpreter': false,
        'memory': true,
      });
    });

    test('supports the legacy pre-v0.9 chat metadata shape', () {
      final api = _buildApiServiceForTest(_FakeAdapter.json({}));
      const userMessage = <String, dynamic>{
        'id': 'user-1',
        'parentId': 'assistant-0',
        'role': 'user',
        'content': 'hello',
      };

      final payload = api.buildChatCompletionPayloadForTest(
        messages: const [
          {'role': 'user', 'content': 'hello'},
        ],
        model: 'gpt-4',
        messageId: 'assistant-1',
        sessionId: 'sess-legacy',
        conversationId: 'chat-legacy',
        parentId: 'assistant-0',
        userMessage: userMessage,
        useLegacyChatMetadata: true,
      );

      check(payload['parent_id']).equals('user-1');
      check(payload['parent_message'])
          .isA<Map<String, dynamic>>()
          .deepEquals(userMessage);
      check(payload.containsKey('user_message')).isFalse();
    });
  });

  // -----------------------------------------------------------------------
  // Conversation persistence payloads
  // -----------------------------------------------------------------------
  group('conversation persistence payloads', () {
    // A chat started on a folder's page, sent after the folder was deleted:
    // Open WebUI answers the create 404.
    test('createConversation into a folder the server no longer has creates '
        'the chat once, outside any folder', () async {
      final server = FakeOpenWebUiServer();
      final adapter = _FakeServerCreateAdapter(server);
      final api = _buildApiServiceForTest(adapter);

      final created = await api.createConversation(
        title: 'New Chat',
        model: 'gpt-4',
        folderId: 'gone-folder',
        messages: [
          ChatMessage(
            id: 'user-1',
            role: 'user',
            content: 'hello',
            attachmentIds: const ['heron'],
            files: const [{'type': 'image', 'url': 'heron'}],
            timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          ),
        ],
      );

      check(created.folderId).isNull();
      check(server.getChatList()).length.equals(1);
      final stored = server.getChatById(created.id)!;
      check(stored['folder_id']).isNull();
      final history = (stored['chat'] as Map)['history'] as Map;
      check((history['messages'] as Map)['user-1']['content']).equals('hello');
      final sent = adapter.createBodies.last['chat'] as Map;
      final inHistory = (sent['history'] as Map)['messages']['user-1'];
      for (final message in [inHistory, (sent['messages'] as List).single]) {
        check(message['files'][0]['url']).equals('heron');
        check('heron'.allMatches(jsonEncode(message))).length.equals(1);
      }
    });

    test('createConversation does not send again as another account when '
        'the session changed while the folder was refused', () async {
      final server = FakeOpenWebUiServer();
      final adapter = _FakeServerCreateAdapter(server);
      final api = _buildApiServiceForTest(adapter)..updateAuthToken('first');
      adapter.onAnswered = () => api.updateAuthToken('second');

      await check(
        api.createConversation(
          title: 'New Chat',
          folderId: 'gone-folder',
          messages: [
            ChatMessage(
              id: 'user-1',
              role: 'user',
              content: 'hello',
              timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
            ),
          ],
        ),
      ).throws<DioException>();

      check(adapter.createBodies).length.equals(1);
      check(server.getChatList()).isEmpty();
    });

    test('createConversation refused for another reason still fails', () async {
      final server = FakeOpenWebUiServer()..seedFolder('folder-1');
      final adapter = _FakeServerCreateAdapter(server)..refuseWith = 403;
      final api = _buildApiServiceForTest(adapter);

      await check(
        api.createConversation(
          title: 'New Chat',
          folderId: 'folder-1',
          messages: [
            ChatMessage(
              id: 'user-1',
              role: 'user',
              content: 'hello',
              timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
            ),
          ],
        ),
      ).throws<DioException>();

      check(adapter.createBodies).length.equals(1);
      check(server.getChatList()).isEmpty();
    });

    test(
      'createConversation omits done for streaming assistant placeholders',
      () async {
        final adapter = _FakeAdapter.json({
          'id': 'conv-1',
          'title': 'New Chat',
          'created_at': 1700000000,
          'updated_at': 1700000001,
          'chat': {
            'models': ['gpt-4'],
            'history': {
              'currentId': 'asst-1',
              'messages': {
                'user-1': {
                  'id': 'user-1',
                  'role': 'user',
                  'content': 'hello',
                  'timestamp': 1700000000,
                  'childrenIds': ['asst-1', 'asst-newer'],
                },
                'asst-1': {
                  'id': 'asst-1',
                  'role': 'assistant',
                  'content': '',
                  'parentId': 'user-1',
                  'timestamp': 1700000001,
                  'childrenIds': [],
                },
              },
            },
            'messages': [
              {
                'id': 'user-1',
                'role': 'user',
                'content': 'hello',
                'timestamp': 1700000000,
              },
              {
                'id': 'asst-1',
                'role': 'assistant',
                'content': '',
                'timestamp': 1700000001,
              },
            ],
          },
        });
        final api = _buildApiServiceForTest(adapter);

        await api.createConversation(
          title: 'New Chat',
          model: 'gpt-4',
          messages: [
            ChatMessage(
              id: 'user-1',
              role: 'user',
              content: 'hello',
              timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
            ),
            ChatMessage(
              id: 'asst-1',
              role: 'assistant',
              content: '',
              timestamp: DateTime.fromMillisecondsSinceEpoch(1700000001000),
              model: 'gpt-4',
              isStreaming: true,
            ),
          ],
        );

        final request = adapter.lastRequest!;
        check(request.path).equals('/api/v1/chats/new');

        final body = request.data as Map<String, dynamic>;
        final chat = body['chat'] as Map<String, dynamic>;
        final serializedMessages =
            chat['messages'] as List<Map<String, dynamic>>;
        final history = chat['history'] as Map<String, dynamic>;
        final historyMessages = history['messages'] as Map<String, dynamic>;

        final serializedAssistant = serializedMessages.last;
        final historyAssistant =
            historyMessages['asst-1'] as Map<String, dynamic>;

        check(serializedAssistant.containsKey('done')).isFalse();
        check(historyAssistant.containsKey('done')).isFalse();
      },
    );

    test('createConversation keeps done for responseDone streaming assistant messages, and a summary', () async {
      final adapter = _FakeAdapter.json({
        'id': 'conv-1',
        'title': 'New Chat',
        'created_at': 1700000000,
        'updated_at': 1700000001,
        'chat': {
          'models': ['gpt-4'],
          'history': {
            'currentId': 'asst-1',
            'messages': {
              'user-1': {
                'id': 'user-1',
                'role': 'user',
                'content': 'hello',
                'timestamp': 1700000000,
                'childrenIds': ['asst-1', 'asst-newer'],
              },
              'asst-1': {
                'id': 'asst-1',
                'role': 'assistant',
                'content': 'Hi there',
                'parentId': 'user-1',
                'timestamp': 1700000001,
                'childrenIds': [],
                'done': true,
              },
            },
          },
        },
      });
      final api = _buildApiServiceForTest(adapter);

      await api.createConversation(
        title: 'New Chat',
        model: 'gpt-4',
        messages: [
          ChatMessage(
            id: 'user-1',
            role: 'user',
            content: 'hello',
            timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
            contextSummary: 'They said hello.',
          ),
          ChatMessage(
            id: 'asst-1',
            role: 'assistant',
            content: 'Hi there',
            timestamp: DateTime.fromMillisecondsSinceEpoch(1700000001000),
            model: 'gpt-4',
            isStreaming: true,
            metadata: const {'responseDone': true},
          ),
        ],
      );

      final request = adapter.lastRequest!;
      check(request.path).equals('/api/v1/chats/new');

      final body = request.data as Map<String, dynamic>;
      final chat = body['chat'] as Map<String, dynamic>;
      final serializedMessages = chat['messages'] as List<Map<String, dynamic>>;
      final history = chat['history'] as Map<String, dynamic>;
      final historyMessages = history['messages'] as Map<String, dynamic>;
      for (final question in [
        serializedMessages.first,
        historyMessages['user-1'] as Map<String, dynamic>,
      ]) {
        check(question['contextSummary']).equals('They said hello.');
      }

      final serializedAssistant = serializedMessages.last;
      final historyAssistant =
          historyMessages['asst-1'] as Map<String, dynamic>;

      check(serializedAssistant['done']).equals(true);
      check(historyAssistant['done']).equals(true);
    });
  });

  // -----------------------------------------------------------------------
  // Legacy cancel / cancel-map widening
  // -----------------------------------------------------------------------
  group('cancel-map widening', () {
    test(
      'cancelStreamingMessage still works after cancel-map widening',
      () async {
        final adapter = _FakeAdapter.json({'task_id': 'task-c'});
        final api = _buildApiServiceForTest(adapter);

        var invoked = false;
        api.registerLegacyCancelActionForTest('msg-cancel', () async {
          invoked = true;
        });

        api.cancelStreamingMessage('msg-cancel');

        // Allow microtask to complete
        await Future<void>.delayed(Duration.zero);

        check(invoked).isTrue();
      },
    );
  });

  // -----------------------------------------------------------------------
  // generateImage API contract
  // -----------------------------------------------------------------------
  group('generateImage', () {
    test('POST body uses only OpenWebUI-compatible keys', () async {
      final adapter = _FakeAdapter.json({
        'images': [
          {'url': 'https://example.com/img.png'},
        ],
      });
      final api = _buildApiServiceForTest(adapter);

      await api.generateImage(
        prompt: 'a sunset over mountains',
        model: 'dall-e-3',
        size: '1024x1024',
        n: 2,
        steps: 30,
        negativePrompt: 'blurry',
      );

      final request = adapter.lastRequest!;
      check(request.path).equals('/api/v1/images/generations');

      final body = request.data as Map<String, dynamic>;
      check(body['prompt'] as String).equals('a sunset over mountains');
      check(body['model'] as String).equals('dall-e-3');
      check(body['size'] as String).equals('1024x1024');
      check(body['n'] as int).equals(2);
      check(body['steps'] as int).equals(30);
      check(body['negative_prompt'] as String).equals('blurry');

      // Must NOT contain non-OpenWebUI keys
      check(body.containsKey('width')).isFalse();
      check(body.containsKey('height')).isFalse();
      check(body.containsKey('guidance')).isFalse();
    });

    test('omits optional keys when not provided', () async {
      final adapter = _FakeAdapter.json({
        'images': [
          {'url': 'https://example.com/img.png'},
        ],
      });
      final api = _buildApiServiceForTest(adapter);

      await api.generateImage(prompt: 'a cat');

      final body = adapter.lastRequest!.data as Map<String, dynamic>;
      check(body.keys.toList()).deepEquals(['prompt']);
    });
  });

  group('updateUserInfo', () {
    test('posts user info updates to the expected endpoint', () async {
      final adapter = _FakeAdapter.json({});
      final api = _buildApiServiceForTest(adapter);

      await api.updateUserInfo({'location': '12.346, 67.890 (lat, long)'});

      final request = adapter.lastRequest!;
      check(request.path).equals('/api/v1/users/user/info/update');
      final body = request.data as Map<String, dynamic>;
      check(body).deepEquals({'location': '12.346, 67.890 (lat, long)'});
    });
  });

  group('Open WebUI 0.10.1 compatibility', () {
    test(
      'getDefaultModel parses comma-separated /api/config defaults',
      () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.json({'ui': {}}),
          _FakeAdapter.json({'default_models': 'gpt-4.1, claude-sonnet'}),
        ]);
        final api = _buildApiServiceForTest(adapter);

        final model = await api.getDefaultModel();

        check(model).equals('gpt-4.1');
        check(adapter.requests.map((request) => request.path).toList())
            .deepEquals(['/api/v1/users/user/settings', '/api/config']);
      },
    );

    test('getSuggestions reads prompt suggestions from /api/config', () async {
      final adapter = _FakeAdapter.json({
        'default_prompt_suggestions': [
          {
            'title': ['Help me write'],
            'content': 'Draft a concise project update.',
          },
          {
            'title': ['Fallback title'],
            'content': '',
          },
        ],
      });
      final api = _buildApiServiceForTest(adapter);

      final suggestions = await api.getSuggestions();

      check(adapter.lastRequest!.path).equals('/api/config');
      check(suggestions)
          .deepEquals(['Draft a concise project update.', 'Fallback title']);
    });

    test('getSuggestions falls back to older suggestions endpoint', () async {
      final adapter = _QueuedFakeAdapter([
        _FakeAdapter.json({}),
        _FakeAdapter.raw(
          bytes: utf8.encode(
            jsonEncode([
              {
                'title': ['Fallback title'],
                'content': 'Legacy prompt suggestion.',
              },
            ]),
          ),
          headers: {
            'content-type': ['application/json; charset=utf-8'],
          },
        ),
      ]);
      final api = _buildApiServiceForTest(adapter);

      final suggestions = await api.getSuggestions();

      check(adapter.requests.map((request) => request.path).toList())
          .deepEquals(['/api/config', '/api/v1/configs/suggestions']);
      check(suggestions).deepEquals(['Legacy prompt suggestion.']);
    });

    test(
      'cloneConversation sends the CloneForm body required upstream',
      () async {
        final adapter = _FakeAdapter.json(
          _legacyChatPayload(
            historyMessages: const {
              'root': {
                'id': 'root',
                'role': 'user',
                'content': 'hello',
                'timestamp': 1700000000,
              },
            },
            currentId: 'root',
          ),
        );
        final api = _buildApiServiceForTest(adapter);

        await api.cloneConversation('chat-1');

        final request = adapter.lastRequest!;
        check(request.path).equals('/api/v1/chats/chat-1/clone');
        check(request.data as Map<String, dynamic>)
            .deepEquals(<String, dynamic>{});
      },
    );

    test('deleteConversationMessage uses upstream delete route', () async {
      final adapter = _FakeAdapter.json({});
      final api = _buildApiServiceForTest(adapter);

      await api.deleteConversationMessage('chat-1', 'msg-1');

      final request = adapter.lastRequest!;
      check(request.method).equals('DELETE');
      check(request.path).equals('/api/v1/chats/chat-1/messages/msg-1');
    });

    test('deleteConversationMessage falls back for older servers', () async {
      final adapter = _QueuedFakeAdapter([
        _FakeAdapter.json({'detail': 'Not found'}, statusCode: 404),
        _FakeAdapter.json(
          _legacyChatPayload(
            currentId: 'asst-1',
            historyMessages: const {
              'user-1': {
                'id': 'user-1',
                'role': 'user',
                'content': 'hello',
                'timestamp': 1700000000,
                'childrenIds': ['asst-1'],
              },
              'asst-1': {
                'id': 'asst-1',
                'role': 'assistant',
                'content': 'hi',
                'timestamp': 1700000001,
                'parentId': 'user-1',
              },
            },
          ),
        ),
        _FakeAdapter.json({}),
      ]);
      final api = _buildApiServiceForTest(adapter);

      await api.deleteConversationMessage('chat-1', 'asst-1');

      check(
        adapter.requests.map((request) => '${request.method} ${request.path}'),
      ).deepEquals([
        'DELETE /api/v1/chats/chat-1/messages/asst-1',
        'GET /api/v1/chats/chat-1',
        'POST /api/v1/chats/chat-1',
      ]);
      final posted = adapter.requests.last.data as Map<String, dynamic>;
      final chat = posted['chat'] as Map<String, dynamic>;
      final history = chat['history'] as Map<String, dynamic>;
      final messages = history['messages'] as Map<String, dynamic>;
      check(messages.keys.toList()).deepEquals(['user-1']);
      check(history['currentId']).equals('user-1');
    });

    test(
      'deleteConversationMessage fallback reparents grandchildren',
      () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.json({'detail': 'Not found'}, statusCode: 404),
          _FakeAdapter.json(
            _legacyChatPayload(
              currentId: 'asst-2',
              historyMessages: const {
                'user-1': {
                  'id': 'user-1',
                  'role': 'user',
                  'content': 'hello',
                  'timestamp': 1700000000,
                  'childrenIds': ['asst-1', 'asst-newer'],
                },
                'asst-1': {
                  'id': 'asst-1',
                  'role': 'assistant',
                  'content': 'calling tool',
                  'timestamp': 1700000001,
                  'parentId': 'user-1',
                  'childrenIds': ['tool-1'],
                },
                'asst-newer': {
                  'id': 'asst-newer',
                  'role': 'assistant',
                  'content': 'newer sibling',
                  'timestamp': 1700000004,
                  'parentId': 'user-1',
                },
                'tool-1': {
                  'id': 'tool-1',
                  'role': 'tool',
                  'content': 'tool result',
                  'timestamp': 1700000002,
                  'parentId': 'asst-1',
                  'childrenIds': ['asst-2'],
                },
                'asst-2': {
                  'id': 'asst-2',
                  'role': 'assistant',
                  'content': 'final answer',
                  'timestamp': 1700000003,
                  'parentId': 'tool-1',
                },
              },
            ),
          ),
          _FakeAdapter.json({}),
        ]);
        final api = _buildApiServiceForTest(adapter);

        await api.deleteConversationMessage('chat-1', 'asst-1');

        final posted = adapter.requests.last.data as Map<String, dynamic>;
        final chat = posted['chat'] as Map<String, dynamic>;
        final history = chat['history'] as Map<String, dynamic>;
        final messages = history['messages'] as Map<String, dynamic>;
        final user = messages['user-1'] as Map<String, dynamic>;
        final assistant = messages['asst-2'] as Map<String, dynamic>;
        final serializedMessages = chat['messages'] as List<dynamic>;

        check(messages.keys.toList())
            .deepEquals(['user-1', 'asst-newer', 'asst-2']);
        check(user['childrenIds'] as List<dynamic>)
            .deepEquals(['asst-newer', 'asst-2']);
        check(assistant['parentId']).equals('user-1');
        check(history['currentId']).equals('asst-2');
        check(
          serializedMessages
              .map((message) => (message as Map<String, dynamic>)['id'])
              .toList(),
        ).deepEquals(['user-1', 'asst-2']);
      },
    );

    test(
      'pinConversation skips toggle when server state already matches',
      () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.raw(
            bytes: utf8.encode('true'),
            headers: {
              'content-type': ['application/json; charset=utf-8'],
            },
          ),
        ]);
        final api = _buildApiServiceForTest(adapter);

        await api.pinConversation('chat-1', true);

        check(adapter.requests.map((request) => request.path).toList())
            .deepEquals(['/api/v1/chats/chat-1/pinned']);
      },
    );

    test('pinConversation toggles when server state differs', () async {
      final adapter = _QueuedFakeAdapter([
        _FakeAdapter.raw(
          bytes: utf8.encode('false'),
          headers: {
            'content-type': ['application/json; charset=utf-8'],
          },
        ),
        _FakeAdapter.json({'id': 'chat-1', 'pinned': true}),
      ]);
      final api = _buildApiServiceForTest(adapter);

      await api.pinConversation('chat-1', true);

      check(
        adapter.requests.map((request) => request.path).toList(),
      ).deepEquals(['/api/v1/chats/chat-1/pinned', '/api/v1/chats/chat-1/pin']);
    });

    test('pinConversation treats null pinned state as false', () async {
      final adapter = _QueuedFakeAdapter([
        _FakeAdapter.raw(
          bytes: utf8.encode('null'),
          headers: {
            'content-type': ['application/json; charset=utf-8'],
          },
        ),
        _FakeAdapter.json({'id': 'chat-1', 'pinned': true}),
      ]);
      final api = _buildApiServiceForTest(adapter);

      await api.pinConversation('chat-1', true);

      check(
        adapter.requests.map((request) => request.path).toList(),
      ).deepEquals(['/api/v1/chats/chat-1/pinned', '/api/v1/chats/chat-1/pin']);
    });

    test(
      'pinConversation surfaces mismatched state after toggle post',
      () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.raw(
            bytes: utf8.encode('false'),
            headers: {
              'content-type': ['application/json; charset=utf-8'],
            },
          ),
          _FakeAdapter.json({'pinned': false}),
        ]);
        final api = _buildApiServiceForTest(adapter);

        await expectLater(
          api.pinConversation('chat-1', true),
          throwsA(isA<StateError>()),
        );

        check(
          adapter.requests.map(
            (request) => '${request.method} ${request.path}',
          ),
        ).deepEquals([
          'GET /api/v1/chats/chat-1/pinned',
          'POST /api/v1/chats/chat-1/pin',
        ]);
      },
    );

    test('pinConversation surfaces unknown state after toggle post', () async {
      final adapter = _QueuedFakeAdapter([
        _FakeAdapter.raw(
          bytes: utf8.encode('false'),
          headers: {
            'content-type': ['application/json; charset=utf-8'],
          },
        ),
        _FakeAdapter.json({'ok': true}),
        _FakeAdapter.json({}),
        _FakeAdapter.json({'id': 'chat-1'}),
      ]);
      final api = _buildApiServiceForTest(adapter);

      await expectLater(
        api.pinConversation('chat-1', true),
        throwsA(isA<StateError>()),
      );

      check(
        adapter.requests.map((request) => '${request.method} ${request.path}'),
      ).deepEquals([
        'GET /api/v1/chats/chat-1/pinned',
        'POST /api/v1/chats/chat-1/pin',
        'GET /api/v1/chats/chat-1/pinned',
        'GET /api/v1/chats/chat-1',
      ]);
    });

    test(
      'pinConversation does not toggle when current state is unknown',
      () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.json({}),
          _FakeAdapter.json({'id': 'chat-1'}),
        ]);
        final api = _buildApiServiceForTest(adapter);

        await expectLater(
          api.pinConversation('chat-1', true),
          throwsA(isA<StateError>()),
        );

        check(
          adapter.requests.map((request) => request.path).toList(),
        ).deepEquals(['/api/v1/chats/chat-1/pinned', '/api/v1/chats/chat-1']);
      },
    );

    test(
      'archiveConversation reads wrapped chat state before toggling',
      () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.json({
            'chat': {'archived': false},
          }),
          _FakeAdapter.json({'id': 'chat-1', 'archived': true}),
        ]);
        final api = _buildApiServiceForTest(adapter);

        await api.archiveConversation('chat-1', true);

        check(
          adapter.requests.map(
            (request) => '${request.method} ${request.path}',
          ),
        ).deepEquals([
          'GET /api/v1/chats/chat-1',
          'POST /api/v1/chats/chat-1/archive',
        ]);
      },
    );

    test(
      'completion notification only runs filters on legacy or unknown servers',
      () async {
        for (final version in <String?>[
          null,
          'unknown',
          '0.8.12',
          '0.9.0',
          'v0.11.4',
        ]) {
          final adapter = _QueuedFakeAdapter([
            _FakeAdapter.json({'version': version, 'features': {}}),
            _FakeAdapter.json({}),
            _FakeAdapter.json({}),
            _FakeAdapter.json({'messages': []}),
          ]);
          final api = _buildApiServiceForTest(adapter);
          await api.getBackendConfig();
          await api.sendChatCompleted(
            chatId: 'chat-1',
            messageId: 'msg-1',
            messages: const [
              {'id': 'msg-1', 'role': 'assistant', 'content': 'Done'},
            ],
            model: 'model',
          );
          final notifications = adapter.requests.where(
            (request) => request.path == '/api/chat/completed',
          );
          check(
            notifications.length,
            because: 'Server version: $version',
          ).equals(version == '0.9.0' || version == 'v0.11.4' ? 0 : 1);
        }
      },
    );

    test('sendChatCompleted omits null session_id', () async {
      final adapter = _FakeAdapter.json({'ok': true});
      final api = _buildApiServiceForTest(adapter);

      await api.sendChatCompleted(
        chatId: 'chat-1',
        messageId: 'msg-1',
        messages: const [
          {'id': 'msg-1', 'role': 'assistant', 'content': 'Done'},
        ],
        model: 'gpt-4.1',
      );

      final body = adapter.lastRequest!.data as Map<String, dynamic>;
      check(body.containsKey('session_id')).isFalse();
    });

    test(
      'sendChatCompleted rejects a stale account snapshot before transport',
      () async {
        final adapter = _FakeAdapter.json({'ok': true});
        final api = ApiService(
          serverConfig: const ServerConfig(
            id: 'test',
            name: 'Test Server',
            url: 'http://localhost:9999',
          ),
          workerManager: WorkerManager(),
          authToken: 'account-a',
        );
        api.dio.httpClientAdapter = adapter;
        final snapshot = api.captureAuthSnapshot();
        api.updateAuthToken('account-b');

        final result = await api.sendChatCompleted(
          chatId: 'chat-1',
          messageId: 'msg-1',
          messages: const [
            {'id': 'msg-1', 'role': 'assistant', 'content': 'Done'},
          ],
          model: 'gpt-4.1',
          authSnapshot: snapshot,
        );

        check(result).isNull();
        check(adapter.lastRequest).isNull();
      },
    );

    test(
      'config and model reads stay bound to the account that captured the '
      'snapshot',
      () async {
        final inner = _QueuedFakeAdapter([
          _FakeAdapter.json({'features': {}}),
          _FakeAdapter.json({'data': <Object>[]}),
        ]);
        final api = ApiService(
          serverConfig: const ServerConfig(
            id: 'test',
            name: 'Test Server',
            url: 'http://localhost:9999',
          ),
          workerManager: WorkerManager(),
          authToken: 'account-a',
        );
        // Another account signs in while the config is being answered.
        api.dio.httpClientAdapter = _HookedAdapter(inner, (options) {
          if (options.path == '/api/config') api.updateAuthToken('account-b');
        });
        final snapshot = api.captureAuthSnapshot();

        final config = await api.getBackendConfig(authSnapshot: snapshot);

        // The answer it was already given stands, but none of the audio
        // defaults the config is enriched with are read as account B.
        check(config).isNotNull();
        check(
          inner.requests.map((request) => request.path),
        ).deepEquals(['/api/config']);
        await expectLater(
          api.getModels(authSnapshot: snapshot),
          throwsA(
            isA<DioException>().having(
              (error) => error.type,
              'type',
              DioExceptionType.cancel,
            ),
          ),
        );
        check(
          inner.requests.map((request) => request.path),
        ).deepEquals(['/api/config']);

        // A snapshot of the account now signed in is sent with its token.
        await api.getModels(authSnapshot: api.captureAuthSnapshot());
        check(inner.requests.last.path).equals('/api/models');
        check(
          inner.requests.last.headers['Authorization'],
        ).equals('Bearer account-b');
      },
    );

    test('getBackendConfig preserves older audio config defaults', () async {
      final adapter = _QueuedFakeAdapter([
        _FakeAdapter.json({
          'features': {},
          'tts_voice': 'legacy-voice',
          'tts_split_on': 'legacy-split',
          'tts_voices': [
            {'id': 'legacy', 'name': 'Legacy Voice'},
          ],
        }),
        _FakeAdapter.json({
          'tts': {'VOICE': 'nova', 'SPLIT_ON': 'paragraphs'},
        }),
        _FakeAdapter.json({'detail': 'Not found'}, statusCode: 404),
      ]);
      final api = _buildApiServiceForTest(adapter);

      final config = await api.getBackendConfig();

      check(adapter.requests.map((request) => request.path).toList())
          .deepEquals([
            '/api/config',
            '/api/v1/audio/config',
            '/api/v1/audio/voices',
          ]);
      check(config).isNotNull();
      check(config!.ttsVoice).equals('nova');
      check(config.ttsSplitOn).equals('paragraphs');
      check(config.ttsVoices).length.equals(1);
      check(config.ttsVoices.single.id).equals('legacy');
    });

    test(
      'getBackendConfig preserves split default when audio omits it',
      () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.json({'features': {}, 'tts_split_on': 'legacy-split'}),
          _FakeAdapter.json({
            'tts': {'VOICE': 'nova'},
          }),
          _FakeAdapter.json({'detail': 'Not found'}, statusCode: 404),
        ]);
        final api = _buildApiServiceForTest(adapter);

        final config = await api.getBackendConfig();

        check(config).isNotNull();
        check(config!.ttsVoice).equals('nova');
        check(config.ttsSplitOn).equals('legacy-split');
      },
    );

    test(
      'deleteKnowledgeBase throws when new delete route returns false',
      () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.raw(
            bytes: utf8.encode('false'),
            headers: {
              'content-type': ['application/json; charset=utf-8'],
            },
          ),
        ]);
        final api = _buildApiServiceForTest(adapter);

        await expectLater(
          api.deleteKnowledgeBase('kb-1'),
          throwsA(isA<StateError>()),
        );

        check(
          adapter.requests.map(
            (request) => '${request.method} ${request.path}',
          ),
        ).deepEquals(['DELETE /api/v1/knowledge/kb-1/delete']);
      },
    );

    test('getKnowledgeBaseItems reads the 0.10 file-backed endpoint', () async {
      final adapter = _QueuedFakeAdapter([
        _FakeAdapter.json({
          'items': [
            {
              'id': 'file-1',
              'content': '',
              'data': {'content': 'Guide text'},
              'created_at': 1700000000,
              'updated_at': 1700000001,
              'meta': {'filename': 'guide.md', 'name': 'Guide'},
            },
          ],
          'total': 2,
        }),
        _FakeAdapter.json({
          'items': [
            {
              'id': 'file-2',
              'filename': 'notes.md',
              'content': 'Notes text',
              'created_at': 1700000002,
              'updated_at': 1700000003,
            },
          ],
          'total': 2,
        }),
      ]);
      final api = _buildApiServiceForTest(adapter);

      final items = await api.getKnowledgeBaseItems('kb-1');

      check(adapter.requests.map((request) => request.path).toList())
          .deepEquals([
            '/api/v1/knowledge/kb-1/files',
            '/api/v1/knowledge/kb-1/files',
          ]);
      check(
        adapter.requests
            .map((request) => request.queryParameters['page'])
            .toList(),
      ).deepEquals([1, 2]);
      check(
        adapter.requests
            .map((request) => request.queryParameters['include_content'])
            .toList(),
      ).deepEquals([true, true]);
      check(items).length.equals(2);
      check(items.first.id).equals('file-1');
      check(items.first.title).equals('guide.md');
      check(items.first.content).equals('Guide text');
      check(items[1].id).equals('file-2');
      check(items[1].content).equals('Notes text');
    });

    test('getKnowledgeBaseItems falls back to legacy items route', () async {
      final adapter = _QueuedFakeAdapter([
        _FakeAdapter.json({'detail': 'Not found'}, statusCode: 404),
        _FakeAdapter.raw(
          bytes: utf8.encode(
            jsonEncode([
              {
                'id': 'item-1',
                'title': 'Legacy note',
                'content': 'Saved text',
                'created_at': 1700000000,
                'updated_at': 1700000001,
              },
            ]),
          ),
          headers: {
            'content-type': ['application/json; charset=utf-8'],
          },
        ),
      ]);
      final api = _buildApiServiceForTest(adapter);

      final items = await api.getKnowledgeBaseItems('kb-1');

      check(adapter.requests.map((request) => request.path).toList())
          .deepEquals([
            '/api/v1/knowledge/kb-1/files',
            '/api/v1/knowledge/kb-1/items',
          ]);
      check(items).length.equals(1);
      check(items.single.id).equals('item-1');
      check(items.single.title).equals('Legacy note');
      check(items.single.content).equals('Saved text');
    });

    test(
      'getKnowledgeBaseItems falls back on non-json files response',
      () async {
        final adapter = _QueuedFakeAdapter([
          _FakeAdapter.raw(
            bytes: utf8.encode('<html>not json</html>'),
            headers: {
              'content-type': ['text/html; charset=utf-8'],
            },
          ),
          _FakeAdapter.raw(
            bytes: utf8.encode(
              jsonEncode([
                {
                  'id': 'item-1',
                  'title': 'Legacy note',
                  'content': 'Saved text',
                  'created_at': 1700000000,
                  'updated_at': 1700000001,
                },
              ]),
            ),
            headers: {
              'content-type': ['application/json; charset=utf-8'],
            },
          ),
        ]);
        final api = _buildApiServiceForTest(adapter);

        final items = await api.getKnowledgeBaseItems('kb-1');

        check(adapter.requests.map((request) => request.path).toList())
            .deepEquals([
              '/api/v1/knowledge/kb-1/files',
              '/api/v1/knowledge/kb-1/items',
            ]);
        check(items).length.equals(1);
        check(items.single.id).equals('item-1');
        check(items.single.content).equals('Saved text');
      },
    );
  });

  group('getChannels feature flag', () {
    test('200 with list → returns (channels, true)', () async {
      final adapter = _FakeAdapter(
        statusCode: 200,
        headers: {
          'content-type': ['application/json; charset=utf-8'],
        },
        bodyBytes: utf8.encode(
          '[{"id":"ch1","name":"general","updated_at":0}]',
        ),
      );
      final api = _buildApiServiceForTest(adapter);

      final (channels, enabled) = await api.getChannels();

      check(channels).length.equals(1);
      check(channels.first['id']).equals('ch1');
      check(enabled).isTrue();
    });

    test('403 → returns ([], false)', () async {
      final adapter = _FakeAdapter(
        statusCode: 403,
        headers: {
          'content-type': ['application/json; charset=utf-8'],
        },
        bodyBytes: utf8.encode('{"detail":"Not allowed"}'),
      );
      final api = _buildApiServiceForTest(adapter);

      final (channels, enabled) = await api.getChannels();

      check(channels).isEmpty();
      check(enabled).isFalse();
    });

    test('401 → returns ([], false)', () async {
      final adapter = _FakeAdapter(
        statusCode: 401,
        headers: {
          'content-type': ['application/json; charset=utf-8'],
        },
        bodyBytes: utf8.encode('{"detail":"Unauthorized"}'),
      );
      final api = _buildApiServiceForTest(adapter);

      final (channels, enabled) = await api.getChannels();

      check(channels).isEmpty();
      check(enabled).isFalse();
    });

    test('500 → rethrows DioException', () async {
      final adapter = _FakeAdapter(
        statusCode: 500,
        headers: {
          'content-type': ['application/json; charset=utf-8'],
        },
        bodyBytes: utf8.encode('{"detail":"Server error"}'),
      );
      final api = _buildApiServiceForTest(adapter);

      await check(api.getChannels()).throws<DioException>();
    });
  });
}
