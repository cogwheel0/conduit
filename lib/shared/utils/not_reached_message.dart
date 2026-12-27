import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show openWebUiNotReached;
import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart'
    show libreChatNotReached;

/// What a change that failed with [error] says: that the account's server was
/// not reached, else [failed].
String failedOrNotReached(
  AppLocalizations l10n,
  Object? error,
  String failed,
) => error != null && (openWebUiNotReached(error) || libreChatNotReached(error))
    ? l10n.unableToConnectServer
    : failed;
