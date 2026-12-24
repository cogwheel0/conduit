import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/tether/tether_relay_failure.dart';
import 'package:conduit_core/models/chat_message.dart';

/// The error an answer keeps when Open WebUI says [content] about it, read
/// once, where it arrives. [raw] is the error as it came, whose code may say
/// what its words do not.
///
/// [content] stays the server's own text: its saved copy has the same, and
/// an answer that said another would change with every pull. [known] is the
/// error the answer has: the same words keep what was read of them, as the
/// server saves no code.
ChatMessageError openWebUiAnswerError(
  String? content, {
  required bool viaTether,
  required String? serverName,
  TetherRelayFailure? recorded,
  ChatMessageError? known,
  Object? raw,
}) {
  final same = content != null && known?.content == content ? known : null;
  final relay =
      recorded ??
      same?.relay ??
      tetherRelayFailureOf(raw, viaTether: viaTether) ??
      tetherRelayFailureOf(content, viaTether: viaTether);
  if (relay != null) return ChatMessageError(content: content, relay: relay);
  if (same?.failure case final failure?) {
    return ChatMessageError(content: content, failure: failure);
  }
  final found = providerErrorCodeIn(raw ?? content);
  final words = answerServerWords(content);
  return ChatMessageError(
    content: content,
    failure: AnswerFailure(
      found.status == null && found.code == null && words == null
          ? AnswerErrorCode.unknown
          : answerErrorCodeOf(
              status: found.status,
              providerCode: found.code,
              words: words,
            ),
      name: AnswerSource('Open WebUI', name: serverName).shownName,
      words: words,
    ),
  );
}
