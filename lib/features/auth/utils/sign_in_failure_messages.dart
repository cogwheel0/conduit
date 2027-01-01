import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:flutter_inappwebview/flutter_inappwebview.dart'
    show WebResourceError;

import 'package:conduit/l10n/app_localizations.dart';

import 'browser_sign_in_messages.dart';

/// What every way to sign in says for one that failed with [error]: an
/// `AuthState.error`, whatever a sign-in threw, or a web view that can't load
/// its page. Always a sentence, never the error's own text.
///
/// Null only for a browser sign-in with nothing to tell
/// ([BrowserSignInFailure.isSilent]).
String? signInFailureMessage(AppLocalizations l10n, Object error) =>
    switch (error) {
      BrowserSignInException(:final failure) => browserSignInFailureMessage(
        l10n,
        failure,
      ),
      WebResourceError() => l10n.pleaseCheckConnection,
      _ => _messageFor(l10n, classifySignInFailure('$error')),
    };

/// The reason a server gives in its page's address (`?error=`), to show as
/// plain text: untrusted, so on one line, without control or direction
/// characters, and no longer than a sentence or two.
String serverReasonText(String reason) {
  final line = reason
      .replaceAll(RegExp(r'[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]'), '')
      .replaceAll(RegExp(r'[\s\x00-\x1f\x7f-\x9f]+'), ' ')
      .trim();
  // One character can be a letter under any number of accents.
  final bounded = String.fromCharCodes(line.runes.take(1000));
  final characters = bounded.characters;
  return bounded.length == line.length && characters.length <= 200
      ? line
      : '${characters.take(199)}…';
}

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
  SignInFailure.tailscaleNotAllowed => l10n.tailscaleNotAllowed,
  SignInFailure.savedServersUnread => l10n.savedServersUnread,
  SignInFailure.unreachable => l10n.unableToConnectServer,
  SignInFailure.timedOut => l10n.requestTimedOut,
  SignInFailure.signOutUnfinished => l10n.earlierSignInNotCleared,
  SignInFailure.failed => l10n.genericSignInFailed,
};
