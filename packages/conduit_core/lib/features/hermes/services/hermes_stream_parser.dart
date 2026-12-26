import 'dart:async';
import 'dart:convert';

import 'package:openai_dart/openai_dart.dart' as openai;

import 'package:conduit_core/models/answer_failure.dart';
import 'package:conduit_core/services/openai_responses_codec.dart';
import 'package:conduit_core/services/sse_frame_scanner.dart';

import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_errors.dart'
    show hermesEndedRunCode;
import 'package:conduit_core/features/hermes/services/hermes_identifier.dart';
import 'package:conduit_core/features/hermes/services/hermes_json_guard.dart';
import 'package:conduit_core/features/hermes/services/hermes_turn_usage.dart';

/// Shown with the answer when Hermes ran out of steps and wrapped up early.
const String kHermesBudgetExhaustedNotice =
    'Hermes reached its step limit, so it wrapped up early.';

/// Shown with the answer when a Responses turn ended `incomplete`.
const String kHermesIncompleteNotice =
    'Hermes stopped before finishing, so this answer may be incomplete.';

/// A restart cut the run off, and Hermes does not know how far it got.
const HermesRunError kHermesUnknownAdmission = HermesRunError(
  'Hermes restarted while this message ran and does not know how far it '
  'got. Check the chat for its reply.',
  code: AnswerErrorCode.hermesUnsure,
);

/// Hermes was asked whether it took the message and did not say.
const HermesRunError kHermesAdmissionUnanswered = HermesRunError(
  'Hermes could not say whether this message ran. Check the chat for its '
  'reply.',
  code: AnswerErrorCode.hermesUnsure,
);

// Keep the lexical decoder ceiling above the typed-output traversal ceiling so
// a moderately over-nested terminal output can still become a useful typed
// error. It remains finite before `jsonDecode` constructs any containers.
const int _maxHermesStreamJsonDepth = 256;

/// Parses a Hermes runs SSE byte stream into typed [HermesRunEvent]s.
///
/// Reuses the shared [SseFrameScanner] for byte-level framing (split frames,
/// CRLF, multibyte UTF-8) and layers Hermes-specific decoding on top.
///
/// Hermes v0.21.7+ numbers every run event with `seq`; [onSequence] receives
/// each one so a dropped stream can resume with `Last-Event-ID`.
Stream<HermesRunEvent> parseHermesRunStream(
  Stream<List<int>> chunks, {
  void Function(int seq)? onSequence,
}) => _parseHermesStream(
  chunks,
  onSequence == null
      ? parseHermesRunFrame
      : (frame) => parseHermesRunFrame(frame, onSequence: onSequence),
);

/// Parses the OpenAI-compatible `/v1/responses` stream with `openai_dart`.
///
/// Hermes versions predating the strict Responses schema can emit sparse
/// lifecycle envelopes or custom aliases. Those frames fall back to the
/// narrow, tolerant Hermes mapper while valid standard frames stay SDK-owned.
Stream<HermesRunEvent> parseHermesResponseStream(Stream<List<int>> chunks) =>
    _parseHermesStream(chunks, parseHermesResponseFrame);

Stream<HermesRunEvent> _parseHermesStream(
  Stream<List<int>> chunks,
  Iterable<HermesRunEvent> Function(SseFrame frame) decodeFrame,
) async* {
  final scanner = SseFrameScanner();
  final textChunks = chunks.transform(utf8.decoder);

  await for (final chunk in textChunks) {
    for (final frame in scanner.addChunk(chunk)) {
      for (final event in decodeFrame(frame)) {
        yield event;
      }
    }
  }
  for (final frame in scanner.close()) {
    for (final event in decodeFrame(frame)) {
      yield event;
    }
  }
}

