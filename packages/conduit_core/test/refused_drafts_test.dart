import 'package:checks/checks.dart';
import 'package:conduit_core/providers/refused_drafts.dart';
import 'package:test/test.dart';

void main() {
  test('a new key is a thing\'s own until that is refused, then another\'s', () {
    final drafts = RefusedDrafts<String, String>();
    final renamed = drafts.ask('work', becomes: 'job');
    drafts.ask('job');
    check(renamed('older')).isFalse();
    check(drafts['work']).isNull();

    check(drafts.ask('work', becomes: 'job')('typed')).isTrue();
    drafts.ask('job');
    check(drafts['work']).equals('typed');
    check(drafts['job']).isNull();
  });
}
