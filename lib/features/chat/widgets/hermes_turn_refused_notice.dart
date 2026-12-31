import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show HermesTurnRefused;
import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import 'assistant_error_text.dart';
import 'not_sent_notice.dart';

/// Says why Hermes didn't take a question that was edited or asked again: the chat is
/// as it was.
void showHermesTurnRefused(
  BuildContext context,
  HermesTurnRefused refusal, {
  bool Function()? whileMeant,
}) {
  final l10n = AppLocalizations.of(context)!;
  final error = refusal.error;
  AdaptiveSnackBar.show(
    context,
    message: error == null
        ? l10n.chatDataControlsResponseRunning
        : assistantErrorText(l10n, error),
    maxLines: error == null ? null : AdaptiveSnackBar.foreignWordLines,
    ownFirst: error != null,
    whileMeant: whileMeant ?? whileChatShown(context),
    type: AdaptiveSnackBarType.error,
  );
}
