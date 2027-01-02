part of 'user_message_bubble.dart';

extension _NotSent on _UserMessageBubbleState {
  void _sayNotSent(Object refusal) {
    final l10n = AppLocalizations.of(context)!;
    switch (refusal) {
      case _SaidNo() || HermesTurnStopped():
        break;
      case ChatBackendNotReadyException():
        showChatBackendNotReady(context, refusal.reason);
      case HermesTurnRefused():
        showHermesTurnRefused(context, refusal);
      case HermesFilesRefusedException():
        showHermesFilesRefused(context, refusal.reason);
      case LibreChatReplyRunningException():
        AdaptiveSnackBar.show(
          context,
          message: l10n.chatDataControlsResponseRunning,
          whileMeant: whileChatShown(context),
          type: AdaptiveSnackBarType.error,
        );
      case FileRefusalException(refusal: final file):
        showSendFileRefused(context, file);
      case LibreChatApiException():
        AdaptiveSnackBar.show(
          context,
          message: libreChatRefusalSentence(
            l10n,
            l10n.channelSendError,
            refusal,
            aMessage: true,
          ),
          maxLines: AdaptiveSnackBar.foreignWordLines,
          ownFirst: true,
          whileMeant: whileChatShown(context),
          type: AdaptiveSnackBarType.error,
        );
      default:
        AdaptiveSnackBar.show(
          context,
          message: l10n.channelSendError,
          whileMeant: whileChatShown(context),
          type: AdaptiveSnackBarType.error,
        );
    }
  }
}
