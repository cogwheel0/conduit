import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_stream_parser.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show tailscaleAlwaysRefusalMessage;
import 'package:conduit_core/services/file_refusal.dart';

/// The error an answer keeps when Hermes failed with [error]; null for an
/// error that is not Hermes' own.
ChatMessageError? hermesAnswerErrorOf(
  Object error,
  AnswerSource source, {
  Iterable<String> sensitiveValues = const <String>[],
}) {
  // What the person has to answer or knows already keeps its own words.
  if (error is HermesModelSwitchHeld) {
    return ChatMessageError(content: error.message);
  }
  if (tailscaleAlwaysRefusalMessage(error) case final refused?) {
    return ChatMessageError(content: refused);
  }
  if (fileRefusalOf(error) case final refusal?) {
    return ChatMessageError(content: fileRefusalStoredText(refusal));
  }
  if (error is HermesModelSwitchDeclined) {
    return ChatMessageError(content: error.message);
  }
  final code = switch (error) {
    HermesStreamGuardException(:final code) => code,
    HermesDesktopGatewayStartingException() => AnswerErrorCode.serverProblem,
    HermesGatewaySignInRequired() => AnswerErrorCode.signedOut,
    HermesGatewayTooOld() => AnswerErrorCode.hermesTooOld,
    HermesApiException(:final code) => switch (code) {
      HermesApiErrorCode.permissionDenied => AnswerErrorCode.hermesReadOnly,
      HermesApiErrorCode.notFound => AnswerErrorCode.hermesChatGone,
      HermesApiErrorCode.unknownExecution => AnswerErrorCode.hermesUnsure,
      HermesApiErrorCode.admissionQueued => AnswerErrorCode.hermesSavedMessage,
      // Restarting or busy.
      HermesApiErrorCode.runtimeDraining ||
      HermesApiErrorCode.gatewayDraining ||
      HermesApiErrorCode.storageUnavailable ||
      HermesApiErrorCode.chainMoved => AnswerErrorCode.serverProblem,
      _ => null,
    },
    _ => null,
  };
  if (code != null) return answerErrorFor(code, source);
  if (isHermesDesktopSessionNotFound(error)) {
    return answerErrorFor(AnswerErrorCode.hermesChatGone, source);
  }
  if (error is HermesDesktopRpcException) {
    // Without an answer of Hermes' (its errors carry a code), the message is
    // Conduit's own.
    final own = error.timedOut
        ? AnswerErrorCode.timedOut
        : error.notReady
        ? AnswerErrorCode.serverProblem
        : error.disconnected || (error.code == null && error.data == null)
        ? AnswerErrorCode.unreachable
        : null;
    if (own != null) return answerErrorFor(own, source);
    final words = answerServerWords(
      error.message,
      sensitiveValues: sensitiveValues,
    );
    return answerErrorFor(
      answerErrorCodeOf(words: words),
      source,
      words: words,
    );
  }
  if (error is! HermesApiException) return null;
  // No reason's advice fits: the same message is not to be sent as it is.
  final own = switch (error.code) {
    HermesApiErrorCode.admissionConflict ||
    HermesApiErrorCode.idempotencyKeyConflict =>
      'Hermes refused this message because it conflicts with another request '
          'for this chat.',
    HermesApiErrorCode.staleGeneration ||
    HermesApiErrorCode.approvalNotPending =>
      'This Hermes request was already answered or has expired.',
    _ => null,
  };
  if (own != null) return ChatMessageError(content: own);
  final words = answerServerWords(
    error.serverMessage,
    sensitiveValues: sensitiveValues,
  );
  return answerErrorFor(
    answerErrorCodeOf(
      status: error.statusCode,
      providerCode: error.code,
      words: words,
      ownKey: true,
    ),
    source,
    words: words,
  );
}

/// The error an answer keeps for [error], whatever failed while Hermes ran.
ChatMessageError hermesTurnError(
  Object error,
  AnswerSource source, {
  Iterable<String> sensitiveValues = const <String>[],
}) {
  final own = hermesAnswerErrorOf(
    error,
    source,
    sensitiveValues: sensitiveValues,
  );
  if (own != null) return own;
  final code = answerErrorCodeOfException(error);
  return answerErrorFor(
    // A run that failed without saying why, not a slip of the app's.
    code == AnswerErrorCode.unknown
        ? AnswerErrorCode.serverProblem
        : error is DioException && error.response?.statusCode == 401
        ? AnswerErrorCode.keyRejected
        : code,
    source,
  );
}

/// What is known about a turn's start when something fails.
enum HermesTurnStart {
  /// Nothing went to Hermes yet.
  notSent,

  /// The start was sent, and this failure is what came back for it.
  sent,

  /// Hermes took it: what fails now is following it, and says nothing about
  /// the work.
  accepted,
}

/// Whether sending the turn again could do its work twice: the one rule for
/// every failure of a turn, its error and its card alike.
///
/// Once the start was sent, only Hermes' own refusal of that very start, or
/// proof that nothing arrived, says that it did not run. A later look-up
/// that fails, or finds nothing, is neither.
bool hermesMayHaveRun(Object error, HermesTurnStart start) => switch (start) {
  HermesTurnStart.notSent => false,
  HermesTurnStart.accepted => true,
  HermesTurnStart.sent => !_didNotStart(error),
};

