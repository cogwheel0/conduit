import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/tether/tether_relay_failure.dart';
import 'package:conduit_core/models/chat_message.dart';

const String _kind = 'Open WebUI';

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

/// The failure an error Open WebUI saved names by its code; null for one
/// without a code, whose words were read when it arrived.
AnswerFailure? savedAnswerFailure(Object? saved) {
  if (saved is! Map) return null;
  final coded = {...saved}
    ..remove('content')
    ..remove('message');
  final found = providerErrorCodeIn(coded);
  if (found.code == null && found.status == null) return null;
  final text = saved['content'] ?? saved['message'];
  return _failureOf(
    coded,
    name: _kind,
    words: text is String ? answerServerWords(text) : null,
  );
}

/// [saved], a [savedAnswerFailure] read with no account at hand, for the
/// server it came from: with its name, and without what this app sent it.
AnswerFailure ownAnswerFailure(
  AnswerFailure saved, {
  required String serverName,
  required Iterable<String> sensitiveValues,
}) => AnswerFailure(
  saved.known ?? AnswerErrorCode.unknown,
  name: AnswerSource(_kind, name: serverName).shownName,
  words: answerServerWords(saved.words, sensitiveValues: sensitiveValues),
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

/// [read], just read from the server's copy, or [known], the error the answer
/// has, when both say the same: the copy often lacks the code [known] was
/// read with.
ChatMessageError keptAnswerError(
  ChatMessageError read,
  ChatMessageError? known,
) {
  if (known == null || known.content != read.content || read.relay != null) {
    return read;
  }
  final vague = switch (known.failure?.known) {
    null || AnswerErrorCode.unknown || AnswerErrorCode.refused => true,
    _ => false,
  };
  return known.relay != null || !vague ? known : read;
}
