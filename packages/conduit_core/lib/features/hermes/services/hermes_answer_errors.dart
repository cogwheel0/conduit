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

/// As [hermesTurnError], for a message Hermes may have taken: the failure is
/// in following it, or its answer got lost, and sending it again could do the
/// work twice. Only a refusal says that Hermes did not take it.
ChatMessageError hermesTakenTurnError(
  Object error,
  AnswerSource source, {
  Iterable<String> sensitiveValues = const <String>[],
}) {
  final status = error is DioException ? error.response?.statusCode : null;
  return status != null && status >= 400 && status < 500 && status != 408
      ? hermesTurnError(error, source, sensitiveValues: sensitiveValues)
      : answerErrorFor(AnswerErrorCode.hermesUnsure, source);
}

/// Whether a request that starts a turn and failed with [error] may have
/// reached Hermes all the same.
bool hermesMayHaveTaken(Object error) => switch (error) {
  FormatException() => true,
  HermesStreamGuardException() => true,
  DioException(:final type, :final response) =>
    response?.statusCode == 504 ||
        type == DioExceptionType.receiveTimeout ||
        (type == DioExceptionType.unknown && response == null),
  _ => false,
};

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
  kHermesRunInterruptedMessage: AnswerErrorCode.cutOff,
  kHermesUnknownAdmissionMessage: AnswerErrorCode.hermesUnsure,
  kHermesAdmissionUnansweredMessage: AnswerErrorCode.hermesUnsure,
};

/// How a recovered run with [status], which is no answer, ended.
AnswerErrorCode hermesEndedRunCode(String status) => switch (status) {
  'cancelled' ||
  'canceled' ||
  'stopped' ||
  'interrupted' => AnswerErrorCode.cutOff,
  _ => AnswerErrorCode.serverProblem,
};
