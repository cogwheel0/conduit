import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'package:conduit_core/features/hermes/services/hermes_stream_guard_exception.dart';
import 'package:conduit_core/models/answer_failure.dart';
import 'package:conduit_core/services/openai_responses_codec.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_identifier.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_http_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_json_guard.dart';
import 'package:conduit_core/features/hermes/services/hermes_stream_parser.dart';

export 'package:conduit_core/features/hermes/services/hermes_stream_guard_exception.dart';

export 'package:conduit_core/features/hermes/services/hermes_identifier.dart'
    show kMaxHermesOpaqueIdentifierCharacters, validateHermesOpaqueIdentifier;
export 'package:conduit_core/features/hermes/services/hermes_backend_service.dart'
    show HermesResponseStream;

const Duration kHermesStreamIdleTimeout = Duration(minutes: 5);
const Duration kHermesStreamMaxDuration = Duration(minutes: 30);
const int kMaxHermesStreamBytes = 64 * 1024 * 1024;
const int kMaxHermesStreamRawFrames = 100000;
const int kMaxHermesStreamCharacters = 8 * 1024 * 1024;
const int kMaxHermesStreamEvents = 100000;
const int kMaxHermesRecoveryBytes = 16 * 1024 * 1024;
const int kMaxHermesRecoveryJsonDepth = kMaxHermesJsonDepth;
const int kMaxHermesRecoveryJsonNodes = kMaxHermesJsonNodes;
const int kMaxHermesRecoveryJsonTokens = kMaxHermesJsonTokens;
const int _hermesDecodedJsonNodeCost = 8;
const int kMaxHermesCreateResponseBytes = 64 * 1024;
const int kMaxHermesCreateResponseCharacters = 32 * 1024;
const Duration kHermesCreateResponseTimeout = Duration(seconds: 60);
const int kMaxHermesSessionHistoryBytes = 16 * 1024 * 1024;
const int kMaxHermesSessionHistoryCharacters = 8 * 1024 * 1024;
const int kMaxHermesSessionHistoryMessages = 10000;
const Duration kHermesSessionHistoryTimeout = Duration(seconds: 60);
const int kMaxHermesJsonResponseBytes = 4 * 1024 * 1024;
const int kMaxHermesJsonResponseCharacters = 2 * 1024 * 1024;
const int kMaxHermesJsonCollectionItems = 10000;

/// The most sessions the Hermes API server lists in one page.
const int kHermesApiServerMaxSessionPage = 200;
const int kMaxHermesMutationResponseBytes = 64 * 1024;
const int kMaxHermesMutationResponseCharacters = 32 * 1024;
const Duration kHermesJsonResponseTimeout = Duration(seconds: 60);
const int kMaxHermesErrorBodyBytes = 8 * 1024;
const Duration _hermesErrorBodyTimeout = Duration(seconds: 10);
const int _maxHermesErrorCodeCharacters = 64;

/// Session/run refusal codes the Hermes API server (v0.22.1+) sends in its
/// `{"error": {"code": ...}}` envelope.
abstract final class HermesApiErrorCode {
  /// The session belongs to another Hermes surface (CLI, desktop, a
  /// messaging platform); the API server may not add turns to it.
  static const permissionDenied = 'permission_denied';

  /// The session or run id was deleted (retired) or never existed.
  static const notFound = 'not_found';
  static const admissionConflict = 'admission_conflict';
  static const idempotencyKeyConflict = 'idempotency_key_conflict';
  static const staleGeneration = 'stale_generation';
  static const approvalNotPending = 'approval_not_pending';
  static const unknownExecution = 'unknown_execution';

  /// A session title Hermes refuses, usually one another session already
  /// has: titles are unique per Hermes profile.
  static const invalidTitle = 'invalid_title';

  /// Accepted and saved; it runs once Hermes is back. Must not be resent.
  static const admissionQueued = 'admission_queued';

  /// Refusals of a Hermes that is restarting or busy: its runtime or
  /// gateway is draining, its session store is out of reach, or the
  /// session's chain moved on. Conduit explains them alike and offers to
  /// try again.
  static const runtimeDraining = 'runtime_draining';
  static const gatewayDraining = 'gateway_draining';
  static const storageUnavailable = 'storage_unavailable';
  static const chainMoved = 'chain_moved';
}

/// A non-2xx Hermes answer with its bounded, decoded error envelope.
///
/// This stays a [DioException] (type `badResponse`, with the HTTP status on
/// [response]) so callers that only branch on the status keep working.
final class HermesApiException extends DioException {
  HermesApiException({
    required super.requestOptions,
    required int statusCode,
    Headers? headers,
    this.code,
    this.serverMessage,
  }) : super(
         response: Response<void>(
           requestOptions: requestOptions,
           statusCode: statusCode,
           headers: headers,
         ),
         type: DioExceptionType.badResponse,
         message: 'Hermes request failed (HTTP $statusCode).',
       );

  /// The envelope's `error.code`, when it is a short machine token.
  final String? code;

  /// The envelope's `error.message`. Provider-controlled: never show it
  /// without sanitizing it first.
  final String? serverMessage;

  int get statusCode => response?.statusCode ?? 0;

  /// Whether the server marked the refusal as not retryable
  /// (`x-should-retry: false`), as it does for a saved, queued input.
  bool get retryForbidden =>
      response?.headers.value('x-should-retry')?.trim().toLowerCase() ==
      'false';

  /// `Retry-After` in whole seconds, when the server sent one.
  Duration? get retryAfter {
    final raw = response?.headers.value('retry-after')?.trim();
    final seconds = raw == null ? null : int.tryParse(raw);
    if (seconds == null || seconds < 0 || seconds > 3600) return null;
    return Duration(seconds: seconds);
  }

  @override
  String toString() =>
      'HermesApiException: HTTP $statusCode${code == null ? '' : ' $code'}';
}

/// Reads at most [kMaxHermesErrorBodyBytes] of a non-2xx body and turns its
/// `{"error": {"code", "message"}}` envelope into a [HermesApiException].
///
/// Oversized, slow, or malformed bodies still produce the exception, just
/// without a code, so a refusal is never mistaken for success. [maxWait]
/// keeps the read inside the request's own deadline.
Future<HermesApiException> _hermesApiExceptionFor(
  Response<dynamic> response, {
  Duration maxWait = _hermesErrorBodyTimeout,
}) async {
  final statusCode = response.statusCode ?? 0;
  String? code;
  String? message;
  try {
    final data = response.data;
    String? source;
    if (data is ResponseBody) {
      source = await _readHermesErrorBody(
        data.stream.cast<List<int>>(),
        timeout: maxWait < _hermesErrorBodyTimeout
            ? maxWait
            : _hermesErrorBodyTimeout,
      );
    } else if (data is String) {
      source = data.length <= kMaxHermesErrorBodyBytes ? data : null;
    } else if (data is Map) {
      source = null;
      final error = data['error'];
      if (error is Map) {
        code = _hermesErrorToken(error['code']);
        message = _hermesErrorMessage(error['message']);
      }
    }
    if (source != null && source.isNotEmpty) {
      validateHermesJsonSource(source, maxDepth: 8);
      final decoded = jsonDecode(source);
      if (decoded is Map) {
        final error = decoded['error'];
        if (error is Map) {
          code = _hermesErrorToken(error['code']);
          message = _hermesErrorMessage(error['message']);
        } else if (error is String) {
          message = _hermesErrorMessage(error);
        }
        code ??= _hermesErrorToken(decoded['code']);
      }
    }
  } catch (_) {
    // A refusal without a readable envelope is still a refusal.
  }
  return HermesApiException(
    requestOptions: response.requestOptions,
    statusCode: statusCode,
    headers: response.headers,
    code: code,
    serverMessage: message,
  );
}

Future<String?> _readHermesErrorBody(
  Stream<List<int>> source, {
  required Duration timeout,
}) async {
  final iterator = StreamIterator<List<int>>(source);
  final builder = BytesBuilder(copy: false);
  try {
    final deadline = Stopwatch()..start();
    while (true) {
      final remaining = timeout - deadline.elapsed;
      if (remaining <= Duration.zero) return null;
      final hasNext = await iterator.moveNext().timeout(remaining);
      if (!hasNext) break;
      if (builder.length + iterator.current.length > kMaxHermesErrorBodyBytes) {
        return null;
      }
      builder.add(iterator.current);
    }
    return utf8.decode(builder.takeBytes(), allowMalformed: false);
  } on TimeoutException {
    return null;
  } finally {
    _cancelHermesStreamIterator(iterator);
  }
}

String? _hermesErrorToken(Object? value) {
  if (value is! String ||
      value.isEmpty ||
      value.length > _maxHermesErrorCodeCharacters ||
      !RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(value)) {
    return null;
  }
  return value.toLowerCase();
}

String? _hermesErrorMessage(Object? value) {
  // Whole, as its body is bounded: cut before the secrets are out, one could
  // survive as a fragment.
  return value is String && value.isNotEmpty ? value : null;
}

bool _isHermesSuccessStatus(int? status) =>
    status != null && status >= 200 && status < 300;

bool _acceptEveryHermesStatus(int? status) => true;

