import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:dio/dio.dart';

import 'package:openai_dart/openai_dart.dart' as openai;

import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/utils/sensitive_value_utils.dart';

import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/utils/steady_stopwatch.dart';

/// Applies the common direct-provider message policy at the adapter boundary.
///
/// Images are prompt inputs and therefore remain attached only to user turns.
/// A non-user turn that contained only images has no serializable content after
/// that filtering, so omit it rather than emitting an invalid empty protocol
/// message. The neutral chat builder applies the same policy, but adapters keep
/// this guard because they are also callable directly and through runtime
/// registries.
List<DirectChatMessage> requireSerializableDirectMessages(
  Iterable<DirectChatMessage> messages,
) {
  final result = <DirectChatMessage>[];
  for (final message in messages) {
    final parts = message.role == 'user'
        ? message.parts
        : message.parts.whereType<DirectTextPart>().toList(growable: false);
    final annotations = message.role == 'assistant'
        ? message.annotations
        : const <Map<String, dynamic>>[];
    if (parts.isEmpty && annotations.isEmpty) continue;
    result.add(
      DirectChatMessage(
        role: message.role,
        parts: parts,
        annotations: annotations,
        reasoning: message.role == 'assistant' ? message.reasoning : null,
      ),
    );
  }
  if (result.isEmpty) {
    throw const DirectProviderException(
      'The direct request has no serializable messages.',
    );
  }
  return List<DirectChatMessage>.unmodifiable(result);
}

const String kDirectToolCallingUnsupportedMessage =
    'Raw provider tool configuration is not supported.';

/// Rejects provider tool configuration before a built-in adapter sends it.
///
/// Conduit cannot safely treat a tool-call-only response as assistant text and
/// does not yet have a normalized permission/execution path for direct tools.
/// `none` remains valid because it explicitly disables tool selection.
void rejectUnsupportedDirectToolParameters(Map<String, dynamic> parameters) {
  bool populated(Object? value) => switch (value) {
    null => false,
    String value => value.trim().isNotEmpty,
    Iterable value => value.isNotEmpty,
    Map value => value.isNotEmpty,
    _ => true,
  };

  bool selectsTool(Object? value) {
    if (!populated(value)) return false;
    if (value is String && value.trim().toLowerCase() == 'none') return false;
    return true;
  }

  if (populated(parameters['tools']) ||
      populated(parameters['functions']) ||
      populated(parameters['plugins']) ||
      populated(parameters['transforms']) ||
      populated(parameters['max_tool_calls']) ||
      populated(parameters['stop_server_tools_when']) ||
      populated(parameters['web_search_options']) ||
      selectsTool(parameters['tool_choice']) ||
      selectsTool(parameters['function_call']) ||
      parameters['parallel_tool_calls'] == true) {
    throw const DirectProviderException(kDirectToolCallingUnsupportedMessage);
  }
}

Stream<List<int>> directResponseBytes(ResponseBody body) =>
    body.stream.cast<List<int>>();

/// How long a chat request waits for its provider to start answering. A
/// local server can read a long prompt for many minutes before its first
/// token.
const Duration kDirectStreamFirstEventTimeout = Duration(minutes: 30);

/// How long a provider may pause once it has started answering.
const Duration kDirectStreamIdleTimeout = Duration(minutes: 5);

/// How long an answer may run, counted from its first event.
const Duration kDirectStreamMaxDuration = Duration(minutes: 30);

/// The longest an answer can still be written by some device: until its first
/// words, and from there to its last.
final Duration kDirectAnswerLongest =
    kDirectStreamFirstEventTimeout + kDirectStreamMaxDuration;
const Duration kDirectSuccessDrainTimeout = Duration(milliseconds: 500);
const int kMaxDirectStreamBytes = 64 * 1024 * 1024;
const int kMaxDirectSuccessDrainBytes = 256 * 1024;
const int kMaxDirectStreamCharacters = 8 * 1024 * 1024;
const int kMaxDirectStreamEvents = 100000;
const int kMaxDirectStreamWorkUnits = 1024 * 1024;

/// Tool calls one model response may request. A larger response is
/// malformed; this does not limit how many rounds a reply runs.
const int kDirectMaxToolCalls = 16;

/// Internal backstop for a Direct tool loop. There is no user-facing round
/// limit: past this many rounds Conduit stops offering tools and asks the
/// model to answer.
const int kDirectToolRoundBackstop = 100;

/// Failed tool calls in a row after which Conduit stops offering tools and
/// asks the model to answer, so a blocked web search can't loop.
const int kDirectMaxConsecutiveToolFailures = 3;

/// Appended to the last tool result the model sees before its final request,
/// which offers no tools.
const String kDirectFinalAnswerToolNote =
    'Tool use for this reply has ended. Do not call any more tools. Answer '
    'the user now with the information gathered so far, and say briefly if '
    'anything could not be found.';

/// Stored as the reply's error when a model asked for tools again instead of
/// answering after tools were turned off.
const String kDirectToolLoopNoAnswerMessage =
    'The model kept calling tools without giving an answer.';

/// Whether a stored Direct error is [kDirectToolLoopNoAnswerMessage].
bool isDirectToolLoopNoAnswerError(String? message) =>
    message?.trim() == kDirectToolLoopNoAnswerMessage;

