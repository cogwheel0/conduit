import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart';
import 'package:conduit_core/auth/sign_in_fields.dart';

import 'server_address_wording.dart';

/// What the app tells the user for [problem].
String signInFieldProblemText(
  SignInFieldProblem problem,
  AppLocalizations l10n,
) => switch (problem) {
  SignInFieldProblem.empty => l10n.formFieldRequired,
  SignInFieldProblem.invalidEmail => l10n.validationInvalidEmail,
  SignInFieldProblem.usernameTooShort => l10n.usernameTooShort,
  SignInFieldProblem.usernameTooLong => l10n.usernameTooLong,
  SignInFieldProblem.usernameInvalidCharacters =>
    l10n.usernameInvalidCharacters,
};

/// What to say under a field holding [value] that must be filled in, or
/// null.
String? requiredFieldError(String value, AppLocalizations l10n) =>
    _text(validateRequiredField(value), l10n);

/// What to say under an email or username field holding [value], or null.
String? emailOrUsernameFieldError(String value, AppLocalizations l10n) =>
    _text(validateEmailOrUsername(value), l10n);

/// What to say under a server address field holding [value], or null.
String? serverAddressFieldError(String value, AppLocalizations l10n) {
  final empty = requiredFieldError(value, l10n);
  if (empty != null) return empty;
  final problem = validateServerAddressInput(value);
  return problem == null ? null : serverAddressProblemText(problem, l10n);
}

String? _text(SignInFieldProblem? problem, AppLocalizations l10n) =>
    problem == null ? null : signInFieldProblemText(problem, l10n);
