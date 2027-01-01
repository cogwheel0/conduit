import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show openWebUiNotReached;
import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart'
    show libreChatNotReached;
import 'package:conduit_core/models/folder.dart';

/// What a change that failed with [error] says: that the account's server was
/// not reached, else [failed].
String failedOrNotReached(
  AppLocalizations l10n,
  Object? error,
  String failed,
) => error != null && (openWebUiNotReached(error) || libreChatNotReached(error))
    ? l10n.unableToConnectServer
    : failed;

/// [failedOrNotReached] for a folder to be called [name], which another one
/// there may have.
String folderFailedOrNotReached(
  AppLocalizations l10n,
  Object error,
  String failed, {
  required String name,
}) =>
    error is FolderActionException &&
        error.reason == FolderActionFailure.nameTaken
    ? l10n.folderNameTaken(name)
    : failedOrNotReached(l10n, error, failed);