/// [result] with [kDirectFinalAnswerToolNote] after it.
String withDirectFinalAnswerNote(String result) => result.trim().isEmpty
    ? kDirectFinalAnswerToolNote
    : '$result\n\n$kDirectFinalAnswerToolNote';

/// Follows one Direct tool loop and says when it must end with an answer.
///
/// Shared by the OpenAI-compatible, Ollama and Apple adapters so MCP tools,
/// on-device web search and Ollama Cloud search end the same way: after
/// [maxConsecutiveFailures] failed calls in a row, or after [maxRounds]
/// rounds, the model gets one final request with tools turned off.
final class DirectToolLoopGuard {
  DirectToolLoopGuard({
    this.maxRounds = kDirectToolRoundBackstop,
    this.maxConsecutiveFailures = kDirectMaxConsecutiveToolFailures,
  }) {
    if (maxRounds < 1) throw ArgumentError.value(maxRounds, 'maxRounds');
    if (maxConsecutiveFailures < 1) {
      throw ArgumentError.value(
        maxConsecutiveFailures,
        'maxConsecutiveFailures',
      );
    }
  }

  final int maxRounds;
  final int maxConsecutiveFailures;
  int _rounds = 0;
  int _consecutiveFailures = 0;

  /// Records one tool call's outcome. A denied call counts as failed.
  void recordResult({required bool isError}) {
    _consecutiveFailures = isError ? _consecutiveFailures + 1 : 0;
  }

  /// Records a finished round of tool calls.
  void completeRound() => _rounds++;

  /// Whether the next model request must be the final one, with no tools.
  bool get mustAnswer =>
      _rounds >= maxRounds || _consecutiveFailures >= maxConsecutiveFailures;
}

const int kDirectMaxToolArgumentBytes = 64 * 1024;

/// Provider-independent limits for normalized direct stream events.
///
/// Protocol adapters still enforce raw transfer, frame, and decoded-payload
/// limits. The chat dispatcher applies these limits again to the normalized
/// event stream so a future/runtime adapter cannot bypass Conduit's memory and
/// liveness bounds.
final class DirectNormalizedStreamLimits {
  const DirectNormalizedStreamLimits({
    this.firstEventTimeout = kDirectStreamFirstEventTimeout,
    this.idleTimeout = kDirectStreamIdleTimeout,
    this.maxDuration = kDirectStreamMaxDuration,
    this.maxCharacters = kMaxDirectStreamCharacters,
    this.maxEvents = kMaxDirectStreamEvents,
    this.maxWorkUnits = kMaxDirectStreamWorkUnits,
  });

  final Duration firstEventTimeout;
  final Duration idleTimeout;
  final Duration maxDuration;
  final int maxCharacters;
  final int maxEvents;
  final int maxWorkUnits;
}

/// When a Direct stream stops waiting: up to [firstEventTimeout] for the
/// provider to start answering, then [idleTimeout] between events, all
/// within [maxDuration] counted from the first answering event. Each request
/// of a run, such as a tool round, waits for its own first answer, still
/// within [maxDuration].
///
/// The byte reader keeps one per request and the chat dispatcher one per
/// run, so both apply the same rule.
final class DirectStreamPace {
  DirectStreamPace({
    this.firstEventTimeout = kDirectStreamFirstEventTimeout,
    this.idleTimeout = kDirectStreamIdleTimeout,
    this.maxDuration = kDirectStreamMaxDuration,
  });

  final Duration firstEventTimeout;
  final Duration idleTimeout;
  final Duration maxDuration;

  Stopwatch _sinceRequest = steadyStopwatch()..start();
  Stopwatch? _sinceAnswer;
  bool _answering = false;

  bool get answering => _answering;

  /// The provider has started answering the current request.
  void answered() {
    _answering = true;
    _sinceAnswer ??= steadyStopwatch()..start();
  }

  /// Another request of the run starts: it waits for its own first answer.
  void nextRequest() {
    _answering = false;
    _sinceRequest = steadyStopwatch()..start();
  }

  /// Local work that is not the provider's does not count toward
  /// [maxDuration] while paused.
  void pause() => _sinceAnswer?.stop();

  void resume() => _sinceAnswer?.start();

  /// How long to wait for the next event, and whether running out of that
  /// wait means [maxDuration] has passed.
  ({Duration wait, bool exceedsMax}) next() {
    final phase = _answering
        ? idleTimeout
        : firstEventTimeout - _sinceRequest.elapsed;
    final sinceAnswer = _sinceAnswer;
    if (sinceAnswer != null) {
      final left = maxDuration - sinceAnswer.elapsed;
      if (left.compareTo(phase) <= 0) return (wait: left, exceedsMax: true);
    }
    return (wait: phase, exceedsMax: false);
  }
}

/// Whether [event] shows the provider has started answering. Blank text and
/// bookkeeping (usage, routing metadata) do not: some servers send those
/// long before they answer.
bool directEventStartsAnswer(DirectStreamEvent event) => switch (event) {
  DirectContentDelta(:final content) => content.trim().isNotEmpty,
  DirectReasoningDelta(:final content) => content.trim().isNotEmpty,
  DirectUsageUpdate() || DirectProviderMetadataUpdate() => false,
  _ => true,
};

