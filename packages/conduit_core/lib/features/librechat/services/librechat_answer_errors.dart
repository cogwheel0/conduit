import 'dart:convert';

import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/librechat/models/librechat_message.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_turn_runner.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/rights_unread.dart';
import 'package:conduit_core/network/unanswered.dart' show gotNoAnswer;
import 'package:conduit_core/services/chat_completion_transport.dart'
    show tailscaleAlwaysRefusalMessage;

/// The LibreChat server behind [api] as an answer's error names it, [name]
/// being what the person calls it.
AnswerSource libreChatSource(LibreChatApiService? api, {String? name}) =>
    AnswerSource(
      'LibreChat',
      name: name,
      secrets: api?.sentSecrets ?? const [],
    );

/// The error a LibreChat reply that failed with [error] keeps.
ChatMessageError libreChatAnswerError(
  LibreChatApiException error,
  AnswerSource source,
) {
  if (tailscaleAlwaysRefusalMessage(error) case final refused?) {
    return ChatMessageError(content: refused);
  }
  final code = libreChatFailureCode(error);
  if (code != null) return answerErrorFor(code, source);
  // Conduit's own words, with nothing of the server's to go by, or a proxy's
  // to a renewal.
  if (error.statusCode == null && error.code == null && !error.said) {
    return ChatMessageError(content: libreChatRefusalText(error));
  }
  return libreChatReplyError(
    error.said ? error.message : null,
    AnswerSource(
      source.kind,
      name: source.name,
      secrets: source.secrets.followedBy(error.sent),
    ),
    status: error.statusCode,
    type: error.code,
  );
}

/// Why [error] happened, where Conduit knows it without the server's words.
AnswerErrorCode? libreChatFailureCode(LibreChatApiException error) =>
    switch (error) {
      LibreChatSessionExpiredException() => AnswerErrorCode.signedOut,
      LibreChatBannedException() => AnswerErrorCode.accountBlocked,
      // It has a status, too, which says less.
      LibreChatApiException(needsHttps: true) =>
        AnswerErrorCode.libreChatHttpsOnly,
      LibreChatApiException(:final reason) => reason,
    };

/// Whether [error] says that the LibreChat server was not reached, as
/// [gotNoAnswer] says it of a request to Open WebUI: a request held back for
/// Tailscale is not that either.
bool libreChatNotReached(Object error) =>
    error is RightsUnread &&
        (error.cause == null || libreChatNotReached(error.cause!)) ||
    error is LibreChatApiException &&
    tailscaleRefusalIn(error) == null &&
    (error.reason == AnswerErrorCode.unreachable ||
        error.reason == AnswerErrorCode.timedOut ||
        const {502, 503, 504}.contains(error.statusCode));

/// What a refusal of LibreChat's says as text alone, without what its request
/// carried: [LibreChatApiException.message] can quote any of it.
String libreChatRefusalText(LibreChatApiException error) =>
    withoutSecrets(error.message, error.sent) ??
    'The LibreChat server refused the request.';

/// The error a LibreChat reply that ended with [failed] keeps.
ChatMessageError libreChatTurnError(
  LibreChatTurnFailed failed,
  AnswerSource source,
) => switch (failed.refusal) {
  final refusal? => libreChatAnswerError(refusal, source),
  null => libreChatReplyError(failed.message, source),
};

/// The error a LibreChat reply that ended with [text] keeps, [text] being
/// what the server put in its error frame or saved as the reply.
///
/// LibreChat writes its typed errors as JSON (`{"type":"token_balance",...}`,
/// `ErrorTypes` and `ViolationTypes` in its data-provider), its provider's
/// own as a sentence and then JSON.
ChatMessageError libreChatReplyError(
  String? text,
  AnswerSource source, {
  int? status,
  String? type,
}) {
  final details = _detailsIn(text);
  // JSON without a message in it leaves no words: the filter drops it.
  final readable = text == null ? null : libreChatReadableError(text);
  final found = providerErrorCodeIn(details);
  final words = answerServerWords(
    readable,
    sensitiveValues: source.secrets,
  );
  final knownStatus = status ?? found.status;
  final code = answerErrorCodeOf(
    status: knownStatus,
    providerCode: type ?? found.code,
    words: words,
  );
  final given = type ?? found.code;
  return answerErrorFor(
    // Any other type says only that LibreChat did not take the message.
    code == AnswerErrorCode.serverProblem &&
            knownStatus == null &&
            given != null &&
            given != 'upstream_model_error' &&
            !providerCodeSaysWhy(given)
        ? AnswerErrorCode.refused
        : code,
    source,
    words: words,
  );
}

/// Whether [text], a LibreChat reply's, is what [error] was made of
/// ([libreChatReplyError]), and so no part of an answer: read again, it says
/// the same.
bool isLibreChatReplyError(String text, ChatMessageError error) {
  final kept = error.failure;
  if (kept == null) return text.startsWith('{') && _detailsIn(text) is Map;
  final read = libreChatReplyError(text, const AnswerSource('LibreChat'));
  return read.failure!.code == kept.code && read.failure!.words == kept.words;
}

Object? _detailsIn(String? text) {
  final start = text?.indexOf('{') ?? -1;
  if (start < 0) return null;
  try {
    return jsonDecode(text!.substring(start));
  } on FormatException {
    return null;
  }
}
