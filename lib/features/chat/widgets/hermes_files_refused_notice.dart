import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/utils/file_refusal_text.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import 'not_sent_notice.dart';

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
    whileMeant: whileChatShown(context),
  );
}

/// Says why a send was refused for its files ([fileRefusalOf]); the draft and
/// its files stay.
void showSendFileRefused(BuildContext context, FileRefusal refusal) {
  AdaptiveSnackBar.show(
    context,
    message: fileRefusalText(AppLocalizations.of(context)!, refusal),
    type: AdaptiveSnackBarType.error,
    whileMeant: whileChatShown(context),
  );
}

/// Says why a message's files were refused, if that is what [error] is.
bool showFilesRefused(BuildContext context, Object error) {
  if (error is HermesFilesRefusedException) {
    showHermesFilesRefused(context, error.reason);
    return true;
  }
  final refusal = fileRefusalOf(error);
  if (refusal != null) showSendFileRefused(context, refusal);
  return refusal != null;
}