const String _kDirectStreamWaitMessage =
    'The provider stream timed out while waiting for data.';
const String _kDirectStreamLimitMessage =
    'The provider stream exceeded Conduit\'s time limit.';

/// The failure for a [DirectStreamPace] wait that ran out.
DirectProviderException directStreamTimeout({
  required bool exceedsMax,
  Object? cause,
}) => DirectProviderException(
  exceedsMax ? _kDirectStreamLimitMessage : _kDirectStreamWaitMessage,
  cause: cause,
  failure: const DirectFailure(AnswerErrorCode.timedOut),
);

const int kMaxDirectUsageDepth = 8;
const int kMaxDirectUsageContainerEntries = 128;
const int kMaxDirectUsageNodes = 512;
const int kMaxDirectUsageStringCharacters = 16 * 1024;
const int kMaxDirectUsageIntegerBitLength = 63;

/// Validates immutable completion limits before an adapter can create a
/// client, controller, or fire-and-forget transport task. Keeping this at the
/// adapter construction boundary prevents invalid injected test/runtime
/// configuration from producing a run whose event stream or `done` future can
/// never settle.
void validateDirectCompletionStreamLimits({
  Duration firstEventTimeout = kDirectStreamFirstEventTimeout,
  required Duration idleTimeout,
  required Duration maxDuration,
  required int maxBytes,
  required int maxCharacters,
  required int maxEvents,
}) {
  if (firstEventTimeout <= Duration.zero) {
    throw ArgumentError.value(firstEventTimeout, 'firstEventTimeout');
  }
  if (idleTimeout <= Duration.zero) {
    throw ArgumentError.value(idleTimeout, 'idleTimeout');
  }
  if (maxDuration <= Duration.zero) {
    throw ArgumentError.value(maxDuration, 'maxDuration');
  }
  if (maxBytes <= 0) throw RangeError.value(maxBytes, 'maxBytes');
  if (maxCharacters <= 0) {
    throw ArgumentError.value(maxCharacters, 'maxCharacters');
  }
  if (maxEvents <= 0) {
    throw ArgumentError.value(maxEvents, 'maxEvents');
  }
}

/// [body]'s bytes, within the [DirectStreamPace] rule.
///
/// With [firstEventTimeout], the body may go that long, from its start,
/// before the provider answers; [answering] says once the caller has read
/// an answer from it, as keep-alive comments and empty deltas are bytes but
/// not answers. Without [answering], the first byte is the answer. Without
/// [firstEventTimeout], the first byte is waited for [idleTimeout], as any
/// other.
Stream<List<int>> directStreamingResponseBytes(
  ResponseBody body, {
  Duration? firstEventTimeout,
  bool Function()? answering,
  Duration idleTimeout = kDirectStreamIdleTimeout,
  Duration maxDuration = kDirectStreamMaxDuration,
  int maxBytes = kMaxDirectStreamBytes,
  bool Function()? successfulProtocolTerminal,
  Duration successDrainTimeout = kDirectSuccessDrainTimeout,
  int maxSuccessDrainBytes = kMaxDirectSuccessDrainBytes,
}) async* {
  if (firstEventTimeout != null && firstEventTimeout <= Duration.zero) {
    throw ArgumentError.value(firstEventTimeout, 'firstEventTimeout');
  }
  if (idleTimeout <= Duration.zero) {
    throw ArgumentError.value(idleTimeout, 'idleTimeout');
  }
  if (maxDuration <= Duration.zero) {
    throw ArgumentError.value(maxDuration, 'maxDuration');
  }
  if (maxBytes <= 0) throw RangeError.value(maxBytes, 'maxBytes');
  if (successDrainTimeout <= Duration.zero) {
    throw ArgumentError.value(successDrainTimeout, 'successDrainTimeout');
  }
  if (maxSuccessDrainBytes <= 0) {
    throw RangeError.value(maxSuccessDrainBytes, 'maxSuccessDrainBytes');
  }

  final pace = DirectStreamPace(
    firstEventTimeout: firstEventTimeout ?? idleTimeout,
    idleTimeout: idleTimeout,
    maxDuration: maxDuration,
  );
  Stopwatch? successDrainElapsed;
  final iterator = StreamIterator(directResponseBytes(body));
  var receivedBytes = 0;
  var drainedBytes = 0;
  var reachedEof = false;
  try {
    while (true) {
      final drainingSuccess = successfulProtocolTerminal?.call() == true;
      if (!pace.answering && (answering?.call() ?? receivedBytes > 0)) {
        pace.answered();
      }
      final next = pace.next();
      if (next.wait <= Duration.zero) {
        if (drainingSuccess) {
          throw const DirectStreamDrainException();
        }
        throw directStreamTimeout(exceedsMax: next.exceedsMax);
      }
      final drainRemaining = drainingSuccess
          ? successDrainTimeout -
                ((successDrainElapsed ??= Stopwatch()..start()).elapsed)
          : null;
      if (drainRemaining != null && drainRemaining <= Duration.zero) {
        throw const DirectStreamDrainException();
      }
      final wait =
          drainRemaining != null && drainRemaining.compareTo(next.wait) < 0
          ? drainRemaining
          : next.wait;
      bool hasNext;
      try {
        hasNext = await iterator.moveNext().timeout(wait);
      } on TimeoutException catch (error) {
        if (drainingSuccess) {
          throw DirectStreamDrainException(cause: error);
        }
        throw directStreamTimeout(exceedsMax: next.exceedsMax, cause: error);
      } catch (error, stackTrace) {
        if (drainingSuccess) {
          Error.throwWithStackTrace(
            DirectStreamDrainException(cause: error),
            stackTrace,
          );
        }
        rethrow;
      }
      if (!hasNext) {
        reachedEof = true;
        break;
      }
      final chunk = iterator.current;
      receivedBytes += chunk.length;
      if (receivedBytes > maxBytes) {
        if (drainingSuccess) {
          throw const DirectStreamDrainException();
        }
        throw const DirectProviderException.unreadable(
          'The provider stream exceeded Conduit\'s transfer limit.',
        );
      }
      if (drainingSuccess) {
        drainedBytes += chunk.length;
        if (drainedBytes > maxSuccessDrainBytes) {
          throw const DirectStreamDrainException();
        }
        // Bytes received after the protocol terminal exist only to drain the
        // HTTP body for keep-alive reuse. Feeding them back into the protocol
        // parser could turn an already-successful completion into duplicate
        // content or an error from hostile trailing frames.
        continue;
      }
      yield chunk;
    }
  } finally {
    successDrainElapsed?.stop();
    if (!reachedEof) _initiateDirectStreamCancellation(iterator);
  }
}

