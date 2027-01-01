import 'package:checks/checks.dart';
import 'package:conduit_core/features/notes/services/note_conflict_copy.dart';
import 'package:test/test.dart';

void main() {
  test('a copy that holds the text shown is named until it is deleted, and told '
      'of once the other text shows', () {
    final copy = NoteConflictCopy()
      ..named((id: null, fill: null, newest: 5))
      ..namedWhileWritten((id: 'c', fill: 6, newest: 6), apart: true);
    check((copy.holdsShown, copy.shown)).equals((true, false));
    copy.namedWhileWritten((id: 'c', fill: 6, newest: 6), apart: true);
    check(copy.holdsShown).isTrue();
    copy.namedWhileWritten((id: null, fill: null, newest: 6), apart: true);
    check(copy.holdsShown).isFalse();
    copy.named((id: 'c', fill: 6, newest: 6));
    check((copy.holdsShown, copy.shown)).equals((false, true));
    copy.told();
    check(copy.shown).isFalse();
  });

  test('a second copy that holds the text shown takes the place of the first one '
      'told of', () {
    final copy = NoteConflictCopy()
      ..named((id: null, fill: null, newest: 5))
      ..named((id: 'b', fill: 6, newest: 6));
    check((copy.holdsShown, copy.shown)).equals((false, true));
    for (var i = 0; i < 2; i++) {
      copy.namedWhileWritten((id: 'c', fill: 7, newest: 7), apart: true);
      check((copy.holdsShown, copy.shown)).equals((true, false));
    }
    copy.named((id: 'c', fill: 7, newest: 7));
    check((copy.id, copy.holdsShown, copy.shown)).equals(('c', false, true));
    copy
      ..namedWhileWritten((id: 'd', fill: 8, newest: 8), apart: true)
      ..namedWhileWritten((id: null, fill: null, newest: 8), apart: true);
    check((copy.holdsShown, copy.shown)).equals((false, false));
  });
}
