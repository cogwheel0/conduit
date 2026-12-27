import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

/// Which requests name a session of their own when no socket is connected, so
/// that the server writes the reply as a job.
void main() {
  _refusalTests();

  Future<(ChatCompletionSession, Map<String, dynamic>)> send({
    String version = '0.13.2',
    String? chat = 'chat-1',
    String? connected,
    List<String>? tools,
    String? terminal,
    List<Map<String, dynamic>>? toolServers,
    bool codeInterpreter = false,
    bool goesOn = false,
    bool compares = false,
    bool again = false,
    bool versionKnown = true,
  }) async {
    final server = _Server(version);
    final api = _api(server);
    if (versionKnown) await api.servesMachines();
    final session = await api.sendMessageSession(
      messages: const [
        {'role': 'user', 'content': 'Any herons?'},
      ],
      model: 'finch',
      conversationId: chat,
      responseMessageId: 'answer-1',
      sessionIdOverride: connected,
      toolIds: tools,
      terminalId: terminal,
      toolServers: toolServers,
      enableCodeInterpreter: codeInterpreter,
      continueAnswer: goesOn,
      regenerationMessageId: again ? 'answer-1' : null,
      messageIds: compares
          ? const [
              ChatCompletionTarget(
                modelId: 'finch',
                messageId: 'answer-1',
                modelIdx: 0,
              ),
              ChatCompletionTarget(
                modelId: 'wren',
                messageId: 'answer-2',
                modelIdx: 1,
              ),
            ]
          : null,
    );
    return (session, server.asked!);
  }

  test('with no socket connected, a saved chat names a session of its own, '
      'another for each request', () async {
    final (first, asked) = await send();
    check(asked['session_id']).isA<String>().isNotEmpty();
    check(first.sessionId).equals(asked['session_id'] as String);
    check(first.unconnected).isTrue();
    check(first.taskId).equals('run-1');
    final (_, again) = await send();
    check(again['session_id']).not((it) => it.equals(asked['session_id']));
  });

  test('a new version of an answer, whose request reads the server\'s version '
      'first, goes by that', () async {
    for (final (version, names) in [('0.13.2', true), ('0.13.1', false)]) {
      final (session, asked) = await send(
        version: version,
        again: true,
        versionKnown: false,
      );
      check(asked['session_id'] != null).equals(names);
      check(session.unconnected).equals(names);
    }
  });

  test('a connected socket is named as before', () async {
    final (session, asked) = await send(connected: 'socket-1');
    check(asked['session_id']).equals('socket-1');
    check(session.unconnected).isFalse();
  });

  for (final (what, sent) in [
    ('an older server', () => send(version: '0.13.1')),
    ('a temporary chat', () => send(chat: 'local:1')),
    ('no chat', () => send(chat: null)),
    ('picked tools', () => send(tools: ['weather'])),
    ('a terminal', () => send(terminal: 'shed')),
    (
      'tools this device runs',
      () => send(
        toolServers: [
          {'url': 'https://tools.example.invalid'},
        ],
      ),
    ),
    ('the Code Interpreter', () => send(codeInterpreter: true)),
    ('an answer that goes on', () => send(goesOn: true)),
    ('a comparison', () => send(compares: true)),
  ]) {
    test('none is named for $what', () async {
      final (session, asked) = await sent();
      check(asked['session_id']).isNull();
      check(session.unconnected).isFalse();
    });
  }
}

/// What the server says to a request it answers only once the reply is
/// written, and when.
void _refusalTests() {
  for (final (after, taken) in [
    (const Duration(milliseconds: 2900), false),
    (const Duration(milliseconds: 3100), true),
  ]) {
    test('a request held to the end of its reply, refused after '
        '${after.inMilliseconds} ms, ${taken ? 'had' : 'had not'} counted as '
        'taken', () {
      fakeAsync((async) {
        final server = _Server('0.13.1', refusesAfter: after);
        final api = _api(server);
        final held = <String>[];
        api.onAnswersHeld = held.addAll;
        Object? refused;
        api
            .sendMessageSession(
              messages: const [
                {'role': 'user', 'content': 'Any herons?'},
              ],
              model: 'finch',
              conversationId: 'chat-1',
              responseMessageId: 'answer-1',
            )
            .then(
              (_) {},
              onError: (Object error) {
                refused = error;
              },
            );
        async.elapse(const Duration(seconds: 2));
        check(api.answerHeld('answer-1')).isTrue();
        async.elapse(const Duration(seconds: 2));
        check(refused).isA<ChatCompletionHttpException>();
        check(held).deepEquals([if (taken) 'answer-1']);
        check(api.answerHeld('answer-1')).isFalse();
      });
    });
  }

  test('a Stop of a request held to the end of its reply says that it was '
      'held', () {
    fakeAsync((async) {
      final api = _api(
        _Server('0.13.1', refusesAfter: const Duration(minutes: 2)),
      )..beginSend('answer-1');
      Object? ended;
      api
          .sendMessageSession(
            messages: const [
              {'role': 'user', 'content': 'Any herons?'},
            ],
            model: 'finch',
            conversationId: 'chat-1',
            responseMessageId: 'answer-1',
          )
          .then(
            (_) {},
            onError: (Object error) {
              ended = error;
            },
          );
      async.elapse(const Duration(seconds: 7));
      api.cancelStreamingMessage('answer-1');
      async.flushMicrotasks();
      check(ended)
          .isA<ChatCompletionStopped>()
          .has((it) => it.held, 'held')
          .isTrue();
    });
  });
}

ApiService _api(_Server server) {
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'home',
      name: 'Home',
      url: 'https://home.example.invalid',
    ),
    workerManager: WorkerManager(),
  );
  addTearDown(api.dispose);
  api.dio
    ..httpClientAdapter = server
    ..interceptors.clear();
  return api;
}

class _Server implements HttpClientAdapter {
  _Server(this.version, {this.refusesAfter});

  final String version;
  final Duration? refusesAfter;
  Map<String, dynamic>? asked;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Object body = {'version': version};
    if (options.path == '/api/chat/completions') {
      asked = options.data as Map<String, dynamic>;
      if (refusesAfter case final after?) {
        await Future<void>.delayed(after);
        return ResponseBody.fromString('{"detail": "Model not found"}', 400);
      }
      body = {
        'status': true,
        'run_ids': ['run-1'],
      };
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
