import 'package:checks/checks.dart';
import 'package:conduit_core/utils/first_failure.dart';
import 'package:test/test.dart';

void main() {
  test('a wait for several fails as the first of them that failed', () async {
    Future<int> fails(String why) => Future.error(FormatException(why));
    final one = Future.value(1);
    for (final (what, wait, why) in [
      ('the second', () => (one, fails('b')).wait.orFirstFailure, 'b'),
      ('both', () => (fails('a'), fails('b')).wait.orFirstFailure, 'a'),
      ('the third', () => (one, one, fails('c')).wait.orFirstFailure, 'c'),
    ]) {
      await check(because: what, wait()).throws<FormatException>(
        (it) => it.has((e) => e.message, 'message').equals(why),
      );
    }
    check(await (one, Future.value('two')).wait.orFirstFailure)
        .equals((1, 'two'));
  });
}
