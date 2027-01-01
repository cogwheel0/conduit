import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/app_localizations.dart';
import 'ui_utils.dart';

/// Whether the device took the setting that is being [saved]. Where it refused, it
/// shows the last one again by then, and this says so.
Future<bool> settingSaved(BuildContext context, Future<void> saved) async {
  // What was pressed can have left its page or sheet by then.
  final page = Navigator.of(context, rootNavigator: true).context;
  try {
    await saved;
    return true;
  } catch (error) {
    DebugLogger.warning(
      'setting-not-stored',
      scope: 'settings/store',
      data: {'errorType': error.runtimeType.toString()},
    );
    if (page.mounted) {
      UiUtils.showMessage(
        page,
        AppLocalizations.of(page)!.errorMessage,
        isError: true,
      );
    }
    return false;
  }
}
