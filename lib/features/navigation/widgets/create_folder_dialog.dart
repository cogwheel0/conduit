import 'package:conduit/l10n/app_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show OpenWebUiAccountChangedException;
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show chatRefusalOwnerProvider;
import 'package:conduit_core/utils/debug_logger.dart';

import '../../../shared/utils/not_reached_message.dart';
import '../../../shared/widgets/themed_dialogs.dart';

/// Handles showing the create-folder dialog and persisting the result.
class CreateFolderDialog {
  CreateFolderDialog._();

  /// Shows a dialog prompting the user to enter a folder name, then creates
  /// the folder via the API and updates the local cache.
  ///
  /// [context] is used for dialog presentation and localization.
  /// [onError] is called with an error message if creation fails.
  /// [parentId] optionally nests the new folder beneath an existing folder.
  ///
  /// Returns the created folder, or null when the user cancels or creation
  /// fails. It is made for whoever is in charge as this opens: once that is
  /// another account, nothing is made and nothing said.
  static Future<Folder?> show(
    BuildContext context, {
    required Future<void> Function(String message) onError,
    String? parentId,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    // What asked can be gone once the name is typed.
    final container = ProviderScope.containerOf(context, listen: false);
    final openedFor = container.read(chatRefusalOwnerProvider);
    final name = await ThemedDialogs.promptTextInput(
      context,
      title: l10n.newFolder,
      hintText: l10n.folderName,
      confirmText: l10n.create,
      cancelText: l10n.cancel,
    );

    if (name == null) return null;
    final trimmedName = name.trim();
    if (trimmedName.isEmpty ||
        container.read(chatRefusalOwnerProvider) != openedFor) {
      return null;
    }
    try {
      final folder = await container
          .read(foldersProvider.notifier)
          .createFolder(trimmedName, parentId: parentId);
      ConduitHaptics.lightImpact();
      return folder;
    } on OpenWebUiAccountChangedException {
      // Not the account in charge now, which has nothing to hear of it.
      return null;
    } catch (e, stackTrace) {
      DebugLogger.error(
        'create-folder-failed',
        scope: 'drawer',
        error: e,
        stackTrace: stackTrace,
      );
      await onError(
        folderFailedOrNotReached(
          l10n,
          e,
          l10n.failedToCreateFolder,
          name: trimmedName,
        ),
      );
      return null;
    }
  }
}
