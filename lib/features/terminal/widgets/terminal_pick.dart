import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/utils/not_reached_message.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/widgets.dart';

/// Waits for [pick], a terminal picked or let go of, and says when the server
/// didn't take it: it is then as it was again. The sheet it was picked in can be
/// closed by then.
Future<void> sayTerminalPickRefused(
  BuildContext context,
  Future<void> pick,
) async {
  final page = Navigator.of(context, rootNavigator: true).context;
  try {
    await pick;
  } catch (error) {
    if (!page.mounted) return;
    final l10n = AppLocalizations.of(page)!;
    AdaptiveSnackBar.show(
      page,
      message: failedOrNotReached(l10n, error, l10n.errorMessage),
      type: AdaptiveSnackBarType.error,
    );
  }
}