bool _didNotStart(Object error) {
  if (tailscaleAlwaysRefusalMessage(error) != null) return true;
  return switch (error) {
    // Its own, by a code it gives before it runs anything.
    HermesApiException(
      code: HermesApiErrorCode.runtimeDraining ||
          HermesApiErrorCode.gatewayDraining ||
          HermesApiErrorCode.storageUnavailable ||
          HermesApiErrorCode.chainMoved ||
          HermesApiErrorCode.admissionQueued,
    ) =>
      true,
    // A 5xx can be a proxy's, whose Hermes went on; a 4xx took no turn.
    DioException(response: Response(:final statusCode?)) =>
      statusCode >= 400 && statusCode < 500 && statusCode != 408,
    // Dio also calls it a connection error when the server hung up after the
    // request: only a connection that was never made proves anything.
    DioException(type: DioExceptionType.connectionTimeout) => true,
    DioException(
      type: DioExceptionType.connectionError,
      error: final SocketException error,
    ) =>
      _neverConnected(error),
    DioException(error: HandshakeException()) => true,
    DioException() ||
    HermesStreamGuardException() ||
    FormatException() ||
    TimeoutException() => false,
    // The Desktop gateway's prompt has an outcome of its own; what its start
    // throws came before it. So did every check of Conduit's.
    _ => true,
  };
}

/// Whether [error] is of a connection that was never made. dart:io says so by
/// its message, or passes on the system's error, whose number differs between
/// systems. A connection that was made can fail to write or read with the same
/// numbers ("no route" once the network is gone): that proves nothing.
bool _neverConnected(SocketException error) {
  final message = error.message;
  if (message == 'Connection failed' ||
      message.startsWith('Failed host lookup')) {
    return true;
  }
  if (message == 'Write failed' || message == 'Read failed') return false;
  return switch (error.osError?.errorCode) {
    // Refused: iOS and macOS, Android and Linux, Windows.
    61 || 111 || 10061 => true,
    // No route to the host, or the host is down.
    65 || 64 || 113 || 112 || 10065 => true,
    // No network, or none that leads there.
    50 || 51 || 100 || 101 || 10050 || 10051 => true,
    _ => false,
  };
}

/// The error an answer keeps when its run ended with [event]. A failure
/// Hermes classified keeps its text, for its card.
ChatMessageError hermesRunErrorFor(
  HermesRunError event,
  AnswerSource source, {
  Iterable<String> sensitiveValues = const <String>[],
}) {
  final text = sanitizeHermesProviderErrorMessage(
    event.message,
    sensitiveValues: sensitiveValues,
  );
  if (event.surface != null) return ChatMessageError(content: text);
  if (event.cause case final cause?) {
    return hermesTurnError(cause, source, sensitiveValues: sensitiveValues);
  }
  if (event.code ?? _ownRunEndings[text] case final code?) {
    return answerErrorFor(code, source);
  }
  return answerErrorFor(AnswerErrorCode.serverProblem, source, words: text);
}

/// The sentences Conduit itself writes for a run that ended without one from
/// Hermes: none is the server's words.
const Map<String, AnswerErrorCode> _ownRunEndings = {
  'Hermes run failed.': AnswerErrorCode.serverProblem,
  'Hermes failed.': AnswerErrorCode.serverProblem,
  'Hermes response failed.': AnswerErrorCode.serverProblem,
  'The Hermes response failed.': AnswerErrorCode.serverProblem,
  'Hermes failed to complete the response.': AnswerErrorCode.serverProblem,
  'Hermes run was cancelled.': AnswerErrorCode.cutOff,
  'Hermes run was stopped.': AnswerErrorCode.cutOff,
  'Hermes cancelled this message before running it.': AnswerErrorCode.cutOff,
  'The Hermes response was cancelled.': AnswerErrorCode.cutOff,
  'The Hermes response was incomplete.': AnswerErrorCode.cutOff,
  'The Hermes response is not complete.': AnswerErrorCode.cutOff,
  'The Hermes response has an unsupported status.': AnswerErrorCode.unreadable,
  kHermesRunInterruptedMessage: AnswerErrorCode.hermesUnsure,
  kHermesUnknownAdmissionMessage: AnswerErrorCode.hermesUnsure,
  kHermesAdmissionUnansweredMessage: AnswerErrorCode.hermesUnsure,
};

/// How a recovered run with [status], which is no answer, ended. Only a run
/// that Hermes says failed or was cancelled is over: an interrupted one may
/// have done part of its work, and any other status says nothing.
AnswerErrorCode hermesEndedRunCode(String status) => switch (status) {
  'cancelled' || 'canceled' || 'stopped' => AnswerErrorCode.cutOff,
  'failed' => AnswerErrorCode.serverProblem,
  _ => AnswerErrorCode.hermesUnsure,
};
