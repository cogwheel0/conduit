import 'package:conduit_core/models/folder.dart';

/// Open WebUI folder menu eligibility. Saving still checks the current
/// account and the server's access detail.
extension FolderSettingsAccess on Folder {
  bool get canRenameFolder => !shared;

  /// A write grant covers project settings but does not confer ownership.
  /// Check this before fetching the workspace's sharing capabilities.
  bool canManageFolderAccess(String? role) => !shared || role == 'admin';

  bool canEditProjectPrompt(bool accountCanEditPrompt) =>
      canWrite && accountCanEditPrompt;
}
