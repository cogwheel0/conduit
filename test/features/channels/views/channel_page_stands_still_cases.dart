part of 'channel_page_test.dart';

/// What somebody reads in a channel stays where it is as others type and write.
void _standsStill() {
  Map<String, Object?> said(String id, String content, DateTime at) => {
    ..._messageJson(content),
    'id': id,
    'created_at': at.microsecondsSinceEpoch * 1000,
  };

  /// The page [from] points above its end, and where each of its messages stands.
  Future<(ProviderContainer, ScrollPosition, Map<String, double> Function())>
  opened(
    WidgetTester tester,
    double from, [
    Completer<Map<String, dynamic>>? answer,
  ]) async {
    final container = _appRigContainer(
      _ChannelApi(
        sendResponse: answer,
        messages: [
          for (var hour = 17; hour > (answer == null ? -1 : -40); hour--)
            said(
              'm-$hour',
              List.filled(1 + hour % 4, 'Hour $hour').join('\n'),
              DateTime(2026, 11, 8, hour),
            ),
        ],
      ),
    );
    addTearDown(container.dispose);
    await _pumpChannelPage(tester, container);
    await tester.pumpAndSettle();
    final list = find.descendant(
      of: find.byType(TimelineDayHeaders),
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(list.first).position;
    position.jumpTo(from);
    await tester.pumpAndSettle();
    final screen = tester.getRect(find.byType(ChannelPage));
    Map<String, double> places() => {
      for (var hour = 17; hour >= 0; hour--)
        if (find.byKey(ValueKey('m-$hour')).evaluate().isNotEmpty)
          if (tester.getRect(find.byKey(ValueKey('m-$hour'))) case final row
              when row.overlaps(screen))
            'm-$hour': row.top,
    };
    if (answer == null) check(places()).length.isGreaterThan(3);
    return (container, position, places);
  }

  Future<void> atRest(
    WidgetTester tester,
    String what,
    Map<String, double> Function() places,
    void Function() happens,
  ) async {
    final before = places();
    happens();
    for (var frame = 0; frame < 6; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      final now = places();
      check(because: '$what, frame $frame', {
        for (final row in before.keys) row: now[row],
      }).deepEquals(before);
    }
  }

  for (final from in [0.0, 60.0, 500.0]) {
    testWidgets('no message moves as somebody types, $from points up', (
      tester,
    ) async {
      await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
        final (container, _, places) = await opened(tester, from);
        final typing = container.read(channelTypingUsersProvider.notifier);
        final line = find.text(AppLocalizationsEn().channelTypingOne('Robin'));
        await atRest(
          tester,
          'begins',
          places,
          () => typing.setTyping('u9', 'Robin'),
        );
        check(
          tester.getRect(line).bottom,
        ).isLessOrEqual(tester.getRect(find.byType(ModernChatInput).first).top);
        await atRest(tester, 'ends', places, typing.clear);
        check(line.evaluate()).isEmpty();
      });
    });
  }

  for (final (what, from, lines, held) in [
    ('a message', 60.0, 3, false),
    ('a message', 500.0, 3, false),
    ('a message', 500.0, 3, true),
    ('a message longer than the page', 500.0, 90, false),
  ]) {
    testWidgets('$what that comes moves nothing for somebody $from points up'
        '${held ? ', with a finger on the page' : ''}', (tester) async {
      await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
        final (container, _, places) = await opened(tester, from);
        if (held) {
          final finger = await tester.startGesture(
            tester.getCenter(find.byType(TimelineDayHeaders)),
          );
          await finger.moveBy(const Offset(0, 40));
          await tester.pump();
          addTearDown(finger.up);
        }
        for (var n = 1; n < 3; n++) {
          await atRest(tester, 'message $n', places, () {
            container
                .read(channelMessagesProvider('channel-1').notifier)
                .prependMessage(
                  ChannelMessage.fromJson(
                    said(
                      'new-$n',
                      List.filled(lines, 'New $n').join('\n'),
                      DateTime(2026, 11, 8, 17, n),
                    ),
                  ),
                );
          });
        }
      });
    });
  }

  testWidgets('at the end the page goes along with a message that comes', (
    tester,
  ) async {
    await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
      final (container, position, _) = await opened(tester, 0);
      container
          .read(channelMessagesProvider('channel-1').notifier)
          .prependMessage(
            ChannelMessage.fromJson(
              said('new', 'New\nhere', DateTime(2026, 11, 8, 17, 1)),
            ),
          );
      await tester.pumpAndSettle();
      check(position.pixels).equals(0);
      check(tester.getRect(find.byKey(const ValueKey('new'))).bottom)
          .isLessThan(tester.getRect(find.byType(ModernChatInput).first).top);
    });
  });

  for (final from in [0.0, 60.0, 300.0, 500.0, 700.0, 900.0, 2500.0]) {
    testWidgets('a message sent from $from points up stands whole at the end, '
        'also as the server answers', (tester) async {
      await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
        final answer = Completer<Map<String, dynamic>>();
        final (_, position, _) = await opened(tester, from, answer);
        final composer = find.byType(ModernChatInput).first;
        final send = tester.widget<ModernChatInput>(composer).onSendMessage;
        unawaited(Future.value(send('Mine')));
        Future<void> atTheEnd(String what) async {
          for (var frame = 0; frame < 20; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            final row = tester.getRect(find.text('Mine'));
            check(because: '$what, frame $frame', position.pixels).equals(0);
            check(because: '$what, frame $frame', row.bottom)
                .isLessOrEqual(tester.getRect(composer).top);
          }
        }

        await atTheEnd('sent');
        answer.complete(said('stored', 'Mine', DateTime(2026, 11, 8, 17, 9)));
        await atTheEnd('answered');
      });
    });
  }

  testWidgets(
    'pulled past its end, the page stays with the finger as a message comes',
    (tester) async {
      await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
        final (container, position, _) = await opened(tester, 0);
        final finger = await tester.startGesture(
          tester.getCenter(find.byType(TimelineDayHeaders)),
        );
        await finger.moveBy(const Offset(0, -40));
        await finger.moveBy(const Offset(0, -80));
        await tester.pump();
        final pulled = position.pixels;
        check(pulled).isLessThan(-10);
        container
            .read(channelMessagesProvider('channel-1').notifier)
            .prependMessage(
              ChannelMessage.fromJson(
                said('new', 'New', DateTime(2026, 11, 8, 17, 1)),
              ),
            );
        await tester.pump();
        check(position.pixels).equals(pulled);
        await finger.up();
        await tester.pumpAndSettle();
        check(position.pixels).equals(0);
      });
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('channel previews exclude the composer as its height changes', (
    tester,
  ) async {
    final api = _ChannelApi(messages: [_messageJson('A folded paper sketch.')]);
    final container = _appRigContainer(api);
    addTearDown(container.dispose);
    await _pumpChannelPage(tester, container);
    await tester.pumpAndSettle();
    final composer = find.byType(ModernChatInput).first;
    for (final lines in [1, 7]) {
      await tester.enterText(
        find
            .descendant(of: composer, matching: find.byType(EditableText))
            .first,
        List.filled(lines, 'Fold the next corner.').join('\n'),
      );
      await tester.pumpAndSettle();
      final visible = NativeContextMenuViewport.boundsOf(
        tester.element(find.byType(ConduitContextMenu).first),
      );
      expect(visible, isNotNull);
      expect(visible!.bottom, closeTo(tester.getRect(composer).top, 0.01));
      expect(visible.height, greaterThan(0));
    }
  });
}
