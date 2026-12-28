import 'package:conduit_core/error/error_parser.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show answerErrorCodeOf, answerServerWords, kMaxAnswerServerWords;
import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart'
    show libreChatFailureCode;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
import 'package:conduit_core/models/answer_failure.dart' show AnswerErrorCode;
import 'package:conduit_core/services/api_service.dart'
    show KnowledgeUploadRefused;
import 'package:dio/dio.dart';

/// What a server said as it refused a request, and what the person calls that
/// server: plain text for a line of its own under the app's sentence, never
/// alone.
typedef ServerSaid = ({String name, String words});

/// [raw] as [ServerSaid] by the server called [name], filtered as the words
/// under an answer's error are ([answerServerWords]). Null when nothing is
/// left. [raw] keeps its lines, which can each be about a file of their own; all
/// of them together are as long as one may be, and end with a whole line.
ServerSaid? serverSaidIn(
  String? raw, {
  required String name,
  Iterable<String> secrets = const <String>[],
}) {
  if (answerServerWords(raw, sensitiveValues: secrets) == null) return null;
  final lines = <String>[];
  var length = 0;
  for (final part in raw!.split('\n')) {
    final line = answerServerWords(part, sensitiveValues: secrets);
    if (line == null) continue;
    length += line.runes.length + (lines.isEmpty ? 0 : 1);
    if (length > kMaxAnswerServerWords) break;
    lines.add(line);
  }
  return lines.isEmpty ? null : (name: name, words: lines.join('\n'));
}

/// Where [keepServerSaid] keeps it.
const String _kept = 'serverSaid';

/// Keeps with [error]'s response what it says, read with [said] while the
/// account that asked is at hand.
void keepServerSaid(DioException error, ServerSaid? Function(String?) said) {
  final response = error.response;
  if (response != null) response.extra[_kept] = said(_reasonIn(response, error));
}

/// What the server said in [error], or null when it said nothing fit to show.
/// A refusal without [keepServerSaid] is the app's own: nothing was asked.
ServerSaid? serverSaid(Object error) => switch (error) {
  DioException(:final response?) => response.extra[_kept] as ServerSaid?,
  KnowledgeUploadRefused(:final said) => said,
  LibreChatApiException(said: true, :final message, :final sent) =>
    serverSaidIn(message, name: 'LibreChat', secrets: sent),
  _ => null,
};

/// Why LibreChat did not do what was asked, where the app has a sentence for it:
/// it takes the place of the general one. Null for a refusal that LibreChat gave
/// its own reason for ([serverSaid]), and for any other error. Some sentences
/// are about a message to be answered ("pick another model"): they are only for
/// [aMessage], not for a changed memory, say.
AnswerErrorCode? refusalCode(Object error, {required bool aMessage}) {
  if (error is! LibreChatApiException) return null;
  final code =
      libreChatFailureCode(error) ??
      switch (error.statusCode) {
        final _ when serverSaid(error) != null => null,
        null => null,
        401 => AnswerErrorCode.signedOut,
        final status => answerErrorCodeOf(status: status),
      };
  return aMessage
      ? code ?? (error.needsHttps ? AnswerErrorCode.httpsOnly : null)
      : _trueOfAnyRequest.contains(code)
      ? code
      : null;
}

const _trueOfAnyRequest = {
  AnswerErrorCode.unreachable,
  AnswerErrorCode.timedOut,
  AnswerErrorCode.signedOut,
  AnswerErrorCode.tooManyRequests,
  AnswerErrorCode.serverProblem,
  AnswerErrorCode.accountBlocked,
};

String? _reasonIn(Response<dynamic> response, DioException error) =>
    switch (response.data) {
      {'detail': final String detail} => detail,
      final Object data when data is Map || data is String =>
        ErrorParser().parseErrorResponse(data).message,
      _ => null,
    };
