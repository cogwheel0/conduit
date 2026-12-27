import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/tether/tether_relay_failure.dart';
import 'package:conduit_core/models/chat_message.dart';

const String _kind = 'Open WebUI';

/// The error an answer is given here when the server is taken to have stopped
/// in the middle of it.
const String kAnswerCutOffMessage = 'Connection lost. Please retry.';

/// The error an answer keeps when Open WebUI says [content] about it: the one
/// reading of a server's error. Whoever needs it later is handed this record,
/// never the text alone, which says less.
///
/// [raw] is the error as it came, whose code may say what its words do not,
/// and [status] the HTTP status it came with. [sensitiveValues] are what this
/// app sent the server and a refusal may quote.
///
/// [content] stays the server's own text: its saved copy has the same, and
/// an answer that said another would change with every pull.
ChatMessageError openWebUiAnswerError(
  String? content, {
  required bool viaTether,
  required String? serverName,
  TetherRelayFailure? recorded,
  Object? raw,
  int? status,
  Iterable<String> sensitiveValues = const <String>[],
}) {
  final relay =
      recorded ??
      tetherRelayFailureOf(raw, viaTether: viaTether) ??
      tetherRelayFailureOf(content, viaTether: viaTether);
  if (relay != null) return ChatMessageError(content: content, relay: relay);
  return ChatMessageError(
    content: content,
    failure: _failureOf(
      raw ?? content,
      status: status,
      name: AnswerSource(_kind, name: serverName).shownName,
      words: answerServerWords(content, sensitiveValues: sensitiveValues),
    ),
  );
}

/// The error a stored or served copy of an answer holds: the one reading of
/// it, whoever needs it. With what this app recorded in it, else the relay
/// or the reason its code names.
ChatMessageError? savedAnswerError(Object? saved) {
  final error = chatMessageErrorFromJson(saved);
  if (error == null || error.relay != null) return error;
  final relay = tetherRelayFailureByCode(saved);
  return error.copyWith(
    relay: relay,
    failure: relay == null ? error.failure ?? savedAnswerFailure(saved) : null,
  );
}

/// The failure an error Open WebUI saved names by its code; null for one whose
/// code doesn't say why, whose text says more.
///
/// Without the server's name and words: what this app sent it can only be
/// taken out of them where the account is at hand ([ownAnswerFailure]), as
/// when the chat is shown (`shownAnswers`).
AnswerFailure? savedAnswerFailure(Object? saved) {
  if (saved is! Map) return null;
  final coded = {...saved}
    ..remove('content')
    ..remove('message');
  final found = providerErrorCodeIn(coded);
  if (found.code == null && found.status == null) return null;
  final text = saved['content'] ?? saved['message'];
  final code = _failureOf(
    coded,
    name: _kind,
    words: text is String ? answerServerWords(text) : null,
  ).known!;
  return code == AnswerErrorCode.refused
      ? null
      : AnswerFailure(code);
}

/// [saved], a [savedAnswerFailure] of an error that said [content], for the
/// server it came from: with its name, and its words without what this app
/// sent it.
AnswerFailure ownAnswerFailure(
  AnswerFailure saved, {
  required String? content,
  required String serverName,
  required Iterable<String> sensitiveValues,
}) => AnswerFailure(
  saved.known ?? AnswerErrorCode.unknown,
  name: AnswerSource(_kind, name: serverName).shownName,
  words: answerServerWords(content, sensitiveValues: sensitiveValues),
);

AnswerFailure _failureOf(
  Object? error, {
  required String name,
  required String? words,
  int? status,
}) {
  final found = providerErrorCodeIn(error);
  final knownStatus = status ?? found.status;
  return AnswerFailure(
    knownStatus == null && found.code == null && words == null
        ? AnswerErrorCode.unknown
        : answerErrorCodeOf(
            status: knownStatus,
            providerCode: found.code,
            words: words,
          ),
    name: name,
    words: words,
  );
}
