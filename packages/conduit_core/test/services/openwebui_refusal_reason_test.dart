import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessageErrorFor;
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show parseChatRowsWorker;
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// Answers every request with [body] and keeps what it was sent.
final class _Server implements HttpClientAdapter {
  _Server(this.status, this.body);

  final int status;
  final Object body;
  final sent = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (requestStream != null) sent.add(await utf8.decodeStream(requestStream));
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

const _headerKey = 'tide-table-9f3k2';

ApiService _api(_Server server) => ApiService(
  serverConfig: const ServerConfig(
    id: 'study',
    name: 'Study',
    url: 'http://localhost:0',
    customHeaders: {'X-Gate': _headerKey},
  ),
  workerManager: WorkerManager(),
  authToken: 'synthetic-token',
)..dio.httpClientAdapter = server;

void main() {
  group('a completion Open WebUI refuses', () {
    Future<ChatMessageError> refused(int status, Object body) async {
      try {
        await _api(_Server(status, body)).sendMessageSession(
          messages: const [
            {'role': 'user', 'content': 'hi'},
          ],
          model: 'tide-model',
        );
      } on ChatCompletionHttpException catch (refusal) {
        // The account in use changed while the request was out.
        return chatMessageErrorFor(
          refusal,
          const AnswerSource('Open WebUI', name: 'Elsewhere'),
        );
      }
      fail('not refused');
    }

    for (final (status, code, known) in [
      (429, 'insufficient_quota', AnswerErrorCode.noCredit),
      (400, 'context_length_exceeded', AnswerErrorCode.chatTooLong),
      (400, 'content_policy_violation', AnswerErrorCode.declined),
      (404, 'model_not_found', AnswerErrorCode.modelUnavailable),
      (429, null, AnswerErrorCode.tooManyRequests),
    ]) {
      test('with $status and $code', () async {
        final error = await refused(status, {
          'error': {'message': 'Not now.', 'code': ?code},
        });
        check(error.failure!.known).equals(known);
        check(error.failure!.name).equals('Study');
      });
    }

    test('keeps no key of a custom header it quotes', () async {
      final error = await refused(403, {'detail': 'No entry for $_headerKey.'});
      check(error.failure!.words!)
        ..contains('No entry')
        ..not((it) => it.contains(_headerKey));
      check(error.content!).not((it) => it.contains(_headerKey));
    });
  });

  group('why an answer failed', () {
    final answer = <String, dynamic>{
      'id': 'a1',
      'parentId': null,
      'childrenIds': const <String>[],
      'role': 'assistant',
      'content': '',
      'timestamp': 1767225600,
      'error': ChatMessageError(
        content: 'Refused.',
        failure: AnswerFailure(AnswerErrorCode.refused, name: 'Harbour home'),
      ).toJson(),
    };
    final chat = <String, dynamic>{
      'title': 'Tides',
      'history': {
        'currentId': 'a1',
        'messages': {'a1': answer},
      },
      'messages': [answer],
    };
    final served = <String, dynamic>{
      'id': 'c1',
      'title': 'Tides',
      'chat': chat,
      'created_at': 1767225600,
      'updated_at': 1767225600,
    };

    test('goes out with no chat', () async {
      final server = _Server(200, {...served, 'chat': <String, dynamic>{}});
      final api = _api(server);
      await api.createChatRaw(chat);
      await api.updateChatRaw('c1', chat);
      await api.createConversation(
        title: 'Tides',
        messages: [ChatMessage.fromJson({...answer, 'timestamp': '2026-01-01'})],
      );
      check(server.sent).length.equals(3);
      for (final body in server.sent) {
        check(body)
          ..contains('Refused.')
          ..not((it) => it.contains('Harbour home'));
      }
    });

    test('is not taken from a server', () {
      final conversation = parseFullConversationModelWorker(
        Uint8List.fromList(utf8.encode(jsonEncode(served))),
      );
      check(conversation.messages.single.error!.content).equals('Refused.');
      check(conversation.messages.single.error!.failure).isNull();
      check(parseChatRowsWorker(served).messages.single.payload.toString())
          .not((it) => it.contains('Harbour home'));
    });
  });
}