/// Decodes one Responses SSE frame using the SDK before applying Hermes-only
/// compatibility handling.
Iterable<HermesRunEvent> parseHermesResponseFrame(SseFrame frame) sync* {
  final raw = frame.data.trim();
  if (raw.isEmpty) {
    // Some Hermes versions put terminal lifecycle state entirely in the SSE
    // `event` field. The SDK cannot decode an absent JSON payload, but the
    // tolerant runs mapper deliberately handles these event-only frames.
    yield* parseHermesRunFrame(frame);
    return;
  }
  if (raw == '[DONE]') {
    yield const HermesRunDone();
    return;
  }

  Map<String, dynamic> payload;
  try {
    validateHermesJsonSource(raw, maxDepth: _maxHermesStreamJsonDepth);
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return;
    payload = decoded.cast<String, dynamic>();
  } catch (_) {
    return;
  }

  final declaredType = frame.event?.trim();
  if (payload['type'] == null &&
      declaredType != null &&
      declaredType.isNotEmpty) {
    payload = <String, dynamic>{...payload, 'type': declaredType};
  } else if (payload['type'] == null && payload['event'] is String) {
    payload = <String, dynamic>{...payload, 'type': payload['event']};
  }
  final type = _str(payload['type'])?.trim().toLowerCase();
  if (type == null || type.isEmpty) {
    yield* parseHermesRunFrame(frame);
    return;
  }

  // Hermes exposes tool results as output items for progress rendering. The
  // OpenAI SDK correctly models function-call results as subsequent *input*
  // items, so this Hermes extension is intentionally ignored here; the
  // matching function_call.done frame already closes the visible tool row.
  if ((type == 'response.output_item.added' ||
          type == 'response.output_item.done') &&
      payload['item'] is Map &&
      (payload['item'] as Map)['type'] == 'function_call_output') {
    return;
  }

  if (type == 'error' || type.startsWith('response.')) {
    try {
      final event = OpenAiResponsesCodec.decodeStreamEvent(
        withoutHermesCommentary(payload),
      );
      if (_usageAtEnd(type, payload) case final usage?) yield usage;
      yield* _mapOpenAiResponseEvent(event);
      return;
    } catch (_) {
      // Current and older Hermes servers sometimes omit SDK-required response
      // or item metadata. Preserve that wire compatibility without weakening
      // strict direct OpenAI-compatible adapters.
      yield* parseHermesRunFrame(frame);
      return;
    }
  }

  yield* parseHermesRunFrame(frame);
}

/// What the turn took, by the frame [type] that ends it.
HermesTurnUsage? _usageAtEnd(String? type, Map<String, dynamic> data) {
  if (!const {
    'response.completed',
    'response.incomplete',
    'response.failed',
    'run.completed',
    'run.failed',
    'run.cancelled',
    'run.canceled',
    'run.stopped',
  }.contains(type)) {
    return null;
  }
  final response = data['response'];
  return hermesRequestUsage(
    (response is Map ? response['usage'] : null) ?? data['usage'],
  );
}

Iterable<HermesRunEvent> _mapOpenAiResponseEvent(
  openai.ResponseStreamEvent event,
) sync* {
  switch (event) {
    case openai.ResponseCreatedEvent(:final response):
      yield HermesResponseCreated(response.id);
      yield const HermesLifecycle('created');

    case openai.ResponseQueuedEvent(:final response):
      yield HermesResponseCreated(response.id);
      yield const HermesLifecycle('queued');

    case openai.ResponseInProgressEvent(:final response):
      yield HermesResponseCreated(response.id);
      yield const HermesLifecycle('in_progress');

    case openai.OutputTextDeltaEvent(:final delta):
      if (delta.isNotEmpty) yield HermesTokenDelta(delta);

    case openai.RefusalDeltaEvent(:final delta):
      if (delta.isNotEmpty) yield HermesTokenDelta(delta);

    case openai.ReasoningTextDeltaEvent(:final delta):
      if (delta.isNotEmpty) yield HermesReasoningDelta(delta);

    case openai.ReasoningSummaryTextDeltaEvent(:final delta):
      if (delta.isNotEmpty) yield HermesReasoningDelta(delta);

    case openai.OutputItemAddedEvent(:final item):
      final progress = _sdkToolProgress(item, done: false);
      if (progress != null) yield progress;

    case openai.OutputItemDoneEvent(:final item):
      final progress = _sdkToolProgress(item, done: true);
      if (progress != null) yield progress;

    case openai.ResponseCompletedEvent(:final response):
      yield* _mapTerminalResponse(response);

    case openai.ResponseFailedEvent(:final response):
      yield HermesResponseCreated(response.id);
      yield _failure(
        response.error?.message,
        fallback: 'Hermes response failed.',
      );
      yield const HermesRunDone();

    case openai.ResponseIncompleteEvent(:final response):
      // Hermes reports a turn that stopped short (for example on its step
      // budget) as incomplete; its text is still a usable answer.
      yield HermesResponseCreated(response.id);
      final text = OpenAiResponsesCodec.content(response).text;
      if (text.isNotEmpty) yield HermesFinalOutput(text);
      yield HermesRunNotice(
        _incompleteNotice(response.incompleteDetails?.reason),
      );
      yield const HermesRunDone();

    case openai.ErrorEvent(:final message):
      yield HermesRunError(message);

    case openai.UnknownEvent(:final type, :final rawJson)
        when type == 'response.reasoning.delta' ||
            type == 'response.reasoning_summary.delta':
      final delta = rawJson['delta'] ?? rawJson['text'];
      if (delta is String && delta.isNotEmpty) {
        yield HermesReasoningDelta(delta);
      }

    default:
      break;
  }
}

