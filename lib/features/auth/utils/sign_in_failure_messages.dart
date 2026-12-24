import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';

import 'package:conduit/l10n/app_localizations.dart';

import 'browser_sign_in_messages.dart';

/// What every way to sign in says for one that failed with [error]: an
/// `AuthState.error`, or whatever a sign-in threw. Always a sentence, never
/// the error's own text.
///
/// Null only for a browser sign-in with nothing to tell
/// ([BrowserSignInFailure.isSilent]).
String? signInFailureMessage(AppLocalizations l10n, Object error) =>
    error is BrowserSignInException
    ? browserSignInFailureMessage(l10n, error.failure)
    : _messageFor(l10n, classifySignInFailure('$error'));

/// Exhaustive, so a new failure does not compile until it has a message.
String _messageFor(
  AppLocalizations l10n,
  SignInFailure failure,
) => switch (failure) {
  SignInFailure.browserSignInSessionExpired => l10n.browserSignInSessionExpired,
  SignInFailure.openWebUiSessionEnded => l10n.authSessionExpired,
  SignInFailure.openWebUiAppSessionsDisabled =>
    l10n.openWebUiAppSessionsDisabled,
  // Its own words come with the web sign-in's screens.
  SignInFailure.openWebUiSignInTooOld => l10n.genericSignInFailed,
  SignInFailure.twoStepRequired => l10n.signInTwoStepVerificationRequired,
  SignInFailure.twoStepSessionRejected => l10n.twoStepExpired,
  SignInFailure.accountPendingApproval => l10n.signInAccountPendingApproval,
  SignInFailure.accountArchived => l10n.signInAccountArchived,
  SignInFailure.apiKeyNotSupported => l10n.apiKeyNotSupported,
  SignInFailure.apiKeyNoLongerSupported => l10n.apiKeyNoLongerSupported,
  SignInFailure.ldapNotEnabled => l10n.ldapNotEnabled,
  SignInFailure.invalidCredentials => l10n.invalidCredentials,
  SignInFailure.serverRedirect => l10n.serverRedirectingHttps,
  SignInFailure.tailscaleAlwaysNotConnected => l10n.tailscaleAlwaysNotConnected,
  SignInFailure.tailscaleAlwaysNotInBuild => l10n.tailscaleAlwaysNotInBuild,
  SignInFailure.tailscaleAlwaysNoRoute => l10n.tailscaleAlwaysNoRoute,
  SignInFailure.savedServersUnread => l10n.savedServersUnread,
  SignInFailure.unreachable => l10n.unableToConnectServer,
  SignInFailure.timedOut => l10n.requestTimedOut,
  SignInFailure.signOutUnfinished => l10n.earlierSignInNotCleared,
  SignInFailure.failed => l10n.genericSignInFailed,
};
