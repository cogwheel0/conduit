import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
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
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/testing/fake_app_lifecycle.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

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
/// turn: an error, or a run or a response. The last one stays. They come over
/// the wire, so that the limits of a read hold.
final class _Api extends HermesApiService {
  _Api(List<Object> answers, {this.queued = false})
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
        ),
        dio: Dio()..httpClientAdapter = _Answers(answers),
        recoveryClock: () => clock.now().difference(DateTime.utc(2000)),
      );

  /// The run is kept for after a restart of Hermes, and its stream ends.
  final bool queued;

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
    if (queued) {
      yield const HermesLifecycle('queued');
      return;
    }
    yield const HermesTokenDelta('Low tide ');
    throw _noNetwork;
  }
}

/// Out of reach from its first word until [back], for the stream and for looks at
/// the run. Its events are numbered.
final class _Away extends _Api {
  _Away(this.back) : super(const []);

  final Duration back;
  final _from = clock.now();
  final looks = <Duration>[];
  final resumedFrom = <int?>[];

  bool get _reached => clock.now().difference(_from) >= back;

  @override
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) async {
    looks.add(clock.now().difference(_from));
    if (!_reached) throw _noNetwork;
    // Its last words come a minute after it is back.
    return looks.last - back < const Duration(minutes: 1)
        ? {'id': 'run-1', 'status': 'running'}
        : {
            'id': 'run-1',
            'status': 'completed',
            'output': 'Low tide is at noon.',
          };
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) async* {
    if (lastEventId == null) {
      onSequence?.call(1);
      yield const HermesTokenDelta('Low tide ');
      throw _noNetwork;
    }
    if (!_reached) throw _noNetwork;
    resumedFrom.add(lastEventId);
    onSequence?.call(2);
    yield const HermesTokenDelta('is at ');
    await Future<void>.delayed(const Duration(minutes: 1));
    onSequence?.call(3);
    yield const HermesTokenDelta('noon.');
    yield const HermesRunDone();
  }
}

final class _Answers implements HttpClientAdapter {
  _Answers(this.answers);