Iterable<HermesRunEvent> _mapTerminalResponse(openai.Response response) sync* {
  yield HermesResponseCreated(response.id);
  final incomplete = response.status == openai.ResponseStatus.incomplete;
  final statusError = incomplete ? null : _typedResponseError(response);
  if (statusError != null) {
    yield statusError;
    yield const HermesRunDone();
    return;
  }
  final content = OpenAiResponsesCodec.content(response);
  if (content.reasoning.isNotEmpty) {
    yield HermesReasoningDelta(content.reasoning, terminal: true);
  }
  if (content.text.isNotEmpty) yield HermesFinalOutput(content.text);
  if (incomplete) {
    yield HermesRunNotice(
      _incompleteNotice(response.incompleteDetails?.reason),
    );
  }
  yield const HermesRunDone();
}

String _incompleteNotice(Object? reason) {
  if (reason is! String ||
      !RegExp(r'^[A-Za-z0-9_.-]{1,64}$').hasMatch(reason)) {
    return kHermesIncompleteNotice;
  }
  return 'Hermes stopped before finishing ($reason), so this answer may be '
      'incomplete.';
}

/// Drops Responses message items Hermes marks `phase: "commentary"`.
///
/// Hermes v2026.9.24+ lists mid-turn commentary as separate message items,
/// including in the final `response.output`; it is progress, not part of the
/// answer. Checked on the raw JSON because the SDK may drop unknown keys.
Map<String, dynamic> withoutHermesCommentary(Map<String, dynamic> payload) {
  final response = payload['response'];
  if (response is Map) {
    final filtered = _withoutCommentaryOutput(response);
    if (identical(filtered, response)) return payload;
    return <String, dynamic>{...payload, 'response': filtered};
  }
  return _withoutCommentaryOutput(payload).cast<String, dynamic>();
}

Map _withoutCommentaryOutput(Map response) {
  final output = response['output'];
  if (output is! List || !output.any(_isHermesCommentaryItem)) {
    return response;
  }
  return <String, dynamic>{
    ...response.cast<String, dynamic>(),
    'output': [
      for (final item in output)
        if (!_isHermesCommentaryItem(item)) item,
    ],
  };
}

bool _isHermesCommentaryItem(Object? item) =>
    item is Map && item['phase'] == 'commentary';

HermesToolProgress? _sdkToolProgress(
  openai.OutputItem item, {
  required bool done,
}) {
  if (item is! openai.FunctionCallOutputItemResponse) return null;
  return HermesToolProgress(
    toolName: item.name.isEmpty ? 'tool' : item.name,
    detail: item.arguments.isEmpty ? null : item.arguments,
    done: done,
  );
}

/// The approvals and questions a run still waits on (`GET /v1/runs/{id}`
/// `pending_controls`, v0.22.3+), as the events that first showed them: a
/// stream that dropped for good, or a run saved during a restart, can still
/// show and answer them.
List<HermesRunEvent> hermesPendingControlEvents(Object? controls) {
  if (controls is! List) return const [];
  final events = <HermesRunEvent>[];
  for (final control in controls.whereType<Map>().take(16)) {
    final kind = control['kind'];
    if (kind != 'approval' && kind != 'clarify') continue;
    final String data;
    try {
      data = jsonEncode(control);
    } catch (_) {
      continue;
    }
    events.addAll(
      parseHermesRunFrame(SseFrame(event: '$kind.request', data: data)),
    );
  }
  return events;
}

