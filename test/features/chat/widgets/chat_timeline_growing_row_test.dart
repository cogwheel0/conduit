// A long answer comes in above the screen with its first blocks and gets the
// rest over the next frames. What is on screen stays under the finger, and the
// answer's last line is the first one seen.
import 'dart:math' show max, min;

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/answer_words.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_sliver_list.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/features/chat/widgets/held_line.dart';
import 'package:conduit/shared/widgets/markdown/renderer/chunked_block_column.dart';
import 'package:conduit_core/database/models/chat_transcript_window.dart';
import 'package:flutter/rendering.dart' show RenderObject, RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _lines = 100;

/// An answer of [_lines] short paragraphs, as the markdown renderer builds a
/// settled one.
Widget _shortLines([int lines = _lines]) => ChunkedBlockColumn(
  children: [
    for (var line = 1; line <= lines; line++)
      SizedBox(height: 62, child: Text('line $line')),
  ],
);

Widget _below() => Column(
  children: [
    for (var part = 0; part < 20; part++)
      SizedBox(height: 200, child: Text('below $part')),
  ],
);

/// A chat of [before] short messages, the answer, and a long message.
Future<ScrollPosition> _openAtEnd(WidgetTester tester, int before) => _openRows(
  tester,
  before + 2,
  (index) => index < before
      ? const SizedBox(height: 60)
      : index == before
      ? _shortLines()
      : _below(),
);

/// A chat of [count] messages drawn by [row], at its end, or as it opens at
/// [place].
Future<ScrollPosition> _openRows(
  WidgetTester tester,
  int count,
  Widget Function(int index) row, {
  ChatScrollAnchor? place,
  ChatTimelineViewportController? controller,
  String? pinned,
  bool restsAtEnd = false,
  bool settles = true,
  bool followLatest = false,
  ValueChanged<ChatTimelineViewportMetrics>? onMetrics,
  bool turnEnded = false,
  List<String>? messageIds,
  int ownerGeneration = 1,
  WordsAtTop? words,
}) async {
  tester.view
    ..physicalSize = const Size(411, 914)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final ids =
      messageIds ?? [for (var i = 0; i < count; i++) 'message-$i'];
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ChatTimelineViewport(
          controller: controller ?? ChatTimelineViewportController(),
          ownerGeneration: ownerGeneration,
          messageIds: ids,
          initialAnchor: place,
          initialWords: words,
          restsAtEnd: restsAtEnd,
          turnEnded: turnEnded,
          topContentInset: 60,
          bottomPadding: 80,
          horizontalPadding: 16,
          cacheExtent: 1200,
          physics: const AlwaysScrollableScrollPhysics(),
          pinnedUserMessageId: pinned,
          maintainVisibleAnchor: pinned == null && !followLatest,
          followLatest: followLatest,
          pinAutomatic: pinned != null,
          hideUntilSettled: false,
          onPointerDown: () {},
          onUserDragStart: () {},
          onUserDragEnd: () {},
          onMetricsChanged: onMetrics ?? (_) {},
          onPinEndSpaceChanged: (_) {},
          onTrailingRefresh: () async {},
          onNativeScrollToTop: () async {},
          rowBuilder: (_, index) => row(index),
        ),
      ),
    ),
  );
  if (settles) await tester.pumpAndSettle();
  final position = tester
      .state<ScrollableState>(find.byType(Scrollable))
      .position;
  if (place != null || !settles) return position;
  position.jumpTo(position.maxScrollExtent);
  await tester.pumpAndSettle();
  return position;
}

/// The texts on screen, from the top, with where each starts.
Map<String, double> _onScreen(WidgetTester tester) {
  final shown = <({String text, double top})>[];
  for (final element in find.byType(Text).evaluate()) {
    final box = element.renderObject! as RenderBox;
    final top = box.localToGlobal(Offset.zero).dy;
    if (top + box.size.height > 0 && top < 914) {
      shown.add((text: (element.widget as Text).data!, top: top));
    }
  }
  shown.sort((a, b) => a.top.compareTo(b.top));
  return {for (final text in shown) text.text: text.top};
}

/// Moves a finger down, a step a frame, until [there] is so of what is on
/// screen, and expects all of it to stay under the finger. [between] runs
/// before each step.
Future<void> _dragUntil(
  WidgetTester tester,
  ScrollPosition position,
  bool Function(Map<String, double> shown) there, {
  void Function(Map<String, double> shown)? between,
}) async {
  final finger = await tester.startGesture(const Offset(200, 300));
  await finger.moveBy(const Offset(0, 30));
  await tester.pump();

  var last = _onScreen(tester);
  while (!there(last)) {
    between?.call(last);
    final offset = position.pixels;
    await finger.moveBy(const Offset(0, 25));
    await tester.pump();
    final now = _onScreen(tester);
    final kept = now.keys.where(last.containsKey);
    check(
      because: 'at $offset, ${last.keys} then ${now.keys}',
      kept,
    ).isNotEmpty();
    for (final text in kept) {
      check(
        because: 'at $offset, $text',
        now[text]! - last[text]!,
      ).isCloseTo(25, 1);
    }
    last = now;
  }
  await finger.up();
  await tester.pumpAndSettle();
}

/// A row that says, as it comes, that its text is still being prepared.
class _Coming extends StatefulWidget {
  const _Coming({required this.child, this.hasText = true});