/// The provider emitted a successful protocol terminal but did not finish its
/// HTTP body within the small keep-alive drain budget.
///
/// Callers retain the already-emitted successful completion while cancelling
/// this non-reusable transport instead of waiting for the normal stream limits.
final class DirectStreamDrainException implements Exception {
  const DirectStreamDrainException({this.cause});

  final Object? cause;

  @override
  String toString() => 'The completed provider response could not be drained.';
}

/// Starts source teardown without letting a provider-controlled cancellation
/// future replace or indefinitely delay the stream's actual outcome.
///
/// Some HTTP stream implementations return a future from `onCancel`. A hostile
/// or broken peer can leave that future pending forever even after Conduit has
/// detected an idle, duration, or transfer-limit failure. The adapter still
/// needs to receive that failure so its own transport `finally` can run.
void _initiateDirectStreamCancellation(StreamIterator<List<int>> iterator) {
  try {
    unawaited(
      iterator.cancel().then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {},
      ),
    );
  } catch (_) {
    // Cancellation is best-effort cleanup. A synchronous teardown failure must
    // not mask the provider error (or successful EOF) already being delivered.
  }
}

/// Bounds both aggregate output and decoded payloads for one provider run.
/// Raw transfer and line limits alone are insufficient because a peer can send
/// an excessive sequence of individually tiny, valid frames.
final class DirectStreamBudget {
  DirectStreamBudget({
    this.maxCharacters = kMaxDirectStreamCharacters,
    this.maxEvents = kMaxDirectStreamEvents,
    this.maxWorkUnits = kMaxDirectStreamWorkUnits,
  }) {
    if (maxCharacters <= 0) {
      throw ArgumentError.value(maxCharacters, 'maxCharacters');
    }
    if (maxEvents <= 0) {
      throw ArgumentError.value(maxEvents, 'maxEvents');
    }
    if (maxWorkUnits <= 0) {
      throw ArgumentError.value(maxWorkUnits, 'maxWorkUnits');
    }
  }

  final int maxCharacters;
  final int maxEvents;
  final int maxWorkUnits;
  int _characters = 0;
  int _events = 0;
  int _workUnits = 0;

  /// Counts decoded provider protocol payloads, including payloads that emit
  /// no text. The raw-byte ceiling alone still permits millions of tiny JSON
  /// frames to monopolize the isolate before a useful completion arrives.
  void addEvent() {
    _events += 1;
    if (_events > maxEvents) {
      throw const DirectProviderException.unreadable(
        'The provider response exceeded Conduit\'s resource limit.',
      );
    }
  }

  void add(String value) => addCharacters(value.length);

  void addCharacters(int characters) {
    if (characters < 0) throw RangeError.value(characters, 'characters');
    _characters += characters;
    if (_characters > maxCharacters) {
      throw const DirectProviderException.unreadable(
        'The provider response exceeded Conduit\'s size limit.',
      );
    }
  }

  /// Charges bounded normalization work that is not represented by text or
  /// by the top-level event count, such as nodes in usage metadata.
  void addWork(int units) {
    if (units < 0) throw RangeError.value(units, 'units');
    _workUnits += units;
    if (_workUnits > maxWorkUnits) {
      throw const DirectProviderException.unreadable(
        'The provider response exceeded Conduit\'s resource limit.',
      );
    }
  }
}

/// A deeply frozen usage payload and the resources spent normalizing it.
///
/// The dispatcher charges both costs to the run-wide budget. Per-event usage
/// limits alone are insufficient because an adapter can otherwise emit many
/// individually valid maps and force unbounded aggregate allocation/work.
final class DirectNormalizedUsageMetadata {
  const DirectNormalizedUsageMetadata({
    required this.usage,
    required this.stringCharacters,
    required this.nodes,
  });

  final Map<String, dynamic> usage;
  final int stringCharacters;
  final int nodes;
}