/// Decodes a single SSE [frame] into zero or more [HermesRunEvent]s.
///
/// Decoding is intentionally tolerant: the Hermes runs API mixes OpenAI
/// chat-completion chunks, Responses-API event types, and bespoke
/// `tool.*` / `approval.*` events depending on version. Unrecognized frames
/// yield nothing rather than throwing.
Iterable<HermesRunEvent> parseHermesRunFrame(
  SseFrame frame, {
  void Function(int seq)? onSequence,
}) sync* {
  final raw = frame.data.trim();
  final declaredEvent = frame.event?.trim().toLowerCase();
  final frameEventType = declaredEvent == null || declaredEvent.isEmpty
      ? null
      : declaredEvent;
  // Unlike OpenWebUI heartbeats, Hermes may encode terminal lifecycle state in
  // the SSE event field with an explicitly empty data payload.
  if (raw.isEmpty) {
    final emptyStatus =
        frameEventType != null && frameEventType.startsWith('run.')
        ? frameEventType.substring('run.'.length)
        : _lifecycleStatus(frameEventType, const <String, dynamic>{});
    if (emptyStatus == null || !_isTerminal(emptyStatus)) return;
  }
  if (raw == '[DONE]') {
    yield const HermesRunDone();
    return;
  }

  Map<String, dynamic> data = const <String, dynamic>{};
  if (raw.isNotEmpty) {
    try {
      validateHermesJsonSource(raw, maxDepth: _maxHermesStreamJsonDepth);
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      data = decoded.cast<String, dynamic>();
    } catch (_) {
      return;
    }
    final seq = data['seq'];
    if (onSequence != null && seq is int && seq >= 0) onSequence(seq);
  }

  final eventType =
      (frameEventType ?? _str(data['type']) ?? _str(data['event']))
          ?.toLowerCase();

  // Responses lifecycle envelopes keep their identity, final output, and
  // errors under `response`. Preserve those details before the generic
  // lifecycle fallback reduces the frame to a status string.
  if (eventType == 'response.created') {
    final response = data['response'];
    final responseMap = response is Map ? response : null;
    final responseId =
        _strictString(responseMap?['id']) ?? _strictString(data['id']);
    if (responseId != null && responseId.isNotEmpty) {
      yield HermesResponseCreated(responseId);
    }
    yield const HermesLifecycle('created');
    return;
  }
  if (_usageAtEnd(eventType, data) case final usage?) yield usage;
  if (eventType == 'response.completed') {
    final response = data['response'];
    final responseMap = response is Map ? response : null;
    final responseId =
        _strictString(responseMap?['id']) ?? _strictString(data['id']);
    if (responseId != null && responseId.isNotEmpty) {
      yield HermesResponseCreated(responseId);
    }
    final status = _str(responseMap?['status'] ?? data['status'])
        ?.toLowerCase();
    final statusError = _fallbackResponseStatusError(
      status,
      responseMap ?? data,
    );
    if (statusError != null) {
      yield statusError;
      yield const HermesRunDone();
      return;
    }
    final output = _extractHermesTerminalOutput(
      responseMap?['output'] ?? data['output'],
    );
    if (output == null) {
      yield _unreadableOutput;
      return;
    }
    if (output.isNotEmpty) yield HermesFinalOutput(output);
    yield const HermesRunDone();
    return;
  }
  if (eventType == 'response.failed') {
    final response = data['response'];
    final responseMap = response is Map ? response : null;
    final responseId =
        _strictString(responseMap?['id']) ?? _strictString(data['id']);
    if (responseId != null && responseId.isNotEmpty) {
      yield HermesResponseCreated(responseId);
    }
    yield _failure(responseMap?['error'] ?? data['error']);
    yield const HermesRunDone();
    return;
  }
  if (eventType == 'response.incomplete') {
    final response = data['response'];
    final responseMap = response is Map ? response : null;
    final responseId =
        _strictString(responseMap?['id']) ?? _strictString(data['id']);
    if (responseId != null && responseId.isNotEmpty) {
      yield HermesResponseCreated(responseId);
    }
    final output = _extractHermesTerminalOutput(
      responseMap?['output'] ?? data['output'],
    );
    if (output == null) {
      yield _unreadableOutput;
      return;
    }
    if (output.isNotEmpty) yield HermesFinalOutput(output);
    final details = (responseMap ?? data)['incomplete_details'];
    yield HermesRunNotice(
      _incompleteNotice(details is Map ? details['reason'] : null),
    );
    yield const HermesRunDone();
    return;
  }

  // Documented Responses-style error events carry `type: "error"` and put
  // their code/message at the top level rather than under an `error` field.
  if (eventType == 'error') {
    final error = data['error'] ?? data['message'] ?? data['detail'];
    yield _failure(error);
    return;
  }

  // Since v0.22 a turn that ran out of steps ends `run.failed` with no
  // `error` but with its wrap-up `output` and a `turn_exit_reason`. Keep the
  // output; a budget stop is a note, not a failure.
  if (eventType == 'run.failed' &&
      (data.containsKey('output') || data.containsKey('turn_exit_reason'))) {
    final output = _extractHermesTerminalOutput(data['output']);
    if (output == null) {
      yield _unreadableOutput;
      return;
    }
    if (output.isNotEmpty) yield HermesFinalOutput(output);
    final exitReason = _strictString(data['turn_exit_reason']) ?? '';
    if (!_isTruthyError(data['error']) &&
        (exitReason.startsWith('budget_exhausted') ||
            exitReason.startsWith('max_iterations_reached('))) {
      yield const HermesRunNotice(kHermesBudgetExhaustedNotice);
    } else {
      yield _failure(data['error']);
    }
    yield const HermesRunDone();
    return;
  }

  // A Hermes restart interrupted the run (v0.23+). Its `error` field is a
  // fixed server sentence; show Conduit's own explanation instead.
  final isToolLifecycle = eventType?.contains('tool') ?? false;
  if (eventType == 'run.interrupted' ||
      !isToolLifecycle && _lifecycleStatus(eventType, data) == 'interrupted') {
    yield const HermesRunError.interrupted();
    yield const HermesRunDone();
    return;
  }

  // Errors first — terminal. Guard against falsy `error` fields that appear on
  // non-error events (e.g. `tool.completed` carries `error: "False"`). Tool
  // failures remain scoped to their tool row; they do not fail the whole run.
  final error = data['error'];
  if (_isTruthyError(error) && !isToolLifecycle) {
    yield _failure(error);
    return;
  }

  // An answered or lapsed gate is not a new one. The runs API follows every
  // approval with `approval.responded`, carrying only `run_id`, which would
  // otherwise decode as a fresh request for the same gate and put the
  // answered card back up until the run ends (issue #769). Hermes v0.22.1+
  // sends `approval.settled` / `clarify.settled` with the prompt's id, also
  // when the prompt times out, so the matching card can close.
  if (_approvalOutcomeEvents.contains(eventType)) {
    if (eventType == 'approval.settled' || eventType == 'clarify.settled') {
      final promptId = validateHermesOpaqueIdentifier(data['prompt_id']);
      if (promptId != null) {
        yield HermesPromptSettled(
          promptId: promptId,
          kind: eventType == 'clarify.settled' ? 'clarify' : 'approval',
        );
      }
    }
    return;
  }

  // A question for the user (Hermes v0.22.3+, when the operator enables
  // clarify for the API server). Answered by prompt id and generation, like
  // an approval; never mistaken for one.
  if (eventType == 'clarify.request') {
    final promptId = validateHermesOpaqueIdentifier(data['prompt_id']);
    final generation = data['execution_generation'];
    final question = _strictString(data['question']);
    if (promptId != null &&
        generation is int &&
        generation >= 0 &&
        question != null) {
      yield HermesDecisionRequested(
        kind: HermesDecisionKind.clarification,
        requestId: promptId,
        prompt: question,
        raw: data,
      );
    }
    return;
  }

  // Human-approval gate.
  if ((eventType?.contains('approval') ?? false) ||
      data.containsKey('approval_id') ||
      data.containsKey('approvalId')) {
    // Hermes v0.22.1+ names each prompt and the execution generation that
    // owns it; the approval answer must echo both exactly.
    final promptId = data['prompt_id'];
    final generation = data['execution_generation'];
    if (promptId is String && generation is int && generation >= 0) {
      final canonicalId = validateHermesOpaqueIdentifier(promptId);
      if (canonicalId != null) {
        yield HermesApprovalRequested(
          approvalId: canonicalId,
          summary:
              _strictString(data['description']) ??
              _strictString(data['summary']) ??
              _strictString(data['command']) ??
              _strictString(data['message']),
          executionGeneration: generation,
          raw: data,
        );
        return;
      }
    }
    // Approval identifiers are protocol control values, not display text.
    // Never call toString() on an arbitrary JSON container before the bounded
    // opaque-id validator gets a chance to reject it.
    final legacyApprovalId =
        _strictString(data['approval_id']) ??
        _strictString(data['approvalId']) ??
        _strictString(data['id']);
    final hasLegacyApprovalId =
        data.containsKey('approval_id') ||
        data.containsKey('approvalId') ||
        data.containsKey('id');
    // The current runs API scopes one pending approval to the run itself, so
    // its official approval.request event carries only `run_id`. Accept that
    // control value only when no legacy approval identifier was supplied and
    // only after applying the bounded opaque-identifier contract.
    final approvalId =
        legacyApprovalId ??
        (hasLegacyApprovalId
            ? null
            : validateHermesOpaqueIdentifier(data['run_id']));
    if (approvalId != null) {
      yield HermesApprovalRequested(
        approvalId: approvalId,
        summary:
            _strictString(data['summary']) ??
            _strictString(data['description']) ??
            _strictString(data['prompt']) ??
            _strictString(data['message']),
        raw: data,
      );
      return;
    }
  }

  // Terminal lifecycle (`run.completed` / `run.failed` / `run.cancelled` /
  // `run.canceled` / `run.stopped`). `run.completed` carries the full `output`
  // as a fallback.
  if (eventType != null && eventType.startsWith('run.')) {
    final status = eventType.substring('run.'.length);
    if (status == 'completed' ||
        status == 'failed' ||
        status == 'cancelled' ||
        status == 'canceled' ||
        status == 'stopped') {
      if (status != 'failed') {
        final output = _extractHermesTerminalOutput(data['output']);
        if (output == null) {
          yield _unreadableOutput;
          return;
        }
        if (output.isNotEmpty) {
          yield HermesFinalOutput(output);
        }
      }
      final statusError = _terminalRunStatusError(status, data['error']);
      if (statusError != null) yield statusError;
      yield const HermesRunDone();
      return;
    }
    // run.started / other non-terminal lifecycle.
    yield HermesLifecycle(status);
    return;
  }

  // Tool progress.
  final toolEvent = _maybeToolProgress(eventType, data);
  if (toolEvent != null) {
    yield toolEvent;
    return;
  }

  // Token / reasoning deltas.
  var emitted = false;
  for (final delta in _textDeltas(eventType, data)) {
    emitted = true;
    yield delta;
  }
  if (emitted) return;

  // Generic lifecycle fallback (explicit status field / Responses-API events).
  final status = _lifecycleStatus(eventType, data);
  if (status != null) {
    // Failed and externally cancelled terminal lifecycles must surface an
    // error; a bare HermesLifecycle is treated downstream as an advisory no-op
    // and would otherwise make a cancelled run look successfully completed.
    final statusError = _terminalRunStatusError(status, data['error']);
    if (statusError != null) {
      yield statusError;
    } else {
      yield HermesLifecycle(status);
    }
    if (_isTerminal(status)) {
      yield const HermesRunDone();
    }
  }
}