  final Widget child;
  final bool hasText;

  @override
  State<_Coming> createState() => _ComingState();
}

class _ComingState extends State<_Coming> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => AnswerComesNotification(
        context,
        hasText: widget.hasText,
      ).dispatch(context),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

Widget _short(int index) => SizedBox(height: 60, child: Text('short $index'));

void main() {
  // Up to 50 messages the list grows down from the oldest one; in a longer
  // chat it grows up and down from one in between.
  for (final before in [1, 48, 49, 60]) {
    testWidgets('a finger keeps what it moves, $before messages before', (
      tester,
    ) async {
      final position = await _openAtEnd(tester, before);
      await _dragUntil(
        tester,
        position,
        (shown) => shown.containsKey('line ${_lines - 5}'),
      );
    });
  }

  testWidgets('a finger keeps what it moves into an answer above the row the '
      'list grows from', (tester) async {
    final position = await _openRows(
      tester,
      63,
      (index) => index == 2 ? _shortLines() : _short(index),
    );
    await _dragUntil(
      tester,
      position,
      (shown) => shown.containsKey('line ${_lines - 25}'),
    );
  });

  // A row off screen, on the side of it that the list grows from, changes its
  // height under the finger: a picture that arrives, a section that folds.
  for (final (from, to) in [(200.0, 700.0), (700.0, 200.0)]) {
    final change = to > from ? 'grows' : 'shrinks';
    for (final above in [false, true]) {
      testWidgets(
        'a finger keeps what it moves while a row off screen $change, '
        '${above ? 'above' : 'below'} the row the list grows from',
        (tester) async {
          final height = ValueNotifier(from);
          addTearDown(height.dispose);
          final row = ValueListenableBuilder(
            valueListenable: height,
            builder: (_, height, _) => SizedBox(height: height),
          );
          // Of 80 rows the list grows from the 30th. From there up, the row
          // before the screen is under it, and from there down, over it.
          final at = above ? 28 : 40;
          final position = await _openRows(
            tester,
            80,
            (index) => index == at ? row : _short(index),
          );
          var changed = false;
          await _dragUntil(
            tester,
            position,
            (shown) => shown.containsKey('short ${above ? 2 : 34}'),
            between: (shown) {
              if (changed || !shown.containsKey('short ${above ? 10 : 50}')) {
                return;
              }
              // Its neighbour towards the screen isn't on it.
              check(shown.keys)
                  .not((it) => it.contains('short ${above ? 27 : 41}'));
              height.value = to;
              changed = true;
            },
          );
          check(changed).isTrue();
        },
      );
    }
  }

  // A very long answer stands as a few grey lines until it is prepared.
  testWidgets('a finger keeps what it moves while an answer it has pulled in '
      'gets its text', (tester) async {
    final prepared = ValueNotifier(false);
    addTearDown(prepared.dispose);
    final answer = ValueListenableBuilder(
      valueListenable: prepared,
      builder: (_, prepared, _) =>
          prepared ? _shortLines() : const SizedBox(height: 260),
    );
    final position = await _openRows(
      tester,
      4,
      (index) => index < 2
          ? _short(index)
          : index == 2
          ? answer
          : _below(),
    );
    await _dragUntil(
      tester,
      position,
      (shown) => shown.containsKey('line ${_lines - 5}'),
      between: (shown) {
        // Its lower half is on screen.
        if ((shown['below 0'] ?? 0) > 180) prepared.value = true;
      },
    );
  });

  // Its text comes over many frames: the finger can be gone long before.
  for (final count in [6, 80]) {
    testWidgets('what a finger left on screen stays while a very long answer '
        'above it gets its text, $count messages', (tester) async {
      final height = ValueNotifier(260.0);
      addTearDown(height.dispose);
      final at = count - 5;
      final answer = ValueListenableBuilder(
        valueListenable: height,
        builder: (_, height, _) => SizedBox(height: height),
      );
      await _openRows(
        tester,
        count,
        (index) => index == at
            ? answer
            : SizedBox(height: 500, child: Text('short $index')),
      );
      final finger = await tester.startGesture(const Offset(200, 300));
      for (var step = 0; step < 10; step++) {
        await finger.moveBy(const Offset(0, 40));
        await tester.pump();
      }
      final before = _onScreen(tester);
      for (var piece = 0; piece < 6; piece++) {
        if (piece == 3) await finger.up();
        height.value += 11000;
        await tester.pump();
        check(because: 'piece $piece', _onScreen(tester)).deepEquals(before);
      }
    });
  }

  for (final (what, lines, found) in [
    ('is found once it is', _lines, true),
    ('is given up where it has got shorter', 20, false),
  ]) {
    testWidgets('a place in an answer that isn\'t prepared yet $what', (
      tester,
    ) async {
      final text = ValueNotifier(0);
      addTearDown(text.dispose);
      late BuildContext answer;
      await _openRows(
        tester,
        3,
        (index) => index != 1
            ? SizedBox(height: 700, child: Text('short $index'))
            : _Coming(
                child: ValueListenableBuilder(
                  valueListenable: text,
                  builder: (context, lines, _) {
                    answer = context;
                    return lines == 0
                        ? const SizedBox(height: 260)
                        : ChunkedBlockColumn(
                            children: [
                              for (var line = 1; line <= lines; line++)
                                SizedBox(height: 62, child: Text('line $line')),
                            ],
                          );
                  },
                ),
              ),
        place: const ChatScrollAnchor(
          messageId: 'message-1',
          offsetWithinMessage: -62.0 * 40,
        ),
      );
      check(_onScreen(tester)).not((it) => it.containsKey('line 41'));

      text.value = lines;
      await tester.pumpAndSettle();
      AnswerWholeNotification(answer).dispatch(answer);
      if (found) {
        check(_onScreen(tester)['line 41']).equals(60);
        return;
      }
      final before = _onScreen(tester);
      check(before).containsKey('line 15');

      // Longer again: whoever reads there is not taken away.
      text.value = _lines;
      await tester.pumpAndSettle();
      check(_onScreen(tester)['line 15']).equals(before['line 15']);
    });
  }

  // An answer that was kept as one message is read as several.
  for (final moved in [false, true]) {
    testWidgets('a place in a later step of an answer whose first is prepared for long '
        '${moved ? 'is given up where the reader moves' : 'is found'}', (tester) async {
      final lines = ValueNotifier(4);
      addTearDown(lines.dispose);
      late BuildContext first;
      final list = ChatTimelineViewportController();
      final told = <(bool, double?)>[];
      await _openRows(
        tester,
        4,
        controller: list,
        onMetrics: (_) =>
            told.add((list.hasOpened, _onScreen(tester)['later 11'])),
        (index) => switch (index) {
          1 => _Coming(
            child: ValueListenableBuilder(
              valueListenable: lines,
              builder: (context, lines, _) {
                first = context;
                return _shortLines(lines);
              },
            ),
          ),
          2 => Column(
            children: [
              for (var line = 1; line <= 40; line++)
                SizedBox(height: 62, child: Text('later $line')),
            ],
          ),
          _ => SizedBox(height: 700, child: Text('short $index')),
        },
        place: const ChatScrollAnchor(
          messageId: 'message-1',
          offsetWithinMessage: -62.0 * 30,
          continuesIn: ['message-2'],
        ),
      );
      check(_onScreen(tester)['line 1']).equals(60);
      if (moved) {
        await tester.drag(find.byType(Scrollable), const Offset(0, 100));
        await tester.pumpAndSettle();
      }
      lines.value = 20;
      await tester.pumpAndSettle();
      final before = _onScreen(tester);
      told.clear();
      AnswerWholeNotification(first).dispatch(first);
      await tester.pumpAndSettle();
      if (moved) {
        check(_onScreen(tester)).deepEquals(before);
      } else {
        check(_onScreen(tester)['later 11']).equals(60);
        // The page follows the end again only from a place that is found.
        check([for (final (isFound, top) in told) if (isFound) top])
          ..isNotEmpty()
          ..every((it) => it.equals(60));
      }
    });
  }

  testWidgets('a chat opens within a second at a place many steps down', (
    tester,
  ) async {
    final list = ChatTimelineViewportController();
    const steps = 12;
    await _openRows(
      tester,
      steps + 2,
      (index) => index == 0
          ? _short(index)
          : SizedBox(
              height: index > steps ? 900 : 300,
              child: Text('step $index'),
            ),
      place: ChatScrollAnchor(
        messageId: 'message-1',
        offsetWithinMessage: -300.0 * (steps - 1) - 20,
        continuesIn: [for (var i = 2; i <= steps + 1; i++) 'message-$i'],
      ),
      controller: list,
      settles: false,
    );
    for (var frame = 0; frame < 59 && !list.hasOpened; frame++) {
      await tester.pump(const Duration(microseconds: 16667));
    }
    check(list.hasOpened).isTrue();
    check(_onScreen(tester)['step $steps']).isNotNull().isCloseTo(40, 1);
  });

  testWidgets('words that are there twice are found where the same ones follow, in their '
      'order', (tester) async {
    Future<List<RenderObject>> show(List<List<String>> rows) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Column(
            children: [
              for (final (i, row) in rows.indexed)
                Column(
                  key: ValueKey(i),
                  children: [
                    for (final words in row)
                      SizedBox(height: 40, child: Text(words)),
                  ],
                ),
            ],
          ),
        ),
      );
      return [
        for (var i = 0; i < rows.length; i++)
          tester.renderObject(find.byKey(ValueKey(i))),
      ];
    }

    final [written] = await show([
      ['rope', 'note', 'next'],
    ]);
    final at = (words: HeldLine.of(written, from: 0)!.apart, offset: 120.0);
    final rows = await show([
      ['note', 'next', 'rope'],
      ['rope'],
      ['note'],
      ['next'],
    ]);
    check(
      nearestMoveOf(at, [
        for (final (i, row) in rows.indexed)
          (row: row, top: const [0.0, 120.0, 160.0, 200.0][i]),
      ]),
    ).equals(0);
  });

  // The distance leads to the first step; what is found further on is laid out as far as
  // the first one no longer is from there.
  for (final step in [4, 6, 7]) {
    testWidgets('a chat opens at the words found in step $step, far from where the distance '
        'leads', (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: Align(child: Text('step $step', key: const ValueKey(0)))),
      );
      final words = HeldLine.of(
        tester.renderObject(find.byKey(const ValueKey(0))),
        from: 0,
      )!.apart;
      await _openRows(
        tester,
        30,
        (index) => index == 0
            ? _short(index)
            : SizedBox(height: 300, child: Text('step $index')),
        place: ChatScrollAnchor(
          messageId: 'message-1',
          offsetWithinMessage: -20,
          continuesIn: [for (var i = 2; i < 30; i++) 'message-$i'],
        ),
        words: (words: words, offset: -20),
      );
      check(_onScreen(tester)['step $step']).isNotNull().isCloseTo(40, 1);
    });
  }

  testWidgets('a chat left far up opens there after a longer one was at its end', (
    tester,
  ) async {
    await _openRows(
      tester,
      40,
      (index) => SizedBox(height: 700, child: Text('other $index')),
    );
    await _openRows(
      tester,
      30,
      (index) => SizedBox(height: 300, child: Text('row $index')),
      messageIds: [for (var i = 0; i < 30; i++) 'chat-$i'],
      place: const ChatScrollAnchor(messageId: 'chat-3', offsetWithinMessage: -20),
      ownerGeneration: 2,
    );
    check(_onScreen(tester)['row 3']).isNotNull().isCloseTo(40, 1);
  });

  testWidgets('a chat opens at a place many steps down once a step on the way has its '
      'text', (tester) async {
    const steps = 12;
    late BuildContext waited;
    await _openRows(
      tester,
      steps + 2,
      (index) => index == 0
          ? _short(index)
          : index == 5
          ? _Coming(
              hasText: false,
              child: Builder(
                builder: (context) {
                  waited = context;
                  return const SizedBox(height: 300, child: Text('step 5'));
                },
              ),
            )
          : SizedBox(height: index == 1 ? 6000 : 300, child: Text('step $index')),
      place: ChatScrollAnchor(
        messageId: 'message-1',
        offsetWithinMessage: -6000 - 300.0 * 5 - 20,
        continuesIn: [for (var i = 2; i <= steps + 1; i++) 'message-$i'],
      ),
      settles: false,
    );
    for (var frame = 0; frame < 30; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    check(_onScreen(tester)['step 5']).equals(60);
    AnswerComesNotification(waited).dispatch(waited);
    await tester.pump();
    AnswerWholeNotification(waited).dispatch(waited);
    await tester.pumpAndSettle();
    check(_onScreen(tester)['step 7']).isNotNull().isCloseTo(40, 1);
  });

  /// Whether the list still counts on blocks of some answer.
  bool blocksCome(WidgetTester tester) => tester
      .widgetList<ChatTimelineSliverList>(
        find.byType(ChatTimelineSliverList, skipOffstage: false),
      )
      .any((list) => list.blocksCome());

  testWidgets('an answer scrolled away in its first frames is no longer waited '
      'for, and is once it is there again', (tester) async {
    final position = await _openRows(
      tester,
      12,
      (index) => index == 11
          ? const _Coming(child: SizedBox(height: 900, child: Text('comes')))
          : SizedBox(height: 700, child: Text('short $index')),
    );
    check(blocksCome(tester)).isTrue();

    position.jumpTo(0);
    await tester.pumpAndSettle();
    check(find.text('comes', skipOffstage: false).evaluate()).isEmpty();
    check(blocksCome(tester)).isFalse();

    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    check(blocksCome(tester)).isTrue();
  });

  for (final (what, older, whole) in [
    (
      'the turn that comes after it',
      ['question', 'shortened'],
      ['question', 'shortened', 'next', 'last'],
    ),
    (
      'a new id for an answer that was still coming',
      ['question', 'shortened', 'first id'],
      ['question', 'shortened', 'other id', 'last'],
    ),
  ]) {
    testWidgets('a place in an answer that has been made shorter is given up with '
        '$what', (tester) async {
      final height = ValueNotifier(400.0);
      addTearDown(height.dispose);
      final list = ChatTimelineViewportController();
      Future<void> show(List<String> ids) => _openRows(
        tester,
        ids.length,
        (index) => switch (ids[index]) {
          'shortened' => ValueListenableBuilder(
            valueListenable: height,
            builder: (_, height, _) =>
                SizedBox(height: height, child: const Text('the answer')),
          ),
          'first id' => const _Coming(
            child: SizedBox(height: 700, child: Text('comes')),
          ),
          final id => SizedBox(height: 700, child: Text(id)),
        },
        messageIds: ids,
        place: const ChatScrollAnchor(
          messageId: 'shortened',
          offsetWithinMessage: -2000,
          lastMessageId: 'last',
        ),
        controller: list,
        turnEnded: true,
      );
      await show(older);
      await show(whole);
      final before = _onScreen(tester);
      height.value = 3000;
      await tester.pumpAndSettle();
      // What comes after the answer makes room.
      check(_onScreen(tester)).deepEquals({
        for (final text in ['question', 'the answer']) text: before[text]!,
      });
    });
  }

  testWidgets('a place that is waited for is given up with its message', (
    tester,
  ) async {
    final list = ChatTimelineViewportController();
    Future<void> show(String answer) => _openRows(
      tester,
      3,
      (index) => index == 1
          ? const _Coming(child: SizedBox(height: 260, child: Text('comes')))
          : SizedBox(height: 700, child: Text('short $index')),
      messageIds: ['question', answer, 'next'],
      place: const ChatScrollAnchor(
        messageId: 'answer',
        offsetWithinMessage: -2000,
      ),
      controller: list,
    );
    await show('answer');
    check(list.captureTopVisibleAnchor()?.messageId).equals('answer');
    await show('other answer');
    check(list.captureTopVisibleAnchor()?.messageId)
        .isNotNull()
        .not((it) => it.equals('answer'));
  });

  // Under a pinned question the place is its own.
  for (final frames in [0, 1, 2, 3, 30]) {
    testWidgets('a place in a message that comes $frames frames after an older '
        'copy of the chat is found', (tester) async {
      final list = ChatTimelineViewportController();
      Future<void> show(int count) => _openRows(
        tester,
        count,
        (index) => index == 3
            ? const SizedBox(height: 3000, child: Text('the answer'))
            : SizedBox(height: 400, child: Text('short $index')),
        place: const ChatScrollAnchor(
          messageId: 'message-2',
          offsetWithinMessage: 40,
          lastMessageId: 'message-3',
        ),
        controller: list,
        settles: false,
      );
      await show(2);
      for (var frame = 0; frame < frames; frame++) {
        await tester.pump();
      }
      await show(4);
      await tester.pumpAndSettle();
      check(_onScreen(tester)['short 2']).equals(100);
    });
  }

  for (final (what, place, line) in [
    ('at its end', null, 'line 600'),
    (
      'at a place in it',
      const ChatScrollAnchor(
        messageId: 'message-1',
        offsetWithinMessage: -62.0 * 40,
      ),
      'line 41',
    ),
  ]) {
    for (final comes in [true, false]) {
      testWidgets('an answer still prepared as its chat opens $what '
          '${comes ? 'is the first thing seen' : 'holds nothing back for good'}', (
        tester,
      ) async {
        bool isShown() =>
            tester
                .widget<Opacity>(
                  find.byKey(
                    const ValueKey<String>('sliver-transcript-visibility'),
                  ),
                )
                .opacity ==
            1;
        final hasText = ValueNotifier(false);
        addTearDown(hasText.dispose);
        late BuildContext answer;
        final told = <double>[];
        await _openRows(
          tester,
          2,
          onMetrics: (metrics) {
            if (!isShown()) told.add(metrics.distanceFromLatest);
          },
          (index) => index == 0
              ? _short(index)
              : _Coming(
                  hasText: false,
                  child: ValueListenableBuilder(
                    valueListenable: hasText,
                    builder: (context, hasText, _) {
                      answer = context;
                      return hasText
                          ? _shortLines(600)
                          : const SizedBox(height: 260);
                    },
                  ),
                ),
          place: place,
          // As the page has it once an answer's text is said to come.
          followLatest: place == null,
          settles: false,
        );
        for (var frame = 0; frame < 20; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        check(isShown()).isFalse();

        if (!comes) {
          await tester.pump(const Duration(seconds: 1));
          for (var frame = 0; frame < 3; frame++) {
            await tester.pump();
          }
          check(isShown()).isTrue();
          return;
        }
        hasText.value = true;
        AnswerComesNotification(answer).dispatch(answer);
        while (!isShown()) {
          await tester.pump();
        }
        check(because: 'a way down before the page', told).isEmpty();
        if (place == null) {
          // Not only once all of it is laid out.
          check(find.text('line 1').evaluate()).isEmpty();
        }
        final first = _onScreen(tester);
        check(first).containsKey(line);
        do {
          check(_onScreen(tester)).deepEquals(first);
          await tester.pump();
        } while (tester.binding.hasScheduledFrame);
        check(_onScreen(tester)).deepEquals(first);
      });
    }
  }

  for (final (what, copy) in <(String, List<String>)>[
    ('a line above them', ['new', for (var i = 0; i < 40; i++) 'word $i']),
    ('fewer lines above them', [for (var i = 8; i < 40; i++) 'word $i']),
    (
      'a line above them and another first one',
      [
        'new',
        for (var i = 0; i < 40; i++)
          if (i == 15) 'word 15, put otherwise' else 'word $i',
      ],
    ),
  ]) {
    testWidgets('the words on screen stay where a newer copy of their message '
        'has $what', (tester) async {
      final lines = ValueNotifier([for (var i = 0; i < 40; i++) 'word $i']);
      addTearDown(lines.dispose);
      await _openRows(
        tester,
        3,
        (index) => index != 1
            ? _short(index)
            : ValueListenableBuilder(
                valueListenable: lines,
                // Without keys: the new words are drawn in the old boxes.
                builder: (_, lines, _) => Column(
                  children: [
                    for (final line in lines)
                      SizedBox(height: 62, child: Text(line)),
                  ],
                ),
              ),
        place: const ChatScrollAnchor(
          messageId: 'message-1',
          offsetWithinMessage: -62.0 * 15,
        ),
      );
      final before = _onScreen(tester);
      check(before['word 16']).equals(122);

      lines.value = copy;
      for (var frame = 0; frame < 3; frame++) {
        await tester.pump();
        final now = _onScreen(tester);
        for (final word in ['word 16', 'word 20', 'word 25']) {
          check(because: '$word, frame $frame', now[word]).equals(before[word]);
        }
      }
    });
  }

  testWidgets('the last step of a finger counts though it lifts before a frame', (
    tester,
  ) async {
    final position = await _openRows(tester, 80, _short);
    final before = position.pixels;
    await tester.drag(find.byType(ChatTimelineViewport), const Offset(0, 200));
    await tester.pumpAndSettle();
    check(before - position.pixels).isGreaterThan(150);
  });

  testWidgets('a line that the screen\'s top cuts stays where what stands '
      'under it is drawn taller', (tester) async {
    final drawn = ValueNotifier(false);
    addTearDown(drawn.dispose);
    await _openRows(
      tester,
      3,
      (index) => index != 1
          ? _short(index)
          : ValueListenableBuilder(
              valueListenable: drawn,
              builder: (_, drawn, _) => Column(
                children: [
                  for (var i = 0; i < 40; i++)
                    if (i == 16)
                      drawn
                          ? const SizedBox(height: 180)
                          : const SizedBox(height: 62, child: Text('source'))
                    else
                      SizedBox(
                        height: 62,
                        child: Text('word $i', style: const TextStyle(height: 2)),
                      ),
                ],
              ),
            ),
      place: const ChatScrollAnchor(
        messageId: 'message-1',
        offsetWithinMessage: -62.0 * 15 - 10,
      ),
    );
    final before = _onScreen(tester);
    check(before['word 15']).equals(50);

    drawn.value = true;
    await tester.pump();

    final now = _onScreen(tester);
    check(now['word 15']).equals(50);
    check(now['word 17']).equals(before['word 17']! + 118);
  });

  testWidgets('words that are there twice are held at their own place', (
    tester,
  ) async {
    final above = ValueNotifier(0);
    addTearDown(above.dispose);
    await _openRows(
      tester,
      3,
      (index) => index != 1
          ? _short(index)
          : ValueListenableBuilder(
              valueListenable: above,
              builder: (_, above, _) => Column(
                children: [
                  for (var i = -above; i < 40; i++)
                    SizedBox(
                      height: 62,
                      // The 10th and the 15th line say the same.
                      child: Text('word ${i == 15 ? 10 : i}'),
                    ),
                ],
              ),
            ),
      place: const ChatScrollAnchor(
        messageId: 'message-1',
        offsetWithinMessage: -62.0 * 15,
      ),
    );
    final before = _onScreen(tester);
    check(before['word 10']).equals(60);

    above.value = 5;
    await tester.pump();

    check(_onScreen(tester)['word 16']).equals(before['word 16']);
  });

  // As a formula within a line, whose source is lower than its drawing.
  for (final (where, from, to, offset) in [
    ('above it', 14.0, 90.0, 900.0),
    // The top of the screen goes through that line.
    ('that the top of the screen cuts', 120.0, 300.0, 70.0),
  ]) {
    testWidgets('the lines on screen stay where one $where in the same '
        'paragraph gets taller', (tester) async {
      final height = ValueNotifier(from);
      addTearDown(height.dispose);
      await _openRows(
        tester,
        3,
        (index) => index != 1
            ? _short(index)
            : ValueListenableBuilder(
                valueListenable: height,
                builder: (_, height, _) => Text.rich(
                  TextSpan(
                    children: [
                      const TextSpan(text: 'So '),
                      WidgetSpan(
                        alignment: PlaceholderAlignment.middle,
                        child: SizedBox(width: 20, height: height),
                      ),
                      for (var i = 0; i < 1200; i++) TextSpan(text: ' word$i'),
                    ],
                  ),
                ),
              ),
        place: ChatScrollAnchor(
          messageId: 'message-1',
          offsetWithinMessage: -offset,
        ),
      );
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byWidgetPredicate(
          (widget) =>
              widget is RichText && widget.text.toPlainText().length > 900,
        ),
      );
      double topOf(TextPosition word) => paragraph
          .localToGlobal(paragraph.getOffsetForCaret(word, Rect.zero))
          .dy;
      final first = paragraph.localToGlobal(Offset.zero).dy;
      check(first).isCloseTo(60 - offset, .5);
      check(first + paragraph.size.height).isGreaterThan(914);
      final word = paragraph.getPositionForOffset(
        paragraph.globalToLocal(const Offset(120, 400)),
      );
      final before = topOf(word);

      height.value = to;
      await tester.pump();

      check(topOf(word)).isCloseTo(before, .5);
      check(paragraph.localToGlobal(Offset.zero).dy)
          .isCloseTo(first - (to - from), 20);
    });
  }

  // With Reduce Motion a new question goes to the top at once.
  for (final (where, last, pinned, go)
      in <
        (String, Widget, String?, void Function(ChatTimelineViewportController))
      >[
        (
          'to a message',
          _below(),
          null,
          (list) => list.jumpMessageToTop('message-2'),
        ),
        (
          'to a question that is pinned',
          const SizedBox(height: 200, child: Text('below')),
          'message-2',
          (list) => list.jumpMessageToTop('message-2'),
        ),
        (
          'to the latest',
          const SizedBox(height: 900, child: Text('below')),
          null,
          (list) => list.jumpToLatest(),
        ),
      ]) {
    testWidgets('a place still waited for is left for a jump $where', (
      tester,
    ) async {
      final prepared = ValueNotifier(false);
      addTearDown(prepared.dispose);
      final list = ChatTimelineViewportController();
      await _openRows(
        tester,
        3,
        (index) => switch (index) {
          0 => _short(0),
          1 => _Coming(
            child: ValueListenableBuilder(
              valueListenable: prepared,
              builder: (_, prepared, _) =>
                  prepared ? _shortLines() : const SizedBox(height: 260),
            ),
          ),
          _ => last,
        },
        place: const ChatScrollAnchor(
          messageId: 'message-1',
          offsetWithinMessage: -62.0 * 40,
        ),
        controller: list,
        pinned: pinned,
      );
      go(list);
      await tester.pumpAndSettle();
      final before = _onScreen(tester)
        ..removeWhere((text, _) => !text.startsWith('below'));
      check(before).isNotEmpty();

      prepared.value = true;
      await tester.pumpAndSettle();
      final now = _onScreen(tester);
      check({for (final text in before.keys) text: now[text]})
          .deepEquals(before);
    });
  }

  for (final to in [640.0, 60.0]) {
    testWidgets('at rest at the end, the last words stay while an app above them '
        '${to > 160 ? 'grows' : 'shrinks'}', (tester) async {
      final height = ValueNotifier(160.0);
      addTearDown(height.dispose);
      late BuildContext app;
      await _openRows(
        tester,
        24,
        (index) => index != 23
            ? _short(index)
            : Column(
                children: [
                  const Text('before it'),
                  ValueListenableBuilder(
                    valueListenable: height,
                    builder: (context, height, _) {
                      app = context;
                      return SizedBox(height: height, width: 300);
                    },
                  ),
                  const Text('the last words'),
                ],
              ),
        restsAtEnd: true,
      );
      final before = _onScreen(tester);

      ChatTimelineViewport.preserveMcpAppScrollPosition(app, to - 160);
      height.value = to;
      await tester.pump();

      final now = _onScreen(tester);
      check(now['the last words']).equals(before['the last words']);
      check(now['before it']).equals(before['before it']! - (to - 160));
    });
  }

  testWidgets('at rest at the end, what shows no words stays while an app above '
      'it in its row grows', (tester) async {
    final height = ValueNotifier(160.0);
    addTearDown(height.dispose);
    late BuildContext app;
    const picture = ValueKey('picture');
    await _openRows(
      tester,
      24,
      (index) => index != 23
          ? _short(index)
          : Column(
              children: [
                ValueListenableBuilder(
                  valueListenable: height,
                  builder: (context, height, _) {
                    app = context;
                    return SizedBox(height: height, width: 300);
                  },
                ),
                const SizedBox(key: picture, height: 1200, width: 300),
              ],
            ),
      restsAtEnd: true,
    );
    final before = tester.getRect(find.byKey(picture));
    check(before.top).isLessThan(60);

    ChatTimelineViewport.preserveMcpAppScrollPosition(app, 480);
    height.value = 640;
    await tester.pump();
    check(tester.getRect(find.byKey(picture))).equals(before);
  });

  for (final (what, before) in [('', 1), (' that begins above it', 24)]) {
    testWidgets('at rest at the end, the last line stays while a formula in its '
        'paragraph$what changes its height', (tester) async {
      final height = ValueNotifier(20.0);
      addTearDown(height.dispose);
      const formula = ValueKey('formula');
      await _openRows(
        tester,
        2,
        (index) => index == 0
            ? _below()
            : Text.rich(
                TextSpan(
                  children: [
                    TextSpan(text: 'a line\n' * before),
                    WidgetSpan(
                      child: ValueListenableBuilder(
                        valueListenable: height,
                        builder: (_, height, _) => SizedBox(
                          key: formula,
                          height: height,
                          width: 40,
                        ),
                      ),
                    ),
                    const TextSpan(text: '\nmore\nthe last words'),
                  ],
                  style: const TextStyle(fontSize: 40, height: 1.5),
                ),
              ),
        restsAtEnd: true,
      );
      double lastLine() => tester.getBottomLeft(find.byType(RichText).last).dy;
      final end = lastLine();
      check(tester.getTopLeft(find.byKey(formula)).dy).isGreaterThan(60);

      height.value = 160;
      await tester.pump();
      check(tester.getSize(find.byKey(formula)).height).equals(160);
      check(lastLine()).equals(end);
    });
  }

  // As a chat opens at the end of a very long answer: its blocks come in above
  // over the next frames.
  for (final (what, frames, moves) in <(String, int, List<double>)>[
    ('before the first of them', 0, [30, 25, 25, 25, 25, 25, 25, 25]),
    ('between two of them', 2, [30, 25, 25, 25, 25, 25, 25, 25]),
    ('at once with a fling', 1, [90, 160, 160]),
    ('down on it at first', 1, [0, 0, 30, 25, 25, 25]),
  ]) {
    testWidgets('an answer whose blocks come in above stays under a finger that '
        'comes $what', (tester) async {
      final text = ValueNotifier(false);
      addTearDown(text.dispose);
      late BuildContext answer;
      final position = await _openRows(
        tester,
        2,
        (index) => index == 0
            ? _short(0)
            : _Coming(
                hasText: false,
                child: ValueListenableBuilder(
                  valueListenable: text,
                  builder: (context, hasText, _) {
                    answer = context;
                    return hasText
                        ? _shortLines(1500)
                        : const SizedBox(height: 260);
                  },
                ),
              ),
        restsAtEnd: true,
      );
      text.value = true;
      AnswerComesNotification(answer).dispatch(answer);
      while (_onScreen(tester)['line 1500'] == null ||
          tester
                  .widget<Opacity>(
                    find.byKey(
                      const ValueKey<String>('sliver-transcript-visibility'),
                    ),
                  )
                  .opacity ==
              0) {
        await tester.pump();
      }
      for (var frame = 0; frame < frames; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      check(find.text('line 1').evaluate()).isEmpty();

      var last = _onScreen(tester);
      void movedBy(double most) {
        final now = _onScreen(tester);
        final kept = now.keys.where(last.containsKey);
        check(because: '${last.keys} then ${now.keys}', kept).isNotEmpty();
        final moved = {for (final line in kept) now[line]! - last[line]!};
        check(moved.reduce(max) - moved.reduce(min)).isLessThan(0.5);
        check(because: 'the page moved', moved.first)
          ..isGreaterOrEqual(-0.5)
          ..isLessOrEqual(most);
        last = now;
      }

      final finger = await tester.startGesture(const Offset(200, 300));
      for (final by in moves) {
        await finger.moveBy(Offset(0, by));
        await tester.pump(const Duration(milliseconds: 16));
        movedBy(by + 0.5);
      }
      await finger.up();
      for (var frame = 0; frame < 25; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        movedBy(300);
      }
      check(because: 'all blocks came', position.extentBefore + position.extentAfter)
          .isGreaterThan(1400 * 62);
    });
  }

  testWidgets('a fling passes from below into the last line and goes on', (
    tester,
  ) async {
    final position = await _openAtEnd(tester, 1);
    position.jumpTo(position.pixels - 1700);
    await tester.pump();
    await tester.fling(
      find.byType(ChatTimelineViewport),
      const Offset(0, 100),
      4000,
      warnIfMissed: false,
    );

    var last = _onScreen(tester);
    while (!last.containsKey('line ${_lines - 5}')) {
      await tester.pump(const Duration(milliseconds: 16));
      final now = _onScreen(tester);
      final kept = now.keys.where(last.containsKey);
      check(because: '${last.keys} then ${now.keys}', kept).isNotEmpty();
      final moved = now[kept.first]! - last[kept.first]!;
      check(moved).isGreaterThan(0);
      check(moved).isLessThan(70);
      last = now;
    }
    check(position.isScrollingNotifier.value).isTrue();
    await tester.pumpAndSettle();
  });

  // An answer that is read late is put between what is above the screen and the
  // question after it, whole and several screens high.
  for (final (what, pinned, follows, up) in [
    ('a question at the top', true, false, 0.0),
    ('a question on its way to the top', true, false, 0.0),
    ('a page that goes along with an answer', false, true, 0.0),
    ('a page at rest at its end', false, false, 0.0),
    ('a reader further up', false, false, 500.0),
  ]) {
    testWidgets('$what stays in every frame as a long answer comes in above', (
      tester,
    ) async {
      final ids = [
        for (var i = 0; i < 8; i++) 'message-$i',
        'question',
        'answer',
      ];
      Future<List<double?>> tops({required bool comes}) async {
        final list = ChatTimelineViewportController();
        Future<void> show(
          List<String> ids, {
          required bool settles,
          bool asked = true,
        }) =>
            _openRows(
              tester,
              ids.length,
              (index) => switch (ids[index]) {
                'question' => const SizedBox(
                  height: 60,
                  child: Text('question'),
                ),
                // Short, the question has a way to go.
                'answer' => _shortLines(what.contains('way') ? 4 : 24),
                'late' => _below(),
                _ => const SizedBox(height: 200),
              },
              controller: list,
              messageIds: ids,
              pinned: pinned && asked ? 'question' : null,
              followLatest: follows || !asked,
              restsAtEnd: !pinned && !follows && up == 0,
              settles: settles,
            );
        await tester.pumpWidget(const SizedBox());
        await show(ids, settles: true, asked: !what.contains('way'));
        if (pinned) {
          await show(ids, settles: false);
          list.animateMessageToTop(
            'question',
            duration: const Duration(milliseconds: 400),
          );
          if (!what.contains('way')) await tester.pumpAndSettle();
        } else if (up > 0) {
          await tester.timedDrag(
            find.byType(ChatTimelineViewport),
            Offset(0, up),
            const Duration(seconds: 1),
          );
          await tester.pumpAndSettle();
        }
        final tops = <double?>[];
        for (var frame = 0; frame < 60; frame++) {
          if (frame == 6 && comes) {
            await show([...ids.take(8), 'late', ...ids.skip(8)], settles: false);
          }
          await tester.pump(const Duration(milliseconds: 16));
          final shown = _onScreen(tester);
          tops.add(shown[pinned ? 'question' : 'line 15']);
        }
        return tops;
      }

      final before = await tops(comes: false);
      check(before.last).isNotNull();
      if (what.contains('way')) check(before.first).not((it) => it.equals(before.last));
      final now = await tops(comes: true);
      for (final (frame, top) in now.indexed) {
        check(because: 'frame $frame', top).isNotNull()
            .isCloseTo(before[frame]!, .5);
      }
    });
  }
}
