import 'dart:io';

import 'package:conduit/features/auth/utils/sign_in_failure_messages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// One function words a failed sign-in for every way to sign in on the phone,
/// given what the auth state holds or what was thrown.
void main() {
  late AppLocalizations l10n;
  setUpAll(() async {
    l10n = await AppLocalizations.delegate.load(const Locale('en'));
  });

  // An unfinished sign-out reads the same whichever way met it: a password,
  // LDAP or token sign-in, the browser, or the server's own page.
  for (final (error, failure, message)
      in <(Object, SignInFailure?, String Function(AppLocalizations l10n))>[
        (
          Exception('signOutUnfinished'),
          SignInFailure.signOutUnfinished,
          (l10n) => l10n.earlierSignInNotCleared,
        ),
        (
          const OpenWebUiWebSignInException(
            OpenWebUiWebSignInFailure.signOutUnfinished,
          ),
          SignInFailure.signOutUnfinished,
          (l10n) => l10n.earlierSignInNotCleared,
        ),
        (
          const BrowserSignInException(BrowserSignInFailure.signOutUnfinished),
          null,
          (l10n) => l10n.earlierSignInNotCleared,
        ),
        (
          const BrowserSignInException(BrowserSignInFailure.accessDenied),
          null,
          (l10n) => l10n.browserSignInErrorAccessDenied,
        ),
        (
          'browserSignInSessionExpired',
          SignInFailure.browserSignInSessionExpired,
          (l10n) => l10n.browserSignInSessionExpired,
        ),
        (
          openWebUiSessionEndedMessage,
          SignInFailure.openWebUiSessionEnded,
          (l10n) => l10n.authSessionExpired,
        ),
        (
          openWebUiAppSessionsDisabledMessage,
          SignInFailure.openWebUiAppSessionsDisabled,
          (l10n) => l10n.openWebUiAppSessionsDisabled,
        ),
        (
          openWebUiSignInTooOldMessage,
          SignInFailure.openWebUiSignInTooOld,
          (l10n) => l10n.genericSignInFailed,
        ),
        (
          Exception('twoStepVerificationRequired'),
          SignInFailure.twoStepRequired,
          (l10n) => l10n.signInTwoStepVerificationRequired,
        ),
        (
          Exception('twoStepSessionRejected'),
          SignInFailure.twoStepSessionRejected,
          (l10n) => l10n.twoStepExpired,
        ),
        (
          Exception('accountPendingApproval'),
          SignInFailure.accountPendingApproval,
          (l10n) => l10n.signInAccountPendingApproval,
        ),
        (
          openWebUiAccountArchivedMessage,
          SignInFailure.accountArchived,
          (l10n) => l10n.signInAccountArchived,
        ),
        (
          Exception('apiKeyNotSupported'),
          SignInFailure.apiKeyNotSupported,
          (l10n) => l10n.apiKeyNotSupported,
        ),
        (
          'apiKeyNoLongerSupported',
          SignInFailure.apiKeyNoLongerSupported,
          (l10n) => l10n.apiKeyNoLongerSupported,
        ),
        (
          Exception('LDAP authentication is not enabled'),
          SignInFailure.ldapNotEnabled,
          (l10n) => l10n.ldapNotEnabled,
        ),
        (
          Exception('401 Unauthorized'),
          SignInFailure.invalidCredentials,
          (l10n) => l10n.invalidCredentials,
        ),
        (
          Exception('redirect'),
          SignInFailure.serverRedirect,
          (l10n) => l10n.serverRedirectingHttps,
        ),
        (
          Exception(kTailscaleNotConnectedMessage),
          SignInFailure.tailscaleAlwaysNotConnected,
          (l10n) => l10n.tailscaleAlwaysNotConnected,
        ),
        (
          Exception(kTailscaleNotInBuildMessage),
          SignInFailure.tailscaleAlwaysNotInBuild,
          (l10n) => l10n.tailscaleAlwaysNotInBuild,
        ),
        (
          Exception(kTailscaleNoRouteMessage),
          SignInFailure.tailscaleAlwaysNoRoute,
          (l10n) => l10n.tailscaleAlwaysNoRoute,
        ),
        (
          const SocketException('made-up detail'),
          SignInFailure.unreachable,
          (l10n) => l10n.unableToConnectServer,
        ),
        (
          Exception(signInTimedOutMessage),
          SignInFailure.timedOut,
          (l10n) => l10n.requestTimedOut,
        ),
        (
          StateError('made-up detail'),
          SignInFailure.failed,
          (l10n) => l10n.genericSignInFailed,
        ),
      ]) {
    seen.add(failure);
    test('$error is told in words', () {
      if (failure != null) expect(classifySignInFailure('$error'), failure);
      expect(signInFailureMessage(l10n, error), message(l10n));
    });
  }

  test('every failure is in the table above', () {
    expect(seen, containsAll(SignInFailure.values));
  });
}

final seen = <SignInFailure?>{};
