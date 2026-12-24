import 'dart:convert';

import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/librechat/models/librechat_message.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_turn_runner.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show tailscaleAlwaysRefusalMessage;
import 'package:conduit_core/utils/sensitive_value_utils.dart';

/// The LibreChat [server] as an answer's error names it, [name] being what the
/// person calls it.
AnswerSource libreChatSource(LibreChatServer? server, {String? name}) =>
    AnswerSource(
      'LibreChat',
      name: name,
      secrets: headerSecrets(server?.customHeaders.values ?? const []),
    );

/// The error a LibreChat reply that failed with [error] keeps.
ChatMessageError libreChatAnswerError(
  LibreChatApiException error,
  AnswerSource source,
) {
  if (tailscaleAlwaysRefusalMessage(error) case final refused?) {
    return ChatMessageError(content: refused);
  }
  final code = switch (error) {
    LibreChatSessionExpiredException() => AnswerErrorCode.signedOut,
    LibreChatBannedException() => AnswerErrorCode.accountBlocked,
    LibreChatApiException(:final reason?) => reason,
    _ => null,
  };
  if (code != null) return answerErrorFor(code, source);
  // Conduit's own words, with nothing of the server's to go by.
  if (error.statusCode == null && error.code == null && !error.said) {
    return ChatMessageError(content: error.message);
  }
  return libreChatReplyError(
    error.said ? error.message : null,
    source,
    status: error.statusCode,
    type: error.code,
  );
}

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
            given != 'upstream_model_error'
        ? AnswerErrorCode.refused
        : code,
    source,
    words: words,
  );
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