/// Resource and liveness ceilings for one Hermes SSE request.
final class HermesStreamLimits {
  const HermesStreamLimits({
    this.idleTimeout = kHermesStreamIdleTimeout,
    this.maxDuration = kHermesStreamMaxDuration,
    this.maxBytes = kMaxHermesStreamBytes,
    this.maxRawFrames = kMaxHermesStreamRawFrames,
    this.maxCharacters = kMaxHermesStreamCharacters,
    this.maxEvents = kMaxHermesStreamEvents,
  });

  final Duration idleTimeout;
  final Duration maxDuration;
  final int maxBytes;
  final int maxRawFrames;
  final int maxCharacters;
  final int maxEvents;

  void validate() {
    if (idleTimeout <= Duration.zero) {
      throw ArgumentError.value(idleTimeout, 'idleTimeout');
    }
    if (maxDuration <= Duration.zero) {
      throw ArgumentError.value(maxDuration, 'maxDuration');
    }
    if (maxBytes <= 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes');
    }
    if (maxRawFrames <= 0) {
      throw ArgumentError.value(maxRawFrames, 'maxRawFrames');
    }
    if (maxCharacters <= 0) {
      throw ArgumentError.value(maxCharacters, 'maxCharacters');
    }
    if (maxEvents <= 0) {
      throw ArgumentError.value(maxEvents, 'maxEvents');
    }
  }
}

/// Bounds the provider-controlled transport before UTF-8 and JSON decoding.
///
/// Typed-event limits cannot see comments, malformed JSON, unknown events, or
/// other frames that the tolerant Hermes parser intentionally drops. Counting
/// bytes and SSE blank-line boundaries here keeps that compatibility while
/// ensuring ignored input still consumes a finite request-wide budget.
Stream<List<int>> _guardHermesRawStream(
  Stream<List<int>> source, {
  required CancelToken cancelToken,
  required HermesStreamLimits limits,
}) async* {
  limits.validate();
  final budget = _HermesRawStreamBudget(limits);
  final iterator = StreamIterator<List<int>>(source);
  var endedCleanly = false;
  var sourceFailed = false;
  var guardFailed = false;

  try {
    while (await iterator.moveNext()) {
      final chunk = iterator.current;
      budget.add(chunk);
      yield chunk;
    }
    endedCleanly = true;
  } on HermesStreamGuardException {
    guardFailed = true;
    rethrow;
  } catch (_) {
    sourceFailed = true;
    rethrow;
  } finally {
    // Preserve the token on clean EOF/source failure so transport recovery can
    // still call getRun/getResponse. A local budget failure or downstream
    // cancellation owns teardown and must signal Dio before detached cleanup.
    final consumerCancelled = !endedCleanly && !sourceFailed && !guardFailed;
    if (guardFailed || consumerCancelled) {
      _signalHermesStreamCancellation(cancelToken);
    }
    _cancelHermesStreamIterator(iterator);
  }
}

final class _HermesRawStreamBudget {
  _HermesRawStreamBudget(this.limits);

  final HermesStreamLimits limits;
  int _bytes = 0;
  int _frames = 0;
  bool _lineHasBytes = false;
  bool _skipLineFeed = false;

  void add(List<int> chunk) {
    _bytes += chunk.length;
    if (_bytes > limits.maxBytes) {
      throw const HermesStreamGuardException(
        'The Hermes stream exceeded Conduit\'s transfer limit.',
      );
    }

    // SSE framing is ASCII-delimited, so CR/LF bytes can be counted before
    // decoding without confusing UTF-8 continuation bytes. Count every blank
    // line, including comment-only and empty frames the parser later discards.
    for (final byte in chunk) {
      if (_skipLineFeed) {
        _skipLineFeed = false;
        if (byte == _lineFeed) continue;
      }
      if (byte == _lineFeed) {
        _finishLine();
      } else if (byte == _carriageReturn) {
        _finishLine();
        _skipLineFeed = true;
      } else {
        _lineHasBytes = true;
      }
    }
  }

  void _finishLine() {
    if (!_lineHasBytes) {
      _frames++;
      if (_frames > limits.maxRawFrames) {
        throw const HermesStreamGuardException(
          'The Hermes stream exceeded Conduit\'s frame limit.',
        );
      }
    }
    _lineHasBytes = false;
  }
}

const int _lineFeed = 0x0A;
const int _carriageReturn = 0x0D;

/// Bounds typed events even when a peer sends an endless sequence of valid,
/// individually small SSE frames. Parsed-event idle time intentionally ignores
/// comment heartbeats so they cannot keep a non-progressing run alive forever.
Stream<HermesRunEvent> guardHermesEventStream(
  Stream<HermesRunEvent> source, {
  required CancelToken cancelToken,
  required HermesStreamLimits limits,
}) async* {
  limits.validate();
  final elapsed = Stopwatch()..start();
  final iterator = StreamIterator(source);
  var characters = 0;
  var events = 0;
  var sawTerminal = false;
  var endedWithoutTerminal = false;
  var sourceFailed = false;
  var guardFailed = false;

  try {
    while (true) {
      final remaining = limits.maxDuration - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        throw const HermesStreamGuardException(
          'The Hermes stream exceeded Conduit\'s time limit.',
          code: AnswerErrorCode.timedOut,
        );
      }
      final enforcingAbsoluteLimit =
          remaining.compareTo(limits.idleTimeout) <= 0;
      final wait = enforcingAbsoluteLimit ? remaining : limits.idleTimeout;
      bool hasNext;
      try {
        hasNext = await iterator.moveNext().timeout(wait);
      } on TimeoutException {
        if (enforcingAbsoluteLimit) {
          throw const HermesStreamGuardException(
            'The Hermes stream exceeded Conduit\'s time limit.',
            code: AnswerErrorCode.timedOut,
          );
        }
        throw const HermesStreamGuardException(
          'The Hermes stream was idle for too long.',
          code: AnswerErrorCode.timedOut,
          allowsCheckpointRecovery: true,
        );
      }
      if (!hasNext) {
        endedWithoutTerminal = true;
        break;
      }

      final event = iterator.current;
      events++;
      if (events > limits.maxEvents) {
        throw const HermesStreamGuardException(
          'The Hermes stream exceeded Conduit\'s event limit.',
        );
      }
      final remainingCharacters = limits.maxCharacters - characters;
      final eventCharacters = _hermesEventCharacters(
        event,
        maxCharacters: remainingCharacters,
      );
      if (eventCharacters > remainingCharacters) {
        throw const HermesStreamGuardException(
          'The Hermes stream exceeded Conduit\'s size limit.',
        );
      }
      characters += eventCharacters;

      final terminal = event is HermesRunDone || event is HermesRunError;
      if (terminal) sawTerminal = true;
      yield event;
      if (terminal) break;
    }
  } on HermesStreamGuardException {
    guardFailed = true;
    rethrow;
  } catch (_) {
    sourceFailed = true;
    rethrow;
  } finally {
    elapsed.stop();
    // A clean premature EOF (or a recoverable source error) must leave the
    // token usable for getRun/getResponse reconciliation. Terminal events,
    // local guard failures, and consumer cancellation own transport teardown.
    final consumerCancelled =
        !sawTerminal && !endedWithoutTerminal && !sourceFailed && !guardFailed;
    if (sawTerminal || guardFailed || consumerCancelled) {
      _signalHermesStreamCancellation(cancelToken);
    }
    _cancelHermesStreamIterator(iterator);
  }
}

int _hermesEventCharacters(
  HermesRunEvent event, {
  required int maxCharacters,
}) => switch (event) {
  HermesResponseCreated(:final responseId) => responseId.length,
  HermesTokenDelta(:final content) => content.length,
  HermesReasoningDelta(:final content) => content.length,
  HermesToolProgress(:final toolName, :final detail) =>
    toolName.length + (detail?.length ?? 0),
  HermesApprovalRequested(:final approvalId, :final summary, :final raw) =>
    _hermesApprovalEventCharacters(
      approvalId: approvalId,
      summary: summary,
      raw: raw,
      maxCharacters: maxCharacters,
    ),
  HermesDecisionRequested(:final requestId, :final prompt, :final raw) =>
    requestId.length +
        (prompt?.length ?? 0) +
        min(jsonEncode(raw).length, maxCharacters),
  HermesPromptSettled(:final promptId, :final kind) =>
    promptId.length + kind.length,
  HermesLifecycle(:final status) => status.length,
  HermesFinalOutput(:final text) => text.length,
  HermesComposerPrefill(:final text) => text.length,
  HermesPromptStored() || HermesTurnUsage() || HermesReach() ||
  HermesWordsMissed() => 0,
  HermesRunError(:final message) => message.length,
  HermesRunNotice(:final message) => message.length,
  HermesRunDone() => 0,
};

int _hermesApprovalEventCharacters({
  required String approvalId,
  required String? summary,
  required Map<String, dynamic> raw,
  required int maxCharacters,
}) {
  final visibleCharacters = approvalId.length + (summary?.length ?? 0);
  if (visibleCharacters > maxCharacters) return maxCharacters + 1;

  try {
    final remainingCharacters = maxCharacters - visibleCharacters;
    final rawSize = _validateHermesRecoveryValue(
      raw,
      maxCharacters: remainingCharacters,
    );
    final remainingAfterStrings = remainingCharacters - rawSize.characters;
    if (rawSize.nodes > remainingAfterStrings ~/ _hermesDecodedJsonNodeCost) {
      return maxCharacters + 1;
    }
    return visibleCharacters +
        rawSize.characters +
        rawSize.nodes * _hermesDecodedJsonNodeCost;
  } on FormatException {
    // Injected event streams can contain non-JSON values or cyclic containers.
    // Fail the bounded event guard without ever coercing them through toString.
    return maxCharacters + 1;
  } on HermesStreamGuardException {
    return maxCharacters + 1;
  }
}

