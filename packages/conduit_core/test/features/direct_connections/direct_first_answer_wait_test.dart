import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/services/ollama_adapter.dart';
import 'package:conduit_core/features/direct_connections/services/openai_compatible_adapter.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

/// A provider may take up to 30 minutes to start answering, as a local server
/// reading a long prompt does; once it has, it may pause 5 minutes, and the
/// answer may run 30 minutes from its first event.
void main() {
  group('an OpenAI-compatible chat request', () {
    for (final (name, reply, failsAt, message)
        in <(String, _Reply, Duration?, String?)>[
          (
            'a first answer 20 minutes in',
            _Reply(frames: [(_min(20), _text('High tide')), (_min(20), _done)]),
            null,
            null,
          ),
          (
            'headers held until a first answer 20 minutes in',
            _Reply(
              headersAfter: _min(20),
              frames: [(_min(20), _text('High tide')), (_min(20), _done)],
            ),
            null,
            null,
          ),
          (
            'keep-alive comments and empty deltas, then a first answer 20 '
                'minutes in',
            _Reply(
              frames: [
                (Duration.zero, ': keep-alive\n\n'),
                (const Duration(seconds: 1), _chunk({'role': 'assistant'})),
                (const Duration(seconds: 2), _text('')),
                (_min(20), _text('High tide')),
                (_min(20), _done),
              ],
            ),
            null,
            null,
          ),
          // Dio's own receive timeout, with the same 30 minutes, may say so first.
          ('silence before any answer', _Reply(), _min(30), 'timed out'),
          (
            'keep-alive comments every 30 seconds before any answer',
            _Reply(
              frames: [
                for (var at = Duration.zero; at < _min(40); at += _sec(30))
                  (at, ': keep-alive\n\n'),
              ],
            ),
            _min(30),
            'waiting for data',
          ),
          (
            'a 5-minute pause after the first answer',
            _Reply(frames: [(_min(1), _text('High tide'))]),
            _min(6),
            'waiting for data',
          ),
          (
            'an answer that starts 20 minutes in and runs 25 more',
            _Reply(
              frames: [
                for (var at = _min(20); at <= _min(44); at += _min(4))
                  (at, _text('tide ')),
                (_min(45), _done),
              ],
            ),
            null,
            null,
          ),
          (
            'an answer still running 30 minutes after its first event',
            _Reply(
              frames: [
                for (var at = _min(20); at <= _min(60); at += _min(4))
                  (at, _text('tide ')),
              ],
            ),
            _min(50),
            'time limit',
          ),
        ]) {
      test('with $name', () {
        fakeAsync((async) {
          final events = _start(_TimedServer([reply]));
          final end = failsAt ?? _min(61);

          async.elapse(end - _sec(1));
          check(events.whereType<DirectStreamError>(), because: name).isEmpty();
          async.elapse(_sec(2));

          if (failsAt == null) {
            check(events.whereType<DirectStreamError>()).isEmpty();
            check(events.whereType<DirectStreamDone>()).length.equals(1);
          } else {
            check(events.whereType<DirectStreamError>().single.message)
                .contains(message!);
          }
        });
      });
    }

    test('waits for each tool round its own first answer', () {
      fakeAsync((async) {
        final server = _TimedServer([
          _Reply(
            frames: [
              (
                _min(20),
                _chunk({
                  'role': 'assistant',
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'call-1',
                      'type': 'function',
                      'function': {
                        'name': 'tide_table',
                        'arguments': '{"harbour":"North"}',
                      },
                    },
                  ],
                }, finish: 'tool_calls'),
              ),
              (_min(20), _done),
            ],
          ),
          // The second request reads the prompt and the tool's answer again.
          _Reply(frames: [(_min(20), _text('High tide')), (_min(20), _done)]),
        ]);
        final events = _start(server, tools: _tideTable());

        async.elapse(_min(41));

        check(events.whereType<DirectStreamError>()).isEmpty();
        check(events.whereType<DirectToolCallCompleted>()).length.equals(1);
        check(server.requests).length.equals(2);
        check(events.whereType<DirectStreamDone>()).length.equals(1);
      });
    });
  });

  test('an Ollama chat request waits past empty deltas for a first answer '
      '20 minutes in', () {
    fakeAsync((async) {
      String line(String content, {bool done = false}) =>
          '${jsonEncode({
            'message': {'role': 'assistant', 'content': content},
            'done': done,
          })}\n';
      final server = _TimedServer([
        _Reply(
          frames: [
            (const Duration(seconds: 1), line('')),
            (_min(20), line('High tide')),
            (_min(20), line('', done: true)),
          ],
          ends: true,
        ),
      ], contentType: 'application/x-ndjson');
      final run =
          OllamaAdapter(
            dioFactory: (_) => Dio()..httpClientAdapter = server,
            closeClients: false,
          ).startCompletion(
            DirectConnectionProfile(
              id: 'tide-ollama',
              name: 'Tide Ollama',
              adapterKey: kOllamaAdapterKey,
              baseUrl: 'http://localhost:11434',
            ),
            _request(),
          );
      final events = <DirectStreamEvent>[];
      run.events.listen(events.add);

      async.elapse(_min(21));

      check(events.whereType<DirectStreamError>()).isEmpty();
      check(events.whereType<DirectStreamDone>()).length.equals(1);
    });
  });

  test('a Stop before the provider answers ends the request at once', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final requestArrived = Completer<void>();
    final clientLeft = Completer<void>();
    server.listen((socket) {
      // Reads the request and never answers it.
      socket.listen(
        (_) {
          if (!requestArrived.isCompleted) requestArrived.complete();
        },
        onDone: () {
          if (!clientLeft.isCompleted) clientLeft.complete();
          socket.destroy();
        },
        onError: (Object _) {
          if (!clientLeft.isCompleted) clientLeft.complete();
        },
      );
    });
    final adapter = OpenAiCompatibleAdapter();
    addTearDown(adapter.dispose);
    final run = adapter.startCompletion(
      _profile(baseUrl: 'http://127.0.0.1:${server.port}/v1'),
      _request(),
    );
    final events = <DirectStreamEvent>[];
    run.events.listen(events.add);

    await requestArrived.future;
    await run.cancel();
    await clientLeft.future;

    check(events.whereType<DirectStreamError>()).isEmpty();
    check(events.whereType<DirectStreamDone>()).isEmpty();
  });
}

