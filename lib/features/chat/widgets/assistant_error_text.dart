import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/utils/file_refusal_text.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/file_refusal.dart';

/// What an assistant reply's error banner says, in [l10n]'s language.
String assistantErrorText(AppLocalizations l10n, ChatMessageError error) {
  // Known Direct failures say what to do instead of echoing the provider's
  // wording: a model that can't call tools rejects web search's tool
  // definitions, a provider can refuse a request for too many images, and
  // a model can keep asking for tools after Conduit stopped offering them.
  // So does a failed relay to one of the user's Tether devices.
  return switch (assistantErrorWording(error)) {
    // Its English until this app words it (docs/parity/flutter.md).
    AssistantErrorWording.failure => answerErrorText(error),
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
    AssistantErrorWording.generic =>
      'An error occurred while generating this response.',
  };
}