/// Validates and deeply freezes provider-supplied usage metadata without
/// recursively walking or serializing an untrusted object graph.
///
/// Usage is persisted with the assistant message, so accepting cycles,
/// excessive nesting, or non-JSON values here would defer a provider-controlled
/// crash to the database encoder. Container and aggregate ceilings also keep a
/// single normalized event from bypassing the stream's event/character budget.
Map<String, dynamic> normalizeDirectUsageMetadata(
  Map<String, dynamic> usage, {
  int maxDepth = kMaxDirectUsageDepth,
  int maxContainerEntries = kMaxDirectUsageContainerEntries,
  int maxNodes = kMaxDirectUsageNodes,
  int maxStringCharacters = kMaxDirectUsageStringCharacters,
}) => normalizeDirectUsageMetadataWithCost(
  usage,
  maxDepth: maxDepth,
  maxContainerEntries: maxContainerEntries,
  maxNodes: maxNodes,
  maxStringCharacters: maxStringCharacters,
).usage;

DirectNormalizedUsageMetadata normalizeDirectUsageMetadataWithCost(
  Map<String, dynamic> usage, {
  int maxDepth = kMaxDirectUsageDepth,
  int maxContainerEntries = kMaxDirectUsageContainerEntries,
  int maxNodes = kMaxDirectUsageNodes,
  int maxStringCharacters = kMaxDirectUsageStringCharacters,
}) {
  if (maxDepth <= 0) throw RangeError.value(maxDepth, 'maxDepth');
  if (maxContainerEntries <= 0) {
    throw RangeError.value(maxContainerEntries, 'maxContainerEntries');
  }
  if (maxNodes <= 0) throw RangeError.value(maxNodes, 'maxNodes');
  if (maxStringCharacters <= 0) {
    throw RangeError.value(maxStringCharacters, 'maxStringCharacters');
  }

  Object? normalized;
  var nodes = 0;
  var stringCharacters = 0;
  final activeContainers = HashSet<Object>.identity();
  final tasks = <_DirectUsageWalkTask>[
    _DirectUsageVisit(usage, 0, (value) => normalized = value),
  ];

  Never reject() => throw const DirectProviderException.unreadable(
    'The provider returned invalid or excessive usage metadata.',
  );

  void countString(String value) {
    stringCharacters += value.length;
    if (stringCharacters > maxStringCharacters) reject();
  }

  while (tasks.isNotEmpty) {
    final task = tasks.removeLast();
    if (task is _DirectUsageFinish) {
      activeContainers.remove(task.container);
      task.assign(task.freeze());
      continue;
    }

    final visit = task as _DirectUsageVisit;
    nodes += 1;
    if (nodes > maxNodes) reject();
    final value = visit.value;
    if (value == null || value is bool) {
      visit.assign(value);
      continue;
    }
    if (value is int) {
      if (value.bitLength > kMaxDirectUsageIntegerBitLength) reject();
      visit.assign(value);
      continue;
    }
    if (value is num) {
      if (!value.isFinite) reject();
      visit.assign(value);
      continue;
    }
    if (value is String) {
      countString(value);
      visit.assign(value);
      continue;
    }
    if (value is List) {
      if (visit.depth >= maxDepth ||
          value.length > maxContainerEntries ||
          !activeContainers.add(value)) {
        reject();
      }
      final mutable = List<Object?>.filled(value.length, null);
      tasks.add(
        _DirectUsageFinish(
          value,
          () => List<Object?>.unmodifiable(mutable),
          visit.assign,
        ),
      );
      for (var index = value.length - 1; index >= 0; index--) {
        final targetIndex = index;
        tasks.add(
          _DirectUsageVisit(
            value[targetIndex],
            visit.depth + 1,
            (child) => mutable[targetIndex] = child,
          ),
        );
      }
      continue;
    }
    if (value is Map) {
      if (visit.depth >= maxDepth ||
          value.length > maxContainerEntries ||
          !activeContainers.add(value)) {
        reject();
      }
      final entries = value.entries.toList(growable: false);
      final mutable = <String, Object?>{};
      tasks.add(
        _DirectUsageFinish(
          value,
          () => Map<String, Object?>.unmodifiable(mutable),
          visit.assign,
        ),
      );
      for (var index = entries.length - 1; index >= 0; index--) {
        final entry = entries[index];
        final key = entry.key;
        if (key is! String) reject();
        countString(key);
        tasks.add(
          _DirectUsageVisit(
            entry.value,
            visit.depth + 1,
            (child) => mutable[key] = child,
          ),
        );
      }
      continue;
    }
    reject();
  }

  return DirectNormalizedUsageMetadata(
    usage: (normalized as Map).cast<String, dynamic>(),
    stringCharacters: stringCharacters,
    nodes: nodes,
  );
}

typedef _DirectUsageAssign = void Function(Object? value);

sealed class _DirectUsageWalkTask {
  const _DirectUsageWalkTask();
}

final class _DirectUsageVisit extends _DirectUsageWalkTask {
  const _DirectUsageVisit(this.value, this.depth, this.assign);

  final Object? value;
  final int depth;
  final _DirectUsageAssign assign;
}

final class _DirectUsageFinish extends _DirectUsageWalkTask {
  const _DirectUsageFinish(this.container, this.freeze, this.assign);

