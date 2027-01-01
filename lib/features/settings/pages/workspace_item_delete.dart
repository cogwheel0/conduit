import 'dart:async';

import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/utils/server_said_text.dart';
import 'package:conduit_core/features/workspace/providers/workspace_session.dart';
import 'package:conduit_core/services/server_said.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Closes page [pageId] of an item as its [deletion] goes out ([tellRefusedDelete]).
Future<void> closeDeletedItem(
  SettingsSurface surface,
  AppLocalizations l10n, {
  required String pageId,
  required String name,
  required String id,
  required Future<void> deletion,
  required bool Function() stillIn,
}) async {
  unawaited(
    tellRefusedDelete(
      surface,
      l10n,
      name: name,
      id: id,
      deletion: deletion,
      stillIn: stillIn,
    ),
  );
  await surface.closeDetail(pageId);
}

/// Where the [deletion] of item [name] (or [id], without one) is refused, it is in
/// its list again. That is told wherever Settings is by then, to the account that
/// asked ([stillIn]).
Future<void> tellRefusedDelete(
  SettingsSurface surface,
  AppLocalizations l10n, {
  required String name,
  required String id,
  required Future<void> deletion,
  required bool Function() stillIn,
}) async {
  try {
    await deletion;
  } on WorkspaceSessionChanged {
    // Deleted, for an account that has gone since.
  } catch (error, stackTrace) {
    DebugLogger.error(
      'workspace-delete-failed',
      scope: 'settings/workspace',
      error: error,
      stackTrace: stackTrace,
    );
    if (!stillIn()) return;
    await surface.say(
      l10n,
      withServerSaid(
        l10n,
        l10n.deleteRefused(name.trim().isEmpty ? id : name),
        serverSaid(error),
      ),
      isError: true,
      foreignWords: true,
      whileMeant: stillIn,
    );
  }
}
