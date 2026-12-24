import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/openwebui_answer_error.dart';

/// [messages] as they may be shown, the one door for every chat that comes
/// from a store or a server: what this app sends [api] is taken out of every
/// error's text and words, whoever wrote them, and a reason read without its
/// account ([savedAnswerFailure]) gets the server's name and its words.
List<ChatMessage> shownAnswers(List<ChatMessage> messages, Object? api) {
  final server = api is ApiService ? api : null;
  final secrets = server?.sentSecrets ?? const <String>[];
  ChatMessageError? shown(ChatMessageError? error) {
    if (error == null) return null;
    final failure = error.failure;
    final known = failure?.known;
    if (failure == null || known == null) {
      final text = withoutSecrets(error.content, secrets);
      return text == error.content ? error : error.copyWith(content: text);
    }
    if (failure.name == null) {
      return server == null
          ? error
          : error.copyWith(
              failure: ownAnswerFailure(
                failure,
                content: error.content,
                serverName: server.serverConfig.name,
                sensitiveValues: secrets,
              ),
            );
    }
    final words = answerServerWords(failure.words, sensitiveValues: secrets);
    // The name is this device's, or what a server's copy claims it to be.
    final name =
        withoutKeys(failure.name!, sensitiveValues: secrets) ??
        AnswerSource.genericKind;
    return words == failure.words && name == failure.name
        ? error
        : error.copyWith(
            failure: AnswerFailure(known, name: name, words: words),
          );
  }

  ChatMessage of(ChatMessage message) {
    if (message.role != 'assistant') return message;
    final error = shown(message.error);
    final versions = [
      for (final version in message.versions)
        if (shown(version.error) case final error
            when !identical(error, version.error))
          version.copyWith(error: error)
        else
          version,
    ];
    return identical(error, message.error) &&
            versions.indexed.every(
              (it) => identical(it.$2, message.versions[it.$1]),
            )
        ? message
        : message.copyWith(error: error, versions: versions);
  }

  final next = [for (final message in messages) of(message)];
  return next.indexed.every((it) => identical(it.$2, messages[it.$1]))
      ? messages
      : next;
}