  final Object container;
  final Object? Function() freeze;
  final _DirectUsageAssign assign;
}

const int kMaxDirectJsonResponseBytes = 10 * 1024 * 1024;

/// [firstEventTimeout] is as for [directStreamingResponseBytes]: a reply
/// that arrives whole once it is generated passes it for the first byte.
Future<Object?> decodeDirectJsonValue(
  ResponseBody body, {
  int maxBytes = kMaxDirectJsonResponseBytes,
  Duration? firstEventTimeout,
  Duration idleTimeout = kDirectStreamIdleTimeout,
  Duration maxDuration = kDirectStreamMaxDuration,
  int maxTransferBytes = kMaxDirectStreamBytes,
}) async {
  if (maxBytes <= 0) throw RangeError.value(maxBytes, 'maxBytes');
  final bytes = <int>[];
  await for (final chunk in directStreamingResponseBytes(
    body,
    firstEventTimeout: firstEventTimeout,
    idleTimeout: idleTimeout,
    maxDuration: maxDuration,
    maxBytes: maxTransferBytes,
  )) {
    if (bytes.length + chunk.length > maxBytes) {
      throw const FormatException('Provider response is too large.');
    }
    bytes.addAll(chunk);
  }
  return jsonDecode(utf8.decode(bytes));
}

Future<Map<String, dynamic>> decodeDirectJsonBody(
  ResponseBody body, {
  int maxBytes = kMaxDirectJsonResponseBytes,
  Duration? firstEventTimeout,
  Duration idleTimeout = kDirectStreamIdleTimeout,
  Duration maxDuration = kDirectStreamMaxDuration,
  int maxTransferBytes = kMaxDirectStreamBytes,
}) async {
  final decoded = await decodeDirectJsonValue(
    body,
    maxBytes: maxBytes,
    firstEventTimeout: firstEventTimeout,
    idleTimeout: idleTimeout,
    maxDuration: maxDuration,
    maxTransferBytes: maxTransferBytes,
  );
  if (decoded is! Map) {
    throw const FormatException('Provider response must be a JSON object.');
  }
  return decoded.cast<String, dynamic>();
}

DirectProviderException normalizeDirectProviderError(Object error) {
  if (error is DirectProviderException) return error;
  if (error is TimeoutException) {
    return DirectProviderException(
      _kDirectStreamWaitMessage,
      cause: error,
      failure: const DirectFailure(AnswerErrorCode.timedOut),
    );
  }
  if (error is DioException) {
    final status = error.response?.statusCode;
    if (status != null) {
      return DirectProviderException(
        'The provider returned HTTP $status.',
        statusCode: status,
        cause: error,
        failure: DirectFailure(answerErrorCodeOf(status: status, ownKey: true)),
      );
    }
    return DirectProviderException(switch (error.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout => 'The provider request timed out.',
      DioExceptionType.cancel => 'The provider request was cancelled.',
      _ => 'Could not connect to the provider.',
    }, cause: error, failure: DirectFailure(switch (error.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout => AnswerErrorCode.timedOut,
      DioExceptionType.cancel => AnswerErrorCode.unknown,
      _ => AnswerErrorCode.unreachable,
    }));
  }
  if (error is FormatException) {
    return DirectProviderException.unreadable(
      'The provider returned an invalid response.',
      cause: error,
    );
  }
  return DirectProviderException('The provider request failed.', cause: error);
}

const int _kMaxDirectErrorBodyBytes = 64 * 1024;
const String _kDirectUnreportedError = 'The provider reported an error.';

/// Like [normalizeDirectProviderError], but also reads the bounded JSON body of
/// a failed HTTP response so the provider's own explanation (for example "Free
/// tier users do not have access to this model") reaches the user instead of a
/// bare status code. The message keeps its `HTTP <status>` prefix so
/// [directAuthModeHintApplies] still recognizes auth failures.
///
/// Pass the profile's [sensitiveValues]: the detail is redacted before it is
/// clipped, so a reflected credential cannot survive as a truncated fragment.
Future<DirectProviderException> normalizeDirectProviderErrorWithBody(
  Object error, {
  Iterable<String> sensitiveValues = const <String>[],
}) async {
  final normalized = normalizeDirectProviderError(error);
  final status = normalized.statusCode;
  // Only a rejected request carries an error document. A successful status
  // here means the completion stream itself failed; never re-read it.
  if (error is! DioException || status == null || status < 400) {
    return normalized;
  }
  final body = await _directErrorBody(error.response?.data);
  if (body == null) return normalized;
  final detail = directErrorMessage(body, sensitiveValues: sensitiveValues);
  return DirectProviderException(
    detail == _kDirectUnreportedError
        ? normalized.message
        : 'The provider returned HTTP $status: $detail',
    statusCode: status,
    cause: error,
    failure: directFailureOf(body, status: status),
  );
}

/// What an error [body] a provider sent means for the answer. Its words are
/// the provider's whole text: cut before the connection's secrets are out
/// ([safeDirectFailure]), one could survive as a fragment.
DirectFailure directFailureOf(Object? body, {int? status}) {
  final words = _directErrorText(body);
  final found = providerErrorCodeIn(body);
  return DirectFailure(
    answerErrorCodeOf(
      // OpenRouter answers 200 and names the status in the body.
      status: status ?? found.status,
      providerCode: found.code,
      words: words,
      ownKey: true,
      limitsImages: true,
    ),
    words: words,
  );
}

