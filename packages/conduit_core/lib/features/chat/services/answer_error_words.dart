import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/file_refusal.dart';

/// What the user is told of a reply's [error] in the language of [strings]: the
/// one table for the chat's error line and for a voice call.
///
/// With [serverWords], what the server said is on a line of its own, or is all
/// there is to say. A voice call has it false: a server's words can hold
/// prompts or keys, and are never said there.
String answerErrorWords(
  ChatMessageError error,
  CoreStrings strings, {
  required bool serverWords,
}) => switch (assistantErrorWording(error)) {
  AssistantErrorWording.failure => _failure(
    error,
    strings,
    serverWords: serverWords,
  ),
  AssistantErrorWording.directModelToolsUnsupported =>
    strings.directModelToolsUnsupported,
  AssistantErrorWording.directModelTooManyImages =>
    strings.directModelTooManyImages,
  AssistantErrorWording.directToolLoopNoAnswer =>
    strings.directToolLoopNoAnswer,
  AssistantErrorWording.heldReplyStillRunning => strings.heldReplyStillRunning,
  AssistantErrorWording.channelSendError => strings.channelSendError,
  AssistantErrorWording.settingsUnread => strings.settingsUnread,
  AssistantErrorWording.tetherRelayInterrupted =>
    strings.tetherRelayInterrupted,
  AssistantErrorWording.tetherRelayUnavailable =>
    strings.tetherRelayUnavailable,
  AssistantErrorWording.tetherRelayBusy => strings.tetherRelayBusy,
  AssistantErrorWording.chatDataControlsResponseRunning =>
    strings.chatDataControlsResponseRunning,
  AssistantErrorWording.tailscaleAlwaysNotConnected =>
    strings.tailscaleAlwaysNotConnected,
  AssistantErrorWording.tailscaleAlwaysNotInBuild =>
    strings.tailscaleAlwaysNotInBuild,
  AssistantErrorWording.tailscaleAlwaysNoRoute =>
    strings.tailscaleAlwaysNoRoute,
  AssistantErrorWording.tailscaleNotAllowed =>
    strings.tailscaleNotAllowed,
  AssistantErrorWording.savedServersUnread => strings.savedServersUnread,
  AssistantErrorWording.fileRefused => fileRefusalSentence(
    fileRefusalOfStoredText(error.content)!,
    strings,
  ),
  AssistantErrorWording.serverText when serverWords => answerErrorText(error),
  AssistantErrorWording.serverText ||
  AssistantErrorWording.generic => strings.answerErrorUnknown,
};

/// The sentence for why an answer failed, naming the connection.
String _failure(
  ChatMessageError error,
  CoreStrings strings, {
  required bool serverWords,
}) {
  final failure = error.failure!;
  final code = failure.known!;
  return answerErrorSentence(
    code,
    strings: strings,
    kind: switch (failure.name) {
      // Read from a server's copy of the answer, its account not at hand.
      null => 'Open WebUI',
      AnswerSource.genericKind => strings.answerErrorProvider,
      final name => name,
    },
    words: serverWords
        ? answerServerWords(
            // Such a copy has the words only in what the server said.
            failure.words ??
                (failure.name == null && code.showsWords
                    ? error.content
                    : null),
          )
        : null,
    wordsAfter: '\n',
  );
}