String? _extractHermesTerminalOutput(Object? output) {
  try {
    return extractHermesOutputText(output);
  } on FormatException {
    return null;
  }
}

/// Extracts visible assistant text from a terminal/recovered Hermes output.
/// Function-call items are deliberately omitted from the rendered answer.
String extractHermesOutputText(
  dynamic output, {
  int maxCharacters = 8 * 1024 * 1024,
  int maxDepth = 128,
  int maxNodes = 100000,
}) {
  if (maxCharacters <= 0) {
    throw RangeError.value(maxCharacters, 'maxCharacters');
  }
  if (maxDepth <= 0) throw RangeError.value(maxDepth, 'maxDepth');
  if (maxNodes <= 0) throw RangeError.value(maxNodes, 'maxNodes');

  final buffer = StringBuffer();
  final pending = <({Object? value, int depth})>[(value: output, depth: 0)];
  final visited = <Object>{};
  var characters = 0;
  var nodes = 0;
  var scheduledNodes = 1;

  void schedule(Object? value, int depth) {
    scheduledNodes++;
    if (scheduledNodes > maxNodes) {
      throw const FormatException('Hermes output exceeds the value limit.');
    }
    pending.add((value: value, depth: depth));
  }

  while (pending.isNotEmpty) {
    final current = pending.removeLast();
    nodes++;
    if (nodes > maxNodes) {
      throw const FormatException('Hermes output exceeds the value limit.');
    }
    final value = current.value;
    if (value == null) continue;
    if (value is String) {
      for (final rune in value.runes) {
        characters++;
        if (characters > maxCharacters) {
          throw const FormatException('Hermes output exceeds the size limit.');
        }
        buffer.writeCharCode(rune);
      }
      continue;
    }
    if (current.depth >= maxDepth) {
      throw const FormatException('Hermes output exceeds the nesting limit.');
    }
    if (value is List) {
      if (!visited.add(value)) {
        throw const FormatException('Hermes output contains a cycle.');
      }
      if (value.length > maxNodes - scheduledNodes) {
        throw const FormatException('Hermes output exceeds the value limit.');
      }
      for (final item in value.reversed) {
        schedule(item, current.depth + 1);
      }
      continue;
    }
    if (value is Map) {
      if (!visited.add(value)) {
        throw const FormatException('Hermes output contains a cycle.');
      }
      final rawType = value['type'];
      final type = rawType is String ? rawType : null;
      if (type != null && type.contains('function')) continue;
      if (value['phase'] == 'commentary') continue;
      schedule(value['text'] ?? value['content'], current.depth + 1);
      continue;
    }
  }
  return buffer.toString();
}