/// The failure a provider reported in [payload], in a stream or an answer
/// that came with a successful status, in its whole text
/// ([safeDirectProviderError] filters and cuts it).
DirectProviderException directReportedError(Object? payload) =>
    DirectProviderException(
      _directErrorText(payload) ?? _kDirectUnreportedError,
      failure: directFailureOf(payload),
    );

/// The failure a Responses API [response] ended with, [message] being its
/// words or Conduit's own.
DirectProviderException directResponseError(
  openai.Response response,
  String message,
) {
  final error = response.error;
  return DirectProviderException(
    message,
    failure: error != null
        ? DirectFailure(
            answerErrorCodeOf(
              providerCode: error.code,
              words: error.message,
              ownKey: true,
              limitsImages: true,
            ),
            words: error.message,
          )
        : DirectFailure(switch (response.incompleteDetails?.reason) {
            'content_filter' => AnswerErrorCode.declined,
            _ when response.status == openai.ResponseStatus.failed =>
              AnswerErrorCode.serverProblem,
            _ => AnswerErrorCode.cutOff,
          }),
  );
}

/// [error] as it may leave an adapter, be logged or be stored: the one place
/// that makes it so. The connection's secrets go out of the whole text, the
/// message's and the words', before either is cut.
DirectProviderException safeDirectProviderError(
  Object error, {
  required Iterable<String> sensitiveValues,
}) {
  final normalized = normalizeDirectProviderError(error);
  return DirectProviderException(
    sanitizeDirectProviderErrorMessage(
      normalized.message,
      sensitiveValues: sensitiveValues,
    ),
    statusCode: normalized.statusCode,
    cause: normalized.cause,
    reason: normalized.reason,
    failure: safeDirectFailure(normalized.failure, sensitiveValues),
  );
}

/// [failure] with its words fit to leave the adapter: without the
/// connection's secrets ([answerServerWords]).
DirectFailure? safeDirectFailure(
  DirectFailure? failure,
  Iterable<String> sensitiveValues,
) => failure == null
    ? null
    : DirectFailure(
        failure.code,
        words: answerServerWords(
          failure.words,
          sensitiveValues: sensitiveValues,
        ),
        toolServer: failure.toolServer,
      );

Future<Map<dynamic, dynamic>?> _directErrorBody(Object? data) async {
  try {
    // Error documents arrive with the headers; keep the wait short so an
    // open body cannot hold back a failure the status code already reports.
    final decoded = data is ResponseBody
        ? await decodeDirectJsonValue(
            data,
            maxBytes: _kMaxDirectErrorBodyBytes,
            idleTimeout: const Duration(seconds: 1),
            maxDuration: const Duration(seconds: 2),
            maxTransferBytes: _kMaxDirectErrorBodyBytes,
          )
        : data;
    return decoded is Map ? decoded : null;
  } catch (_) {
    // An unreadable body is not worth masking the status code over.
    return null;
  }
}

/// Hint appended to an authentication failure when the profile sends its
/// credential in the Azure `api-key` header. Most OpenAI-compatible servers
/// (llama.cpp, vLLM, LM Studio, Ollama) only honor `Authorization: Bearer`.
const String kDirectBearerAuthModeHint =
    'This provider may expect the Bearer authentication mode.';

final RegExp _directAuthFailureStatusPattern = RegExp(r'\bHTTP (401|403)\b');

/// Whether [message] (or [statusCode]) reports an HTTP 401/403 while
/// [profile] sends its credential in the Azure API-key header.
///
/// Adapters may surface the failure either as a thrown
/// [DirectProviderException] (carrying [statusCode]) or as a returned probe
/// whose message came from [normalizeDirectProviderError]; the message text is
/// the common denominator, so both shapes are recognized.
bool directAuthModeHintApplies(
  String message, {
  required DirectConnectionProfile profile,
  int? statusCode,
}) {
  if (profile.apiKeyAuthMode != DirectApiKeyAuthMode.apiKeyHeader) {
    return false;
  }
  if (message.contains(kDirectBearerAuthModeHint)) return false;
  return statusCode == 401 ||
      statusCode == 403 ||
      _directAuthFailureStatusPattern.hasMatch(message);
}

/// Appends [kDirectBearerAuthModeHint] to an already sanitized [message] when
/// [directAuthModeHintApplies]. Call this after
/// [sanitizeDirectProviderErrorMessage]: the hint is trusted app text, and the
/// sanitizer's Authorization-header redaction would otherwise mangle it.
String appendDirectAuthModeHint(
  String message, {
  required DirectConnectionProfile profile,
  int? statusCode,
}) {
  if (!directAuthModeHintApplies(
    message,
    profile: profile,
    statusCode: statusCode,
  )) {
    return message;
  }
  final trimmed = message.trimRight();
  final separator = trimmed.isEmpty ? '' : (trimmed.endsWith('.') ? ' ' : '. ');
  return '$trimmed$separator$kDirectBearerAuthModeHint';
}

