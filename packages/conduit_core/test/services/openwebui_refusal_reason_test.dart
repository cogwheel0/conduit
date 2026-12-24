import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessageErrorFor, chatMessagesProvider;
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart'
    show DirectProviderException;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart'
    show HermesApiException;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/librechat/models/librechat_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/services/shown_answers.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show parseChatRowsWorker;
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Answers every request with [body] and keeps what it was sent.
final class _Server implements HttpClientAdapter {
  _Server(this.status, this.body, {this.saved});

  final int status;
  final Object body;

  /// The chat a read is answered with, if not [body].
  final Object? saved;
  final sent = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (requestStream != null) sent.add(await utf8.decodeStream(requestStream));
    final read = options.method == 'GET' && saved != null;
    return ResponseBody.fromString(
      jsonEncode(read ? saved : body),
      read ? 200 : status,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

const _headerKey = 'tide-table-9f3k2';
const _cookieKey = 'orchardDoor77';
const _bearer = 'lanternRow4821';
const _shortBearer = 'qz7v2';

ApiService _api(_Server server) => ApiService(
  serverConfig: const ServerConfig(
    id: 'study',
    name: 'Study',
    url: 'http://localhost:0',
    customHeaders: {
      'X-Gate': _headerKey,
      'Cookie': 'gate=$_cookieKey; mode=app',
      'X-Upstream-Authorization': 'Bearer $_bearer',
      'X-Relay-Authorization': 'bearer $_shortBearer',
    },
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
      for (final key in [_headerKey, _cookieKey, _bearer, _shortBearer]) {
        final error = await refused(403, {
          'detail': 'No entry for $key in this app.',
        });
        check(error.failure!.words!)
          ..contains('No entry')
          ..contains('in this app')
          ..not((it) => it.contains(key));
        check(error.content!).not((it) => it.contains(key));
        final relay = await refused(502, {
          'detail': 'Tether connection interrupted: No entry for $key.',
        });
        check(relay.relay).equals(TetherRelayFailure.interrupted);
        check(relay.content!)
          ..startsWith('Tether connection interrupted: No entry')
          ..not((it) => it.contains(key));
      }
    });

    test('hands its reason to the saved answer read instead', () async {
      final session = await _api(
        _Server(
          429,
          {
            'error': {'message': 'Limit reached', 'code': 'insufficient_quota'},
          },
          saved: {
            'id': 'c1',
            'chat': {
              'history': {
                'messages': {
                  'a1': {
                    'id': 'a1',
                    'role': 'assistant',
                    'content': '',
                    'done': true,
                    'error': {'content': 'Limit reached'},
                  },
                },
              },
            },
          },
        ),
      ).sendMessageSession(
        messages: const [
          {'role': 'user', 'content': 'hi'},
        ],
        model: 'tide-model',
        conversationId: 'c1',
        responseMessageId: 'a1',
      );
      check(session.refusal!.content).equals('Limit reached');
      check(session.refusal!.failure!.known).equals(AnswerErrorCode.noCredit);
    });
  });

  test('a refusal of Hermes keeps no key it quotes', () {
    final config = HermesConfig(
      apiKey: _headerKey,
      desktopCredentials: HermesDesktopCredentials(
        accessHeaders: const {'X-Gate': 'Bearer $_shortBearer'},
      ),
    );
    for (final key in [_headerKey, _shortBearer]) {
      final error = chatMessageErrorFor(
        HermesApiException(
          requestOptions: RequestOptions(),
          statusCode: 403,
          serverMessage: '${'x' * 500} $key.',
        ),
        AnswerSource('Hermes', secrets: config.sensitiveValues),
      );
      check(error.failure!.words!).startsWith('xxx');
      check(error.content!).not((it) => it.contains(key.substring(0, 4)));
      final short = chatMessageErrorFor(
        HermesApiException(
          requestOptions: RequestOptions(),
          statusCode: 403,
          serverMessage: 'No entry for $key.',
        ),
        AnswerSource('Hermes', secrets: config.sensitiveValues),
      );
      check(short.failure!.words).equals('No entry for [REDACTED].');
    }
  });

  test('a reason read from a synced copy gets its words when shown', () {
    final failed = parseFullConversationModelWorker(
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'id': 'c1',
            'title': 'Tides',
            'chat': {
              'history': {
                'currentId': 'a1',
                'messages': {
                  'a1': {
                    'id': 'a1',
                    'role': 'assistant',
                    'content': '',
                    'timestamp': 1767225600,
                    'error': {
                      'content': 'No model for $_headerKey.',
                      'code': 'model_not_found',
                    },
                  },
                },
              },
            },
            'created_at': 1767225600,
            'updated_at': 1767225600,
          }),
        ),
      ),
    ).messages.single;
    check(failed.error!.failure!.words).isNull();
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(_api(_Server(200, const {}))),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    container.read(chatMessagesProvider.notifier).setMessages([
      failed.copyWith(
        versions: [
          ChatMessageVersion(
            id: 'v1',
            content: '',
            timestamp: DateTime(2026),
            error: failed.error,
          ),
        ],
      ),
    ]);
    final shown = container.read(chatMessagesProvider).single;
    for (final error in [shown.error!, shown.versions.single.error!]) {
      check(error.failure!.known).equals(AnswerErrorCode.modelUnavailable);
      check(error.failure!.name).equals('Study');
      check(error.failure!.words).equals('No model for [REDACTED].');
    }
  });

  test('what is shown is filtered again, whoever wrote it', () {
    ChatMessage answer(ChatMessageError error) => ChatMessage(
      id: 'a1',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      error: error,
    );
    final api = _api(_Server(200, const {}));
    final claimed = answer(
      ChatMessageError(
        content: 'Harmless.',
        failure: AnswerFailure(
          AnswerErrorCode.refused,
          name: 'Study $_headerKey',
          words: 'No entry for $_headerKey.',
        ),
      ),
    );
    final [words] = shownAnswers([claimed], api);
    check(words.error!.failure!.words).equals('No entry for [REDACTED].');
    check(words.error!.failure!.name).equals('Study [REDACTED]');
    // Too many values to look for: nothing the server said is shown.
    final many = ApiService(
      serverConfig: ServerConfig(
        id: 'study',
        name: 'Study',
        url: 'http://localhost:0',
        customHeaders: {for (var i = 0; i < 200; i++) 'X-$i': 'value-$i-long'},
      ),
      workerManager: WorkerManager(),
    );
    final [unsafe] = shownAnswers([claimed], many);
    check(unsafe.error!.failure!.words).isNull();
    // The answer can be another server's: no name rather than a wrong one.
    check(unsafe.error!.failure!.name).equals(AnswerSource.genericKind);
    check(answerErrorText(unsafe.error!)).not((it) => it.contains('No entry'));
    check(answerErrorText(unsafe.error!)).not((it) => it.contains('Harmless'));
    // One without a reason has its text alone.
    final [text] = shownAnswers([
      answer(const ChatMessageError(content: 'No entry for $_headerKey.')),
    ], api);
    check(text.error!.content).equals('No entry for [REDACTED].');
    // Nothing to take out: the same list, so nothing is drawn again.
    final clean = [answer(const ChatMessageError(content: 'No.'))];
    check(shownAnswers(clean, api)).identicalTo(clean);
  });

  test('what Conduit or Apple says of a Direct run stays as it is', () {
    const own = DirectProviderException(
      'OpenRouter web search needs Chat Completions.',
    );
    const apple = DirectProviderException.cutOff('Apple On-Device timed out.');
    check(chatMessageErrorFor(own, const AnswerSource('OpenRouter')))
        .equals(ChatMessageError(content: own.message));
    check(chatMessageErrorFor(apple, const AnswerSource('Apple On-Device')))
        .equals(ChatMessageError(content: apple.message));
  });

  test('a failed send names the server it went to', () {
    final failure = DioException.connectionError(
      requestOptions: RequestOptions(),
      reason: 'refused',
    );
    for (final (transport, kind) in [
      (null, 'Open WebUI'),
      (kDirectTransport, 'The provider'),
      (kHermesTransport, 'Hermes'),
      (kLibreChatTransport, 'LibreChat'),
    ]) {
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(chatMessagesProvider.notifier)
        ..setMessages([
          ChatMessage(
            id: 'a1',
            role: 'assistant',
            content: '',
            timestamp: DateTime(2026),
            isStreaming: true,
            metadata: {'transport': ?transport},
          ),
        ])
        ..failLastStreamingAssistant(failure);
      final error = container.read(chatMessagesProvider).single.error!;
      check(error.content!).startsWith("$kind couldn't be reached");
      check(error.failure!.known).equals(AnswerErrorCode.unreachable);
      notifier.clearMessages();
    }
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

    test('is not taken from a server', () async {
      final shared = await _api(_Server(200, served)).getSharedChatRaw('s1');
      check(jsonEncode(shared))
        ..contains('Refused.')
        ..not((it) => it.contains('Harbour home'));
      final imported = await _api(
        _Server(200, [served]),
      ).importChatsRaw(Uint8List(0));
      check(jsonEncode(imported))
        ..contains('Refused.')
        ..not((it) => it.contains('Harbour home'));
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