final Object _hermesInternalCancellationReason = Object();

/// Whether Hermes' own stream/recovery guard cancelled [cancelToken].
///
/// The first cancellation wins in Dio. If the caller stopped the request
/// first, this remains false even when parser teardown later observes an
/// invalid frame; transport code can therefore avoid surfacing a protocol
/// error onto a deliberately stopped message.
bool hermesCancellationWasInternal(CancelToken cancelToken) => identical(
  cancelToken.cancelError?.error,
  _hermesInternalCancellationReason,
);

/// Signals parser/guard teardown while retaining cancellation provenance.
/// Exposed so injected Hermes transports used by tests can preserve the same
/// contract as the built-in Dio/parser path.
void signalHermesInternalCancellation(CancelToken cancelToken) {
  _signalHermesStreamCancellation(cancelToken);
}

void _signalHermesStreamCancellation(CancelToken cancelToken) {
  if (!cancelToken.isCancelled) {
    cancelToken.cancel(_hermesInternalCancellationReason);
  }
}

void _cancelHermesStreamIterator<T>(StreamIterator<T> iterator) {
  try {
    unawaited(
      iterator.cancel().then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {},
      ),
    );
  } catch (_) {
    // Provider-owned source teardown is best effort. It must never replace or
    // indefinitely delay the successful terminal event or guard failure.
  }
}

Future<Map<String, dynamic>> _decodeHermesRecoveryObject(
  Object? data, {
  required CancelToken cancelToken,
  required HermesStreamLimits limits,
  required _HermesRecoveryBudget recoveryBudget,
}) async {
  final decoded = await _decodeHermesBoundedJsonValue(
    data,
    cancelToken: cancelToken,
    limits: limits,
    recoveryBudget: recoveryBudget,
  );
  if (decoded is! Map) {
    _signalHermesStreamCancellation(cancelToken);
    throw const FormatException('Hermes recovery payload is not an object');
  }
  return Map<String, dynamic>.from(decoded);
}

Future<Object?> _decodeHermesBoundedJsonValue(
  Object? data, {
  required CancelToken cancelToken,
  required HermesStreamLimits limits,
  required _HermesRecoveryBudget recoveryBudget,
}) async {
  final byteLimit = limits.maxBytes < kMaxHermesRecoveryBytes
      ? limits.maxBytes
      : kMaxHermesRecoveryBytes;

  try {
    recoveryBudget.requireRemainingDuration();
    Object? decoded;
    if (data is ResponseBody) {
      final contentLengthValues =
          data.headers[Headers.contentLengthHeader] ?? const <String>[];
      final advertisedLength = int.tryParse(
        contentLengthValues.isEmpty ? '' : contentLengthValues.first,
      );
      if (advertisedLength != null &&
          (advertisedLength > byteLimit ||
              advertisedLength > recoveryBudget.remainingBytes)) {
        throw const HermesStreamGuardException(
          'The Hermes recovery response exceeded Conduit\'s transfer limit.',
        );
      }
      final bytes = await _readHermesRecoveryBytes(
        data.stream.cast<List<int>>(),
        maxBytes: byteLimit,
        idleTimeout: limits.idleTimeout,
        recoveryBudget: recoveryBudget,
      );
      recoveryBudget.requireRemainingDuration();
      final source = utf8.decode(bytes, allowMalformed: false);
      _validateHermesJsonStructure(source);
      decoded = jsonDecode(source);
    } else if (data is String) {
      final bytes = utf8.encode(data);
      if (bytes.length > byteLimit) {
        throw const HermesStreamGuardException(
          'The Hermes recovery response exceeded Conduit\'s transfer limit.',
        );
      }
      recoveryBudget.consume(bytes.length);
      _validateHermesJsonStructure(data);
      decoded = jsonDecode(data);
    } else {
      // Interceptors used by tests and embedders can resolve an already-decoded
      // body even when ResponseType.stream was requested. They are trusted for
      // transport allocation, but their value still must pass the same shape,
      // depth, node, and aggregate-string ceilings before Conduit uses it.
      decoded = data;
    }

    final valueSize = _validateHermesRecoveryValue(
      decoded,
      maxCharacters: limits.maxCharacters,
    );
    if (data is! ResponseBody && data is! String) {
      recoveryBudget.consume(
        valueSize.characters + valueSize.nodes * _hermesDecodedJsonNodeCost,
      );
    }
    recoveryBudget.requireRemainingDuration();
    return decoded;
  } on HermesStreamGuardException {
    _signalHermesStreamCancellation(cancelToken);
    rethrow;
  } on FormatException {
    _signalHermesStreamCancellation(cancelToken);
    rethrow;
  }
}

Future<void> _consumeHermesBoundedBody(
  Object? data, {
  required CancelToken cancelToken,
  required HermesStreamLimits limits,
  required _HermesRecoveryBudget recoveryBudget,
}) async {
  final byteLimit = limits.maxBytes < kMaxHermesRecoveryBytes
      ? limits.maxBytes
      : kMaxHermesRecoveryBytes;
  try {
    recoveryBudget.requireRemainingDuration();
    if (data is ResponseBody) {
      final contentLengthValues =
          data.headers[Headers.contentLengthHeader] ?? const <String>[];
      final advertisedLength = int.tryParse(
        contentLengthValues.isEmpty ? '' : contentLengthValues.first,
      );
      if (advertisedLength != null &&
          (advertisedLength > byteLimit ||
              advertisedLength > recoveryBudget.remainingBytes)) {
        throw const HermesStreamGuardException(
          'The Hermes response exceeded Conduit\'s transfer limit.',
        );
      }
      await _readHermesRecoveryBytes(
        data.stream.cast<List<int>>(),
        maxBytes: byteLimit,
        idleTimeout: limits.idleTimeout,
        recoveryBudget: recoveryBudget,
      );
    } else if (data is String) {
      final bytes = utf8.encode(data);
      if (bytes.length > byteLimit) {
        throw const HermesStreamGuardException(
          'The Hermes response exceeded Conduit\'s transfer limit.',
        );
      }
      recoveryBudget.consume(bytes.length);
    } else if (data != null) {
      final valueSize = _validateHermesRecoveryValue(
        data,
        maxCharacters: limits.maxCharacters,
      );
      recoveryBudget.consume(
        valueSize.characters + valueSize.nodes * _hermesDecodedJsonNodeCost,
      );
    }
    recoveryBudget.requireRemainingDuration();
  } on HermesStreamGuardException {
    _signalHermesStreamCancellation(cancelToken);
    rethrow;
  } on FormatException {
    _signalHermesStreamCancellation(cancelToken);
    rethrow;
  }
}

Future<Uint8List> _readHermesRecoveryBytes(
  Stream<List<int>> source, {
  required int maxBytes,
  required Duration idleTimeout,
  required _HermesRecoveryBudget recoveryBudget,
}) async {
  final iterator = StreamIterator<List<int>>(source);
  final builder = BytesBuilder(copy: false);
  var total = 0;
  try {
    while (true) {
      final remaining = recoveryBudget.requireRemainingDuration();
      final wait = remaining < idleTimeout ? remaining : idleTimeout;
      bool hasNext;
      try {
        hasNext = await iterator.moveNext().timeout(wait);
      } on TimeoutException {
        throw HermesStreamGuardException(
          remaining <= idleTimeout
              ? 'The Hermes recovery response exceeded Conduit\'s time limit.'
              : 'The Hermes recovery response was idle for too long.',
          code: AnswerErrorCode.timedOut,
        );
      }
      if (!hasNext) break;
      recoveryBudget.requireRemainingDuration();
      final chunk = iterator.current;
      total += chunk.length;
      if (total > maxBytes) {
        throw const HermesStreamGuardException(
          'The Hermes recovery response exceeded Conduit\'s transfer limit.',
        );
      }
      recoveryBudget.consume(chunk.length);
      builder.add(chunk);
    }
    recoveryBudget.requireRemainingDuration();
    return builder.takeBytes();
  } finally {
    _cancelHermesStreamIterator(iterator);
  }
}

final class _HermesRecoveryDeadline {
  _HermesRecoveryDeadline({
    required this.maxDuration,
    required Duration Function() clock,
  }) : _clock = clock,
       _startedAt = clock();

  final Duration maxDuration;
  final Duration Function() _clock;
  Duration _startedAt;

  Duration get remainingDuration {
    final now = _clock();
    // Production uses Stopwatch and cannot move backwards. If an injected
    // clock violates that contract, fail closed instead of extending a
    // provider-controlled recovery operation indefinitely.
    if (now < _startedAt) return Duration.zero;
    return maxDuration - (now - _startedAt);
  }

  Duration requireRemainingDuration() {
    final remaining = remainingDuration;
    if (remaining <= Duration.zero) {
      throw const HermesStreamGuardException(
        'The Hermes recovery response exceeded Conduit\'s time limit.',
        code: AnswerErrorCode.timedOut,
      );
    }
    return remaining;
  }
}