const int kMaxDirectProviderErrorCharacters = 512;
final String _invalidProviderSensitiveValuesSentinel = List<String>.filled(
  kMaxProviderErrorSecretCharacters + 1,
  'x',
).join();

/// Every profile value that must be treated as confidential when a provider or
/// runtime adapter can reflect request configuration in an error.
List<String> directProfileSensitiveValues(DirectConnectionProfile profile) {
  final values = <String>{};
  var totalCharacters = 0;
  var invalid = false;

  void addCandidate(String candidate) {
    if (invalid || candidate.isEmpty || values.contains(candidate)) return;
    if (candidate.length > kMaxProviderErrorSecretCharacters ||
        values.length >= kMaxProviderErrorSecrets ||
        totalCharacters + candidate.length >
            kMaxProviderErrorSecretTotalCharacters) {
      invalid = true;
      values.clear();
      return;
    }
    values.add(candidate);
    totalCharacters += candidate.length;
  }

  void add(String? raw, {bool normalizePem = false}) {
    if (invalid || raw == null || raw.isEmpty) return;
    // Check before trim/line-ending normalization so an imported oversized
    // profile cannot force multiple unbounded copies merely by failing closed.
    if (raw.length > kMaxProviderErrorSecretCharacters) {
      invalid = true;
      values.clear();
      return;
    }
    addCandidate(raw);
    addCandidate(raw.trim());
    if (invalid) return;
    if (normalizePem) {
      final lf = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
      final trimmedLf = lf.trim();
      addCandidate(lf);
      addCandidate(trimmedLf);
      addCandidate(lf.replaceAll('\n', '\r\n'));
      addCandidate(trimmedLf.replaceAll('\n', '\r\n'));
      // TLS stacks often report the offending PEM line instead of replaying
      // the complete document. Treat each bounded line as sensitive too.
      for (final line in lf.split('\n')) {
        addCandidate(line.trim());
        if (invalid) return;
      }
    }
  }

  add(profile.apiKey);
  for (final value in profile.customHeaders.values) {
    final variants = boundedSensitiveValueVariants(
      value,
      maxCharacters: kMaxProviderErrorSecretCharacters,
      maxVariants: kMaxProviderErrorSecrets,
    );
    if (variants == null) {
      invalid = true;
      values.clear();
      break;
    }
    for (final candidate in variants) {
      addCandidate(candidate);
      if (invalid) break;
    }
    if (invalid) break;
  }
  add(profile.mtlsCertificateChainPem, normalizePem: true);
  add(profile.mtlsCertificateLabel);
  add(profile.mtlsPrivateKeyPem, normalizePem: true);
  add(profile.mtlsPrivateKeyLabel);
  add(profile.mtlsPrivateKeyPassword);
  if (invalid) {
    return List<String>.unmodifiable([_invalidProviderSensitiveValuesSentinel]);
  }
  return List<String>.unmodifiable(values);
}

/// Extracts a provider protocol error without allowing it to become a secret
/// exfiltration or control-character injection channel when persisted in chat.
String directErrorMessage(
  Object? raw, {
  Iterable<String> sensitiveValues = const <String>[],
  int maxCharacters = kMaxDirectProviderErrorCharacters,
}) => sanitizeDirectProviderErrorMessage(
  _directErrorText(raw) ?? _kDirectUnreportedError,
  sensitiveValues: sensitiveValues,
  maxCharacters: maxCharacters,
);

/// The words in an error [raw] of any shape a provider uses, as it sent
/// them; null without any.
String? _directErrorText(Object? raw) {
  var current = raw;
  final visited = <Object>{};
  for (var depth = 0; depth < 8; depth++) {
    if (current is String && current.trim().isNotEmpty) return current;
    if (current is List) return _formatDirectErrorList(current);
    if (current is! Map || !visited.add(current)) break;
    final nested = current['message'] ?? current['detail'] ?? current['error'];
    if (nested == null || identical(nested, current)) break;
    current = nested;
  }
  return null;
}

String? _formatDirectErrorList(List<dynamic> items) {
  final parts = <String>[];
  for (final item in items) {
    if (parts.length >= 4) break;
    if (item is String) {
      final trimmed = item.trim();
      if (trimmed.isNotEmpty) parts.add(trimmed);
      continue;
    }
    if (item is! Map) continue;
    final rawMessage = item['msg'] ?? item['message'] ?? item['detail'];
    if (rawMessage is! String) continue;
    final message = rawMessage.trim();
    if (message.isEmpty) continue;
    String? field;
    final loc = item['loc'];
    if (loc is List) {
      for (var i = loc.length - 1; i >= 0; i--) {
        final segment = loc[i];
        if (segment is String) {
          final trimmed = segment.trim();
          if (trimmed.isNotEmpty && trimmed != 'body') {
            field = trimmed;
            break;
          }
        }
      }
    }
    parts.add(field == null ? message : '$field: $message');
  }
  return parts.isEmpty ? null : parts.join('; ');
}

String sanitizeDirectProviderErrorMessage(
  String raw, {
  Iterable<String> sensitiveValues = const <String>[],
  int maxCharacters = kMaxDirectProviderErrorCharacters,
}) => sanitizeProviderErrorMessage(
  raw,
  fallback: 'The provider reported an error.',
  sensitiveValues: sensitiveValues,
  maxCharacters: maxCharacters,
);
