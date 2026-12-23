import 'package:conduit_core/ports/ui_request_port.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';

/// Says that the note [title] is back in the list, because the server refused
/// to delete it. Nothing without a screen to say it on.
void showNoteDeleteRefused(UiRequestPort requests, String title) {
  final context = NavigationService.context;
  final l10n = context == null ? null : AppLocalizations.of(context);
  if (l10n == null) return;
  requests.notify(
    UiNoticeLevel.warning,
    l10n.noteDeleteRefused(title.isEmpty ? l10n.untitled : title),
  );
}