HermesToolProgress? _maybeToolProgress(
  String? eventType,
  Map<String, dynamic> data,
) {
  final isToolEvent =
      (eventType != null &&
          (eventType.contains('tool') ||
              eventType == 'response.output_item.added' ||
              eventType == 'response.output_item.done')) ||
      data.containsKey('tool') ||
      data.containsKey('tool_name');
  if (!isToolEvent) return null;

  // Responses-API items wrap the tool under `item`.
  final item = data['item'];
  final itemMap = item is Map ? item.cast<String, dynamic>() : null;
  if (eventType != null &&
      eventType.startsWith('response.output_item') &&
      (_str(itemMap?['type'])?.contains('function') != true)) {
    return null;
  }

  final toolName =
      _str(data['tool']) ??
      _str(data['tool_name']) ??
      _str(data['name']) ??
      _str(itemMap?['name']) ??
      'tool';

  final statusStr = _str(data['status'])?.toLowerCase();
  final failed =
      (eventType?.contains('failed') ?? false) ||
      statusStr == 'failed' ||
      statusStr == 'error' ||
      _isTruthyError(data['error']);
  final done =
      (eventType?.contains('completed') ?? false) ||
      (eventType?.contains('failed') ?? false) ||
      (eventType?.contains('error') ?? false) ||
      (eventType?.contains('cancelled') ?? false) ||
      (eventType?.contains('canceled') ?? false) ||
      (eventType?.contains('stopped') ?? false) ||
      (eventType?.endsWith('.done') ?? false) ||
      data['done'] == true ||
      statusStr == 'completed' ||
      statusStr == 'done' ||
      statusStr == 'success' ||
      // Failed/cancelled/stopped tool runs are terminal too — otherwise the
      // tool row spins forever.
      statusStr == 'failed' ||
      statusStr == 'cancelled' ||
      statusStr == 'canceled' ||
      statusStr == 'stopped' ||
      statusStr == 'error';

  return HermesToolProgress(
    toolName: toolName,
    done: done,
    failed: failed,
    detail:
        _str(data['preview']) ??
        _str(data['detail']) ??
        _str(data['summary']) ??
        _str(data['message']) ??
        _str(data['arguments']) ??
        (_isTruthyError(data['error'])
            ? _failure(data['error']).message
            : null),
  );
}