Duration _min(int minutes) => Duration(minutes: minutes);
Duration _sec(int seconds) => Duration(seconds: seconds);

String _chunk(Map<String, Object?> delta, {String? finish}) =>
    'data: ${jsonEncode({
      'choices': [
        {'index': 0, 'delta': delta, 'finish_reason': finish},
      ],
    })}\n\n';

String _text(String content) => _chunk({'content': content});

const String _done = 'data: [DONE]\n\n';

DirectConnectionProfile _profile({
  String baseUrl = 'https://tides.example/v1',
}) => DirectConnectionProfile(
  id: 'tide-provider',
  name: 'Tide provider',
  adapterKey: kOpenAiCompatibleAdapterKey,
  baseUrl: baseUrl,
  apiKey: 'synthetic-key',
);

DirectCompletionRequest _request({DirectToolRuntime? tools}) =>
    DirectCompletionRequest(
      remoteModelId: 'tide-model',
      messages: [DirectChatMessage.text(role: 'user', text: 'When?')],
      tools: tools,
    );

/// Starts a completion against [server] and collects its events.
List<DirectStreamEvent> _start(
  _TimedServer server, {
  DirectToolRuntime? tools,
}) {
  final run = OpenAiCompatibleAdapter(
    dioFactory: (_) => Dio()..httpClientAdapter = server,
    closeClients: false,
  ).startCompletion(_profile(), _request(tools: tools));
  final events = <DirectStreamEvent>[];
  run.events.listen(events.add);
  return events;
}

DirectToolRuntime _tideTable() => DirectToolRuntime(
  definitions: [
    DirectToolDefinition(
      name: 'tide_table',
      serverId: 'harbour',
      serverName: 'Harbour office',
      remoteName: 'tide_table',
      displayName: 'Tide table',
      description: 'Looks up the tides.',
      approvalFingerprint: 'b' * 64,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'harbour': {'type': 'string'},
        },
      },
    ),
  ],
  requestApproval: (callId, definition, arguments) => DirectToolApprovalHandle(
    request: DirectToolApprovalRequest(
      id: 'approval-$callId',
      serverName: definition.serverName,
      toolName: definition.displayName,
      callId: callId,
      argumentsJson: jsonEncode(arguments),
    ),
    decision: Future.value(DirectToolApprovalDecision.allowOnce),
    requiresUserDecision: false,
  ),
  execute: (_, _) =>
      Future.value(const DirectToolResult(text: 'High tide at 14:05.')),
);

/// One response: its headers after [headersAfter], then each frame at its
/// time from the request's start, and its end after the last when [ends].
final class _Reply {
  const _Reply({
    this.headersAfter = Duration.zero,
    this.frames = const [],
    this.ends = false,
  });

  final Duration headersAfter;
  final List<(Duration, String)> frames;
  final bool ends;
}

/// Answers each request with the next [_Reply]. It waits for the headers as
/// dart:io's adapter does, under the request's receive timeout.
final class _TimedServer implements HttpClientAdapter {
  _TimedServer(this.replies, {this.contentType = 'text/event-stream'});

  final List<_Reply> replies;
  final String contentType;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final reply = replies[requests.length];
    requests.add(options);
    final body = StreamController<Uint8List>();
    final timers = <Timer>[];
    final headers = Completer<void>();
    unawaited(
      cancelFuture?.whenComplete(() {
        for (final timer in timers) {
          timer.cancel();
        }
        if (!headers.isCompleted) {
          headers.completeError(
            DioException.requestCancelled(
              requestOptions: options,
              reason: 'cancelled',
            ),
          );
        }
        unawaited(body.close());
      }),
    );
    timers.add(
      Timer(reply.headersAfter, () {
        if (!headers.isCompleted) headers.complete();
      }),
    );
    final receiveTimeout = options.receiveTimeout ?? Duration.zero;
    if (receiveTimeout > Duration.zero) {
      await headers.future.timeout(
        receiveTimeout,
        onTimeout: () => throw DioException.receiveTimeout(
          timeout: receiveTimeout,
          requestOptions: options,
        ),
      );
    } else {
      await headers.future;
    }
    for (final (at, frame) in reply.frames) {
      final after = at - reply.headersAfter;
      timers.add(
        Timer(after.isNegative ? Duration.zero : after, () {
          if (!body.isClosed) body.add(utf8.encode(frame));
        }),
      );
    }
    if (reply.ends && reply.frames.isNotEmpty) {
      final after = reply.frames.last.$1 - reply.headersAfter;
      timers.add(
        Timer(after.isNegative ? Duration.zero : after, () {
          unawaited(body.close());
        }),
      );
    }
    return ResponseBody(
      body.stream,
      200,
      headers: {
        Headers.contentTypeHeader: [contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
