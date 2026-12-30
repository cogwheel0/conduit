import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show HermesRunRegistry;
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDesktopHttpException;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show HermesDesktopRpcException;
import 'package:conduit_core/features/hermes/services/hermes_reach_wait.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';

DioException _dio(DioExceptionType type, {int? status, Object? error}) {
  final request = RequestOptions(path: '/v1/runs/run-1');
  return DioException(
    requestOptions: request,
    type: type,
    error: error,
    response: status == null
        ? null
        : Response<void>(requestOptions: request, statusCode: status),
  );
}

final _noNetwork = _dio(
  DioExceptionType.connectionError,
  error: const SocketException('Network is unreachable'),
);

/// An API server whose stream breaks off, and whose reads go by [answers] in
/// turn: an error, or a run or a response. The last one stays.
final class _Api extends HermesApiService {
  _Api(this.answers)
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
        ),
        dio: Dio(),
      );

  final List<Object> answers;

  Future<Map<String, dynamic>> _next() async {
    final answer = answers.length > 1 ? answers.removeAt(0) : answers.single;
    return answer is Map<String, dynamic> ? answer : throw answer;
  }

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async => 'run-1';

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) async* {
    yield const HermesTokenDelta('Low tide ');
    throw _noNetwork;
  }

  @override
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) => _next();

  @override
  Future<Map<String, dynamic>> getResponse(
    String responseId, {
    CancelToken? cancelToken,
  }) => _next();
}

/// The answer once its turn has ended, and whether Hermes was in reach, as told.
Future<({ChatMessage answer, List<bool> reach})> _answer(
  _Api api, {
  required bool responses,
}) async {
  final reach = <bool>[];
  final wait = HermesReachWait(tell: reach.add);
  var answer = ChatMessage(
    id: 'a',
    role: 'assistant',
    content: '',
    timestamp: DateTime.utc(2026),
  );
  void add(String text) =>
      answer = answer.copyWith(content: answer.content + text);
  void replace(String text) => answer = answer.copyWith(content: text);
  void update(ChatMessage Function(ChatMessage) change) =>
      answer = change(answer);
  if (responses) {
    await dispatchHermesTurn(
      startTurn: (_) async => HermesResponseStream(
        sessionId: 's-1',
        events: () async* {
          yield const HermesResponseCreated('resp-1');
          yield const HermesTokenDelta('Low tide ');
          throw _noNetwork;
        }(),
      ),
      sensitiveValues: const [],
      recoverResponse: hermesResponseRecoverer(api, wait),
      registry: HermesRunRegistry(),
      assistantMessageId: 'a',
      reach: wait,
      appendContent: add,
      replaceContent: replace,
      appendStatus: (_) {},
      updateMessage: update,
      finishStreaming: () {},
      completeStreamingUi: () {},
    );
  } else {
    await dispatchHermesRun(
      service: api,
      registry: HermesRunRegistry(),
      assistantMessageId: 'a',
      input: 'When is low tide?',
      reach: wait,
      appendContent: add,
      replaceContent: replace,
      appendStatus: (_) {},
      updateMessage: update,
      finishStreaming: () {},
      completeStreamingUi: () {},
    );
  }
  return (answer: answer, reach: reach);
}

void main() {
  test('only a server that did not answer is out of reach', () {
    for (final (error, out) in <(Object?, bool)>[
      (_noNetwork, true),
      (_dio(DioExceptionType.connectionTimeout), true),
      (_dio(DioExceptionType.receiveTimeout), true),
      (
        _dio(
          DioExceptionType.unknown,
          error: const HttpException('Connection closed'),
        ),
        true,
      ),
      (_dio(DioExceptionType.unknown, error: const FormatException()), false),
      (_dio(DioExceptionType.cancel), false),
      (_dio(DioExceptionType.badCertificate), false),
      (_dio(DioExceptionType.badResponse, status: 503), true),
      (_dio(DioExceptionType.badResponse, status: 404), false),
      (_dio(DioExceptionType.badResponse, status: 401), false),
      (const HermesDesktopHttpException(502), true),
      (const HermesDesktopHttpException(403), false),
      (const HermesDesktopRpcException('late', timedOut: true), true),
      (const HermesDesktopRpcException('gone', disconnected: true), true),
      (const HermesDesktopRpcException('no', code: 4007), false),
      (const HermesDesktopGatewayStartingException(), true),
      (const SocketException('Failed host lookup'), true),
      (const HandshakeException('not trusted'), false),
      (TimeoutException('late'), true),
      (HermesGatewaySignInRequired(), false),
      (StateError('closed'), false),
      (null, false),
    ]) {
      check(because: '$error', hermesOutOfReach(error)).equals(out);
    }
  });

  final whole = {
    false: <String, dynamic>{
      'id': 'run-1',
      'status': 'completed',
      'output': 'Low tide is at noon.',
    },
    true: <String, dynamic>{
      'id': 'resp-1',
      'status': 'completed',
      'output': [
        {
          'type': 'message',
          'role': 'assistant',
          'content': [
            {'type': 'output_text', 'text': 'Low tide is at noon.'},
          ],
        },
      ],
    },
  };
  for (final responses in [false, true]) {
    final kind = responses ? 'response' : 'run';
    fakeTimeTest('a $kind whose stream broke off is read once Hermes is in '
        'reach again, and says nothing before', () async {
      final (:answer, :reach) = await _answer(
        _Api([for (var i = 0; i < 5; i++) _noNetwork, whole[responses]!]),
        responses: responses,
      );
      check(answer.error).isNull();
      check(answer.content).equals('Low tide is at noon.');
      check(reach).deepEquals([false, true]);
    });

    fakeTimeTest('a $kind says that its end is not known where Hermes stays out '
        'of reach, or keeps refusing', () async {
      for (final error in [
        _noNetwork,
        _dio(DioExceptionType.badResponse, status: 500),
      ]) {
        final (:answer, reach: _) = await _answer(
          _Api([error]),
          responses: responses,
        );
        check(answer.error?.failure?.known).equals(AnswerErrorCode.hermesUnsure);
      }
    });
  }
}
