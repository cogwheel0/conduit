import 'package:conduit_core/auth/sign_in_failure.dart';

import 'package:conduit/l10n/app_localizations.dart';

/// What the sign-in page says for a sign-in that failed with [error] (an
/// `AuthState.error`, or what a sign-in threw), read by the core's
/// [classifySignInFailure].
///
/// Exhaustive, so a new failure does not compile until it has a message.
String signInFailureMessage(
  AppLocalizations l10n,
  String error,
) => switch (classifySignInFailure(error)) {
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
  SignInFailure.unreachable => l10n.unableToConnectServer,
  SignInFailure.timedOut => l10n.requestTimedOut,
  SignInFailure.signOutUnfinished => l10n.earlierSignInNotCleared,
  SignInFailure.failed => l10n.genericSignInFailed,
};
