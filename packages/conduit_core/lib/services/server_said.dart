import 'package:conduit_core/error/error_parser.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show answerServerWords;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
import 'package:conduit_core/services/api_service.dart'
    show KnowledgeUploadRefused;
import 'package:dio/dio.dart';

/// What a server said as it refused a request, and what the person calls that
/// server: plain text for a line of its own under the app's sentence, never
/// alone.
typedef ServerSaid = ({String name, String words});

/// [raw] as [ServerSaid] by the server called [name], filtered as the words
/// under an answer's error are ([answerServerWords]). Null when nothing is
/// left. [raw] keeps its lines, which can each be about a file of their own.
ServerSaid? serverSaidIn(
  String? raw, {
  required String name,
  Iterable<String> secrets = const <String>[],
}) {
  final lines = [
    for (final line in (raw ?? '').split('\n'))
      ?answerServerWords(line, sensitiveValues: secrets),
  ];
  if (lines.isEmpty || answerServerWords(raw, sensitiveValues: secrets) == null) {
    return null;
  }
  return (name: name, words: lines.join('\n'));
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
ServerSaid? serverSaid(Object error) => switch (error) {
  DioException(:final response?) =>
    response.extra.containsKey(_kept)
        ? response.extra[_kept] as ServerSaid?
        : serverSaidIn(_reasonIn(response, error), name: 'Open WebUI'),
  KnowledgeUploadRefused(:final said) => said,
  LibreChatApiException(said: true, :final message, :final sent) =>
    serverSaidIn(message, name: 'LibreChat', secrets: sent),
  _ => null,
};

String? _reasonIn(Response<dynamic> response, DioException error) =>
    switch (response.data) {
      {'detail': final String detail} => detail,
      final Object data when data is Map || data is String =>
        ErrorParser().parseErrorResponse(data).message,
      _ => null,
    };
