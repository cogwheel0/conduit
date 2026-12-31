import 'package:checks/checks.dart';
import 'package:conduit/features/chat/views/shown_turns.dart';
import 'package:flutter_test/flutter_test.dart';

/// What the page shows at one moment: its rows, the one whose answer is being
/// written, and whether that was asked elsewhere.
typedef _News = (List<String> rows, String? running, bool elsewhere);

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
    elsewhere: news.$3,
    unfinished: unfinished || news.$2 != null,
    mode: mode,
    spoken: false,
  );

  setUp(() {
    turns = ShownTurns();
    show((_old, null, false));
    check(turns.rest).isTrue();
  });

  for (final (order, news) in <(String, List<_News>)>[
    ('at once', [(_new, 'a2', true)]),
    ('its rows first', [(_new, null, false), (_new, 'a2', true)]),
    // Before the core's word that it only follows it.
    ('its rows first, then the mark alone', [
      (_new, null, false),
      (_new, 'a2', false),
      (_new, 'a2', true),
    ]),
    ('its question first', [
      (['q1', 'a1', 'q2'], null, false),
      (_new, 'a2', true),
    ]),
    ('its answer before its question', [
      (['q1', 'a1', 'a2'], 'a2', true),
      (_new, 'a2', true),
    ]),
    ('that one runs first, on the old answer', [
      (_old, 'a1', true),
      (_new, 'a2', true),
    ]),
    ('twice', [
      (_new, 'a2', true),
      (_new, null, false),
      ([..._new, 'q3'], null, false),
      ([..._new, 'q3', 'a3'], 'a3', true),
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
    show((_new, 'a2', true));
    check(turns.rest).isTrue();
  });

  test('a page taken to the end goes along with an answer that is only then '
      'known to be written', () {
    show((_new, null, false));
    turns.goAlong();
    show((_new, 'a2', true));
    check(turns.rest).isFalse();
  });

  test('a page goes along with an answer written anew here', () {
    show((_old, 'a1', false));
    check(turns.rest).isFalse();
  });

  test('a page goes along with a question asked here', () {
    show((_new, 'a2', false), mode: ChatTimelineScrollMode.anchoringNewTurn);
    show((_new, 'a2', false));
    check(turns.rest).isFalse();
  });

  for (final known in [true, false]) {
    test('a page goes along with an answer that was running as the chat was '
        'opened, ${known ? 'known at once' : 'found out later'}', () {
      turns.reset();
      show((_old, known ? 'a1' : null, known), unfinished: true);
      show((_old, 'a1', true));
      check(turns.rest).isFalse();
    });
  }
}
