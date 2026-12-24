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

  test('a server\'s own reason is one plain line of bounded length', () {
    expect(serverReasonText('Not\u202e\u061c allowed.\r\n\tAsk.'), 'Not allowed. Ask.');
    expect(serverReasonText('x' * 200), 'x' * 200);
    expect(serverReasonText('x' * 201), '${'x' * 199}…');
    // One letter under thousands of accents is one character.
    final piled = serverReasonText('No: a${'\u0301' * 5000}');
    expect(piled, startsWith('No: a\u0301'));
    expect(piled, endsWith('…'));
    expect(piled.length, lessThanOrEqualTo(1001));
  });
}
