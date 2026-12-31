import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_error_surface.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_errors.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_stream_parser.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestActiveConversationNotifier extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

class _FakeHermesApiService extends HermesApiService {
  _FakeHermesApiService(
    this.events, {
    this.runResult = const {},
    this.runResults = const [],
    this.eventsOverride,
    this.runStreamError,
    this.eventStreamLimits,
    this.createRunGate,
    this.createRunError,
    this.createRunErrorStack,
    this.getRunGate,
    this.getRunError,
    this.stopRunGate,
    this.stopRunError,
    this.responseEvents = const [],
    this.responseEventsOverride,
    this.responseStreamError,
    this.responseEventStreamLimits,
    this.responseSessionId,
    this.responseResult = const {},
    this.responseResults,
    this.getResponseError,
    this.getResponseErrorStack,
    this.cancelTokenOnCreateError = false,
    this.cancelTokenOnStreamError = false,
    this.cancelTokenOnRecoveryError = false,
    this.resolveUnknownReceipt = const {
      'status': 'terminal',
      'outcome': 'interrupted',
    },
    this.resolveUnknownErrors = const [],
    HermesConfig? serviceConfig,
    HermesStreamLimits serviceStreamLimits = const HermesStreamLimits(),
  }) : super(
         config:
             serviceConfig ??
             HermesConfig(enabled: true, baseUrl: 'http://x', apiKey: 'k'),
         dio: Dio(),
         streamLimits: serviceStreamLimits,
       );

  final List<HermesRunEvent> events;
  final Map<String, dynamic> runResult;
  final List<Map<String, dynamic>> runResults;
  final Stream<HermesRunEvent>? eventsOverride;
  final Object? runStreamError;
  final HermesStreamLimits? eventStreamLimits;
  final Completer<String>? createRunGate;
  final Object? createRunError;
  final StackTrace? createRunErrorStack;
  final Completer<Map<String, dynamic>>? getRunGate;
  final Object? getRunError;
  final Completer<void>? stopRunGate;
  final Object? stopRunError;
  final List<HermesRunEvent> responseEvents;
  final Stream<HermesRunEvent>? responseEventsOverride;
  final Object? responseStreamError;
  final HermesStreamLimits? responseEventStreamLimits;
  final String? responseSessionId;
  final Map<String, dynamic> responseResult;
  final List<Map<String, dynamic>>? responseResults;
  final Object? getResponseError;
  final StackTrace? getResponseErrorStack;
  final bool cancelTokenOnCreateError;
  final bool cancelTokenOnStreamError;
  final bool cancelTokenOnRecoveryError;
  final Map<String, dynamic> resolveUnknownReceipt;
  final List<Object> resolveUnknownErrors;
  final List<(String, String, int)> resolvedUnknownRuns = [];
  var getRunCalls = 0;
  var streamResponseCalls = 0;
  var getResponseCalls = 0;
  final List<String> stoppedRuns = [];
  CancelToken? lastStopCancelToken;
  HermesChatInput? lastResponseInput;
  String? lastResponseSessionId;
  String? lastResponseConversation;
  String? lastResponsePreviousResponseId;
  List<Map<String, dynamic>>? lastResponseConversationHistory;
  String? lastResponseInstructions;
  CancelToken? lastResponseCancelToken;
  CancelToken? lastRunEventsCancelToken;
  List<Map<String, dynamic>>? lastRunConversationHistory;

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    lastRunConversationHistory = conversationHistory;
    final error = createRunError;
    if (error != null) {
      if (cancelTokenOnCreateError && cancelToken != null) {
        signalHermesInternalCancellation(cancelToken);
      }
      final stackTrace = createRunErrorStack;
      if (stackTrace != null) Error.throwWithStackTrace(error, stackTrace);
      throw error;
    }
    return Future.any([
      createRunGate?.future ?? Future.value('run-1'),
      ?cancelToken?.whenCancel.then((error) => throw error),
    ]);
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) {
    lastRunEventsCancelToken = cancelToken;
    final streamError = runStreamError;
    final source = streamError == null
        ? (eventsOverride ?? Stream<HermesRunEvent>.fromIterable(events))
        : _failedHermesStream(
            streamError,
            cancelToken: cancelToken,
            cancelBeforeError: cancelTokenOnStreamError,
          );
    final limits = eventStreamLimits;
    if (limits == null) return source;
    return guardHermesEventStream(
      source,
      cancelToken: cancelToken ?? CancelToken(),
      limits: limits,
    );
  }

  @override
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) async {
    final index = getRunCalls++;
    if (getRunGate != null) return getRunGate!.future;
    final error = getRunError;
    if (error != null) {
      if (cancelTokenOnRecoveryError &&
          cancelToken != null &&
          !cancelToken.isCancelled) {
        signalHermesInternalCancellation(cancelToken);
      }
      throw error;
    }
    if (runResults.isNotEmpty) {
      return runResults[index.clamp(0, runResults.length - 1)];
    }
    return runResult;
  }

  @override
  Future<Map<String, dynamic>> resolveUnknownRun(
    String runId, {
    required String admissionId,
    required int executionGeneration,
    CancelToken? cancelToken,
  }) async {
    final attempt = resolvedUnknownRuns.length;
    resolvedUnknownRuns.add((runId, admissionId, executionGeneration));
    if (attempt < resolveUnknownErrors.length) {
      throw resolveUnknownErrors[attempt];
    }
    return resolveUnknownReceipt;
  }

  @override
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async {
    stoppedRuns.add(runId);
    lastStopCancelToken = cancelToken;
    await stopRunGate?.future;
    final error = stopRunError;
    if (error != null) throw error;
  }

  @override
  Future<HermesResponseStream> streamResponse(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    streamResponseCalls++;
    lastResponseInput = input;
    lastResponseSessionId = sessionId;
    lastResponseConversation = conversation;
    lastResponsePreviousResponseId = previousResponseId;
    lastResponseConversationHistory = conversationHistory;
    lastResponseInstructions = instructions;
    lastResponseCancelToken = cancelToken;
    final streamError = responseStreamError;
    final source = streamError == null
        ? (responseEventsOverride ??
              Stream<HermesRunEvent>.fromIterable(responseEvents))
        : _failedHermesStream(
            streamError,
            cancelToken: cancelToken,
            cancelBeforeError: cancelTokenOnStreamError,
          );
    final limits = responseEventStreamLimits;
    return HermesResponseStream(
      events: limits == null
          ? source
          : guardHermesEventStream(
              source,
              cancelToken: cancelToken ?? CancelToken(),
              limits: limits,
            ),
      sessionId: responseSessionId,
    );
  }

  @override
  Future<Map<String, dynamic>> getResponse(
    String responseId, {
    CancelToken? cancelToken,
  }) async {
    getResponseCalls++;
    final error = getResponseError;
    if (error != null) {
      if (cancelTokenOnRecoveryError &&
          cancelToken != null &&
          !cancelToken.isCancelled) {
        signalHermesInternalCancellation(cancelToken);
      }
      final stackTrace = getResponseErrorStack;
      if (stackTrace != null) Error.throwWithStackTrace(error, stackTrace);
      throw error;
    }
    final results = responseResults;
    if (results != null && results.isNotEmpty) {
      final requestedIndex = getResponseCalls - 1;
      final index = requestedIndex < results.length
          ? requestedIndex
          : results.length - 1;
      return results[index];
    }
    return responseResult;
  }
}

/// Serves one scripted run stream per connection, numbering events like
/// Hermes v0.21.7+, and records each connection's `Last-Event-ID`.
class _ResumingRunApi extends _FakeHermesApiService {
  _ResumingRunApi(this.connections, {super.runResult, this.failResumeWith})
    : super(const []);

  final List<List<(int?, HermesRunEvent)>> connections;
  final Object? failResumeWith;
  final List<int?> lastEventIds = [];

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) async* {
    final index = lastEventIds.length;
    lastEventIds.add(lastEventId);
    final failure = failResumeWith;
    if (index > 0 && failure != null) throw failure;
    if (index >= connections.length) return;
    for (final (seq, event) in connections[index]) {
      if (seq != null) onSequence?.call(seq);
      yield event;
    }
  }
}

class _TransientResponseRecoveryApi extends _FakeHermesApiService {
  _TransientResponseRecoveryApi()
    : super(
        const [],
        responseResult: const {
          'id': 'resp-retry',
          'object': 'response',
          'created_at': 1,
          'status': 'completed',
          'output': [
            {
              'type': 'message',
              'id': 'msg-retry',
              'role': 'assistant',
              'status': 'completed',
              'content': [
                {'type': 'output_text', 'text': 'Recovered after retry'},
              ],
            },
          ],
        },
      );

  @override
  Future<Map<String, dynamic>> getResponse(
    String responseId, {
    CancelToken? cancelToken,
  }) {
    if (getResponseCalls++ == 0) {
      throw DioException(
        requestOptions: RequestOptions(path: '/v1/responses/$responseId'),
      );
    }
    return Future<Map<String, dynamic>>.value(responseResult);
  }
}

Stream<HermesRunEvent> _failedHermesStream(
  Object error, {
  required CancelToken? cancelToken,
  required bool cancelBeforeError,
}) async* {
  if (cancelBeforeError && cancelToken != null && !cancelToken.isCancelled) {
    signalHermesInternalCancellation(cancelToken);
  }
  throw error;
}

Future<bool> _dispatchFakeHermesResponse({
  required _FakeHermesApiService service,
  required HermesRunRegistry registry,
  required String assistantMessageId,
  HermesRunKey? runKey,
  HermesRunKey Function()? currentRunKey,
  required HermesChatInput input,
  String? sessionId,
  String? conversation,
  String? previousResponseId,
  List<Map<String, dynamic>>? conversationHistory,
  String? instructions,
  String? reasoningEffort,
  CancelToken? cancelToken,
  int maxRecoveryPolls = 120,
  Duration recoveryPollInterval = const Duration(seconds: 1),
  FutureOr<void> Function(String? sessionId)? onSessionEstablished,
  FutureOr<void> Function()? onCompletedSuccessfully,
  required void Function(String content) appendContent,
  void Function(String content)? replaceContent,
  required void Function(ChatStatusUpdate update) appendStatus,
  void Function(String text)? prefillComposer,
  required void Function(ChatMessage Function(ChatMessage) updater)
  updateMessage,
  required void Function() finishStreaming,
  required void Function() completeStreamingUi,
}) => dispatchHermesTurn(
  startTurn: (turnCancelToken) => service.streamResponseWithReasoning(
    input,
    sessionId: sessionId,
    conversation: conversation,
    previousResponseId: previousResponseId,
    conversationHistory: conversationHistory,
    instructions: instructions,
    reasoningEffort: reasoningEffort,
    cancelToken: turnCancelToken,
  ),
  sensitiveValues: service.config.sensitiveValues,
  recoverResponse: hermesResponseRecoverer(service),
  registry: registry,
  assistantMessageId: assistantMessageId,
  runKey: runKey,
  currentRunKey: currentRunKey,
  cancelToken: cancelToken,
  maxRecoveryPolls: maxRecoveryPolls,
  recoveryPollInterval: recoveryPollInterval,
  onSessionEstablished: onSessionEstablished,
  onCompletedSuccessfully: onCompletedSuccessfully,
  appendContent: appendContent,
  replaceContent: replaceContent,
  appendStatus: appendStatus,
  prefillComposer: prefillComposer,
  updateMessage: updateMessage,
  finishStreaming: finishStreaming,
  completeStreamingUi: completeStreamingUi,
);