final class _HermesRecoveryBudget {
  _HermesRecoveryBudget({
    required this.remainingBytes,
    required Duration maxDuration,
    required Duration Function() clock,
  }) : _deadline = _HermesRecoveryDeadline(
         maxDuration: maxDuration,
         clock: clock,
       );

  _HermesRecoveryBudget.forDeadline({
    required this.remainingBytes,
    required _HermesRecoveryDeadline deadline,
  }) : _deadline = deadline;

  int remainingBytes;
  final _HermesRecoveryDeadline _deadline;

  Duration get remainingDuration => _deadline.remainingDuration;

  Duration requireRemainingDuration() => _deadline.requireRemainingDuration();

  void consume(int count) {
    requireRemainingDuration();
    if (count < 0 || count > remainingBytes) {
      throw const HermesStreamGuardException(
        'The Hermes recovery response exceeded Conduit\'s transfer limit.',
      );
    }
    remainingBytes -= count;
  }
}

Duration Function() _createHermesRecoveryClock() {
  final stopwatch = Stopwatch()..start();
  return () => stopwatch.elapsed;
}

void _validateHermesJsonStructure(String source) {
  try {
    validateHermesJsonSource(
      source,
      maxDepth: kMaxHermesRecoveryJsonDepth,
      maxNodes: kMaxHermesRecoveryJsonNodes,
      maxTokens: kMaxHermesRecoveryJsonTokens,
    );
  } on HermesJsonGuardException catch (error) {
    throw switch (error.limit) {
      HermesJsonLimit.depth => const HermesStreamGuardException(
        'The Hermes recovery response exceeded Conduit\'s nesting limit.',
      ),
      HermesJsonLimit.nodes => const HermesStreamGuardException(
        'The Hermes recovery response exceeded Conduit\'s value limit.',
      ),
      HermesJsonLimit.tokens => const HermesStreamGuardException(
        'The Hermes recovery response exceeded Conduit\'s token limit.',
      ),
    };
  }
}

({int characters, int nodes}) _validateHermesRecoveryValue(
  Object? root, {
  required int maxCharacters,
}) {
  final stack = <({Object? value, int depth, bool exiting})>[
    (value: root, depth: 0, exiting: false),
  ];
  final activeContainers = HashSet<Object>.identity();
  var nodes = 0;
  var scheduledNodes = 1;
  var characters = 0;

  void scheduleChildren(Iterable<Object?> children, int depth) {
    for (final child in children) {
      scheduledNodes++;
      if (scheduledNodes > kMaxHermesRecoveryJsonNodes) {
        throw const HermesStreamGuardException(
          'The Hermes recovery response exceeded Conduit\'s value limit.',
        );
      }
      stack.add((value: child, depth: depth, exiting: false));
    }
  }

  while (stack.isNotEmpty) {
    final current = stack.removeLast();
    if (current.exiting) {
      activeContainers.remove(current.value);
      continue;
    }
    nodes++;
    if (nodes > kMaxHermesRecoveryJsonNodes) {
      throw const HermesStreamGuardException(
        'The Hermes recovery response exceeded Conduit\'s value limit.',
      );
    }

    final value = current.value;
    if (value is String) {
      characters += value.length;
      if (characters > maxCharacters) {
        throw const HermesStreamGuardException(
          'The Hermes recovery response exceeded Conduit\'s size limit.',
        );
      }
      continue;
    }
    if (value == null || value is num || value is bool) continue;
    if (value is Map) {
      if (!activeContainers.add(value)) {
        throw const FormatException('Hermes recovery payload contains a cycle');
      }
      if (current.depth >= kMaxHermesRecoveryJsonDepth && value.isNotEmpty) {
        throw const HermesStreamGuardException(
          'The Hermes recovery response exceeded Conduit\'s nesting limit.',
        );
      }
      if (value.length > kMaxHermesRecoveryJsonNodes - scheduledNodes) {
        throw const HermesStreamGuardException(
          'The Hermes recovery response exceeded Conduit\'s value limit.',
        );
      }
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is! String) {
          throw const FormatException(
            'Hermes recovery payload contains a non-string key',
          );
        }
        characters += key.length;
        if (characters > maxCharacters) {
          throw const HermesStreamGuardException(
            'The Hermes recovery response exceeded Conduit\'s size limit.',
          );
        }
      }
      stack.add((value: value, depth: current.depth, exiting: true));
      scheduleChildren(value.values, current.depth + 1);
      continue;
    }
    if (value is List) {
      if (!activeContainers.add(value)) {
        throw const FormatException('Hermes recovery payload contains a cycle');
      }
      if (current.depth >= kMaxHermesRecoveryJsonDepth && value.isNotEmpty) {
        throw const HermesStreamGuardException(
          'The Hermes recovery response exceeded Conduit\'s nesting limit.',
        );
      }
      if (value.length > kMaxHermesRecoveryJsonNodes - scheduledNodes) {
        throw const HermesStreamGuardException(
          'The Hermes recovery response exceeded Conduit\'s value limit.',
        );
      }
      stack.add((value: value, depth: current.depth, exiting: true));
      scheduleChildren(value, current.depth + 1);
      continue;
    }
    throw const FormatException(
      'Hermes recovery payload contains an unsupported value',
    );
  }
  return (characters: characters, nodes: nodes);
}

Future<bool> testHermesDraftConnection(
  HermesConfig config, {
  Future<bool> Function(HermesConfig probeConfig)? probe,
}) async {
  // Enabling a backend and verifying its draft are separate operations.
  final probeConfig = config.copyWith(enabled: true);
  if (probe != null) return probe(probeConfig);

  final service = HermesApiService(config: probeConfig);
  try {
    await service.getCapabilities();
    await service.listToolsets();
    return true;
  } finally {
    service.close();
  }
}

