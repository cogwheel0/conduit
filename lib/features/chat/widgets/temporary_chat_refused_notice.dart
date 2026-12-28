import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import 'not_sent_notice.dart';

/// Says why a temporary chat was not sent.
void showTemporaryChatRefused(BuildContext context, TemporaryChatRefused why) {
  final l10n = AppLocalizations.of(context)!;
  AdaptiveSnackBar.show(
    context,
    message: switch (why) {
      LibreChatTemporaryChatException() => l10n.libreChatTemporaryChatOff,
      HermesTemporaryChatException() => l10n.hermesTemporaryChatOff,
      TemporaryChatCannotGoOnException() => l10n.temporaryChatCannotGoOn,
      _ => l10n.temporaryChatNotAllowed,
    },
    type: AdaptiveSnackBarType.error,
    whileMeant: whileChatShown(context),
  );
}
