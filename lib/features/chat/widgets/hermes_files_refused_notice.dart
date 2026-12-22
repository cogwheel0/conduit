import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show HermesAttachmentsUnsupportedException;
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';

/// Why a Hermes model's files were refused, for [reason].
String hermesFilesRefusedMessage(
  AppLocalizations l10n,
  HermesFilesRefusal reason,
) => switch (reason) {
  HermesFilesRefusal.notItsOwnChat => l10n.hermesFilesOnlyInHermesChats,
  HermesFilesRefusal.notAHermesModel => l10n.hermesFilesOnlyForHermesModels,
};

/// Says why a send, comparison or edit with files was refused before
/// anything was written.
void showHermesFilesRefused(BuildContext context, HermesFilesRefusal reason) {
  AdaptiveSnackBar.show(
    context,
    message: hermesFilesRefusedMessage(AppLocalizations.of(context)!, reason),
    type: AdaptiveSnackBarType.error,
  );
}

/// Says why a send to Hermes was refused for a file Hermes cannot read; the
/// draft and its files stay.
void showHermesFileUnsupported(
  BuildContext context,
  HermesAttachmentsUnsupportedException error,
) {
  AdaptiveSnackBar.show(
    context,
    message: error.message,
    type: AdaptiveSnackBarType.error,
  );
}