/// Thin client for the direct Hermes Agent API server.
///
/// Deliberately separate from the ~6000-line OpenWebUI `ApiService`: Hermes is a
/// different backend with its own bearer auth and `X-Hermes-*` headers, and
/// reusing the OpenWebUI auth interceptor (with its public-endpoint list and
/// 401/403 escalation) would be wrong here.
class HermesApiService implements HermesBackendService, HermesTurnService {
  HermesApiService({
    required this.config,
    Dio? dio,
    this.streamLimits = const HermesStreamLimits(),
    Duration Function()? recoveryClock,
  }) : _root = _normalizeRoot(config.baseUrl),
       _recoveryClock = recoveryClock ?? _createHermesRecoveryClock(),
       _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 20),
               // Regular endpoints get a finite timeout so they can't hang
               // forever; SSE requests use their explicit idle limit below.
               receiveTimeout: const Duration(seconds: 60),
               followRedirects: false,
               headers: {
                 if ((config.apiKey ?? '').isNotEmpty)
                   'Authorization': 'Bearer ${config.apiKey}',
               },
             ),
           ) {
    streamLimits.validate();
    // Injected clients are used by tests and embedders. Enforce the same
    // boundary there: Dio preserves custom headers across redirects, so an
    // automatic cross-origin redirect could leak bearer/session credentials.
    _dio.options.followRedirects = false;
    // Streamed error bodies are never useful to callers and Dio otherwise
    // exposes them on badResponse exceptions without our bounded consumer.
    // Disable receipt so an endless/oversized 4xx body cannot retain a socket
    // or bypass the success-path transfer guard.
    _dio.options.receiveDataWhenStatusError = false;
    configureHermesTransport(_dio, config);
  }

  @override
  final HermesConfig config;
  final HermesStreamLimits streamLimits;
  final Dio _dio;
  final String _root;
  final Duration Function() _recoveryClock;
  final Expando<_HermesRecoveryDeadline> _recoveryDeadlines =
      Expando<_HermesRecoveryDeadline>('hermesRecoveryDeadline');

  /// Runs [wait], in which nothing is asked of Hermes: it doesn't count in the time
  /// that the recovery of [cancelToken] has.
  Future<T> outsideRecovery<T>(
    CancelToken cancelToken,
    Future<T> Function() wait,
  ) async {
    final from = _recoveryClock();
    final result = await wait();
    _recoveryDeadlines[cancelToken]?._startedAt += _recoveryClock() - from;
    return result;
  }

  _HermesRecoveryBudget _recoveryBudget(CancelToken cancelToken) {
    var deadline = _recoveryDeadlines[cancelToken];
    if (deadline == null) {
      deadline = _HermesRecoveryDeadline(
        maxDuration: streamLimits.maxDuration,
        clock: _recoveryClock,
      );
      _recoveryDeadlines[cancelToken] = deadline;
    }
    // One CancelToken identifies a recovery operation and therefore shares its
    // absolute deadline across polls. Each HTTP response gets a fresh transfer
    // allowance so a normally-sized `running` result cannot exhaust later
    // reconciliation polls merely by being requested repeatedly.
    return _HermesRecoveryBudget.forDeadline(
      remainingBytes: streamLimits.maxBytes,
      deadline: deadline,
    );
  }

  List<String> get _identifierSensitiveValues =>
      config.sensitiveValues.toList(growable: false);

  String _requireOpaqueIdentifier(Object? value) {
    final validated = validateHermesOpaqueIdentifier(
      value,
      sensitiveValues: _identifierSensitiveValues,
    );
    if (validated == null) {
      throw const FormatException('Hermes returned an invalid identifier.');
    }
    return validated;
  }

  String? _validatedOptionalSessionId(String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) return null;
    return _requireOpaqueIdentifier(sessionId);
  }

  HermesStreamLimits _boundedResponseLimits({
    required int maxBytes,
    required int maxCharacters,
    Duration maxDuration = kHermesJsonResponseTimeout,
  }) {
    var timeout = maxDuration;
    if (streamLimits.idleTimeout < timeout) timeout = streamLimits.idleTimeout;
    if (streamLimits.maxDuration < timeout) {
      timeout = streamLimits.maxDuration;
    }
    return HermesStreamLimits(
      idleTimeout: timeout,
      maxDuration: timeout,
      maxBytes: streamLimits.maxBytes < maxBytes
          ? streamLimits.maxBytes
          : maxBytes,
      maxRawFrames: 1,
      maxCharacters: streamLimits.maxCharacters < maxCharacters
          ? streamLimits.maxCharacters
          : maxCharacters,
      maxEvents: 1,
    );
  }

  Future<Response<dynamic>> _requestBoundedResponse(
    String method,
    String path, {
    required CancelToken cancelToken,
    required HermesStreamLimits limits,
    required _HermesRecoveryBudget recoveryBudget,
    Object? data,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool Function(int?)? validateStatus,
  }) async {
    late final Duration remaining;
    try {
      remaining = recoveryBudget.requireRemainingDuration();
    } on HermesStreamGuardException {
      _signalHermesStreamCancellation(cancelToken);
      rethrow;
    }
    final receiveTimeout = remaining < limits.idleTimeout
        ? remaining
        : limits.idleTimeout;
    final deadlineConstrainsReceive = receiveTimeout == remaining;
    // Without a caller-specific status policy, read the bounded error
    // envelope so refusals keep their machine-readable code.
    final decodesErrors = validateStatus == null;
    try {
      final response = await _dio
          .request<dynamic>(
            path,
            data: data,
            queryParameters: queryParameters,
            cancelToken: cancelToken,
            options: Options(
              method: method,
              responseType: ResponseType.stream,
              receiveTimeout: receiveTimeout,
              headers: headers,
              validateStatus: decodesErrors
                  ? _acceptEveryHermesStatus
                  : validateStatus,
            ),
          )
          .timeout(
            remaining,
            onTimeout: () {
              _signalHermesStreamCancellation(cancelToken);
              throw const HermesStreamGuardException(
                'The Hermes response exceeded Conduit\'s time limit.',
              );
            },
          );
      if (decodesErrors && !_isHermesSuccessStatus(response.statusCode)) {
        throw await _hermesApiExceptionFor(
          response,
          maxWait: recoveryBudget.remainingDuration,
        );
      }
      recoveryBudget.requireRemainingDuration();
      return response;
    } on HermesStreamGuardException {
      _signalHermesStreamCancellation(cancelToken);
      rethrow;
    } on HermesApiException {
      // Hermes refused in time, even if reading why took the rest of the
      // deadline: the refusal keeps its status, headers and code.
      rethrow;
    } on DioException catch (error) {
      if (recoveryBudget.remainingDuration <= Duration.zero ||
          (deadlineConstrainsReceive &&
              error.type == DioExceptionType.receiveTimeout)) {
        _signalHermesStreamCancellation(cancelToken);
        throw const HermesStreamGuardException(
          'The Hermes response exceeded Conduit\'s time limit.',
        );
      }
      rethrow;
    }
  }

  Future<Object?> _requestBoundedJson(
    String method,
    String path, {
    CancelToken? cancelToken,
    Object? data,
    Map<String, dynamic>? queryParameters,
    int maxBytes = kMaxHermesJsonResponseBytes,
    int maxCharacters = kMaxHermesJsonResponseCharacters,
  }) async {
    final requestCancelToken = cancelToken ?? CancelToken();
    final limits = _boundedResponseLimits(
      maxBytes: maxBytes,
      maxCharacters: maxCharacters,
    );
    final budget = _HermesRecoveryBudget(
      remainingBytes: limits.maxBytes,
      maxDuration: limits.maxDuration,
      clock: _recoveryClock,
    );
    final response = await _requestBoundedResponse(
      method,
      path,
      cancelToken: requestCancelToken,
      limits: limits,
      recoveryBudget: budget,
      data: data,
      queryParameters: queryParameters,
    );
    return _decodeHermesBoundedJsonValue(
      response.data,
      cancelToken: requestCancelToken,
      limits: limits,
      recoveryBudget: budget,
    );
  }

  Future<Response<dynamic>> _requestAndConsumeBounded(
    String method,
    String path, {
    CancelToken? cancelToken,
    Object? data,
    Map<String, dynamic>? queryParameters,
    bool Function(int?)? validateStatus,
  }) async {
    final requestCancelToken = cancelToken ?? CancelToken();
    final limits = _boundedResponseLimits(
      maxBytes: kMaxHermesMutationResponseBytes,
      maxCharacters: kMaxHermesMutationResponseCharacters,
    );
    final budget = _HermesRecoveryBudget(
      remainingBytes: limits.maxBytes,
      maxDuration: limits.maxDuration,
      clock: _recoveryClock,
    );
    final response = await _requestBoundedResponse(
      method,
      path,
      cancelToken: requestCancelToken,
      limits: limits,
      recoveryBudget: budget,
      data: data,
      queryParameters: queryParameters,
      validateStatus: validateStatus,
    );
    await _consumeHermesBoundedBody(
      response.data,
      cancelToken: requestCancelToken,
      limits: limits,
      recoveryBudget: budget,
    );
    return response;
  }

  Future<Map<String, dynamic>> _postBoundedCreateObject(
    String path, {
    required Object? data,
    CancelToken? cancelToken,
    Map<String, String>? headers,
  }) async {
    final requestCancelToken = cancelToken ?? CancelToken();
    final maxBytes = streamLimits.maxBytes < kMaxHermesCreateResponseBytes
        ? streamLimits.maxBytes
        : kMaxHermesCreateResponseBytes;
    final maxCharacters =
        streamLimits.maxCharacters < kMaxHermesCreateResponseCharacters
        ? streamLimits.maxCharacters
        : kMaxHermesCreateResponseCharacters;
    var timeout = kHermesCreateResponseTimeout;
    if (streamLimits.idleTimeout < timeout) {
      timeout = streamLimits.idleTimeout;
    }
    if (streamLimits.maxDuration < timeout) {
      timeout = streamLimits.maxDuration;
    }
    final limits = HermesStreamLimits(
      idleTimeout: timeout,
      maxDuration: timeout,
      maxBytes: maxBytes,
      maxRawFrames: 1,
      maxCharacters: maxCharacters,
      maxEvents: 1,
    );
    final budget = _HermesRecoveryBudget(
      remainingBytes: maxBytes,
      maxDuration: timeout,
      clock: _recoveryClock,
    );

    try {
      final response = await _dio
          .post<dynamic>(
            path,
            cancelToken: requestCancelToken,
            data: data,
            options: Options(
              responseType: ResponseType.stream,
              receiveTimeout: timeout,
              headers: headers,
              validateStatus: _acceptEveryHermesStatus,
            ),
          )
          .timeout(
            budget.requireRemainingDuration(),
            onTimeout: () {
              _signalHermesStreamCancellation(requestCancelToken);
              throw const HermesStreamGuardException(
                'The Hermes create response exceeded Conduit\'s time limit.',
              );
            },
          );
      if (!_isHermesSuccessStatus(response.statusCode)) {
        throw await _hermesApiExceptionFor(
          response,
          maxWait: budget.remainingDuration,
        );
      }
      return await _decodeHermesRecoveryObject(
        response.data,
        cancelToken: requestCancelToken,
        limits: limits,
        recoveryBudget: budget,
      );
    } on HermesStreamGuardException {
      _signalHermesStreamCancellation(requestCancelToken);
      throw const FormatException('Hermes returned an invalid response.');
    } on FormatException {
      _signalHermesStreamCancellation(requestCancelToken);
      throw const FormatException('Hermes returned an invalid response.');
    }
  }

  Future<Response<dynamic>> _getRecoveryResponse(
    String path, {
    required CancelToken cancelToken,
    required _HermesRecoveryBudget recoveryBudget,
    HermesStreamLimits? limits,
  }) => _requestBoundedResponse(
    'GET',
    path,
    cancelToken: cancelToken,
    limits: limits ?? streamLimits,
    recoveryBudget: recoveryBudget,
  );

  /// Strips a trailing slash and optional `/v1` so endpoints can be composed
  /// uniformly as `<root>/v1/...` and `<root>/health`.
  static String _normalizeRoot(String baseUrl) {
    var url = baseUrl.trim();
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    if (url.endsWith('/v1')) {
      url = url.substring(0, url.length - '/v1'.length);
    }
    return url;
  }

  /// The per-turn reasoning choice. Hermes reads it only from
  /// `model_options` on both `/v1/runs` and `/v1/responses`; a top-level
  /// `reasoning_effort` or `reasoning` is ignored.
  static Map<String, dynamic>? _reasoningModelOptions(String? effort) =>
      effort == null
      ? null
      : <String, dynamic>{
          'reasoning': <String, dynamic>{'effort': effort},
        };

  /// Session headers for a request about [sessionId].
  ///
  /// `X-Hermes-Session-Key` is only a long-term memory scope while the turn
  /// already names its session: a run's `session_id`, or a Responses
  /// `previous_response_id`. Without one, Hermes also uses the key to pick
  /// the session, so every new chat would land in one shared session that
  /// runs a turn at a time. Callers send the key ([withSessionKey]) only
  /// when the session is named.
  Map<String, String> _sessionHeaders({
    String? sessionId,
    required bool withSessionKey,
  }) {
    final validatedSessionId = _validatedOptionalSessionId(sessionId);
    return {
      'X-Hermes-Session-Id': ?validatedSessionId,
      if (withSessionKey && (config.sessionKey ?? '').isNotEmpty)
        'X-Hermes-Session-Key': config.sessionKey!,
    };
  }

  /// Returns true when the server answers `GET /health` with a 2xx.
  @override
  Future<bool> health() async {
    try {
      final resp = await _requestAndConsumeBounded(
        'GET',
        '$_root/health',
        validateStatus: (status) => status != null && status < 500,
      );
      final code = resp.statusCode ?? 0;
      return code >= 200 && code < 300;
    } catch (_) {
      // The peer controls Dio's rejection object and may reflect bearer or
      // session headers. Health diagnostics intentionally stay value-free.
      DebugLogger.warning('health-check-failed', scope: 'hermes/api');
      return false;
    }
  }

  /// Lists models exposed by the Hermes server (`GET /v1/models`).
  Future<List<Map<String, dynamic>>> getModels() async {
    final data = await _requestBoundedJson('GET', '$_root/v1/models');
    return _boundedHermesMapList(data, envelopeKeys: const <String>['data']);
  }

  /// A name for this connection suggested by the server: the first model id
  /// it advertises, which the Hermes API server sets to its profile name (or
  /// `API_SERVER_MODEL_NAME`).
  Future<String?> suggestedDisplayName() async {
    for (final model in await getModels()) {
      final id = validateHermesBoundedString(model['id'], maxCharacters: 128);
      if (id != null && id.trim().isNotEmpty) return id.trim();
    }
    return null;
  }

  /// Lists the agent's skills (`GET /v1/skills`), the slash-commands invokable
  /// in chat input as `/skill-name args`. Read-only, bearer-gated.
  @override
  Future<List<Map<String, dynamic>>> listSkills() async {
    final data = await _requestBoundedJson('GET', '$_root/v1/skills');
    return _boundedHermesMapList(
      data,
      envelopeKeys: const <String>['skills', 'data'],
    );
  }

  /// Creates a run (`POST /v1/runs`) and returns its `run_id`.
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) => _createRunRequest(
    input: input,
    sessionId: sessionId,
    instructions: instructions,
    previousResponseId: previousResponseId,
    conversationHistory: conversationHistory,
    cancelToken: cancelToken,
  );

  Future<String> createRunWithReasoning({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async {
    if (reasoningEffort == null) {
      return createRun(
        input: input,
        sessionId: sessionId,
        instructions: instructions,
        previousResponseId: previousResponseId,
        conversationHistory: conversationHistory,
        cancelToken: cancelToken,
      );
    }
    return _createRunRequest(
      input: input,
      sessionId: sessionId,
      instructions: instructions,
      previousResponseId: previousResponseId,
      conversationHistory: conversationHistory,
      reasoningEffort: reasoningEffort,
      cancelToken: cancelToken,
    );
  }

  Future<String> _createRunRequest({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async {
    final validatedSessionId = _validatedOptionalSessionId(sessionId);
    final data = await _postBoundedCreateObject(
      '$_root/v1/runs',
      cancelToken: cancelToken,
      data: {
        'input': input,
        'session_id': ?validatedSessionId,
        'instructions': ?instructions,
        'model_options': ?_reasoningModelOptions(reasoningEffort),
        if (conversationHistory != null && conversationHistory.isNotEmpty)
          'conversation_history': conversationHistory
        else
          'previous_response_id': ?previousResponseId,
      },
      headers: _sessionHeaders(
        sessionId: validatedSessionId,
        withSessionKey: validatedSessionId != null,
      ),
    );
    return _requireOpaqueIdentifier(data['run_id'] ?? data['id']);
  }

  /// Opens the run event stream (`GET /v1/runs/{id}/events`) and decodes it into
  /// typed [HermesRunEvent]s. The caller owns the returned subscription.
  ///
  /// [onSequence] receives each event's `seq` (Hermes v0.21.7+). Passing the
  /// last one as [lastEventId] resumes a dropped stream: Hermes replays the
  /// events after it from its backlog.
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) async* {
    final streamCancelToken = cancelToken ?? CancelToken();
    final encodedRunId = Uri.encodeComponent(runId);
    final resp = await _dio.get<ResponseBody>(
      '$_root/v1/runs/$encodedRunId/events',
      cancelToken: streamCancelToken,
      options: Options(
        responseType: ResponseType.stream,
        // The typed-event guard also enforces inactivity, but a finite Dio
        // timeout bounds a peer that stalls below the response-stream layer.
        receiveTimeout: streamLimits.idleTimeout,
        headers: {
          'Accept': 'text/event-stream',
          ..._sessionHeaders(
            sessionId: sessionId,
            withSessionKey: sessionId != null,
          ),
          if (lastEventId != null) 'Last-Event-ID': '$lastEventId',
        },
      ),
    );
    final body = resp.data;
    if (body == null) return;
    // Dio yields a Stream<Uint8List>; cast to Stream<List<int>> so the UTF-8
    // decoder's StreamTransformer<List<int>, String> binds without a runtime
    // variance error.
    yield* guardHermesEventStream(
      parseHermesRunStream(
        _guardHermesRawStream(
          body.stream.cast<List<int>>(),
          cancelToken: streamCancelToken,
          limits: streamLimits,
        ),
        onSequence: onSequence,
      ),
      cancelToken: streamCancelToken,
      limits: streamLimits,
    );
  }

  /// Fetches the current state of a run (`GET /v1/runs/{id}`) — used to recover
  /// a final result when the events stream drops before a terminal event.
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) async {
    final recoveryCancelToken = cancelToken ?? CancelToken();
    final recoveryBudget = _recoveryBudget(recoveryCancelToken);
    final encodedRunId = Uri.encodeComponent(runId);
    final resp = await _getRecoveryResponse(
      '$_root/v1/runs/$encodedRunId',
      cancelToken: recoveryCancelToken,
      recoveryBudget: recoveryBudget,
    );
    final map = await _decodeHermesRecoveryObject(
      resp.data,
      cancelToken: recoveryCancelToken,
      limits: streamLimits,
      recoveryBudget: recoveryBudget,
    );
    for (final key in const ['run', 'data', 'result']) {
      final nested = map[key];
      if (nested is Map) return Map<String, dynamic>.from(nested);
    }
    return map;
  }

  /// Stops a run (`POST /v1/runs/{id}/stop`).
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async {
    try {
      final encodedRunId = Uri.encodeComponent(runId);
      await _requestAndConsumeBounded(
        'POST',
        '$_root/v1/runs/$encodedRunId/stop',
        cancelToken: cancelToken,
      );
    } catch (_) {
      // Remote run ids, rejection objects, and stacks are provider-controlled.
      DebugLogger.warning('stop-run-failed', scope: 'hermes/api');
      rethrow;
    }
  }

  /// Acknowledges a run whose outcome became `unknown` after an unclean
  /// Hermes restart (`POST /v1/runs/{id}/resolve-unknown`, v0.22.1+).
  ///
  /// Later turns in that session wait until this is done. [admissionId] and
  /// [executionGeneration] must be the exact values `GET /v1/runs/{id}`
  /// reported. Returns the admission receipt; its `outcome` is usually
  /// `interrupted`, or `completed` when the answer was produced but its
  /// receipt had been lost.
  Future<Map<String, dynamic>> resolveUnknownRun(
    String runId, {
    required String admissionId,
    required int executionGeneration,
    CancelToken? cancelToken,
  }) async {
    final encodedRunId = Uri.encodeComponent(runId);
    final data = await _requestBoundedJson(
      'POST',
      '$_root/v1/runs/$encodedRunId/resolve-unknown',
      cancelToken: cancelToken,
      data: <String, dynamic>{
        'admission_id': admissionId,
        'execution_generation': executionGeneration,
      },
      maxBytes: kMaxHermesMutationResponseBytes,
      maxCharacters: kMaxHermesMutationResponseCharacters,
    );
    return data is Map ? data.cast<String, dynamic>() : const {};
  }

  // ---------------------------------------------------------------------------
  // Sessions API (`/api/sessions/*`) — server-side transcript persistence.
  // ---------------------------------------------------------------------------

  /// Creates a session (`POST /api/sessions`) and returns its id.
  ///
  /// Hermes refuses a [title] another session already has (two chats that
  /// both start with "hi"). The session is then created untitled instead:
  /// without one, the turn would run outside any session.
  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async {
    Map<String, dynamic> data;
    try {
      data = await _postBoundedCreateObject(
        '$_root/api/sessions',
        cancelToken: cancelToken,
        data: {'title': ?title},
      );
    } on HermesApiException catch (error) {
      if (title == null || error.code != HermesApiErrorCode.invalidTitle) {
        rethrow;
      }
      data = await _postBoundedCreateObject(
        '$_root/api/sessions',
        cancelToken: cancelToken,
        data: const <String, dynamic>{},
      );
    }
    return _requireOpaqueIdentifier(_sessionId(data));
  }

  /// Lists sessions (`GET /api/sessions`).
  ///
  /// The API server cannot leave a source out, so with
  /// [excludeScheduledRuns] it is asked for its largest page instead of its
  /// default 50, and the runs crowd out fewer chats.
  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) async {
    final data = await _requestBoundedJson(
      'GET',
      '$_root/api/sessions',
      queryParameters: excludeScheduledRuns
          ? const <String, dynamic>{'limit': kHermesApiServerMaxSessionPage}
          : null,
    );
    return _boundedHermesMapList(
      data,
      envelopeKeys: const <String>['sessions', 'data', 'items'],
    );
  }

  /// Fetches a session's message history (`GET /api/sessions/{id}/messages`).
  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async {
    final requestCancelToken = cancelToken ?? CancelToken();
    final encodedId = Uri.encodeComponent(_requireOpaqueIdentifier(id));
    var timeout = kHermesSessionHistoryTimeout;
    if (streamLimits.idleTimeout < timeout) {
      timeout = streamLimits.idleTimeout;
    }
    if (streamLimits.maxDuration < timeout) {
      timeout = streamLimits.maxDuration;
    }
    final maxBytes = streamLimits.maxBytes < kMaxHermesSessionHistoryBytes
        ? streamLimits.maxBytes
        : kMaxHermesSessionHistoryBytes;
    final maxCharacters =
        streamLimits.maxCharacters < kMaxHermesSessionHistoryCharacters
        ? streamLimits.maxCharacters
        : kMaxHermesSessionHistoryCharacters;
    final limits = HermesStreamLimits(
      idleTimeout: timeout,
      maxDuration: timeout,
      maxBytes: maxBytes,
      maxRawFrames: 1,
      maxCharacters: maxCharacters,
      maxEvents: 1,
    );
    final budget = _HermesRecoveryBudget(
      remainingBytes: maxBytes,
      maxDuration: timeout,
      clock: _recoveryClock,
    );
    final Object? data;
    try {
      final resp = await _getRecoveryResponse(
        '$_root/api/sessions/$encodedId/messages',
        cancelToken: requestCancelToken,
        recoveryBudget: budget,
        limits: limits,
      );
      data = await _decodeHermesBoundedJsonValue(
        resp.data,
        cancelToken: requestCancelToken,
        limits: limits,
        recoveryBudget: budget,
      );
    } on HermesStreamGuardException catch (error, stackTrace) {
      // Size-class guards become the shared "too large" type so the session
      // list can tell "this conversation is too big" from a connection fault.
      if (_isHermesSizeGuard(error)) {
        Error.throwWithStackTrace(
          HermesResponseTooLargeException(error.message),
          stackTrace,
        );
      }
      rethrow;
    }
    final list = data is Map ? (data['messages'] ?? data['data']) : data;
    if (list is! List) return const [];
    if (list.length > kMaxHermesSessionHistoryMessages) {
      _signalHermesStreamCancellation(requestCancelToken);
      throw const HermesResponseTooLargeException(
        'The Hermes session history exceeded Conduit\'s message limit.',
      );
    }
    return list.whereType<Map>().map((m) => m.cast<String, dynamic>()).toList();
  }

  /// Whether a recovery guard tripped on payload size rather than time.
  static bool _isHermesSizeGuard(HermesStreamGuardException error) {
    const sizeLimits = [
      'transfer limit',
      'size limit',
      'nesting limit',
      'value limit',
      'token limit',
    ];
    return sizeLimits.any(error.message.contains);
  }

  /// Starts one turn through Hermes's existing Responses SSE endpoint.
  ///
  /// Unlike `/v1/runs`, Responses accepts multimodal content on current Hermes
  /// servers and persists a response chain for client-managed conversations.
  Future<HermesResponseStream> streamResponse(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) => _streamResponseRequest(
    input,
    instructions: instructions,
    sessionId: sessionId,
    conversation: conversation,
    previousResponseId: previousResponseId,
    conversationHistory: conversationHistory,
    cancelToken: cancelToken,
  );

  @override
  Future<HermesResponseStream> streamResponseWithReasoning(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async {
    if (reasoningEffort == null) {
      return streamResponse(
        input,
        instructions: instructions,
        sessionId: sessionId,
        conversation: conversation,
        previousResponseId: previousResponseId,
        conversationHistory: conversationHistory,
        cancelToken: cancelToken,
      );
    }
    return _streamResponseRequest(
      input,
      instructions: instructions,
      sessionId: sessionId,
      conversation: conversation,
      previousResponseId: previousResponseId,
      conversationHistory: conversationHistory,
      reasoningEffort: reasoningEffort,
      cancelToken: cancelToken,
    );
  }

  Future<HermesResponseStream> _streamResponseRequest(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async {
    if ((conversation?.isNotEmpty ?? false) &&
        (previousResponseId?.isNotEmpty ?? false)) {
      throw ArgumentError(
        'conversation and previousResponseId are mutually exclusive',
      );
    }
    final streamCancelToken = cancelToken ?? CancelToken();
    final resp = await _dio.post<ResponseBody>(
      '$_root/v1/responses',
      cancelToken: streamCancelToken,
      data: <String, dynamic>{
        ...OpenAiResponsesCodec.createRequestBody(
          // Hermes documents this model id and treats the field as cosmetic;
          // the configured server-side agent still selects the actual model.
          model: 'hermes-agent',
          input: input.toResponseInput(),
          instructions: instructions,
          previousResponseId: previousResponseId,
          // Response chaining and stream-drop recovery retrieve this result.
          store: true,
        ),
        'conversation': ?conversation,
        if (conversationHistory != null && conversationHistory.isNotEmpty)
          'conversation_history': conversationHistory,
        'model_options': ?_reasoningModelOptions(reasoningEffort),
      },
      options: Options(
        responseType: ResponseType.stream,
        receiveTimeout: streamLimits.idleTimeout,
        headers: {
          'Accept': 'text/event-stream',
          // Responses reads no session id header: only a chain names the
          // session.
          ..._sessionHeaders(
            sessionId: sessionId,
            withSessionKey: previousResponseId?.isNotEmpty ?? false,
          ),
        },
        validateStatus: _acceptEveryHermesStatus,
      ),
    );
    if (!_isHermesSuccessStatus(resp.statusCode)) {
      throw await _hermesApiExceptionFor(resp);
    }
    final body = resp.data;
    if (body == null) {
      throw StateError('Hermes Responses returned no event stream');
    }
    return HermesResponseStream(
      sessionId: resp.headers.value('x-hermes-session-id'),
      events: guardHermesEventStream(
        parseHermesResponseStream(
          _guardHermesRawStream(
            body.stream.cast<List<int>>(),
            cancelToken: streamCancelToken,
            limits: streamLimits,
          ),
        ),
        cancelToken: streamCancelToken,
        limits: streamLimits,
      ),
    );
  }

  /// Retrieves a stored Responses result for stream-drop reconciliation.
  Future<Map<String, dynamic>> getResponse(
    String responseId, {
    CancelToken? cancelToken,
  }) async {
    final recoveryCancelToken = cancelToken ?? CancelToken();
    final recoveryBudget = _recoveryBudget(recoveryCancelToken);
    final encoded = Uri.encodeComponent(responseId);
    final resp = await _getRecoveryResponse(
      '$_root/v1/responses/$encoded',
      cancelToken: recoveryCancelToken,
      recoveryBudget: recoveryBudget,
    );
    return _decodeHermesRecoveryObject(
      resp.data,
      cancelToken: recoveryCancelToken,
      limits: streamLimits,
      recoveryBudget: recoveryBudget,
    );
  }

  /// Renames a session (`PATCH /api/sessions/{id}`).
  @override
  Future<void> renameSession(String id, String title) async {
    final encodedId = Uri.encodeComponent(_requireOpaqueIdentifier(id));
    await _requestAndConsumeBounded(
      'PATCH',
      '$_root/api/sessions/$encodedId',
      data: {'title': title},
    );
  }

  /// Sets sidebar flags (`PATCH /api/sessions/{id}`).
  @override
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) async {
    final encodedId = Uri.encodeComponent(_requireOpaqueIdentifier(id));
    await _requestAndConsumeBounded(
      'PATCH',
      '$_root/api/sessions/$encodedId',
      data: {
        'pinned': ?pinned,
        'archived': ?archived,
        'hidden': ?hidden,
        'unread': ?unread,
      },
    );
  }

  /// The API server lists only sessions that are not archived.
  @override
  Future<List<Map<String, dynamic>>?> listArchivedSessions() async => null;

  /// One session (`GET /api/sessions/{id}`), or null once it is gone.
  @override
  Future<Map<String, dynamic>?> getSession(String id) async {
    final encodedId = Uri.encodeComponent(_requireOpaqueIdentifier(id));
    final Object? data;
    try {
      data = await _requestBoundedJson(
        'GET',
        '$_root/api/sessions/$encodedId',
      );
    } on DioException catch (error) {
      if (error.response?.statusCode == 404) return null;
      rethrow;
    }
    final session = data is Map ? (data['session'] ?? data) : null;
    return session is Map ? session.cast<String, dynamic>() : null;
  }

  /// Deletes a session (`DELETE /api/sessions/{id}`).
  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) async {
    final encodedId = Uri.encodeComponent(_requireOpaqueIdentifier(id));
    await _requestAndConsumeBounded(
      'DELETE',
      '$_root/api/sessions/$encodedId',
      cancelToken: cancelToken,
    );
  }

  /// Forks a session via lineage (`POST /api/sessions/{id}/fork`) and returns
  /// the new session id. The copy is owned by the API server, so Conduit can
  /// continue it even when the original belongs to another Hermes surface.
  @override
  Future<String> forkSession(String id) async {
    final encodedId = Uri.encodeComponent(_requireOpaqueIdentifier(id));
    final data = await _postBoundedCreateObject(
      '$_root/api/sessions/$encodedId/fork',
      // The server parses the body as JSON; an empty body is a 400.
      data: const <String, dynamic>{},
    );
    return _requireOpaqueIdentifier(_sessionId(data));
  }

  // ---------------------------------------------------------------------------
  // Discovery (`/v1/capabilities`, `/v1/toolsets`, `/health/detailed`).
  // ---------------------------------------------------------------------------

  /// Machine-readable server capabilities (`GET /v1/capabilities`).
  @override
  Future<Map<String, dynamic>> getCapabilities() async {
    final data = await _requestBoundedJson('GET', '$_root/v1/capabilities');
    return data is Map ? data.cast<String, dynamic>() : const {};
  }

  /// Resolved toolsets and their concrete tools (`GET /v1/toolsets`).
  @override
  Future<List<Map<String, dynamic>>> listToolsets() async {
    final data = await _requestBoundedJson('GET', '$_root/v1/toolsets');
    return _boundedHermesMapList(
      data,
      envelopeKeys: const <String>['toolsets', 'data'],
    );
  }

  /// Extended health (`GET /health/detailed`): active sessions, running agents,
  /// resource usage. Returns an empty map on any failure.
  @override
  Future<Map<String, dynamic>> healthDetailed() async {
    try {
      final data = await _requestBoundedJson('GET', '$_root/health/detailed');
      return data is Map ? data.cast<String, dynamic>() : const {};
    } catch (_) {
      return const {};
    }
  }

  // ---------------------------------------------------------------------------
  // Jobs API (`/api/jobs/*`) — scheduled/background agent runs.
  // ---------------------------------------------------------------------------

  @override
  Future<List<Map<String, dynamic>>> listJobs() async {
    final data = await _requestBoundedJson(
      'GET',
      '$_root/api/jobs',
      queryParameters: const {'include_disabled': true},
    );
    final list = _boundedHermesMapList(
      data,
      envelopeKeys: const <String>['jobs', 'data'],
    );
    final jobs = <Map<String, dynamic>>[];
    for (final job in list) {
      final rawId = job['id'] ?? job['job_id'];
      if (validateHermesOpaqueIdentifier(
            rawId,
            sensitiveValues: _identifierSensitiveValues,
            rejectShortSensitiveSubstrings: false,
          ) ==
          null) {
        continue;
      }
      jobs.add(job);
    }
    return jobs;
  }

  /// Creates a job using any schedule expression accepted by Hermes.
  @override
  Future<Map<String, dynamic>> createJob({
    required String name,
    required String prompt,
    required String schedule,
  }) async {
    final safeName = _requireHermesJobText(
      name,
      field: 'name',
      maxCharacters: kMaxHermesJobNameCharacters,
    );
    final safePrompt = _requireHermesJobText(
      prompt,
      field: 'prompt',
      maxCharacters: kMaxHermesJobPromptCharacters,
    );
    final safeSchedule = _requireHermesJobText(
      schedule,
      field: 'schedule',
      maxCharacters: kMaxHermesJobScheduleCharacters,
    );
    final data = await _postBoundedCreateObject(
      '$_root/api/jobs',
      data: {'name': safeName, 'prompt': safePrompt, 'schedule': safeSchedule},
    );
    return data;
  }

  /// Partially updates a job (any of prompt / schedule / enabled).
  @override
  Future<void> updateJob(
    String id, {
    String? name,
    String? prompt,
    String? schedule,
    bool? enabled,
    String? deliver,
  }) async {
    final encodedId = Uri.encodeComponent(_requireOpaqueIdentifier(id));
    await _requestAndConsumeBounded(
      'PATCH',
      '$_root/api/jobs/$encodedId',
      data: {
        if (name != null)
          'name': _requireHermesJobText(
            name,
            field: 'name',
            maxCharacters: kMaxHermesJobNameCharacters,
          ),
        if (prompt != null)
          'prompt': _requireHermesJobText(
            prompt,
            field: 'prompt',
            maxCharacters: kMaxHermesJobPromptCharacters,
          ),
        if (schedule != null)
          'schedule': _requireHermesJobText(
            schedule,
            field: 'schedule',
            maxCharacters: kMaxHermesJobScheduleCharacters,
          ),
        'enabled': ?enabled,
        'deliver': ?deliver,
      },
    );
  }

  @override
  Future<void> deleteJob(String id) async {
    final encodedId = Uri.encodeComponent(_requireOpaqueIdentifier(id));
    await _requestAndConsumeBounded('DELETE', '$_root/api/jobs/$encodedId');
  }

  @override
  Future<void> pauseJob(String id) async {
    final encodedId = Uri.encodeComponent(_requireOpaqueIdentifier(id));
    await _requestAndConsumeBounded('POST', '$_root/api/jobs/$encodedId/pause');
  }

  @override
  Future<void> resumeJob(String id) async {
    final encodedId = Uri.encodeComponent(_requireOpaqueIdentifier(id));
    await _requestAndConsumeBounded(
      'POST',
      '$_root/api/jobs/$encodedId/resume',
    );
  }

  /// Triggers an immediate run outside the schedule (`POST /api/jobs/{id}/run`).
  @override
  Future<void> runJob(String id) async {
    final encodedId = Uri.encodeComponent(_requireOpaqueIdentifier(id));
    await _requestAndConsumeBounded('POST', '$_root/api/jobs/$encodedId/run');
  }

  static Object? _sessionId(Object? data) {
    if (data is! Map) return null;
    final direct = data['id'] ?? data['session_id'];
    if (direct != null) return direct;
    final session = data['session'];
    if (session is Map) {
      final nested = session['id'] ?? session['session_id'];
      if (nested != null) return nested;
    }
    return null;
  }

  /// Resolves a pending approval gate (`POST /v1/runs/{id}/approval`).
  ///
  /// Hermes v0.22.1+ accepts only the exact prompt identity it announced:
  /// `{request_id, execution_generation, choice}` with no other keys, and
  /// answers `{status: "resolved" | "already_resolved"}`. When the approval
  /// event carried an [executionGeneration], that body is sent; otherwise the
  /// older tolerant body is kept for servers that predate it.
  @override
  Future<void> resolveApproval(
    String runId, {
    required String approvalId,
    required bool approved,
    int? executionGeneration,
    String? choice,
  }) async {
    final encodedRunId = Uri.encodeComponent(runId);
    final answer = choice ?? (approved ? 'once' : 'deny');
    await _requestAndConsumeBounded(
      'POST',
      '$_root/v1/runs/$encodedRunId/approval',
      data: executionGeneration != null
          ? <String, dynamic>{
              'request_id': approvalId,
              'execution_generation': executionGeneration,
              'choice': answer,
            }
          : <String, dynamic>{
              'choice': answer,
              'approval_id': approvalId,
              'approved': approved,
              'decision': approved ? 'approve' : 'deny',
            },
    );
  }

  /// Answers a run's question (`POST /v1/runs/{id}/clarify`, v0.22.3+):
  /// exactly the prompt's id, its execution generation, and the [answer]
  /// (empty skips it; a multi-select answer is a JSON array string).
  Future<void> answerClarify(
    String runId, {
    required String promptId,
    required int executionGeneration,
    required String answer,
  }) async {
    final encodedRunId = Uri.encodeComponent(runId);
    await _requestAndConsumeBounded(
      'POST',
      '$_root/v1/runs/$encodedRunId/clarify',
      data: <String, dynamic>{
        'request_id': promptId,
        'execution_generation': executionGeneration,
        'answer': answer,
      },
    );
  }

  @override
  void close() => _dio.close(force: true);
}

List<Map<String, dynamic>> _boundedHermesMapList(
  Object? data, {
  List<String> envelopeKeys = const <String>[],
}) {
  Object? candidate = data;
  if (data is Map) {
    candidate = null;
    for (final key in envelopeKeys) {
      final value = data[key];
      if (value != null) {
        candidate = value;
        break;
      }
    }
  }
  if (candidate is! List) return const <Map<String, dynamic>>[];
  if (candidate.length > kMaxHermesJsonCollectionItems) {
    throw const HermesStreamGuardException(
      'The Hermes response exceeded Conduit\'s item limit.',
    );
  }
  return candidate
      .whereType<Map>()
      .map((item) => item.cast<String, dynamic>())
      .toList(growable: false);
}

String _requireHermesJobText(
  String value, {
  required String field,
  int? maxCharacters,
}) {
  final normalized = value.trim();
  if (normalized.isEmpty) {
    throw ArgumentError.value(value, field, 'Must not be empty.');
  }
  if (maxCharacters != null && normalized.runes.length > maxCharacters) {
    throw ArgumentError.value(value, field, 'Exceeds the character limit.');
  }
  return normalized;
}
