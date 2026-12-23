import 'package:conduit/features/auth/utils/browser_sign_in_messages.dart';
import 'package:conduit/features/auth/utils/sign_in_failure_messages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Its text alone would read as an unknown failure.
  test('a browser sign-in\'s failure is told in its own words', () async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    const failure = BrowserSignInFailure.accessDenied;
    expect(
      signInFailureMessage(l10n, const BrowserSignInException(failure)),
      browserSignInFailureMessage(l10n, failure),
    );
  });
}