  final List<Object> answers;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final answer = answers.length > 1 ? answers.removeAt(0) : answers.single;
    if (answer case DioException(:final response?)) {
      return ResponseBody.fromString('{}', response.statusCode!);
    }
    if (answer is! Map<String, dynamic>) throw answer;
    return ResponseBody.fromString(
      jsonEncode(answer),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

/// The answer once its turn has ended, and whether Hermes was in reach, as told.
/// [said] hears each time that the answer has more.
Future<({ChatMessage answer, List<bool> reach})> _answer(
  _Api api, {
  required bool responses,
  AppLifecyclePort? lifecycle,
  void Function(String text)? said,
  CancelToken? stop,
}) async {
  final reach = <bool>[];
  final wait = HermesReachWait(tell: reach.add, lifecycle: lifecycle);
  var answer = ChatMessage(
    id: 'a',
    role: 'assistant',
    content: '',
    timestamp: DateTime.utc(2026),
  );
  void add(String text) {
    answer = answer.copyWith(content: answer.content + text);
    said?.call(answer.content);
  }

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
      cancelToken: stop,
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
      // A proxy that answers for a Hermes that isn't there, or turns us away.
      for (final (status, out) in [
        (502, true),
        (503, true),
        (504, true),
        (401, false),
        (403, false),
        (404, false),
        (null, false),
      ])
        (
          WebSocketChannelException.from(
            WebSocketException('not upgraded', status),
          ),
          out,
        ),
      (const HandshakeException('not trusted'), false),
      (TimeoutException('late'), true),
      (HermesGatewaySignInRequired(), false),
      (StateError('closed'), false),
      (null, false),
    ]) {
      check(because: '$error', hermesOutOfReach(error)).equals(out);
    }
  });

  /// Ordering: every wait is used up, the app comes to the front while the next
  /// try is out, and that try fails.
  fakeTimeTest(
    'an app that comes back during a try gets its tries again',
    () async {
      final lifecycle = FakeAppLifecycle()..emit(AppLifecyclePhase.resumed);
      final wait = HermesReachWait(
        lifecycle: lifecycle,
        delays: const [Duration(seconds: 1), Duration(seconds: 2)],
      );
      check(await wait.again()).isTrue();
      check(await wait.again()).isTrue();
      lifecycle
        ..emit(AppLifecyclePhase.paused)
        ..emit(AppLifecyclePhase.resumed);
      await Future<void>.delayed(Duration.zero);

      check(await wait.again()).isTrue();
      check(await wait.again()).isTrue();
      check(await wait.again()).isFalse();
    },
  );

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
  fakeTimeTest('a run kept for after a restart is asked for on when the tries '
      'are used up, and says that Hermes is out of reach', () async {
    final (:answer, :reach) = await _answer(
      _Api([
        for (var i = 0; i < kHermesReachDelays.length + 5; i++) _noNetwork,
        whole[false]!,
      ], queued: true),
      responses: false,
    );
    check(answer.error).isNull();
    check(answer.content).equals('Low tide is at noon.');
    check(reach).deepEquals([false, true]);
  });

  for (final (long, back) in const [
    ('a moment', Duration(seconds: 2)),
    ('longer', Duration(seconds: 8)),
  ]) {
    fakeTimeTest('the words of a run go on where they were once Hermes is in '
        'reach again after $long, not at its end only', () async {
      final api = _Away(back);
      final from = clock.now();
      final words = <String, Duration>{};
      final (:answer, reach: _) = await _answer(
        api,
        responses: false,
        said: (text) => words[text] = clock.now().difference(from),
      );
      check(answer.error).isNull();
      check(answer.content).equals('Low tide is at noon.');
      check(api.resumedFrom).deepEquals([1]);
      check(words.keys)
          .deepEquals(['Low tide ', 'Low tide is at ', 'Low tide is at noon.']);
      check(words['Low tide is at ']!).isLessThan(const Duration(seconds: 30));
    });
  }

  fakeTimeTest('a run stopped while Hermes is out of reach is looked at no more',
      () async {
    final api = _Away(const Duration(days: 1));
    final stop = CancelToken();
    final lifecycle = FakeAppLifecycle();
    final reading = _answer(
      api,
      responses: false,
      stop: stop,
      lifecycle: lifecycle,
    );
    await Future<void>.delayed(const Duration(seconds: 12));
    check(api.looks).isNotEmpty();
    check(lifecycle.isHeard).isTrue();
    final looks = api.looks.length;
    stop.cancel();
    final (:answer, reach: _) = await reading;
    await Future<void>.delayed(const Duration(minutes: 10));
    check(answer.error).isNull();
    check(answer.content).equals('Low tide ');
    check(api.looks).length.equals(looks);
    check(lifecycle.isHeard).isFalse();
  });

  fakeTimeTest('a run says that its end is not known where Hermes stays out of '
      'reach after its first words', () async {
    final lifecycle = FakeAppLifecycle();
    final (:answer, reach: _) = await _answer(
      _Away(const Duration(days: 1)),
      responses: false,
      lifecycle: lifecycle,
    );
    check(lifecycle.isHeard).isFalse();
    check(answer.error?.failure?.known).equals(AnswerErrorCode.hermesUnsure);
    check(answer.content).equals('Low tide ');
  });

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

    fakeTimeTest(
      'a $kind says that its end is not known where Hermes stays out '
      'of reach, or keeps refusing',
      () async {
        for (final error in [
          _noNetwork,
          _dio(DioExceptionType.badResponse, status: 500),
        ]) {
          final (:answer, reach: _) = await _answer(
            _Api([error]),
            responses: responses,
          );
          check(answer.error?.failure?.known)
              .equals(AnswerErrorCode.hermesUnsure);
        }
      },
    );

    /// The quick reads are over after two minutes.
    fakeTimeTest('a $kind that Hermes still works on is waited for', () async {
      final working = {
        'id': responses ? 'resp-1' : 'run-1',
        'status': responses ? 'in_progress' : 'running',
      };
      final (:answer, reach: _) = await _answer(
        _Api([for (var i = 0; i < 200; i++) working, whole[responses]!]),
        responses: responses,
      );
      check(answer.error).isNull();
      check(answer.content).equals('Low tide is at noon.');

      // One that never ends is given up, with what it said so far.
      final (answer: endless, reach: _) = await _answer(
        _Api([working]),
        responses: responses,
      );
      check(endless.error?.failure?.known).equals(AnswerErrorCode.hermesUnsure);
      check(endless.content).equals('Low tide ');
    });

    /// Ordering: a first read starts the time that the recovery has (half an
    /// hour); the app stays without a network in the background for longer; the
    /// read after it comes back still goes out.
    fakeTimeTest(
      'a $kind is read after a wait longer than its reads may take',
      () async {
        final lifecycle = FakeAppLifecycle()..emit(AppLifecyclePhase.paused);
        final reading = _answer(
          _Api([
            for (var i = 0; i <= kHermesReachDelays.length; i++) _noNetwork,
            whole[responses]!,
          ]),
          responses: responses,
          lifecycle: lifecycle,
        );
        await Future<void>.delayed(const Duration(minutes: 45));
        lifecycle.emit(AppLifecyclePhase.resumed);

        final (:answer, reach: _) = await reading;
        check(answer.error).isNull();
        check(answer.content).equals('Low tide is at noon.');
      },
    );
  }
}
