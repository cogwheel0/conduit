import 'package:checks/checks.dart';
import 'package:conduit/features/chat/views/shown_turns.dart';
import 'package:flutter_test/flutter_test.dart';

/// What the page shows at one moment: its rows, the one whose answer is being
/// written, and whether that was begun here.
typedef _News = (List<String> rows, String? running, bool askedHere);

const _old = ['q1', 'a1'];
const _new = ['q1', 'a1', 'q2', 'a2'];

void main() {
  late ShownTurns turns;
  void show(
    _News news, {
    bool unfinished = false,
    ChatTimelineScrollMode mode = ChatTimelineScrollMode.followingLatest,
  }) => turns.show(
    news.$1,
    running: news.$2,
    askedHere: news.$3,
    unfinished: unfinished || news.$2 != null,
    mode: mode,
  );

  setUp(() {
    turns = ShownTurns();
    show((_old, null, false));
    check(turns.rest).isTrue();
  });

  for (final (order, news) in <(String, List<_News>)>[
    ('at once', [(_new, 'a2', false)]),
    ('its rows first', [(_new, null, false), (_new, 'a2', false)]),
    ('its question first', [
      (['q1', 'a1', 'q2'], null, false),
      (_new, 'a2', false),
    ]),
    ('its answer before its question', [
      (['q1', 'a1', 'a2'], 'a2', false),
      (_new, 'a2', false),
    ]),
    ('that one runs first, on the old answer', [
      (_old, 'a1', false),
      (_new, 'a2', false),
    ]),
    ('twice', [
      (_new, 'a2', false),
      (_new, null, false),
      ([..._new, 'q3'], null, false),
      ([..._new, 'q3', 'a3'], 'a3', false),
    ]),
  ]) {
    test('a page at rest stays with a turn from elsewhere, its news coming '
        '$order', () {
      for (final piece in news) {
        show(piece);
        check(because: '$piece', turns.rest).isTrue();
      }
      turns.goAlong();
      show(news.last);
      check(because: 'taken to the end', turns.rest).isFalse();
    });
  }

  test('a page that was taken to the end before the turn came rests', () {
    turns.goAlong();
    show((_new, null, false));
    show((_new, 'a2', false));
    check(turns.rest).isTrue();
  });

  test('a page taken to the end goes along with an answer that is only then '
      'known to be written', () {
    show((_new, null, false));
    turns.goAlong();
    show((_new, 'a2', false));
    check(turns.rest).isFalse();
  });

  test('a page that is scrolled up as a finished turn comes rests again at the '
      'end', () {
    show((_new, null, false), mode: ChatTimelineScrollMode.freeScrolling);
    turns.goAlong();
    show(([..._new, 'q3', 'a3'], 'a3', false));
    check(turns.rest).isTrue();
  });

  test('a page shows a turn begun here that comes finished, and rests', () {
    show((['q1', 'a1', 'q2'], null, false));
    show((_new, null, true));
    check(because: 'it comes', turns.rest).isFalse();
    show(([..._new, 'q3', 'a3'], 'a3', false));
    check(because: 'the next one', turns.rest).isTrue();
  });

  for (final (what, rows, running) in [
    ('written on in its row', _old, 'a1'),
    ('in place of the old one', ['q1', 'a1b'], 'a1b'),
    // While it is prepared, the old one is still in the list.
    ('under the old one', ['q1', 'a1', 'a1b'], 'a1b'),
    ('to a question asked here', _new, 'a2'),
  ]) {
    test('a page goes along with an answer begun here, $what', () {
      show((rows, null, false));
      show((rows, running, true));
      check(turns.rest).isFalse();
      show((rows, running, false));
      check(because: 'once along', turns.rest).isFalse();
    });
  }

  for (final known in [true, false]) {
    test('a page goes along with an answer that was running as the chat was '
        'opened, ${known ? 'known at once' : 'found out later'}', () {
      turns.reset();
      show((_old, known ? 'a1' : null, false), unfinished: true);
      show((_old, 'a1', false));
      check(turns.rest).isFalse();
    });
  }
}
