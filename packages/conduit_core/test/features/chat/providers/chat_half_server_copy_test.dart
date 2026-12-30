import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import 'support/chat_transport_harness.dart';

/// A server that has written [saved] of the answer so far, as [output] where
/// the chat is read for the answer alone, and gives [echoed] back for the
/// finished one.
class _HalfWayServer extends ApiService implements HttpClientAdapter {
  _HalfWayServer({this.saved = '', this.output, this.echoed})
    : super(
        serverConfig: const ServerConfig(
          id: 'test',
          name: 'Test',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
      ) {
    dio
      ..httpClientAdapter = this
      ..interceptors.clear();
  }

  final String saved;
  final List<Map<String, dynamic>>? output;
  final String? echoed;
  final read = Completer<void>();
  int echoes = 0;

  @override
  Future<Conversation> getConversation(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (!read.isCompleted) read.complete();
    return Conversation(
      id: id,
      title: 'Tides',
      createdAt: DateTime.utc(2026, 12, 1),
      updatedAt: DateTime.utc(2026, 12, 1),
      messages: [
        ChatMessage(
          id: 'msg-1',
          role: 'assistant',
          content: saved,
          timestamp: DateTime.utc(2026, 12, 1),
        ),
      ],
    );
  }

  @override
  Future<Map<String, dynamic>?> sendChatCompleted({
    required String chatId,
    required String messageId,
    required List<Map<String, dynamic>> messages,
    required String model,
    Map<String, dynamic>? modelItem,
    String? sessionId,
    List<String>? filterIds,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (echoed == null) return const {};
    echoes += 1;
    return {
      'messages': [
        {'id': messageId, 'role': 'assistant', 'content': echoed},
      ],
    };
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelOnError,
  ) async {
    var body = const <String, dynamic>{};
    if (options.method == 'GET') {
      if (!read.isCompleted) read.complete();
      body = {
        'id': 'conv-1',
        'chat': {
          'history': {
            'messages': {
              'msg-1': {
                'id': 'msg-1',
                'role': 'assistant',
                'content': output == null ? saved : '',
                'output': output,
                'done': true,
              },
            },
          },
        },
      };
    }
    return ResponseBody(
      Stream.value(utf8.encode(jsonEncode(body))),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// The answer as it streamed, and what the server has of it: half, with other
/// blank lines around the tool's block.
const _shown =
    'The tide turns twice a day.\n\n\n'
    '<details type="tool_calls" done="true" name="tide_table">\n'
    '<summary>Tool Executed</summary>\n</details>\n\n'
    'High water is at noon, and low water comes six hours later.';
const _half =
    'The tide turns twice a day.\n'
    '<details type="tool_calls" done="true" name="tide_table">\n'
    '<summary>Tool Executed</summary>\n</details>\n'
    'High water is at noon';

/// The whole answer, with the blank lines of the half one and no block.
const _wholeWithoutBlock =
    'The tide turns twice a day.\n'
    'High water is at noon, and low water comes six hours later.';

Map<String, dynamic> _text(String text) => {
  'type': 'message',
  'role': 'assistant',
  'content': [
    {'type': 'output_text', 'text': text},
  ],
};

const _tool = [
  {
    'type': 'function_call',
    'call_id': 'call-1',
    'name': 'tide_table',
    'arguments': '{}',
  },
  {
    'type': 'function_call_output',
    'call_id': 'call-1',
    'output': [
      {'type': 'input_text', 'text': 'noon'},
    ],
  },
];

void main() {
  void send(FakeSocketInjector socket, Map<String, dynamic> data) =>
      socket.emitChatEvent(
        'chat:completion',
        data,
        conversationId: 'conv-1',
        sessionId: 'sess-1',
        messageId: 'msg-1',
      );

  for (final (what, copy, output) in [
    (
      'half of the answer',
      _half,
      [
        _text('The tide turns twice a day.'),
        ..._tool,
        _text('High water is at noon'),
      ],
    ),
    (
      'the answer without its block',
      _wholeWithoutBlock,
      [_text(_wholeWithoutBlock)],
    ),
    // Longer than the answer, by its blank lines alone.
    (
      'half of the answer, far apart',
      'The tide turns twice a day.${'\n' * 300}High water is at noon',
      null,
    ),
  ]) {
    group('$what, with other blank lines, leaves the shown answer:', () {
      test('read when the stream broke off', () async {
        final server = _HalfWayServer(saved: copy, output: output);
        final log = CallbackLog();
        final socket = FakeSocketInjector();
        final bytes = StreamController<List<int>>();
        attachTransport(
          session: ChatCompletionSession.httpStream(
            messageId: 'msg-1',
            sessionId: 'sess-1',
            conversationId: 'conv-1',
            byteStream: bytes.stream,
            abort: () async {},
          ),
          log: log,
          api: server,
          socketService: MockSocketService(socket),
        );
        send(socket, const {'content': _shown});
        await pumpEventQueue();
        check(log.messages.single.content).equals(_shown);

        await bytes.close();
        await server.read.future;
        await pumpEventQueue();

        check(log.finishCount).equals(1);
        check(log.messages.single.content).equals(_shown);
      });

      test('read after a gap in the events', () async {
        final server = _HalfWayServer(saved: copy);
        final log = CallbackLog();
        final socket = FakeSocketInjector();
        attachTransport(
          session: ChatCompletionSession.taskSocket(
            messageId: 'msg-1',
            sessionId: 'sess-1',
            conversationId: 'conv-1',
            taskId: 'task-1',
          ),
          log: log,
          api: server,
          socketService: MockSocketService(socket),
        );
        send(socket, const {'content': _shown});
        await pumpEventQueue();
        check(log.messages.single.content).equals(_shown);

        socket.replayGap();
        await server.read.future;
        await pumpEventQueue();

        check(log.messages.single.content).equals(_shown);
      });

      test('given back for the finished answer', () async {
        final server = _HalfWayServer(echoed: copy);
        final log = CallbackLog();
        final socket = FakeSocketInjector();
        attachTransport(
          session: ChatCompletionSession.taskSocket(
            messageId: 'msg-1',
            sessionId: 'sess-1',
            conversationId: 'conv-1',
            taskId: 'task-1',
          ),
          log: log,
          api: server,
          socketService: MockSocketService(socket),
        );
        send(socket, const {'content': _shown, 'done': true});
        await pumpEventQueue();

        check(server.echoes).equals(1);
        check(log.messages.single.content).equals(_shown);
      });
    });
  }

  test(
    "a filter's own blank lines are taken from the finished answer",
    () async {
      const spaced = 'High water is at noon.\n\nLow water comes later.';
      final server = _HalfWayServer(echoed: spaced);
      final log = CallbackLog();
      final socket = FakeSocketInjector();
      attachTransport(
        session: ChatCompletionSession.taskSocket(
          messageId: 'msg-1',
          sessionId: 'sess-1',
          conversationId: 'conv-1',
          taskId: 'task-1',
        ),
        log: log,
        api: server,
        socketService: MockSocketService(socket),
      );
      send(socket, const {
        'content': 'High water is at noon.\nLow water comes later.',
        'done': true,
      });
      await pumpEventQueue();

      check(server.echoes).equals(1);
      check(log.messages.single.content).equals(spaced);
    },
  );
}
