import 'package:checks/checks.dart';
import 'package:conduit_core/auth/sign_in_fields.dart';
import 'package:test/test.dart';

void main() {
  test('a field that must be filled in', () {
    check(validateRequiredField('')).equals(SignInFieldProblem.empty);
    check(validateRequiredField('   ')).equals(SignInFieldProblem.empty);
    check(validateRequiredField('hello')).isNull();
  });
}
