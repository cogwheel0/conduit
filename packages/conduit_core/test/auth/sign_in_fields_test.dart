import 'package:checks/checks.dart';
import 'package:conduit_core/auth/sign_in_fields.dart';
import 'package:test/test.dart';

void main() {
  test('a field that must be filled in', () {
    check(validateRequiredField('')).equals(SignInFieldProblem.empty);
    check(validateRequiredField('   ')).equals(SignInFieldProblem.empty);
    check(validateRequiredField('hello')).isNull();
  });

  test('an email address or a username', () {
    final cases = <String, SignInFieldProblem?>{
      '': SignInFieldProblem.empty,
      '  ': SignInFieldProblem.empty,
      'user@example.com': null,
      ' user@mail.example.com ': null,
      'user@Localhost': null,
      'user@': SignInFieldProblem.invalidEmail,
      'user@example': SignInFieldProblem.invalidEmail,
      'abc': null,
      'user_123': null,
      'a' * 20: null,
      'ab': SignInFieldProblem.usernameTooShort,
      'a' * 21: SignInFieldProblem.usernameTooLong,
      'user name': SignInFieldProblem.usernameInvalidCharacters,
      'user.name': SignInFieldProblem.usernameInvalidCharacters,
    };
    for (final MapEntry(:key, :value) in cases.entries) {
      check(because: '"$key"', validateEmailOrUsername(key)).equals(value);
    }
  });
}
