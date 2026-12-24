/// What is wrong with a sign-in field, for each app to word in its own
/// language.
enum SignInFieldProblem {
  empty,
  invalidEmail,

  /// Fewer than 3 characters.
  usernameTooShort,

  /// More than 20 characters.
  usernameTooLong,
  usernameInvalidCharacters,
}

final _email = RegExp(
  r'^[a-zA-Z0-9._%+-]+@([a-zA-Z0-9.-]+\.[a-zA-Z]{2,}|localhost)$',
  caseSensitive: false,
);
final _username = RegExp(r'^[a-zA-Z0-9_]+$');

/// What is wrong with [value] as a field that must be filled in, or null.
SignInFieldProblem? validateRequiredField(String value) =>
    value.trim().isEmpty ? SignInFieldProblem.empty : null;

/// What is wrong with [value] as an email address or a username, or null.
SignInFieldProblem? validateEmailOrUsername(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return SignInFieldProblem.empty;
  if (trimmed.contains('@')) {
    return _email.hasMatch(trimmed) ? null : SignInFieldProblem.invalidEmail;
  }
  if (value.length < 3) return SignInFieldProblem.usernameTooShort;
  if (value.length > 20) return SignInFieldProblem.usernameTooLong;
  return _username.hasMatch(value)
      ? null
      : SignInFieldProblem.usernameInvalidCharacters;
}
