part of 'chat_page_answer_end_test.dart';

/// What was pressed to see another version of an answer stays where it is.
void _otherVersions() {
  group('another version of an answer', () {
    final long = '${_answer(60)}\n\nmarkLongx';
    final short = '${_answer(9)}\n\nmarkShortx';
    final counter = find.textContaining(RegExp(r'^\d/2$')).hitTestable();

    List<ChatMessage> chat(ChatMessage answer, {required bool last}) => [
      for (final (id, role, content) in [
        ('q0', 'user', 'markAskedx tides?'),
        ('a0', 'assistant', _answer(9)),
        ('q1', 'user', 'markAgainx and tomorrow?'),
      ])
        ChatMessage(
          id: id,
          role: role,
          content: content,
          timestamp: DateTime.utc(2026, 7, 13),
        ),
      answer,
      if (!last)
        for (final (id, role, content) in [
          ('q2', 'user', 'markThenx and then?'),
          ('a2', 'assistant', _answer(9)),
        ])
          ChatMessage(
            id: id,
            role: role,
            content: content,
            timestamp: DateTime.utc(2026, 7, 13),
          ),
    ];

    ChatMessage answer(String shown, String other, {bool compared = false}) =>
        ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: shown,
          timestamp: DateTime.utc(2026, 7, 13),
          model: 'alpha',
          metadata: compared ? const {'modelIdx': 0} : null,
          versions: [
            ChatMessageVersion(
              id: 'a1-other',
              content: other,
              timestamp: DateTime.utc(2026, 7, 12),
              model: compared ? 'beta' : 'alpha',
              modelIdx: compared ? 1 : null,
            ),
          ],
        );

    /// Scrolls by finger until [there] is about in the middle.
    Future<void> goTo(WidgetTester tester, Finder there, double way) async {
      final list = tester.getCenter(find.byType(ChatTimelineViewport));
      for (var i = 0; i < 60; i++) {
        if (there.evaluate().isNotEmpty) {
          final y = tester.getCenter(there.first).dy;
          if (y > 200 && y < 600) return;
        }
        await tester.timedDragFrom(
          list,
          Offset(0, way),
          const Duration(milliseconds: 160),
        );
        await _settle(tester);
      }
      fail('not reached');
    }

    for (final last in [true, false]) {
      for (final (what, shown, other, mark) in [
        ('a longer', short, long, 'markLongx'),
        ('a shorter', long, short, 'markShortx'),
      ]) {
        testWidgets('$what, ${last ? 'the chat at its end' : 'in the middle of '
            'a chat'}: its end shows, over the arrows where they were', (
          tester,
        ) async {
          final (:app, :close) = await _open(tester, realCore: true);
          try {
            app
                .read(activeConversationProvider.notifier)
                .set(
                  _chat('read').copyWith(
                    messages: chat(answer(shown, other), last: last),
                  ),
                );
            await _settle(tester);
            if (!last) await goTo(tester, counter, 150);
            final arrows = tester.getCenter(counter).dy;

            for (final (label, end) in [
              (AppLocalizationsEn().previousLabel, mark),
              (
                AppLocalizationsEn().nextLabel,
                mark == 'markLongx' ? 'markShortx' : 'markLongx',
              ),
            ]) {
              final before = tester.widget<Text>(counter).data;
              await tester.tap(find.bySemanticsLabel(label).hitTestable());
              for (var frame = 0; frame < 30; frame++) {
                await tester.pump(const Duration(milliseconds: 16));
                final because = '$label, frame $frame';
                check(
                  because: because,
                  tester.widget<Text>(counter).data,
                ).not((it) => it.equals(before));
                check(
                  because: because,
                  tester.getCenter(counter).dy,
                ).isCloseTo(arrows, 0.5);
                check(because: because, _lines(tester)).containsKey(end);
              }
            }
          } finally {
            await close();
          }
        });
      }
    }

    testWidgets('of a comparison: its beginning shows, under the tabs where '
        'they were', (tester) async {
      final (:app, :close) = await _open(tester, realCore: true);
      try {
        app
            .read(activeConversationProvider.notifier)
            .set(
              _chat('read').copyWith(
                messages: chat(answer(short, long, compared: true), last: true),
              ),
            );
        await _settle(tester);
        final tabs = find.byType(ChatComparisonTabs);
        await goTo(tester, tabs.hitTestable(), 150);
        final before = tester.getRect(tabs);
        await tester.tap(
          find.descendant(of: tabs, matching: find.textContaining('beta')),
        );
        for (var frame = 0; frame < 30; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'frame $frame', tester.getRect(tabs)).equals(before);
          check(because: 'frame $frame', _lines(tester)).containsKey('mark0x');
        }
      } finally {
        await close();
      }
    });
  });
}