Iterable<HermesRunEvent> _textDeltas(
  String? eventType,
  Map<String, dynamic> data,
) sync* {
  // OpenAI chat-completion chunk shape.
  final choices = data['choices'];
  if (choices is List && choices.isNotEmpty) {
    final first = choices.first;
    if (first is Map) {
      final delta = first['delta'];
      if (delta is Map) {
        final reasoning = _str(delta['reasoning_content']);
        if (reasoning != null && reasoning.isNotEmpty) {
          yield HermesReasoningDelta(reasoning);
        }
        final content = _str(delta['content']);
        if (content != null && content.isNotEmpty) {
          yield HermesTokenDelta(content);
        }
      }
    }
    return;
  }

  // Hermes runs token deltas (`message.delta`), Responses-API
  // (`response.output_text.delta`), and Sessions (`assistant.delta`).
  if (eventType == 'message.delta' ||
      eventType == 'response.output_text.delta' ||
      eventType == 'assistant.delta') {
    final text =
        _str(data['delta']) ?? _str(data['content']) ?? _str(data['text']);
    if (text != null && text.isNotEmpty) {
      yield HermesTokenDelta(text);
    }
    return;
  }

  // Incremental reasoning. `reasoning.available` carries the full reasoning
  // (often mirroring the answer), so only stream explicit deltas to avoid
  // duplicating content.
  if (eventType == 'reasoning.delta' ||
      eventType == 'response.reasoning.delta' ||
      eventType == 'response.reasoning_text.delta' ||
      eventType == 'response.reasoning_summary_text.delta') {
    final text = _str(data['delta']) ?? _str(data['text']);
    if (text != null && text.isNotEmpty) {
      yield HermesReasoningDelta(text);
    }
    return;
  }

  // Generic fallback: a bare token-bearing field on a delta-shaped event.
  if (eventType != null &&
      eventType.contains('delta') &&
      !eventType.contains('reasoning')) {
    final text =
        _str(data['delta']) ?? _str(data['content']) ?? _str(data['text']);
    if (text != null && text.isNotEmpty) {
      yield HermesTokenDelta(text);
    }
  }
}

