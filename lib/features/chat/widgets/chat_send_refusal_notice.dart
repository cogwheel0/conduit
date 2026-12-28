import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import 'assistant_error_text.dart';
import 'not_sent_notice.dart';
import 'chat_backend_not_ready_notice.dart';
import 'chat_comparison_widgets.dart';
import 'hermes_files_refused_notice.dart';
import 'temporary_chat_refused_notice.dart';

/// How the page says that a message was refused with [error], before anything
/// of it was written; null for any other failure.
void Function(BuildContext context)? chatSendRefusalNotice(
  WidgetRef ref,
  Object error,
) {
  void Function(BuildContext) notice(
    String Function(AppLocalizations l10n) message,
  ) =>
      (context) => AdaptiveSnackBar.show(
        context,
        message: message(AppLocalizations.of(context)!),
        type: AdaptiveSnackBarType.error,
        whileMeant: whileChatShown(context),
      );
  return switch (error) {
    ChatBackendNotReadyException(:final reason) => (
      context,
    ) => showChatBackendNotReady(context, reason),
    HermesFilesRefusedException(:final reason) => (
      context,
    ) => showHermesFilesRefused(context, reason),
    ComparisonAdmissionException() => notice(
      (l10n) => comparisonAdmissionMessage(
        l10n,
        error,
        models: ref.read(modelsProvider).asData?.value,
      ),
    ),
    ChatContextNotTakenException() => showChatContextNotTaken,
    TemporaryChatRefused() => (context) => showTemporaryChatRefused(
      context,
      error,
    ),
    SharedReplyNotSent(refusal: SharedReplyRefusal.notAllowed) => notice(
      (l10n) => l10n.readOnlySharedChat,
    ),
    SharedReplyNotSent(:final reason?) => (context) => AdaptiveSnackBar.show(
      context,
      message: assistantErrorText(AppLocalizations.of(context)!, reason),
      maxLines: AdaptiveSnackBar.foreignWordLines,
      ownFirst: true,
      type: AdaptiveSnackBarType.error,
      whileMeant: whileChatShown(context),
    ),
    LibreChatReplyRunningException() => notice(
      (l10n) => l10n.chatDataControlsResponseRunning,
    ),
    _ => null,
  };
}
