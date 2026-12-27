import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/utils/file_refusal_text.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:flutter/widgets.dart' show StringCharacters;

/// What an assistant reply's error banner says, in [l10n]'s language. Plain
/// text wherever it goes: a server's words are never markdown or a link.
String assistantErrorText(AppLocalizations l10n, ChatMessageError error) {
  // Known Direct failures say what to do instead of echoing the provider's
  // wording: a model that can't call tools rejects web search's tool
  // definitions, a provider can refuse a request for too many images, and
  // a model can keep asking for tools after Conduit stopped offering them.
  // So does a failed relay to one of the user's Tether devices.
  return switch (assistantErrorWording(error)) {
    AssistantErrorWording.failure => _failureText(l10n, error),
    AssistantErrorWording.directModelToolsUnsupported =>
      l10n.directModelToolsUnsupported,
    AssistantErrorWording.directModelTooManyImages =>
      l10n.directModelTooManyImages,
    AssistantErrorWording.directToolLoopNoAnswer => l10n.directToolLoopNoAnswer,
    AssistantErrorWording.heldReplyStillRunning => l10n.heldReplyStillRunning,
    AssistantErrorWording.channelSendError => l10n.channelSendError,
    AssistantErrorWording.settingsUnread => l10n.settingsUnread,
    AssistantErrorWording.tetherRelayInterrupted => l10n.tetherRelayInterrupted,
    AssistantErrorWording.tetherRelayUnavailable => l10n.tetherRelayUnavailable,
    AssistantErrorWording.tetherRelayBusy => l10n.tetherRelayBusy,
    AssistantErrorWording.chatDataControlsResponseRunning =>
      l10n.chatDataControlsResponseRunning,
    AssistantErrorWording.tailscaleAlwaysNotConnected =>
      l10n.tailscaleAlwaysNotConnected,
    AssistantErrorWording.tailscaleAlwaysNotInBuild =>
      l10n.tailscaleAlwaysNotInBuild,
    AssistantErrorWording.tailscaleAlwaysNoRoute => l10n.tailscaleAlwaysNoRoute,
    AssistantErrorWording.savedServersUnread => l10n.savedServersUnread,
    AssistantErrorWording.fileRefused => fileRefusalText(
      l10n,
      fileRefusalOfStoredText(error.content)!,
    ),
    AssistantErrorWording.serverText => answerErrorText(error),
    AssistantErrorWording.generic => l10n.answerErrorUnknown,
  };
}

/// The sentence for why an answer failed, naming the connection, with what the
/// server said on a line of its own.
String _failureText(AppLocalizations l10n, ChatMessageError error) {
  final failure = error.failure!;
  final code = failure.known!;
  final name = switch (failure.name) {
    // Read from a server's copy of the answer, its account not at hand.
    null => 'Open WebUI',
    AnswerSource.genericKind => l10n.answerErrorProvider,
    final name => name,
  };
  final sentence = switch (code) {
    AnswerErrorCode.unreachable => l10n.answerErrorUnreachable(name),
    AnswerErrorCode.timedOut => l10n.answerErrorTimedOut(name),
    AnswerErrorCode.cutOff => l10n.answerErrorCutOff,
    AnswerErrorCode.keyRejected => l10n.answerErrorKeyRejected(name),
    AnswerErrorCode.signedOut => l10n.answerErrorSignedOut(name),
    AnswerErrorCode.noCredit => l10n.answerErrorNoCredit,
    AnswerErrorCode.tooManyRequests => l10n.answerErrorTooManyRequests(name),
    AnswerErrorCode.dailyLimit => l10n.answerErrorDailyLimit(name),
    AnswerErrorCode.serverProblem => l10n.answerErrorServerProblem(name),
    AnswerErrorCode.refused => l10n.answerErrorRefused(name),
    AnswerErrorCode.modelUnavailable => l10n.answerErrorModelUnavailable(name),
    AnswerErrorCode.imageModelUnavailable => l10n.answerErrorImageModelUnavailable(name),
    AnswerErrorCode.chatTooLong => l10n.answerErrorChatTooLong,
    AnswerErrorCode.declined => l10n.answerErrorDeclined(name),
    AnswerErrorCode.unreadable => l10n.answerErrorUnreadable(name),
    AnswerErrorCode.toolServer => l10n.answerErrorToolServer(name),
    AnswerErrorCode.tooManyTools => l10n.answerErrorTooManyTools,
    AnswerErrorCode.optionsConflict => l10n.answerErrorOptionsConflict,
    AnswerErrorCode.accountBlocked => l10n.answerErrorAccountBlocked(name),
    AnswerErrorCode.httpsOnly => l10n.serverTakesHttpsOnly,
    AnswerErrorCode.hermesReadOnly => l10n.answerErrorHermesReadOnly,
    AnswerErrorCode.hermesChatGone => l10n.answerErrorHermesChatGone,
    AnswerErrorCode.hermesUnsure => l10n.answerErrorHermesUnsure,
    AnswerErrorCode.hermesTooOld => l10n.answerErrorHermesTooOld,
    AnswerErrorCode.hermesSavedMessage => l10n.answerErrorHermesSavedMessage,
    AnswerErrorCode.unknown => l10n.answerErrorUnknown,
    AnswerErrorCode.toolsUnsupported => l10n.directModelToolsUnsupported,
    AnswerErrorCode.tooManyImages => l10n.directModelTooManyImages,
  };
  final words = answerServerWords(
    // Such a copy has the words only in what the server said.
    failure.words ??
        (failure.name == null && code.showsWords ? error.content : null),
  );
  return [
    sentence,
    if (words != null) l10n.answerErrorServerSays(name, words),
    // It may start with a word ("the provider") in place of a name.
  ].map(_capitalized).join('\n');
}

String _capitalized(String line) {
  final first = line.characters.firstOrNull ?? '';
  return first.toUpperCase() + line.substring(first.length);
}