String? _lifecycleStatus(String? eventType, Map<String, dynamic> data) {
  final explicit = _str(data['status']);
  if (explicit != null) return explicit.toLowerCase();
  switch (eventType) {
    case 'response.created':
    case 'run.created':
      return 'created';
    case 'response.completed':
    case 'run.completed':
      return 'completed';
    case 'response.failed':
    case 'run.failed':
      return 'failed';
    case 'response.incomplete':
      return 'incomplete';
    case 'run.cancelled':
      return 'cancelled';
    case 'run.canceled':
      return 'canceled';
    case 'done':
      return 'completed';
    default:
      return null;
  }
}

bool _isTerminal(String status) =>
    status == 'completed' ||
    status == 'failed' ||
    status == 'incomplete' ||
    status == 'cancelled' ||
    status == 'canceled' ||
    status == 'stopped' ||
    status == 'interrupted';

/// Whether an `error` field represents a real failure (vs. a falsy marker like
/// `false` / `"False"` / `"None"` that some events include).
/// Whether a Hermes `error` field is a real error: Python servers send
/// `False`, `None`, `0` or `{}` on events that did not fail.
bool hermesErrorIsTruthy(Object? error) => _isTruthyError(error);

bool _isTruthyError(dynamic error) {
  if (error == null) return false;
  if (error is bool) return error;
  // Python servers often send `error: 0` (int) as a non-error marker.
  if (error is num) return error != 0;
  if (error is Map) return error.isNotEmpty;
  if (error is String) {
    final v = error.trim().toLowerCase();
    return v.isNotEmpty &&
        v != 'false' &&
        v != 'none' &&
        v != 'null' &&
        v != '0';
  }
  return true;
}

/// The failure [error] tells; a falsy marker (`"False"`, `0`, null) says
/// nothing.
HermesRunError _failure(
  dynamic error, {
  String fallback = 'Hermes run failed.',
}) => HermesRunError.said(
  !_isTruthyError(error)
      ? null
      : error is Map
      ? _str(error['message']) ?? _str(error['detail'])
      : _str(error),
  fallback: fallback,
);

/// The turn is over, but not what came of it: Conduit can't read its output.
const HermesRunError _unreadableOutput = HermesRunError(
  'The Hermes response output exceeded Conduit\'s size or shape limit.',
  code: AnswerErrorCode.hermesUnsure,
);

HermesRunError? _terminalRunStatusError(String status, dynamic error) {
  final message = switch (status) {
    'failed' => null,
    'incomplete' => 'The Hermes response was incomplete.',
    'cancelled' || 'canceled' => 'Hermes run was cancelled.',
    'stopped' => 'Hermes run was stopped.',
    'interrupted' => kHermesRunInterruptedMessage,
    _ => '',
  };
  if (message == null) return _failure(error);
  return message.isEmpty
      ? null
      : HermesRunError(message, code: hermesEndedRunCode(status));
}

HermesRunError? _typedResponseError(openai.Response response) {
  final said = response.error?.message;
  if (response.status == openai.ResponseStatus.failed && said != null) {
    return HermesRunError(said);
  }
  final message = OpenAiResponsesCodec.statusError(
    response,
    subject: 'Hermes response',
  );
  return message == null
      ? null
      : HermesRunError(message, code: hermesEndedRunCode(response.status.name));
}

HermesRunError? _fallbackResponseStatusError(String? status, Map response) {
  if (status == null || status == 'completed') return null;
  if (status == 'failed') {
    return _failure(response['error'], fallback: 'Hermes response failed.');
  }
  final details = response['incomplete_details'];
  final reason = details is Map ? _str(details['reason']) : null;
  return HermesRunError(switch (status) {
    'incomplete' when reason == null || reason.isEmpty =>
      'The Hermes response was incomplete.',
    'incomplete' => 'The Hermes response was incomplete: $reason.',
    'cancelled' || 'canceled' => 'The Hermes response was cancelled.',
    'queued' || 'in_progress' => 'The Hermes response is not complete.',
    _ => 'The Hermes response has an unsupported status.',
  }, code: hermesEndedRunCode(status));
}

String? _str(dynamic value) {
  if (value == null) return null;
  if (value is String) return value;
  if (value is num || value is bool) return value.toString();
  return null;
}

String? _strictString(dynamic value) => value is String ? value : null;

const Set<String> _approvalOutcomeEvents = {
  'approval.responded',
  'approval.resolved',
  'approval.expire',
  'approval.expired',
  'approval.settled',
  'clarify.settled',
};