void main() {
  test('OpenWebUI Hermes run identity includes authentication epoch', () {
    final database = Object();
    final api = Object();
    final epochA = Object();
    final epochB = Object();
    final identityA = HermesRunBackendIdentity.openWebUi(
      database: database,
      api: api,
      authSessionEpoch: epochA,
    );
    final sameA = HermesRunBackendIdentity.openWebUi(
      database: database,
      api: api,
      authSessionEpoch: epochA,
    );
    final identityB = HermesRunBackendIdentity.openWebUi(
      database: database,
      api: api,
      authSessionEpoch: epochB,
    );

    expect(identityA, sameA);
    expect(identityA, isNot(identityB));
  });

  test('inline run id binding rejects stale response generations', () {
    final registry = HermesRunRegistry();
    final key = legacyHermesRunKey('response-message');
    final staleToken = registry.registerPending(key, onCancelled: () {});
    final currentToken = registry.registerPending(key, onCancelled: () {});

    check(registry.bindRunId(key, cancelToken: staleToken, runId: 'stale-run'))
        .isFalse();
    check(registry.runIdFor(key)).isNull();
    check(
      registry.bindRunId(key, cancelToken: currentToken, runId: 'current-run'),
    ).isTrue();
    check(registry.runIdFor(key)).equals('current-run');
    check(
      registry.bindRunId(key, cancelToken: currentToken, runId: 'other-run'),
    ).isFalse();
    check(registry.runIdFor(key)).equals('current-run');
  });

  group('dispatchHermesResponse', () {
    test('forwards typed input and response chain context', () async {
      final input = HermesChatInput.multimodal([
        HermesInputTextPart('What is shown?'),
        HermesInputImagePart('data:image/png;base64,aGVsbG8='),
      ]);
      const history = <Map<String, dynamic>>[
        {'role': 'user', 'content': 'Earlier question'},
        {'role': 'assistant', 'content': 'Earlier answer'},
      ];
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [HermesRunDone()],
        responseSessionId: 'session-from-header',
      );
      String? establishedSession;

      final completed = await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'response-message',
        input: input,
        sessionId: 'session-1',
        previousResponseId: 'resp-previous',
        conversationHistory: history,
        instructions: 'Be concise',
        onSessionEstablished: (sessionId) => establishedSession = sessionId,
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(fake.streamResponseCalls).equals(1);
      check(identical(fake.lastResponseInput, input)).isTrue();
      check(fake.lastResponseSessionId).equals('session-1');
      check(fake.lastResponsePreviousResponseId).equals('resp-previous');
      check(fake.lastResponseConversation).isNull();
      expect(fake.lastResponseConversationHistory, equals(history));
      check(fake.lastResponseInstructions).equals('Be concise');
      check(establishedSession).equals('session-from-header');
      check(completed).isTrue();
    });

    // A Desktop turn that streamed its error copy before failing showed the
    // copy as a reply above the card that explains it.
    test('a classified failure clears the copy streamed before it', () async {
      Future<ChatMessage> run(HermesErrorSurface? surface) async {
        final fake = _FakeHermesApiService(
          const [],
          responseEvents: [
            const HermesTokenDelta('Synthetic copy'),
            HermesRunError('Synthetic failure', surface: surface),
            const HermesRunDone(),
          ],
        );
        var message = ChatMessage(
          id: 'm',
          role: 'assistant',
          content: '',
          timestamp: DateTime.fromMillisecondsSinceEpoch(0),
        );
        await _dispatchFakeHermesResponse(
          service: fake,
          registry: HermesRunRegistry(),
          assistantMessageId: message.id,
          input: HermesChatInput.text('hi'),
          appendContent: (text) =>
              message = message.copyWith(content: message.content + text),
          replaceContent: (text) => message = message.copyWith(content: text),
          appendStatus: (_) {},
          updateMessage: (updater) => message = updater(message),
          finishStreaming: () {},
          completeStreamingUi: () {},
        );
        return message;
      }

      final failed = await run(
        const HermesErrorSurface(
          layer: HermesErrorLayer.provider,
          code: 'context_overflow',
          retryable: false,
        ),
      );
      check(failed.content).isEmpty();
      check(failed.error?.content).equals('Synthetic failure');
      check(
        hermesErrorSurfaceOf(failed)?.kind,
      ).equals(HermesErrorKind.contextOverflow);

      // A partial answer, and a failure without a card, keep their text.
      final partial = await run(
        const HermesErrorSurface(
          layer: HermesErrorLayer.provider,
          code: 'truncated',
          retryable: true,
          partial: true,
        ),
      );
      check(partial.content).equals('Synthetic copy');
      check((await run(null)).content).equals('Synthetic copy');
    });

    test('pre-cancelled response reports no successful dispatch', () async {
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [HermesRunDone()],
      );
      final cancelToken = CancelToken()..cancel('stopped');

      final completed = await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'cancelled-response',
        input: HermesChatInput.text('hello'),
        cancelToken: cancelToken,
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(completed).isFalse();
      check(fake.streamResponseCalls).equals(0);
    });

    test('records response identity and transport metadata', () async {
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [
          HermesResponseCreated('resp-1'),
          HermesRunDone(),
        ],
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: message.id,
        input: HermesChatInput.text('hello'),
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(message.metadata?['transport']).equals(kHermesTransport);
      check(message.metadata?['hermesTransportMode'])
          .equals(kHermesResponsesMode);
      check(message.metadata?['hermesResponseId']).equals('resp-1');
      check(message.metadata?['hermesRunId']).isNull();
    });

    test('binds inline approvals to their run id', () async {
      final registry = HermesRunRegistry();
      final runKey = hermesRunKey(
        ownerConversationId: 'conversation-1',
        assistantMessageId: 'm',
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      Object? approvalGeneration;
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [
          HermesApprovalRequested(
            approvalId: 'approval-1',
            summary: 'Write the file?',
            raw: {
              'run_id': 'run-attachment',
              'choices': ['once', 'deny'],
            },
          ),
          HermesRunDone(),
        ],
      );

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: registry,
        assistantMessageId: message.id,
        runKey: runKey,
        input: HermesChatInput.text('hello'),
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) {
          message = updater(message);
          if (message.metadata?[kHermesApprovalMeta] != null) {
            approvalGeneration = registry.generationTokenFor(
              runKey,
              runId: 'run-attachment',
            );
          }
        },
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      final approval = message.metadata?[kHermesApprovalMeta] as Map;
      check(approval['runId']).equals('run-attachment');
      check(approval['approvalId']).equals('approval-1');
      check(approval['choices'] as List<Object?>).deepEquals(['once', 'deny']);
      check(approvalGeneration).isNotNull();
    });

    test('routes Desktop slash prefill back to the composer', () async {
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [
          HermesComposerPrefill('edited prompt'),
          HermesRunDone(),
        ],
      );
      String? prefill;

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'prefill-message',
        input: HermesChatInput.text('/undo'),
        prefillComposer: (text) => prefill = text,
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(prefill).equals('edited prompt');
    });

    test('reconciles deltas with final output without duplication', () async {
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [
          HermesResponseCreated('resp-1'),
          HermesTokenDelta('Hello'),
          HermesTokenDelta(' world'),
          HermesFinalOutput('Hello world'),
          HermesRunDone(),
        ],
      );
      final content = StringBuffer();

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: HermesChatInput.text('hello'),
        appendContent: content.write,
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(content.toString()).equals('Hello world');
    });

    test('a final output that is a strict prefix of the streamed text does not '
        'truncate it', () async {
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [
          HermesResponseCreated('resp-prefix'),
          HermesTokenDelta('Hello'),
          HermesTokenDelta(' world, full streamed answer'),
          HermesFinalOutput('Hello'),
          HermesRunDone(),
        ],
      );
      final content = StringBuffer();
      String? replaced;

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: HermesChatInput.text('hello'),
        appendContent: content.write,
        replaceContent: (value) => replaced = value,
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(replaced).isNull();
      check(content.toString()).equals('Hello world, full streamed answer');
    });

    test('many tiny response deltas reconcile in exact order', () async {
      const deltaCount = 20000;
      final expected = List<String>.filled(deltaCount, 'x').join();
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: <HermesRunEvent>[
          const HermesResponseCreated('resp-many-deltas'),
          for (var index = 0; index < deltaCount; index++)
            const HermesTokenDelta('x'),
          HermesFinalOutput(expected),
          const HermesRunDone(),
        ],
      );
      final content = StringBuffer();

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: HermesChatInput.text('hello'),
        appendContent: content.write,
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      ).timeout(const Duration(seconds: 5));

      check(content.length).equals(deltaCount);
      check(content.toString()).equals(expected);
    });

    test(
      'response transport applies the shared Hermes status budget',
      () async {
        const uniqueToolCount = 2000;
        final fake = _FakeHermesApiService(
          const [],
          responseEvents: [
            const HermesResponseCreated('resp-many-tools'),
            const HermesReasoningDelta('plan'),
            for (var index = 0; index < uniqueToolCount; index++)
              HermesToolProgress(toolName: 'response_tool_$index', done: false),
            for (var index = 0; index < uniqueToolCount; index++)
              HermesToolProgress(toolName: 'response_tool_$index', done: true),
            const HermesRunDone(),
          ],
        );
        final statuses = <ChatStatusUpdate>[];

        await _dispatchFakeHermesResponse(
          service: fake,
          registry: HermesRunRegistry(),
          assistantMessageId: 'm',
          input: HermesChatInput.text('hello'),
          appendContent: (_) {},
          appendStatus: statuses.add,
          updateMessage: (_) {},
          finishStreaming: () {},
          completeStreamingUi: () {},
        );

        expect(
          statuses.where((status) => status.action == 'hermes_tools_omitted'),
          hasLength(1),
        );
        expect(
          statuses
              .where(
                (status) => status.action?.startsWith('hermes_tool_') ?? false,
              )
              .length,
          (kMaxHermesStatusRowsPerTurn - 2) * 2,
        );
        expect(
          statuses.length,
          lessThanOrEqualTo(kMaxHermesStatusRowsPerTurn * 2),
        );
      },
    );

    test('appends a final-only response', () async {
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [
          HermesResponseCreated('resp-1'),
          HermesFinalOutput('Only the final response'),
          HermesRunDone(),
        ],
      );
      final content = StringBuffer();

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: HermesChatInput.text('hello'),
        appendContent: content.write,
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(content.toString()).equals('Only the final response');
    });

    test('surfaces response guard failures without recovery', () async {
      final cancelToken = CancelToken();
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [
          HermesTokenDelta('x'),
          HermesTokenDelta('x'),
          HermesTokenDelta('x'),
          HermesTokenDelta('x'),
        ],
        responseEventStreamLimits: const HermesStreamLimits(
          idleTimeout: Duration(seconds: 1),
          maxDuration: Duration(seconds: 1),
          maxCharacters: 3,
          maxEvents: 100,
        ),
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: message.id,
        input: HermesChatInput.text('hello'),
        cancelToken: cancelToken,
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(cancelToken.isCancelled).isTrue();
      check(fake.getResponseCalls).equals(0);
      check(message.error).isNotNull();
      expect(message.error?.failure?.code, 'hermesUnsure');
    });

    test(
      'surfaces a malformed UTF-8 response stream after parser cancellation',
      () async {
        final cancelToken = CancelToken();
        final fake = _FakeHermesApiService(
          const [],
          responseStreamError: const FormatException('Invalid UTF-8 byte'),
          cancelTokenOnStreamError: true,
        );
        var message = ChatMessage(
          id: 'm',
          role: 'assistant',
          content: '',
          timestamp: DateTime.fromMillisecondsSinceEpoch(0),
        );

        await _dispatchFakeHermesResponse(
          service: fake,
          registry: HermesRunRegistry(),
          assistantMessageId: message.id,
          input: HermesChatInput.text('hello'),
          cancelToken: cancelToken,
          appendContent: (_) {},
          appendStatus: (_) {},
          updateMessage: (updater) => message = updater(message),
          finishStreaming: () {},
          completeStreamingUi: () {},
        );

        check(cancelToken.isCancelled).isTrue();
        check(fake.getResponseCalls).equals(0);
        check(message.error?.failure?.code).equals('hermesUnsure');
      },
    );

    test(
      'local response cancellation wins over queued provider failures',
      () async {
        final listened = Completer<void>();
        final events = StreamController<HermesRunEvent>(
          onListen: listened.complete,
        );
        addTearDown(() async {
          if (!events.isClosed) await events.close();
        });
        final cancelToken = CancelToken();
        final fake = _FakeHermesApiService(
          const [],
          responseEventsOverride: events.stream,
        );
        var message = ChatMessage(
          id: 'm',
          role: 'assistant',
          content: '',
          timestamp: DateTime.fromMillisecondsSinceEpoch(0),
        );

        final dispatch = _dispatchFakeHermesResponse(
          service: fake,
          registry: HermesRunRegistry(),
          assistantMessageId: message.id,
          input: HermesChatInput.text('hello'),
          cancelToken: cancelToken,
          appendContent: (_) {},
          appendStatus: (_) {},
          updateMessage: (updater) => message = updater(message),
          finishStreaming: () {},
          completeStreamingUi: () {},
        );
        await listened.future;
        cancelToken.cancel('user stopped');
        events.add(const HermesRunError('Hermes response was cancelled.'));
        events.addError(const FormatException('truncated after stop'));
        await dispatch;

        check(message.error).isNull();
        check(fake.getResponseCalls).equals(0);
      },
    );

    test('cancellation closes the stream without stopping a run', () async {
      final listened = Completer<void>();
      final cancelled = Completer<void>();
      final events = StreamController<HermesRunEvent>(
        onListen: listened.complete,
        onCancel: cancelled.complete,
      );
      addTearDown(() async {
        if (!events.isClosed) await events.close();
      });
      final fake = _FakeHermesApiService(
        const [],
        responseEventsOverride: events.stream,
      );
      final registry = HermesRunRegistry();
      var finished = false;
      var completedUi = false;

      final dispatch = _dispatchFakeHermesResponse(
        service: fake,
        registry: registry,
        assistantMessageId: 'm',
        input: HermesChatInput.text('hello'),
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () => finished = true,
        completeStreamingUi: () => completedUi = true,
      );
      await listened.future;
      await Future<void>.delayed(Duration.zero);

      final cancellation = registry.cancel(legacyHermesRunKey('m'));
      check(cancellation).isNotNull();
      await cancellation!;
      await dispatch.timeout(const Duration(seconds: 1));
      await cancelled.future.timeout(const Duration(seconds: 1));

      check(fake.lastResponseCancelToken).isNotNull();
      check(fake.lastResponseCancelToken!.isCancelled).isTrue();
      check(fake.stoppedRuns).isEmpty();
      check(finished).isTrue();
      check(completedUi).isTrue();
    });

    test(
      'terminal response ignores hostile subscription cleanup failures',
      () async {
        const errorSecret = 'response-cancel-error-secret';
        const stackSecret = 'response-cancel-stack-secret';
        final logs = <String>[];
        final uncaughtErrors = <Object>[];
        final previousDebugPrint = debugPrint;
        final events = StreamController<HermesRunEvent>(
          onCancel: () => Future<void>.error(
            StateError(errorSecret),
            StackTrace.fromString(stackSecret),
          ),
        );
        final content = StringBuffer();
        final cancelToken = CancelToken();
        final fake = _FakeHermesApiService(
          const [],
          responseEventsOverride: events.stream,
        );
        var finished = 0;
        var completedUi = 0;
        debugPrint = (message, {wrapWidth}) {
          if (message != null) logs.add(message);
        };

        try {
          await runZonedGuarded(() async {
            final dispatch = _dispatchFakeHermesResponse(
              service: fake,
              registry: HermesRunRegistry(),
              assistantMessageId: 'm',
              input: HermesChatInput.text('hello'),
              cancelToken: cancelToken,
              appendContent: content.write,
              appendStatus: (_) {},
              updateMessage: (_) {},
              finishStreaming: () => finished++,
              completeStreamingUi: () => completedUi++,
            );
            events.add(const HermesTokenDelta('answer'));
            events.add(const HermesFinalOutput('answer'));
            events.add(const HermesRunDone());

            await dispatch.timeout(const Duration(seconds: 1));
            await Future<void>.delayed(Duration.zero);
          }, (error, stackTrace) => uncaughtErrors.add(error));
        } finally {
          debugPrint = previousDebugPrint;
          await events.close();
        }

        check(content.toString()).equals('answer');
        check(finished).equals(1);
        check(completedUi).equals(1);
        check(cancelToken.isCancelled).isTrue();
        check(fake.lastResponseCancelToken).identicalTo(cancelToken);
        check(uncaughtErrors).isEmpty();
        final combinedLogs = logs.join('\n');
        check(combinedLogs).contains('response-subscription-cleanup-failed');
        check(combinedLogs).not((value) => value.contains(errorSecret));
        check(combinedLogs).not((value) => value.contains(stackSecret));
      },
    );

    test('recovers a completed response after the stream drops', () async {
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [HermesResponseCreated('resp-recover')],
        responseResult: const {
          'id': 'resp-recover',
          'object': 'response',
          'created_at': 1,
          'status': 'completed',
          'output': [
            {
              'type': 'message',
              'id': 'msg-recover',
              'role': 'assistant',
              'status': 'completed',
              'content': [
                {'type': 'output_text', 'text': 'Recovered response'},
              ],
            },
          ],
        },
      );
      final content = StringBuffer();

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: HermesChatInput.text('hello'),
        appendContent: content.write,
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(fake.getResponseCalls).equals(1);
      check(content.toString()).equals('Recovered response');
    });

    test('response recovery never falls back past its output guard', () async {
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [HermesResponseCreated('resp-refusal')],
        responseResult: const {
          'id': 'resp-refusal',
          'object': 'response',
          'created_at': 1,
          'status': 'completed',
          'output': [
            {
              'type': 'message',
              'id': 'msg-refusal',
              'role': 'assistant',
              'status': 'completed',
              'content': [
                {'type': 'refusal', 'refusal': 'denied'},
              ],
            },
          ],
        },
        serviceStreamLimits: const HermesStreamLimits(maxCharacters: 3),
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: message.id,
        input: HermesChatInput.text('hello'),
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(fake.getResponseCalls).equals(1);
      check(message.error?.failure?.code).equals('hermesUnsure');
    });

    test('recovery waits while a stored response is queued', () async {
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [HermesResponseCreated('resp-queued')],
        responseResults: const [
          {
            'id': 'resp-queued',
            'object': 'response',
            'created_at': 1,
            'status': 'queued',
            'output': <dynamic>[],
          },
          {
            'id': 'resp-queued',
            'object': 'response',
            'created_at': 1,
            'status': 'completed',
            'output': [
              {
                'type': 'message',
                'id': 'msg-queued',
                'role': 'assistant',
                'status': 'completed',
                'content': [
                  {'type': 'output_text', 'text': 'Ready now'},
                ],
              },
            ],
          },
        ],
      );
      final content = StringBuffer();

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: HermesChatInput.text('hello'),
        recoveryPollInterval: Duration.zero,
        appendContent: content.write,
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(fake.getResponseCalls).equals(2);
      check(content.toString()).equals('Ready now');
    });

    test('checkpoint recovery retries a transient response failure', () async {
      final fake = _TransientResponseRecoveryApi();

      final recovered = await recoverHermesCheckpoint(
        service: fake,
        responseId: 'resp-retry',
        transportMode: kHermesResponsesMode,
        cancelToken: CancelToken(),
        maxPolls: 3,
        pollInterval: Duration.zero,
      );

      check(fake.getResponseCalls).equals(2);
      check(recovered).isNotNull();
      check(recovered!.status).equals('completed');
      check(recovered.text).equals('Recovered after retry');
    });

    test(
      'recovers a sparse stored response from older Hermes servers',
      () async {
        final fake = _FakeHermesApiService(
          const [],
          responseEvents: const [HermesResponseCreated('resp-legacy')],
          responseResult: const {
            'status': 'completed',
            'output': 'Legacy response',
          },
        );
        final content = StringBuffer();

        await _dispatchFakeHermesResponse(
          service: fake,
          registry: HermesRunRegistry(),
          assistantMessageId: 'm',
          input: HermesChatInput.text('hello'),
          appendContent: content.write,
          appendStatus: (_) {},
          updateMessage: (_) {},
          finishStreaming: () {},
          completeStreamingUi: () {},
        );

        check(content.toString()).equals('Legacy response');
      },
    );

    test('recovery errors use safe UI and value-free diagnostics', () async {
      const apiKey = 'recovery-api-secret';
      const sessionKey = 'recovery-session-secret';
      const errorSecret = 'provider-recovery-error-secret';
      const stackSecret = 'provider-recovery-stack-secret';
      final logs = <String>[];
      final previousDebugPrint = debugPrint;
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [HermesResponseCreated('resp-recover')],
        getResponseError: StateError(
          '$apiKey $sessionKey $errorSecret\n'
          '${List<String>.filled(1000, 'x').join()}',
        ),
        getResponseErrorStack: StackTrace.fromString(stackSecret),
        serviceConfig: const HermesConfig(
          enabled: true,
          baseUrl: 'http://x',
          apiKey: apiKey,
          sessionKey: sessionKey,
        ),
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      debugPrint = (value, {wrapWidth}) {
        if (value != null) logs.add(value);
      };

      try {
        await _dispatchFakeHermesResponse(
          service: fake,
          registry: HermesRunRegistry(),
          assistantMessageId: message.id,
          input: HermesChatInput.text('hello'),
          appendContent: (_) {},
          appendStatus: (_) {},
          updateMessage: (updater) => message = updater(message),
          finishStreaming: () {},
          completeStreamingUi: () {},
        );
      } finally {
        debugPrint = previousDebugPrint;
      }

      check(fake.getResponseCalls).equals(3);
      check(message.error).isNotNull();
      check(message.error?.failure?.code).equals('hermesUnsure');
      final combinedLogs = logs.join('\n');
      check(combinedLogs).contains('response-stream-error');
      check(combinedLogs).not((value) => value.contains(apiKey));
      check(combinedLogs).not((value) => value.contains(sessionKey));
      check(combinedLogs).not((value) => value.contains(errorSecret));
      check(combinedLogs).not((value) => value.contains(stackSecret));
    });

    test(
      'surfaces malformed stored response after decoder cancellation',
      () async {
        final fake = _FakeHermesApiService(
          const [],
          responseEvents: const [HermesResponseCreated('resp-malformed')],
          getResponseError: const FormatException('invalid recovery JSON'),
          cancelTokenOnRecoveryError: true,
        );
        var message = ChatMessage(
          id: 'm',
          role: 'assistant',
          content: '',
          timestamp: DateTime.fromMillisecondsSinceEpoch(0),
        );

        await _dispatchFakeHermesResponse(
          service: fake,
          registry: HermesRunRegistry(),
          assistantMessageId: message.id,
          input: HermesChatInput.text('hello'),
          appendContent: (_) {},
          appendStatus: (_) {},
          updateMessage: (updater) => message = updater(message),
          finishStreaming: () {},
          completeStreamingUi: () {},
        );

        check(fake.getResponseCalls).equals(1);
        check(message.error?.failure?.code).equals('hermesUnsure');
      },
    );

    test('recovery errors preserve a useful HTTP status', () async {
      final options = RequestOptions(path: '/v1/responses/resp-recover');
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [HermesResponseCreated('resp-recover')],
        getResponseError: DioException(
          requestOptions: options,
          response: Response<void>(requestOptions: options, statusCode: 429),
        ),
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );

      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: message.id,
        input: HermesChatInput.text('hello'),
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(message.error?.failure?.code).equals('hermesUnsure');
    });
  });

  test('create-run errors use safe UI and value-free diagnostics', () async {
    const apiKey = 'create-api-secret';
    const sessionKey = 'create-session-secret';
    const stackSecret = 'create-provider-stack-secret';
    final logs = <String>[];
    final previousDebugPrint = debugPrint;
    final fake = _FakeHermesApiService(
      const [],
      createRunError: StateError(
        '$apiKey\n$sessionKey ${List<String>.filled(1000, 'x').join()}',
      ),
      createRunErrorStack: StackTrace.fromString(stackSecret),
      serviceConfig: const HermesConfig(
        enabled: true,
        baseUrl: 'http://x',
        apiKey: apiKey,
        sessionKey: sessionKey,
      ),
    );
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );
    var finished = false;
    var completedUi = false;
    debugPrint = (value, {wrapWidth}) {
      if (value != null) logs.add(value);
    };

    try {
      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: message.id,
        input: 'hi',
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () => finished = true,
        completeStreamingUi: () => completedUi = true,
      );
    } finally {
      debugPrint = previousDebugPrint;
    }

    check(message.error?.failure?.code).equals('hermesUnsure');
    check(finished).isTrue();
    check(completedUi).isTrue();
    final combinedLogs = logs.join('\n');
    check(combinedLogs).contains('create-run-failed');
    check(combinedLogs).not((value) => value.contains(apiKey));
    check(combinedLogs).not((value) => value.contains(sessionKey));
    check(combinedLogs).not((value) => value.contains(stackSecret));
  });

  test(
    'an internally cancelled create guard still surfaces invalid response',
    () async {
      final fake = _FakeHermesApiService(
        const [],
        createRunError: const FormatException('oversized create envelope'),
        cancelTokenOnCreateError: true,
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      var finished = false;
      var completedUi = false;

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: message.id,
        input: 'hi',
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () => finished = true,
        completeStreamingUi: () => completedUi = true,
      );

      check(message.error?.failure?.code).equals('hermesUnsure');
      check(finished).isTrue();
      check(completedUi).isTrue();
    },
  );

  test('dispatchHermesRun maps events onto chat callbacks', () async {
    final fake = _FakeHermesApiService([
      const HermesToolProgress(toolName: 'web_search', done: false),
      const HermesTokenDelta('Hello'),
      const HermesTokenDelta(' world'),
      const HermesToolProgress(toolName: 'web_search', done: true),
      const HermesApprovalRequested(approvalId: 'a1', summary: 'ok?'),
      const HermesRunDone(),
    ]);

    final content = StringBuffer();
    final statuses = <ChatStatusUpdate>[];
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );
    var finished = false;
    var completedUi = false;
    const history = <Map<String, dynamic>>[
      {'role': 'user', 'content': 'earlier'},
      {'role': 'assistant', 'content': 'prior answer'},
    ];

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      conversationHistory: history,
      appendContent: content.write,
      appendStatus: statuses.add,
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () => finished = true,
      completeStreamingUi: () => completedUi = true,
    );

    check(content.toString()).equals('Hello world');
    expect(fake.lastRunConversationHistory, equals(history));
    check(statuses).has((s) => s.length, 'length').equals(2);
    check(statuses.first.done).equals(false);
    check(statuses.last.done).equals(true);

    check(message.metadata?['transport']).equals(kHermesTransport);
    check(message.metadata?['hermesRunId']).equals('run-1');

    final approval = message.metadata?[kHermesApprovalMeta] as Map?;
    check(approval).isNotNull();
    check(approval!['state']).equals('pending');
    check(approval['approvalId']).equals('a1');

    check(finished).isTrue();
    check(completedUi).isTrue();
  });

  group('coded Hermes refusals', () {
    HermesApiException refusal(int status, String code) => HermesApiException(
      requestOptions: RequestOptions(path: '/v1/runs'),
      statusCode: status,
      code: code,
    );

    Future<(ChatMessage, List<ChatStatusUpdate>, List<String>)> dispatch(
      DioException error,
    ) async {
      final fake = _FakeHermesApiService(const [], createRunError: error);
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      final statuses = <ChatStatusUpdate>[];
      final refusals = <String>[];
      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        sessionId: 'lighthouse-log',
        appendContent: (_) {},
        appendStatus: statuses.add,
        updateMessage: (updater) => message = updater(message),
        onSessionRefused: refusals.add,
        finishStreaming: () {},
        completeStreamingUi: () {},
      );
      return (message, statuses, refusals);
    }

    test('a session owned elsewhere explains itself and is reported', () async {
      final (message, _, refusals) = await dispatch(
        refusal(409, HermesApiErrorCode.permissionDenied),
      );
      check(message.error?.content).isNotNull().contains('Continue in a Copy');
      check(refusals).deepEquals(['permission_denied']);
    });

    test('a deleted session asks for a new chat', () async {
      final (message, _, refusals) = await dispatch(
        refusal(409, HermesApiErrorCode.notFound),
      );
      check(message.error?.failure?.code).equals('hermesChatGone');
      check(refusals).deepEquals(['not_found']);
    });

    test('a saved, queued input is not an error', () async {
      final (message, statuses, refusals) = await dispatch(
        refusal(503, HermesApiErrorCode.admissionQueued),
      );
      check(message.error).isNull();
      check(statuses.single.action).equals('hermes_run_queued');
      check(statuses.single.description).isNotNull().contains('Don\'t send');
      check(refusals).isEmpty();
    });

    test('draining refusals ask to retry shortly', () async {
      final (message, _, _) = await dispatch(refusal(503, 'runtime_draining'));
      check(message.error?.failure?.code).equals('serverProblem');
    });
  });

  test('a settled approval closes its card and keeps it closed', () async {
    final fake = _FakeHermesApiService([
      const HermesApprovalRequested(
        approvalId: 'prm_aa11',
        summary: 'remove a cache folder',
        executionGeneration: 5,
      ),
      const HermesPromptSettled(promptId: 'prm_other', kind: 'approval'),
      const HermesRunDone(),
    ]);
    final settledFake = _FakeHermesApiService([
      const HermesApprovalRequested(
        approvalId: 'prm_aa11',
        summary: 'remove a cache folder',
        executionGeneration: 5,
      ),
      const HermesPromptSettled(promptId: 'prm_aa11', kind: 'approval'),
      const HermesRunDone(),
    ]);

    Future<Map?> approvalAfter(_FakeHermesApiService service) async {
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      await dispatchHermesRun(
        service: service,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        maxRecoveryPolls: 1,
        recoveryPollInterval: Duration.zero,
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );
      return message.metadata?[kHermesApprovalMeta] as Map?;
    }

    final unrelated = await approvalAfter(fake);
    check(unrelated!['state']).equals('pending');
    check(unrelated['executionGeneration']).equals(5);

    final settled = await approvalAfter(settledFake);
    check(settled!['state']).equals('settled');
    check(settled['approvalId']).equals('prm_aa11');
  });

  test(
    'reasoning status text is bounded, redacted, and control-safe',
    () async {
      const apiKey = 'reasoning-api-secret';
      const sessionKey = 'reasoning-session-secret';
      final fake = _FakeHermesApiService(
        [
          HermesReasoningDelta(
            '$apiKey\u0000\n$sessionKey '
            'Authorization: Bearer reflected-reasoning-token '
            '${List<String>.filled(200, '😀').join()}',
          ),
          const HermesRunDone(),
        ],
        serviceConfig: const HermesConfig(
          enabled: true,
          baseUrl: 'http://x',
          apiKey: apiKey,
          sessionKey: sessionKey,
        ),
      );
      final statuses = <ChatStatusUpdate>[];

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        appendContent: (_) {},
        appendStatus: statuses.add,
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      final description = statuses.single.description ?? '';
      check(description).startsWith('Thinking…');
      check(description).not((value) => value.contains(apiKey));
      check(description).not((value) => value.contains(sessionKey));
      check(description)
          .not((value) => value.contains('reflected-reasoning-token'));
      check(description).not((value) => value.contains('\u0000'));
      check(description).not((value) => value.contains('\n'));
      check(description.replaceFirst('Thinking… ', '').runes.length)
          .isLessOrEqual(kMaxHermesStatusDetailCharacters);
    },
  );

  test(
    'many distinct reasoning deltas stop mutating status after the detail cap',
    () async {
      final fragments = List<String>.generate(5000, (index) => 'r$index;');
      final fake = _FakeHermesApiService([
        for (final fragment in fragments) HermesReasoningDelta(fragment),
        const HermesRunDone(),
      ]);
      final statuses = <ChatStatusUpdate>[];

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        appendContent: (_) {},
        appendStatus: statuses.add,
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      final expectedDetail = String.fromCharCodes(
        fragments.join().runes.take(kMaxHermesStatusDetailCharacters),
      );
      expect(statuses, isNotEmpty);
      expect(
        statuses.length,
        lessThanOrEqualTo(kMaxHermesStatusDetailCharacters),
      );
      expect(statuses.every((status) => status.action == 'reasoning'), isTrue);
      expect(statuses.last.description, 'Thinking… $expectedDetail');
      expect(
        statuses.last.description!.replaceFirst('Thinking… ', '').runes.length,
        kMaxHermesStatusDetailCharacters,
      );
      expect(statuses.last.description, isNot(contains('r4999')));
    },
  );

  test(
    'many unique Hermes tools keep notifier history and mutation work bounded',
    () async {
      const uniqueToolCount = 2000;
      final fake = _FakeHermesApiService([
        const HermesReasoningDelta('plan'),
        for (var index = 0; index < uniqueToolCount; index++)
          HermesToolProgress(toolName: 'tool_$index', done: false),
        const HermesReasoningDelta(' safely'),
        for (var index = 0; index < uniqueToolCount; index++)
          HermesToolProgress(toolName: 'tool_$index', done: true),
        const HermesRunDone(),
      ]);
      final container = ProviderContainer(
        overrides: [
          activeConversationProvider.overrideWith(
            () => _TestActiveConversationNotifier(),
          ),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(chatMessagesProvider.notifier);
      notifier.setMessages([
        ChatMessage(
          id: 'bounded-tools',
          role: 'assistant',
          content: '',
          timestamp: DateTime.fromMillisecondsSinceEpoch(0),
          isStreaming: true,
        ),
      ]);

      var notifications = 0;
      var maxHistoryLength = 0;
      final subscription = container.listen<List<ChatMessage>>(
        chatMessagesProvider,
        (_, next) {
          notifications++;
          maxHistoryLength = max(
            maxHistoryLength,
            next.single.statusHistory.length,
          );
        },
        fireImmediately: false,
      );
      addTearDown(subscription.close);

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'bounded-tools',
        input: 'hi',
        appendContent: (_) {},
        appendStatus: (update) =>
            notifier.appendStatusUpdate('bounded-tools', update),
        updateMessage: (update) =>
            notifier.updateMessageById('bounded-tools', update),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      final message = container.read(chatMessagesProvider).single;
      final history = message.statusHistory;
      expect(maxHistoryLength, lessThanOrEqualTo(kMaxHermesStatusRowsPerTurn));
      expect(history, hasLength(kMaxHermesStatusRowsPerTurn - 1));
      expect(hermesThoughtsOf(message.metadata), [
        (at: 0, text: 'plan\n\nsafely'),
      ]);
      final admittedTools = history
          .where((status) => status.action?.startsWith('hermes_tool_') ?? false)
          .toList(growable: false);
      expect(admittedTools, hasLength(kMaxHermesStatusRowsPerTurn - 2));
      expect(admittedTools.every((status) => status.done == true), isTrue);
      final overflow = history.singleWhere(
        (status) => status.action == 'hermes_tools_omitted',
      );
      expect(overflow.done, isTrue);
      expect(overflow.description, 'Additional Hermes tool activity omitted');
      expect(
        notifications,
        // Each thought's place in the answer is one more.
        lessThanOrEqualTo(kMaxHermesStatusRowsPerTurn * 2 + 2),
      );
    },
  );

  test(
    'approval summary is safe while a valid opaque id stays exact',
    () async {
      const apiKey = 'approval-api-secret';
      const sessionKey = 'approval-session-secret';
      const approvalId = 'approval_opaque-123';
      final fake = _FakeHermesApiService(
        [
          HermesApprovalRequested(
            approvalId: approvalId,
            summary:
                '$apiKey\u0000\n$sessionKey '
                'Authorization: Bearer reflected-approval-token '
                '${List<String>.filled(700, '😀').join()}',
          ),
          const HermesRunDone(),
        ],
        serviceConfig: const HermesConfig(
          enabled: true,
          baseUrl: 'http://x',
          apiKey: apiKey,
          sessionKey: sessionKey,
        ),
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: message.id,
        input: 'hi',
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      final approval = message.metadata?[kHermesApprovalMeta] as Map;
      check(approval['approvalId']).equals(approvalId);
      final summary = approval['summary'] as String? ?? '';
      check(summary.runes.length)
          .isLessOrEqual(kMaxHermesApprovalSummaryCharacters);
      check(summary).not((value) => value.contains(apiKey));
      check(summary).not((value) => value.contains(sessionKey));
      check(summary).not((value) => value.contains('reflected-approval-token'));
      check(summary).not((value) => value.contains('\u0000'));
      check(summary).not((value) => value.contains('\n'));
    },
  );

  test('unsafe approval identifiers fail closed without metadata', () async {
    const apiKey = 'approval-id-api-secret';
    final unsafeIds = <String>[
      apiKey,
      'approval\ncontrol',
      List<String>.filled(kMaxHermesOpaqueIdentifierCharacters + 1, 'a').join(),
    ];

    for (final approvalId in unsafeIds) {
      final fake = _FakeHermesApiService(
        [
          HermesApprovalRequested(approvalId: approvalId),
          const HermesRunDone(),
        ],
        serviceConfig: const HermesConfig(
          enabled: true,
          baseUrl: 'http://x',
          apiKey: apiKey,
        ),
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: message.id,
        input: 'hi',
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(message.metadata?[kHermesApprovalMeta]).isNull();
      check(message.error?.failure?.code).equals('hermesUnsure');
    }
  });

  test('failed tool detail is visible in its completed status', () async {
    final fake = _FakeHermesApiService(const [
      HermesToolProgress(toolName: 'web_search', done: false),
      HermesToolProgress(
        toolName: 'web_search',
        done: true,
        detail: 'provider unavailable',
        failed: true,
      ),
      HermesRunDone(),
    ]);
    final statuses = <ChatStatusUpdate>[];

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      appendContent: (_) {},
      appendStatus: statuses.add,
      updateMessage: (_) {},
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(statuses).length.equals(2);
    check(statuses.first.description).equals('web_search');
    check(statuses.first.action).equals('hermes_tool_web_search');
    check(statuses.last)
      ..has(
        (status) => status.description,
        'description',
      ).equals('web_search failed: provider unavailable')
      ..has(
        (status) => status.action,
        'action',
      ).equals('hermes_tool_web_search')
      ..has((status) => status.done, 'done').equals(true);
  });

  test(
    'distinct terminal-only invocations of the same tool remain visible',
    () async {
      final fake = _FakeHermesApiService(const [
        HermesToolProgress(
          toolName: 'web_search',
          done: true,
          detail: 'timeout',
          failed: true,
        ),
        HermesToolProgress(
          toolName: 'web_search',
          done: true,
          detail: 'permission denied',
          failed: true,
        ),
        HermesRunDone(),
      ]);
      final statuses = <ChatStatusUpdate>[];

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        appendContent: (_) {},
        appendStatus: statuses.add,
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(statuses.map((status) => status.description).toList()).deepEquals([
        'web_search failed: timeout',
        'web_search failed: permission denied',
      ]);
    },
  );

  test('exact duplicate terminal tool frames are suppressed', () async {
    const terminal = HermesToolProgress(
      toolName: 'web_search',
      done: true,
      detail: 'timeout',
      failed: true,
    );
    final fake = _FakeHermesApiService(const [
      terminal,
      terminal,
      HermesRunDone(),
    ]);
    final statuses = <ChatStatusUpdate>[];

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      appendContent: (_) {},
      appendStatus: statuses.add,
      updateMessage: (_) {},
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(statuses).length.equals(1);
    check(statuses.single.description).equals('web_search failed: timeout');
  });

  test(
    'hostile tool names are bounded, redacted, and keep stable identity',
    () async {
      const apiKey = 'tool-api-secret';
      const sessionKey = 'tool-session-secret';
      final hostileName =
          '$apiKey\u0000\n$sessionKey '
          'Authorization: Bearer reflected-token '
          '${List<String>.filled(1000, 'x').join()}';
      final fake = _FakeHermesApiService(
        [
          HermesToolProgress(toolName: hostileName, done: false),
          HermesToolProgress(
            toolName: hostileName,
            done: true,
            detail: 'failed safely',
            failed: true,
          ),
          const HermesRunDone(),
        ],
        serviceConfig: const HermesConfig(
          enabled: true,
          baseUrl: 'http://x',
          apiKey: apiKey,
          sessionKey: sessionKey,
        ),
      );
      final statuses = <ChatStatusUpdate>[];

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        appendContent: (_) {},
        appendStatus: statuses.add,
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(statuses).length.equals(2);
      final started = statuses.first;
      final completed = statuses.last;
      check(started.action).equals(completed.action);
      final action = started.action;
      final description = started.description;
      check(action).isNotNull();
      check(description).isNotNull();
      expect(action, matches(r'^hermes_tool_opaque_[0-9a-f]{16}$'));
      check(description!.runes.length)
          .isLessOrEqual(kMaxHermesToolNameCharacters);
      final persisted = <String>[
        started.action ?? '',
        started.description ?? '',
        completed.action ?? '',
        completed.description ?? '',
      ].join('\n');
      check(persisted).not((value) => value.contains(apiKey));
      check(persisted).not((value) => value.contains(sessionKey));
      check(persisted).not((value) => value.contains('reflected-token'));
      check(persisted).not((value) => value.contains('\u0000'));
      expect(completed.description, endsWith('failed: failed safely'));
    },
  );

  test('a credential-only tool name uses a neutral stable label', () async {
    const apiKey = 'tool-name-is-the-api-key';
    final fake = _FakeHermesApiService(
      const [
        HermesToolProgress(toolName: apiKey, done: false),
        HermesToolProgress(toolName: apiKey, done: true),
        HermesRunDone(),
      ],
      serviceConfig: const HermesConfig(
        enabled: true,
        baseUrl: 'http://x',
        apiKey: apiKey,
      ),
    );
    final statuses = <ChatStatusUpdate>[];

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      appendContent: (_) {},
      appendStatus: statuses.add,
      updateMessage: (_) {},
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(statuses.map((status) => status.description).toList())
        .deepEquals(['Hermes tool', 'Hermes tool']);
    check(statuses.first.action).equals(statuses.last.action);
    check(statuses.first.action ?? '').not((value) => value.contains(apiKey));
  });

  test(
    'opaque tool identities stay distinct after display truncation',
    () async {
      final sharedPrefix = List<String>.filled(100, 'p').join();
      final firstName = '${sharedPrefix}a';
      final secondName = '${sharedPrefix}b';
      final fake = _FakeHermesApiService([
        HermesToolProgress(toolName: firstName, done: false),
        HermesToolProgress(toolName: secondName, done: false),
        HermesToolProgress(toolName: firstName, done: true),
        HermesToolProgress(toolName: secondName, done: true),
        const HermesRunDone(),
      ]);
      final statuses = <ChatStatusUpdate>[];

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        appendContent: (_) {},
        appendStatus: statuses.add,
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(statuses).length.equals(4);
      check(statuses[0].description).equals(statuses[1].description);
      check(statuses[0].action).equals(statuses[2].action);
      check(statuses[1].action).equals(statuses[3].action);
      expect(statuses[0].action, isNot(equals(statuses[1].action)));
    },
  );

  test('run error events are bounded, redacted, and control-safe', () async {
    const apiKey = 'event-api-secret';
    const sessionKey = 'event-session-secret';
    final fake = _FakeHermesApiService(
      [
        HermesRunError(
          '$apiKey\u0000\n$sessionKey '
          'Authorization: Bearer reflected-token '
          '${List<String>.filled(1000, 'x').join()}',
        ),
      ],
      serviceConfig: const HermesConfig(
        enabled: true,
        baseUrl: 'http://x',
        apiKey: apiKey,
        sessionKey: sessionKey,
      ),
    );
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      input: 'hi',
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    final error = message.error?.content ?? '';
    check(error).not((value) => value.contains(apiKey));
    check(error).not((value) => value.contains(sessionKey));
    check(error).not((value) => value.contains('reflected-token'));
    check(error).not((value) => value.contains('\u0000'));
    check(error).not((value) => value.contains('\n'));
    check(error.runes.length).isLessOrEqual(kMaxHermesProviderErrorCharacters);
  });

  test('a classified run error leaves its card on the message', () async {
    final fake = _FakeHermesApiService(const [
      HermesRunError(
        'Synthetic overflow',
        surface: HermesErrorSurface(
          layer: HermesErrorLayer.provider,
          code: 'context_overflow',
          retryable: false,
        ),
      ),
    ]);
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      input: 'hi',
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(message.error?.content).equals('Synthetic overflow');
    check(
      hermesErrorSurfaceOf(message)?.kind,
    ).equals(HermesErrorKind.contextOverflow);
  });

  test('appends final output when no deltas streamed', () async {
    final fake = _FakeHermesApiService(const [
      HermesFinalOutput('Only the final'),
      HermesRunDone(),
    ]);
    final content = StringBuffer();
    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      appendContent: content.write,
      appendStatus: (_) {},
      updateMessage: (_) {},
      finishStreaming: () {},
      completeStreamingUi: () {},
    );
    check(content.toString()).equals('Only the final');
  });

  test('does not duplicate when deltas and final output both arrive', () async {
    final fake = _FakeHermesApiService(const [
      HermesTokenDelta('pong'),
      HermesFinalOutput('pong'),
      HermesRunDone(),
    ]);
    final content = StringBuffer();
    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      appendContent: content.write,
      appendStatus: (_) {},
      updateMessage: (_) {},
      finishStreaming: () {},
      completeStreamingUi: () {},
    );
    check(content.toString()).equals('pong');
  });

  test('many tiny run deltas reconcile in exact order', () async {
    const deltaCount = 20000;
    final expected = List<String>.filled(deltaCount, 'y').join();
    final fake = _FakeHermesApiService(<HermesRunEvent>[
      for (var index = 0; index < deltaCount; index++)
        const HermesTokenDelta('y'),
      HermesFinalOutput(expected),
      const HermesRunDone(),
    ]);
    final content = StringBuffer();

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      appendContent: content.write,
      appendStatus: (_) {},
      updateMessage: (_) {},
      finishStreaming: () {},
      completeStreamingUi: () {},
    ).timeout(const Duration(seconds: 5));

    check(content.length).equals(deltaCount);
    check(content.toString()).equals(expected);
  });

  test('surfaces run guard failures without recovery', () async {
    final cancelToken = CancelToken();
    final fake = _FakeHermesApiService(
      const [
        HermesTokenDelta('x'),
        HermesTokenDelta('x'),
        HermesTokenDelta('x'),
        HermesTokenDelta('x'),
      ],
      eventStreamLimits: const HermesStreamLimits(
        idleTimeout: Duration(seconds: 1),
        maxDuration: Duration(seconds: 1),
        maxCharacters: 3,
        maxEvents: 100,
      ),
    );
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      input: 'hello',
      cancelToken: cancelToken,
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(cancelToken.isCancelled).isTrue();
    check(fake.getRunCalls).equals(0);
    check(message.error).isNotNull();
    expect(message.error?.failure?.code, 'hermesUnsure');
  });

  test(
    'surfaces a malformed UTF-8 run stream after parser cancellation',
    () async {
      final cancelToken = CancelToken();
      final fake = _FakeHermesApiService(
        const [],
        runStreamError: const FormatException('Invalid UTF-8 byte'),
        cancelTokenOnStreamError: true,
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: message.id,
        input: 'hello',
        cancelToken: cancelToken,
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(cancelToken.isCancelled).isTrue();
      check(fake.getRunCalls).equals(0);
      check(message.error?.failure?.code).equals('hermesUnsure');
    },
  );

  test('recovers a completed run after the event stream idles', () async {
    final events = StreamController<HermesRunEvent>();
    addTearDown(events.close);
    events.add(const HermesTokenDelta('Recovered'));
    final runCancelToken = CancelToken();
    final fake = _FakeHermesApiService(
      const [],
      eventsOverride: events.stream,
      eventStreamLimits: const HermesStreamLimits(
        idleTimeout: Duration(milliseconds: 10),
        maxDuration: Duration(seconds: 1),
      ),
      runResult: const {'status': 'completed', 'output': 'Recovered answer'},
    );
    final content = StringBuffer();
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      input: 'hello',
      cancelToken: runCancelToken,
      recoveryPollInterval: Duration.zero,
      appendContent: content.write,
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(fake.getRunCalls).equals(1);
    check(content.toString()).equals('Recovered answer');
    check(message.error).isNull();
    check(fake.lastRunEventsCancelToken).isNotNull();
    check(identical(fake.lastRunEventsCancelToken, runCancelToken)).isFalse();
  });

  test('retains the idle error when the run is still active', () async {
    final events = StreamController<HermesRunEvent>();
    addTearDown(events.close);
    final fake = _FakeHermesApiService(
      const [],
      eventsOverride: events.stream,
      eventStreamLimits: const HermesStreamLimits(
        idleTimeout: Duration(milliseconds: 10),
        maxDuration: Duration(seconds: 1),
      ),
      runResult: const {'status': 'running', 'output': ''},
    );
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      input: 'hello',
      recoveryPollInterval: Duration.zero,
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(fake.getRunCalls).equals(1);
    check(message.error?.failure?.code).equals('hermesUnsure');
  });

  test('Stop wins while an idle stream recovery is in flight', () async {
    final events = StreamController<HermesRunEvent>();
    addTearDown(events.close);
    final getRunGate = Completer<Map<String, dynamic>>();
    final registry = HermesRunRegistry();
    final fake = _FakeHermesApiService(
      const [],
      eventsOverride: events.stream,
      eventStreamLimits: const HermesStreamLimits(
        idleTimeout: Duration(milliseconds: 10),
        maxDuration: Duration(seconds: 1),
      ),
      getRunGate: getRunGate,
    );
    final content = StringBuffer();
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );
    final dispatch = dispatchHermesRun(
      service: fake,
      registry: registry,
      assistantMessageId: message.id,
      input: 'hello',
      recoveryPollInterval: Duration.zero,
      appendContent: content.write,
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );
    while (fake.getRunCalls == 0) {
      await Future<void>.delayed(Duration.zero);
    }

    final stop = registry.cancel(legacyHermesRunKey(message.id));
    check(stop).isNotNull();
    getRunGate.complete(const {
      'status': 'completed',
      'output': 'Stale answer',
    });
    await stop;
    await dispatch;

    check(content.toString()).isEmpty();
    check(message.error).isNull();
  });

  test('local run cancellation wins over queued provider failures', () async {
    final listened = Completer<void>();
    final events = StreamController<HermesRunEvent>(
      onListen: listened.complete,
    );
    addTearDown(() async {
      if (!events.isClosed) await events.close();
    });
    final cancelToken = CancelToken();
    final fake = _FakeHermesApiService(const [], eventsOverride: events.stream);
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    final dispatch = dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      input: 'hello',
      cancelToken: cancelToken,
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );
    await listened.future;
    cancelToken.cancel('user stopped');
    events.add(const HermesRunError('Hermes run was cancelled.'));
    events.addError(const FormatException('truncated after stop'));
    await dispatch;

    check(message.error).isNull();
    check(fake.getRunCalls).equals(0);
  });

  test('streamed remote cancellation is not reported as success', () async {
    for (final status in const ['cancelled', 'canceled', 'stopped']) {
      final fake = _FakeHermesApiService(
        const [],
        eventsOverride: parseHermesRunStream(
          Stream<List<int>>.value(
            utf8.encode(
              'event: run.$status\n'
              'data: {"output":"Partial answer"}\n\n',
            ),
          ),
        ),
      );
      var message = ChatMessage(
        id: 'm-$status',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      final content = StringBuffer();

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: message.id,
        input: 'hello',
        appendContent: content.write,
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(content.toString()).equals('Partial answer');
      check(message.error?.failure?.code).equals('cutOff');
      check(fake.getRunCalls).equals(0);
    }
  });

  test('appends missing suffix from authoritative terminal output', () async {
    final fake = _FakeHermesApiService(const [
      HermesTokenDelta('Hello'),
      HermesFinalOutput('Hello world'),
      HermesRunDone(),
    ]);
    final content = StringBuffer();

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      appendContent: content.write,
      appendStatus: (_) {},
      updateMessage: (_) {},
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(content.toString()).equals('Hello world');
  });

  test(
    'replaces streamed text when terminal output corrects its prefix',
    () async {
      final fake = _FakeHermesApiService(const [
        HermesTokenDelta('Helo'),
        HermesFinalOutput('Hello world'),
        HermesRunDone(),
      ]);
      var content = '';

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        appendContent: (delta) => content += delta,
        replaceContent: (value) => content = value,
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(content).equals('Hello world');
    },
  );

  test('terminal event completes dispatch while SSE remains open', () async {
    final events = StreamController<HermesRunEvent>();
    addTearDown(events.close);
    final fake = _FakeHermesApiService(const [], eventsOverride: events.stream);
    final cancelToken = CancelToken();
    final dispatch = dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      cancelToken: cancelToken,
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (_) {},
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    events.add(const HermesRunDone());
    await dispatch.timeout(const Duration(seconds: 1));
    check(cancelToken.isCancelled).isTrue();
  });

  test('terminal run ignores hostile subscription cleanup failures', () async {
    const errorSecret = 'run-cancel-error-secret';
    const stackSecret = 'run-cancel-stack-secret';
    final logs = <String>[];
    final uncaughtErrors = <Object>[];
    final previousDebugPrint = debugPrint;
    final events = StreamController<HermesRunEvent>(
      onCancel: () => Future<void>.error(
        StateError(errorSecret),
        StackTrace.fromString(stackSecret),
      ),
    );
    final cancelToken = CancelToken();
    var finished = 0;
    var completedUi = 0;
    debugPrint = (message, {wrapWidth}) {
      if (message != null) logs.add(message);
    };

    try {
      await runZonedGuarded(() async {
        final dispatch = dispatchHermesRun(
          service: _FakeHermesApiService(
            const [],
            eventsOverride: events.stream,
          ),
          registry: HermesRunRegistry(),
          assistantMessageId: 'm',
          input: 'hi',
          cancelToken: cancelToken,
          appendContent: (_) {},
          appendStatus: (_) {},
          updateMessage: (_) {},
          finishStreaming: () => finished++,
          completeStreamingUi: () => completedUi++,
        );
        events.add(const HermesRunDone());

        await dispatch.timeout(const Duration(seconds: 1));
        await Future<void>.delayed(Duration.zero);
      }, (error, stackTrace) => uncaughtErrors.add(error));
    } finally {
      debugPrint = previousDebugPrint;
      await events.close();
    }

    check(finished).equals(1);
    check(completedUi).equals(1);
    check(cancelToken.isCancelled).isTrue();
    check(uncaughtErrors).isEmpty();
    final combinedLogs = logs.join('\n');
    check(combinedLogs).contains('run-subscription-cleanup-failed');
    check(combinedLogs).not((value) => value.contains(errorSecret));
    check(combinedLogs).not((value) => value.contains(stackSecret));
  });

  test('stop during createRun stops the remote id once it arrives', () async {
    final gate = Completer<String>();
    final registry = HermesRunRegistry();
    final fake = _FakeHermesApiService(const [], createRunGate: gate);
    final dispatch = dispatchHermesRun(
      service: fake,
      registry: registry,
      assistantMessageId: 'm',
      input: 'hi',
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (_) {},
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    registry.cancel(legacyHermesRunKey('m'));
    gate.complete('run-late');

    await dispatch.timeout(const Duration(seconds: 1));
    check(fake.stoppedRuns).deepEquals(['run-late']);
  });

  test('late create cleanup uses a fresh bounded stop token', () async {
    final createGate = Completer<String>();
    final stopGate = Completer<void>();
    final runToken = CancelToken();
    final registry = HermesRunRegistry();
    final fake = _FakeHermesApiService(
      const [],
      createRunGate: createGate,
      stopRunGate: stopGate,
    );
    final dispatch = dispatchHermesRun(
      service: fake,
      registry: registry,
      assistantMessageId: 'm',
      input: 'hi',
      cancelToken: runToken,
      remoteStopTimeout: const Duration(milliseconds: 10),
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (_) {},
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    registry.cancel(legacyHermesRunKey('m'));
    createGate.complete('run-late');
    await dispatch.timeout(const Duration(seconds: 1));

    check(fake.stoppedRuns).deepEquals(['run-late']);
    check(fake.lastStopCancelToken).isNotNull();
    check(identical(fake.lastStopCancelToken, runToken)).isFalse();
    check(fake.lastStopCancelToken!.isCancelled).isTrue();
    stopGate.complete();
  });

  test('local Stop completes cleanup without a cancellation error', () async {
    final events = StreamController<HermesRunEvent>();
    addTearDown(events.close);
    final registry = HermesRunRegistry();
    final fake = _FakeHermesApiService(const [], eventsOverride: events.stream);
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );
    final dispatch = dispatchHermesRun(
      service: fake,
      registry: registry,
      assistantMessageId: 'm',
      input: 'hi',
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    while (registry.runIdFor(legacyHermesRunKey('m')) == null) {
      await Future<void>.delayed(Duration.zero);
    }
    final stop = registry.cancel(legacyHermesRunKey('m'));
    check(stop).isNotNull();
    await stop!;

    await dispatch.timeout(const Duration(seconds: 1));
    check(registry.runIdFor(legacyHermesRunKey('m'))).isNull();
    check(fake.stoppedRuns).deepEquals(['run-1']);
    check(message.error).isNull();
  });

  test(
    'remote stop failure is surfaced without poisoning cancellation',
    () async {
      final events = StreamController<HermesRunEvent>();
      addTearDown(events.close);
      final registry = HermesRunRegistry();
      final fake = _FakeHermesApiService(
        const [],
        eventsOverride: events.stream,
        stopRunError: StateError('offline'),
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      final dispatch = dispatchHermesRun(
        service: fake,
        registry: registry,
        assistantMessageId: 'm',
        input: 'hi',
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      while (registry.runIdFor(legacyHermesRunKey('m')) == null) {
        await Future<void>.delayed(Duration.zero);
      }
      final cancellation = registry.cancel(legacyHermesRunKey('m'));
      check(cancellation).isNotNull();
      await cancellation;
      await dispatch.timeout(const Duration(seconds: 1));

      check(message.error).isNotNull();
      expect(message.error?.failure?.code, 'hermesUnsure');
    },
  );

  test('recovers final output when the event stream drops', () async {
    // Stream ends with no terminal event (dropped); getRun reconciles it.
    final fake = _FakeHermesApiService(
      const [],
      runResult: const {'status': 'completed', 'output': 'Recovered answer'},
    );

    final content = StringBuffer();
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      appendContent: content.write,
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(content.toString()).equals('Recovered answer');
  });

  test('surfaces oversized run recovery after decoder cancellation', () async {
    final fake = _FakeHermesApiService(
      const [],
      getRunError: const HermesStreamGuardException(
        'The Hermes recovery response exceeded Conduit\'s transfer limit.',
      ),
      cancelTokenOnRecoveryError: true,
    );
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      input: 'hello',
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(fake.getRunCalls).equals(1);
    check(message.error?.failure?.code).equals('hermesUnsure');
  });

  test('a model switch held for a confirmation says why', () async {
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesTurn(
      startThrows: HermesTurnStart.notSent,
      startTurn: (_) async =>
          throw const HermesModelSwitchHeld('Synthetic held switch.'),
      sensitiveValues: const [],
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(message.error?.content).equals('Synthetic held switch.');
  });

  // The user's own choice: a note on the turn, not a failure, and the chat
  // hears so it can give the message and the model back.
  test('a model switch the user declined is a note, not an error', () async {
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );
    final statuses = <ChatStatusUpdate>[];
    final declined = <HermesModelSwitchDeclined>[];
    const kept = HermesModelSwitchDeclined(
      model: 'pricier-model',
      previousModel: 'other-model',
    );

    await dispatchHermesTurn(
      startThrows: HermesTurnStart.notSent,
      startTurn: (_) async => throw kept,
      sensitiveValues: const [],
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      appendContent: (_) {},
      appendStatus: statuses.add,
      onModelSwitchDeclined: declined.add,
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(message.error).isNull();
    check(statuses.single.action).equals(kHermesRunNoticeAction);
    check(statuses.single.description).equals(kept.message);
    check(declined).deepEquals([kept]);
  });

  // A Responses turn Hermes saved during a restart carries no response to
  // follow: the chat hears so, to look for the answer in its session.
  test('a turn saved during a restart lets the chat follow it', () async {
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );
    final statuses = <ChatStatusUpdate>[];
    var queued = 0;

    await dispatchHermesTurn(
      startTurn: (_) async => throw HermesApiException(
        requestOptions: RequestOptions(path: '/v1/responses'),
        statusCode: 503,
        code: HermesApiErrorCode.admissionQueued,
      ),
      sensitiveValues: const [],
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      appendContent: (_) {},
      appendStatus: statuses.add,
      onQueued: () => queued++,
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(message.error).isNull();
    check(statuses.single.action).equals('hermes_run_queued');
    check(queued).equals(1);
  });

  test('a gateway that keeps restarting says so', () async {
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesTurn(
      startThrows: HermesTurnStart.notSent,
      startTurn: (_) async =>
          throw const HermesDesktopGatewayStartingException(),
      sensitiveValues: const [],
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(message.error?.failure?.code).equals('serverProblem');
  });

  test(
    'recovery discards a getRun result that arrives after cancellation',
    () async {
      final getRunGate = Completer<Map<String, dynamic>>();
      final runToken = CancelToken();
      final fake = _FakeHermesApiService(const [], getRunGate: getRunGate);
      final content = StringBuffer();
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );

      final dispatch = dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        cancelToken: runToken,
        appendContent: content.write,
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );
      while (fake.getRunCalls == 0) {
        await Future<void>.delayed(Duration.zero);
      }

      runToken.cancel('stopped');
      getRunGate.complete(const {
        'status': 'completed',
        'output': 'Late answer',
      });
      await dispatch.timeout(const Duration(seconds: 1));

      check(content.toString()).isEmpty();
      check(message.error).isNull();
    },
  );

  test('recovery suppresses getRun errors caused by cancellation', () async {
    final getRunGate = Completer<Map<String, dynamic>>();
    final runToken = CancelToken();
    final fake = _FakeHermesApiService(const [], getRunGate: getRunGate);
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    final dispatch = dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      cancelToken: runToken,
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );
    while (fake.getRunCalls == 0) {
      await Future<void>.delayed(Duration.zero);
    }

    runToken.cancel('stopped');
    getRunGate.completeError(StateError('request cancelled'));
    await dispatch.timeout(const Duration(seconds: 1));

    check(message.error).isNull();
  });

  test('recovered remote cancellation is not reported as success', () async {
    for (final status in const ['cancelled', 'canceled', 'stopped']) {
      final fake = _FakeHermesApiService(
        const [],
        runResult: {'status': status, 'output': 'Partial answer'},
      );
      var message = ChatMessage(
        id: 'm-$status',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: message.id,
        input: 'hi',
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(message.error).isNotNull();
    }
  });

  test('recovered incomplete run uses the normal terminal path', () async {
    final fake = _FakeHermesApiService(
      const [],
      runResult: const {'status': 'incomplete', 'output': 'Partial answer'},
    );
    final content = StringBuffer();
    var message = ChatMessage(
      id: 'm-incomplete',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      input: 'hi',
      recoveryPollInterval: Duration.zero,
      appendContent: content.write,
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(fake.getRunCalls).equals(1);
    check(content.toString()).equals('Partial answer');
    // Its text is still the answer: a note, not a failure.
    check(message.error).isNull();
  });

  test('a recovered run that ran out of steps keeps its answer', () async {
    final fake = _FakeHermesApiService(
      const [],
      runResult: const {
        'status': 'failed',
        'output': 'Here is what I found so far.',
        'completed': false,
        'turn_exit_reason': 'budget_exhausted',
      },
    );
    final content = StringBuffer();
    final statuses = <ChatStatusUpdate>[];
    var message = ChatMessage(
      id: 'm-budget',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      input: 'hi',
      recoveryPollInterval: Duration.zero,
      appendContent: content.write,
      appendStatus: statuses.add,
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(content.toString()).equals('Here is what I found so far.');
    check(message.error).isNull();
    check(
      statuses.map((status) => status.description),
    ).contains(kHermesBudgetExhaustedNotice);
  });

  // The stream reads `False`, `None`, `0` and `{}` as no error; recovery
  // read them as a failure.
  test('a budget stop reads a falsy error as no error, like the stream', () {
    for (final error in <Object>['False', 'None', 'null', '0', 0, {}]) {
      check(
        hermesRunEndedOnBudget({
          'status': 'failed',
          'error': error,
          'turn_exit_reason': 'budget_exhausted',
        }),
        because: '$error',
      ).isTrue();
    }
    check(
      hermesRunEndedOnBudget({
        'error': 'provider down',
        'turn_exit_reason': 'budget_exhausted',
      }),
    ).isFalse();
  });

  test('a recovered run status maps to the same note or error everywhere', () {
    check(hermesRecoveredRunNotice(kHermesWrappedUpStatus))
        .equals(kHermesBudgetExhaustedNotice);
    check(hermesRecoveredRunNotice('incomplete'))
        .equals(kHermesIncompleteNotice);
    const hermes = AnswerSource('Hermes');
    String? ended(String status) =>
        hermesRecoveredRunError(status, hermes)?.failure?.code;
    for (final answered in ['incomplete', 'completed', kHermesWrappedUpStatus]) {
      check(ended(answered)).isNull();
    }
    check(ended('interrupted')).equals('hermesUnsure');
    check(ended('failed')).equals('serverProblem');
  });

  test('a recovered run that failed with an error still fails', () async {
    final fake = _FakeHermesApiService(
      const [],
      runResult: const {
        'status': 'failed',
        'output': '',
        'error': 'provider down',
        'turn_exit_reason': 'budget_exhausted',
      },
    );
    var message = ChatMessage(
      id: 'm-failed',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      input: 'hi',
      recoveryPollInterval: Duration.zero,
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(message.error?.failure?.code).equals('serverProblem');
  });

  test(
    'recovery waits for terminal state and ignores running output',
    () async {
      final fake = _FakeHermesApiService(
        const [],
        runResults: const [
          {'status': 'running', 'output': 'Partial'},
          {'status': 'completed', 'output': 'Complete answer'},
        ],
      );
      final content = StringBuffer();

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        appendContent: content.write,
        appendStatus: (_) {},
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      ).timeout(const Duration(seconds: 3));

      check(fake.getRunCalls).equals(2);
      check(content.toString()).equals('Complete answer');
    },
  );

  test('recovery keeps polling an active run, then stops', () async {
    final fake = _FakeHermesApiService(
      const [],
      runResult: const {'status': 'running', 'output': 'Partial'},
    );
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
    );

    await dispatchHermesRun(
      service: fake,
      registry: HermesRunRegistry(),
      assistantMessageId: 'm',
      input: 'hi',
      maxRecoveryPolls: 2,
      recoveryPollInterval: Duration.zero,
      maxExtendedRecoveryPolls: 3,
      extendedRecoveryPollInterval: Duration.zero,
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (updater) => message = updater(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );

    check(fake.getRunCalls).equals(5);
    check(message.error).isNotNull();
  });

  test(
    'recovery surfaces repeated successful responses with unknown status',
    () async {
      final fake = _FakeHermesApiService(
        const [],
        runResult: const {'status': 'mystery', 'output': 'not final'},
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );

      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      ).timeout(const Duration(seconds: 4));

      check(fake.getRunCalls).equals(3);
      check(message.error).isNotNull();
    },
  );

  group('Hermes v0.23 run states', () {
    Future<(ChatMessage, List<ChatStatusUpdate>, String)> recover(
      _FakeHermesApiService fake, {
      int maxRecoveryPolls = 5,
    }) async {
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      final statuses = <ChatStatusUpdate>[];
      final content = StringBuffer();
      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        maxRecoveryPolls: maxRecoveryPolls,
        recoveryPollInterval: Duration.zero,
        maxQueuedPolls: 4,
        queuedPollInterval: Duration.zero,
        appendContent: content.write,
        appendStatus: statuses.add,
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      ).timeout(const Duration(seconds: 4));
      return (message, statuses, content.toString());
    }

    test('an unknown outcome is acknowledged as interrupted', () async {
      final fake = _FakeHermesApiService(
        const [],
        runResult: const {
          'object': 'hermes.run',
          'run_id': 'run-1',
          'status': 'unknown',
          'session_id': 'tidepool-notes',
          'admission_id': 'adm_4c1e',
          'execution_generation': 7,
          'pending_controls': [],
          'output': '',
        },
      );
      final (message, _, _) = await recover(fake);

      check(fake.resolvedUnknownRuns).deepEquals([('run-1', 'adm_4c1e', 7)]);
      check(message.error?.failure?.code).equals('hermesUnsure');
    });

    test('a resolved unknown run that had finished keeps its answer', () async {
      final fake = _FakeHermesApiService(
        const [],
        runResults: const [
          {
            'status': 'unknown',
            'admission_id': 'adm_9d20',
            'execution_generation': 2,
          },
          {'status': 'completed', 'output': 'Seven lanterns were lit.'},
        ],
        resolveUnknownReceipt: const {
          'status': 'terminal',
          'outcome': 'completed',
        },
      );
      final (message, _, content) = await recover(fake);

      check(fake.resolvedUnknownRuns).length.equals(1);
      check(content).equals('Seven lanterns were lit.');
      check(message.error).isNull();
    });

    test('a completed receipt on the last poll keeps the answer', () async {
      final fake = _FakeHermesApiService(
        const [],
        runResults: const [
          {
            'status': 'unknown',
            'admission_id': 'adm_5b10',
            'execution_generation': 4,
          },
          {'status': 'completed', 'output': 'The ferry left at noon.'},
        ],
        resolveUnknownReceipt: const {
          'status': 'terminal',
          'outcome': 'completed',
        },
      );

      final recovered = await recoverHermesCheckpoint(
        service: fake,
        runId: 'run-1',
        cancelToken: CancelToken(),
        maxPolls: 1,
        pollInterval: Duration.zero,
      );

      check(fake.getRunCalls).equals(2);
      check(recovered?.status).equals('completed');
      check(recovered?.text).equals('The ferry left at noon.');
    });

    test('a dropped unknown-run acknowledgement is retried', () async {
      final fake = _FakeHermesApiService(
        const [],
        runResult: const {
          'status': 'unknown',
          'admission_id': 'adm_e2c4',
          'execution_generation': 6,
        },
        resolveUnknownErrors: [
          DioException(
            requestOptions: RequestOptions(path: '/v1/runs/run-1'),
            type: DioExceptionType.connectionError,
          ),
        ],
      );
      final (message, _, _) = await recover(fake);

      check(fake.resolvedUnknownRuns).deepEquals([
        ('run-1', 'adm_e2c4', 6),
        ('run-1', 'adm_e2c4', 6),
      ]);
      check(message.error?.failure?.code).equals('hermesUnsure');
    });

    test('approval waits and server restarts are not malformed', () async {
      final fake = _FakeHermesApiService(
        const [],
        runResults: const [
          {'status': 'waiting_for_approval'},
          {'status': 'waiting_for_approval'},
          {'status': 'waiting_for_approval'},
          {'status': 'interrupted', 'output': ''},
        ],
      );
      final (message, _, _) = await recover(fake);

      check(fake.getRunCalls).equals(4);
      check(message.error?.failure?.code).equals('hermesUnsure');
    });

    test('a run saved during a restart is not a failure', () async {
      final fake = _FakeHermesApiService(
        const [HermesLifecycle('queued')],
        runResults: const [
          {'status': 'queued'},
          {'status': 'running'},
          {'status': 'completed', 'output': 'The kettle is on.'},
        ],
      );
      final (message, statuses, content) = await recover(fake);

      final queued = statuses.where((s) => s.action == 'hermes_run_queued');
      check(queued.map((s) => s.done)).deepEquals([false, true]);
      check(queued.first.description).equals(kHermesRunQueuedMessage);
      check(content).equals('The kettle is on.');
      check(message.error).isNull();
    });

    test('a saved run shows the approval it asks after a restart', () async {
      Map<String, Object?> approval(String id) => {
        'kind': 'approval',
        'prompt_id': id,
        'execution_generation': 3,
        'command': 'make deploy-$id',
        'choices': ['once', 'deny'],
      };
      final shown = <Object?>[];
      final fake = _FakeHermesApiService(
        const [HermesLifecycle('queued')],
        runResults: [
          const {'status': 'queued', 'pending_controls': []},
          {
            'status': 'waiting_for_approval',
            'pending_controls': [approval('prompt-a'), approval('prompt-b')],
          },
          // Listed again: still one card, not a second.
          {
            'status': 'waiting_for_approval',
            'pending_controls': [approval('prompt-a'), approval('prompt-b')],
          },
          // The first was answered: it closes and the next shows.
          {
            'status': 'waiting_for_approval',
            'pending_controls': [approval('prompt-b')],
          },
          const {'status': 'completed', 'output': 'Deployed.'},
        ],
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        maxQueuedPolls: 6,
        queuedPollInterval: Duration.zero,
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) {
          message = updater(message);
          final card = message.metadata?[kHermesApprovalMeta];
          if (card is Map) shown.add('${card['approvalId']}:${card['state']}');
        },
        finishStreaming: () {},
        completeStreamingUi: () {},
      ).timeout(const Duration(seconds: 4));

      check(shown.toSet().toList()).deepEquals([
        'prompt-a:pending',
        'prompt-a:settled',
        'prompt-b:pending',
        'prompt-b:settled',
      ]);
      check(message.error).isNull();
    });

    test('a saved run that outlasts polling stays a notice', () async {
      final fake = _FakeHermesApiService(
        const [HermesLifecycle('queued')],
        getRunError: DioException(
          requestOptions: RequestOptions(path: '/v1/runs/run-1'),
          type: DioExceptionType.connectionError,
        ),
      );
      final (message, statuses, _) = await recover(fake);

      check(fake.getRunCalls).equals(4);
      check(message.error).isNull();
      final queued = statuses.lastWhere((s) => s.action == 'hermes_run_queued');
      check(queued.done).equals(true);
      // Its answer was not fetched: the reply says so and stays recoverable.
      check(statuses.last.action).equals(kHermesRunAwaitingAction);
      check(message.metadata?[kHermesRunAwaitingAnswerKey]).equals(true);
    });

    test('settleUnknownHermesRun acknowledges only unknown runs', () async {
      final unknown = _FakeHermesApiService(
        const [],
        runResult: const {
          'status': 'unknown',
          'admission_id': 'adm_77aa',
          'execution_generation': 3,
        },
      );
      check(await settleUnknownHermesRun(unknown, 'run-9')).isTrue();
      check(unknown.resolvedUnknownRuns).deepEquals([('run-9', 'adm_77aa', 3)]);

      final running = _FakeHermesApiService(
        const [],
        runResult: const {'status': 'running'},
      );
      check(await settleUnknownHermesRun(running, 'run-9')).isFalse();
      check(running.resolvedUnknownRuns).isEmpty();

      final missingIdentity = _FakeHermesApiService(
        const [],
        runResult: const {'status': 'unknown'},
      );
      check(await settleUnknownHermesRun(missingIdentity, 'run-9')).isFalse();
    });
  });

  group('Responses wrap-ups', () {
    test('streamed reasoning is not repeated at the end', () async {
      final statuses = <ChatStatusUpdate>[];
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [
          HermesResponseCreated('resp-1'),
          HermesReasoningDelta('Weigh '),
          HermesReasoningDelta('the parcels.'),
          HermesTokenDelta('Two kilos.'),
          HermesReasoningDelta('Weigh the parcels.', terminal: true),
          HermesFinalOutput('Two kilos.'),
          HermesRunDone(),
        ],
      );
      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: HermesChatInput.text('hi'),
        appendContent: (_) {},
        appendStatus: statuses.add,
        updateMessage: (_) {},
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      final reasoning = statuses
          .where((s) => s.action == 'reasoning')
          .map((s) => s.description);
      check(reasoning.last).equals('Thinking… Weigh the parcels.');
      check(reasoning.where((d) => d!.contains('parcels.Weigh'))).isEmpty();
    });

    // Only a prefix streamed: the rest of the terminal copy was dropped.
    test('terminal reasoning adds what the deltas did not show', () async {
      final statuses = <ChatStatusUpdate>[];
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime(2026),
      );
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [
          HermesResponseCreated('resp-1'),
          HermesReasoningDelta('Weigh the parcels.'),
          HermesTokenDelta('Two kilos.'),
          HermesReasoningDelta(
            'Weigh the parcels.\nRead the scale.',
            terminal: true,
          ),
          HermesFinalOutput('Two kilos.'),
          HermesRunDone(),
        ],
      );
      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: HermesChatInput.text('hi'),
        appendContent: (_) {},
        appendStatus: statuses.add,
        updateMessage: (update) => message = update(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(hermesThoughtsOf(message.metadata).single.text)
          .equals('Weigh the parcels.\n\nRead the scale.');
    });

    test('a terminal copy the deltas do not begin adds nothing', () {
      check(hermesUnstreamedReasoning('Weigh', 'Count the boxes.')).isNull();
      check(
        hermesUnstreamedReasoning('First.Second.', 'First.\nSecond.\nThird.'),
      ).equals('\nThird.');
      check(hermesUnstreamedReasoning('Same.', 'Same.')).equals('');
    });

    test('terminal reasoning shows when nothing was streamed', () async {
      final statuses = <ChatStatusUpdate>[];
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime(2026),
      );
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [
          HermesResponseCreated('resp-1'),
          HermesReasoningDelta('Read the tide table.', terminal: true),
          HermesFinalOutput('High tide is at six.'),
          HermesRunDone(),
        ],
      );
      await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: HermesChatInput.text('hi'),
        appendContent: (_) {},
        appendStatus: statuses.add,
        updateMessage: (update) => message = update(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(statuses).isEmpty();
      check(hermesThoughtsOf(message.metadata)).deepEquals([
        (at: 0, text: 'Read the tide table.'),
      ]);
    });

    test('an incomplete answer is kept with a note, not an error', () async {
      final statuses = <ChatStatusUpdate>[];
      final content = StringBuffer();
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      final fake = _FakeHermesApiService(
        const [],
        responseEvents: const [
          HermesResponseCreated('resp-1'),
          HermesFinalOutput('First half of the list.'),
          HermesRunNotice(kHermesIncompleteNotice),
          HermesRunDone(),
        ],
      );
      final succeeded = await _dispatchFakeHermesResponse(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: HermesChatInput.text('hi'),
        appendContent: content.write,
        appendStatus: statuses.add,
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );

      check(succeeded).isTrue();
      check(content.toString()).equals('First half of the list.');
      check(message.error).isNull();
      check(statuses.single)
        ..has((s) => s.action, 'action').equals('hermes_run_notice')
        ..has(
          (s) => s.description,
          'description',
        ).equals(kHermesIncompleteNotice)
        ..has((s) => s.done, 'done').equals(true);
    });
  });

  group('run stream resume', () {
    Future<(ChatMessage, String)> dispatch(_FakeHermesApiService fake) async {
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      final content = StringBuffer();
      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        recoveryPollInterval: Duration.zero,
        streamResumeDelay: Duration.zero,
        maxExtendedRecoveryPolls: 0,
        appendContent: content.write,
        appendStatus: (_) {},
        updateMessage: (updater) => message = updater(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      ).timeout(const Duration(seconds: 4));
      return (message, content.toString());
    }

    test('a dropped stream resumes after the last seq', () async {
      final fake = _ResumingRunApi([
        [
          (0, const HermesToolProgress(toolName: 'terminal', done: false)),
          (1, const HermesTokenDelta('Low tide ')),
        ],
        [
          (2, const HermesTokenDelta('is at four.')),
          (3, const HermesFinalOutput('Low tide is at four.')),
          (3, const HermesRunDone()),
        ],
      ]);
      final (message, content) = await dispatch(fake);

      check(fake.lastEventIds).deepEquals(<int?>[null, 1]);
      check(content).equals('Low tide is at four.');
      check(fake.getRunCalls).equals(0);
      check(message.error).isNull();
    });

    test('streams without seq are polled, not resumed', () async {
      final fake = _ResumingRunApi(
        [
          [(null, const HermesTokenDelta('Partial'))],
        ],
        runResult: const {'status': 'completed', 'output': 'Partial answer'},
      );
      final (message, content) = await dispatch(fake);

      check(fake.lastEventIds).deepEquals(<int?>[null]);
      check(fake.getRunCalls).equals(1);
      check(content).equals('Partial answer');
      check(message.error).isNull();
    });

    test('resumes stop after attempts without new events', () async {
      final fake = _ResumingRunApi(
        [
          [(5, const HermesTokenDelta('Half'))],
          const [],
          const [],
          const [],
          const [],
        ],
        runResult: const {'status': 'completed', 'output': 'Half done'},
      );
      await dispatch(fake);

      check(fake.lastEventIds).deepEquals(<int?>[null, 5, 5, 5]);
      check(fake.getRunCalls).equals(1);
    });

    test('a question asked while polling shows once from the run', () async {
      const question = {
        'kind': 'clarify',
        'prompt_id': 'prm_q7',
        'execution_generation': 5,
        'question': 'Which branch?',
        'choices': ['main', 'dev'],
        'multi_select': false,
      };
      final fake = _FakeHermesApiService(
        const [HermesTokenDelta('Partial')],
        runResults: const [
          {
            'status': 'running',
            'pending_controls': [question],
          },
          {
            'status': 'running',
            'pending_controls': [question],
          },
          {'status': 'completed', 'output': 'Partial answer'},
        ],
      );
      var changes = 0;
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        recoveryPollInterval: Duration.zero,
        streamResumeDelay: Duration.zero,
        maxExtendedRecoveryPolls: 0,
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) {
          final next = updater(message);
          if (next.metadata?[kHermesDecisionMeta] !=
              message.metadata?[kHermesDecisionMeta]) {
            changes++;
          }
          message = next;
        },
        finishStreaming: () {},
        completeStreamingUi: () {},
      ).timeout(const Duration(seconds: 4));

      final decision = message.metadata![kHermesDecisionMeta] as Map;
      check(decision['requestId']).equals('prm_q7');
      check(decision['runtimeId']).equals('run-1');
      check(decision['executionGeneration']).equals(5);
      check(decision['prompt']).equals('Which branch?');
      // A later poll listing the same question does not reopen its card;
      // the run's end closes it.
      check(changes).equals(2);
      check(decision['state']).equals('resolved');
    });

    // With no stream, only the polls say a question was answered elsewhere
    // or timed out. A reply holds one question card, so a second question
    // waits for the first to close instead of replacing it.
    test('polled questions close when settled, then the next shows', () async {
      Map<String, Object?> question(String id) => {
        'kind': 'clarify',
        'prompt_id': id,
        'execution_generation': 5,
        'question': 'Synthetic question $id?',
      };
      final fake = _FakeHermesApiService(
        const [HermesTokenDelta('Partial')],
        runResults: [
          {
            'status': 'running',
            'pending_controls': [question('prm_a'), question('prm_b')],
          },
          {
            'status': 'running',
            'pending_controls': [question('prm_b')],
          },
          {'status': 'completed', 'output': 'Partial answer'},
        ],
      );
      final seen = <String>[];
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      );
      await dispatchHermesRun(
        service: fake,
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        input: 'hi',
        recoveryPollInterval: Duration.zero,
        streamResumeDelay: Duration.zero,
        maxExtendedRecoveryPolls: 0,
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (updater) {
          message = updater(message);
          final decision = message.metadata?[kHermesDecisionMeta];
          if (decision is Map) {
            final step = '${decision['requestId']} ${decision['state']}';
            if (seen.isEmpty || seen.last != step) seen.add(step);
          }
        },
        finishStreaming: () {},
        completeStreamingUi: () {},
      ).timeout(const Duration(seconds: 4));

      check(seen).deepEquals([
        'prm_a pending',
        'prm_a resolved',
        'prm_b pending',
        'prm_b resolved',
      ]);
    });

    test('a forgotten stream falls back to polling', () async {
      final fake = _ResumingRunApi(
        [
          [(2, const HermesTokenDelta('Half'))],
        ],
        failResumeWith: DioException(
          requestOptions: RequestOptions(path: '/v1/runs/run-1/events'),
          response: Response<void>(
            requestOptions: RequestOptions(path: '/v1/runs/run-1/events'),
            statusCode: 404,
          ),
          type: DioExceptionType.badResponse,
        ),
        runResult: const {'status': 'completed', 'output': 'Half and whole'},
      );
      final (message, content) = await dispatch(fake);

      check(fake.lastEventIds).deepEquals(<int?>[null, 2]);
      check(content).equals('Half and whole');
      check(message.error).isNull();
    });
  });
}
