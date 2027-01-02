import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/app_localizations.dart';
import 'ui_utils.dart';

/// Whether the device took the setting that is being [saved]. Where it refused, it
/// shows the last one again by then, and this says so: by its [name] where its sheet or
/// menu is gone by then.
Future<bool> settingSaved(
  BuildContext context,
  Future<void> saved, {
  String Function(AppLocalizations l10n)? name,
}) async {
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
      final l10n = AppLocalizations.of(page)!;
      UiUtils.showMessage(
        page,
        name == null ? l10n.errorMessage : l10n.namedActionFailed(name(l10n)),
        isError: true,
      );
    }
    return false;
  }
}
