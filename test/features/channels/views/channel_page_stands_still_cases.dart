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
    double from, {
    Completer<Map<String, dynamic>>? answer,
    bool isLong = false,
  }) async {
    final container = _appRigContainer(
      _ChannelApi(
        sendResponse: answer,
        messages: [
          for (var hour = 17; hour > (isLong ? -40 : -1); hour--)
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
    check(position.pixels).equals(from);
    final screen = tester.getRect(find.byType(ChannelPage));
    Map<String, double> places() => {
      for (var hour = 17; hour >= 0; hour--)
        if (find.byKey(ValueKey('m-$hour')).evaluate().isNotEmpty)
          if (tester.getRect(find.byKey(ValueKey('m-$hour'))) case final row
              when row.overlaps(screen))
            'm-$hour': row.top,
    };
    if (!isLong) check(places()).length.isGreaterThan(3);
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

  for (final (what, content) in [
    ('is deleted', null),
    ('gets shorter', 'Short now'),
  ]) {
    for (final (where, from, lines) in [
      ('at the very top', double.infinity, 4),
      ('further up', 500.0, 4),
      ('just above it', 100.0, 30),
      ('just above it', 100.0, 90),
    ]) {
      testWidgets('a message of $lines lines that $what moves nothing for '
          'somebody $where', (tester) async {
        await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
          final (container, position, places) = await opened(
            tester,
            0,
            isLong: lines > 4,
          );
          final messages = container.read(
            channelMessagesProvider('channel-1').notifier,
          );
          ChannelMessage long(String content) => ChannelMessage.fromJson(
            said('long', content, DateTime(2026, 11, 8, 17, 1)),
          );
          messages.prependMessage(long(List.filled(lines, 'Long').join('\n')));
          await tester.pumpAndSettle();
          final row = tester.getSize(find.byKey(const ValueKey('long')));
          position.jumpTo(from.isFinite ? row.height + from : 0);
          await tester.pumpAndSettle();
          if (!from.isFinite) {
            for (var n = 0; n < 5; n++) {
              position.jumpTo(position.maxScrollExtent);
              await tester.pumpAndSettle();
            }
          }
          check(places()).length.isGreaterThan(3);
          await atRest(
            tester,
            what,
            () => places()..remove('long'),
            () => content == null
                ? messages.removeMessage('long')
                : messages.updateMessage(long(content)),
          );
        });
      });
    }
  }

  for (final (what, lines, reacts) in [
    ('gets a reaction', 2, true),
    ('gets longer', 5, false),
    ('gets shorter', 1, false),
  ]) {
    for (final (where, by) in [
      ('is the lowest whole one', 0),
      ('stands above that', 1),
      ('stands below it', -1),
    ]) {
      testWidgets('a message that $what and $where leaves what is read', (
        tester,
      ) async {
        await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
          final (container, _, _) = await opened(tester, 540);
          Map<int, Rect> rows() => {
            for (var hour = 17; hour >= 0; hour--)
              if (find.byKey(ValueKey('m-$hour')).evaluate().isNotEmpty)
                hour: tester.getRect(find.byKey(ValueKey('m-$hour'))),
          };
          Future<void> changes(
            int hour,
            int lines, {
            bool reacts = false,
          }) async {
            final at = DateTime(2026, 11, 8, hour);
            container
                .read(channelMessagesProvider('channel-1').notifier)
                .updateMessage(
                  ChannelMessage.fromJson({
                    ...said(
                      'm-$hour',
                      List.filled(lines, 'Hour $hour').join('\n'),
                      at,
                    ),
                    if (reacts)
                      'reactions': [
                        {
                          'name': 'seedling',
                          'user_ids': ['u9'],
                          'count': 1,
                        },
                      ],
                  }),
                );
            for (var frame = 0; frame < 4; frame++) {
              await tester.pump(const Duration(milliseconds: 16));
            }
          }

          // Below this lies the message box.
          final list = find.descendant(
            of: find.byType(TimelineDayHeaders),
            matching: find.byType(ListView),
          );
          final padding = tester.widget<ListView>(list).padding! as EdgeInsets;
          final line = tester.getRect(list).bottom - padding.bottom;
          int lowestOf(Map<int, Rect> rows) =>
              rows.entries.firstWhere((row) => row.value.bottom <= line).key;
          final lowest = lowestOf(rows());
          final changed = lowest - by;
          await changes(changed, 2);
          final before = rows();
          check(lowestOf(before)).equals(lowest);
          await changes(changed, lines, reacts: reacts);
          final now = rows();
          final grew = now[changed]!.height - before[changed]!.height;
          check(grew.abs()).isGreaterThan(10);
          final screen = tester.getRect(find.byType(ChannelPage));
          for (final hour in before.keys.where(now.containsKey)) {
            final (was, isNow) = (before[hour]!, now[hour]!);
            if (!was.overlaps(screen)) continue;
            // What stands above a message that grew above the lowest whole one
            // goes up, what stands below one that did there goes down.
            final moved = switch (hour - changed) {
              < 0 when by > 0 => -grew,
              > 0 when by <= 0 => grew,
              _ => 0.0,
            };
            check(
              because: 'm-$hour, of m-$changed, lowest m-$lowest',
              by > 0 ? isNow.bottom - was.bottom : isNow.top - was.top,
            ).isCloseTo(moved, 0.01);
          }
        });
      });
    }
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

  for (final (what, by) in [('up', 1.0), ('down', -1.0)]) {
    for (final heldAt in [null, 9]) {
      testWidgets(
        'a page that runs on $what after a swipe goes on as messages come'
        '${heldAt == null ? '' : ', until a finger holds it'}',
        (tester) async {
          await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
            final (container, position, _) = await opened(
              tester,
              1200,
              isLong: true,
            );
            Map<Object, double> rows() => {
              for (final row in find.byType(StillListRow).evaluate())
                (row.widget as StillListRow).id: tester
                    .getRect(find.byWidget(row.widget))
                    .top,
            };
            void comes(int n) => container
                .read(channelMessagesProvider('channel-1').notifier)
                .prependMessage(
                  ChannelMessage.fromJson(
                    said('new-$n', 'New $n', DateTime(2026, 11, 8, 17, n)),
                  ),
                );

            await tester.fling(
              find.byType(TimelineDayHeaders),
              Offset(0, 100 * by),
              1500,
            );
            var before = rows();
            // A glide that is taken up again stands for a frame, in Flutter's own list, too.
            final steps = [double.infinity];
            double step() => steps.reversed.take(3).reduce(math.max);
            var ran = 0;
            for (var frame = 0; frame < 400; frame++) {
              // The last ones as it has almost come to rest.
              if (frame % 4 == 1 && (frame < 24 || step() < 2)) comes(frame);
              if (frame == heldAt) {
                final finger = await tester.startGesture(
                  tester.getCenter(find.byType(TimelineDayHeaders)),
                );
                addTearDown(finger.up);
              }
              await tester.pump(const Duration(milliseconds: 16));
              final now = rows();
              final id = before.keys.firstWhere(now.containsKey);
              final moved = (now[id]! - before[id]!) * by;
              final because = 'frame $frame, $moved after $steps';
              // It only gets slower, and never goes back.
              check(because: because, moved).isGreaterOrEqual(-0.01);
              check(because: because, moved).isLessOrEqual(step() + 0.5);
              if (heldAt != null && frame >= heldAt) {
                check(because: because, moved).isCloseTo(0, 0.01);
              }
              if (moved > 0) ran = frame;
              if (frame > 1) steps.add(moved);
              before = now;
              if (frame > ran + 12 && frame > 30) break;
            }
            check(position.isScrollingNotifier.value).equals(heldAt != null);
            check(ran).isGreaterThan(heldAt == null ? 24 : 6);
          });
        },
        variant: const TargetPlatformVariant({
          TargetPlatform.android,
          TargetPlatform.iOS,
        }),
      );
    }
  }

  for (final from in [0.0, 60.0, 300.0, 500.0, 700.0, 900.0, 2500.0]) {
    testWidgets('a message sent from $from points up stands whole at the end, '
        'also as the server answers', (tester) async {
      await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
        final answer = Completer<Map<String, dynamic>>();
        final (_, position, _) = await opened(
          tester,
          from,
          answer: answer,
          isLong: true,
        );
        final composer = find.byType(ModernChatInput).first;
        final send = tester.widget<ModernChatInput>(composer).onSendMessage;
        unawaited(Future.value(send('Mine')));
        Future<void> atTheEnd(String what) async {
          for (var frame = 0; frame < 20; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            final row = tester.getRect(find.text('Mine'));
            check(because: '$what, frame $frame', position.pixels).equals(0);
            check(
              because: '$what, frame $frame',
              row.bottom,
            ).isLessOrEqual(tester.getRect(composer).top);
          }
        }

        await atTheEnd('sent');
        answer.complete(said('stored', 'Mine', DateTime(2026, 11, 8, 17, 9)));
        await atTheEnd('answered');
      });
    });
  }

  for (final (where, by) in [('end', -1.0), ('top', 1.0)]) {
    testWidgets(
      'pulled past its $where, the page stays with the finger as a message comes',
      (tester) async {
        await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
          final (container, position, _) = await opened(tester, 0);
          if (by > 0) {
            for (var n = 0; n < 5; n++) {
              position.jumpTo(position.maxScrollExtent);
              await tester.pumpAndSettle();
            }
          }
          // How far it is pulled past that side.
          double pulled() => by > 0
              ? position.pixels - position.maxScrollExtent
              : position.minScrollExtent - position.pixels;
          final finger = await tester.startGesture(
            tester.getCenter(find.byType(TimelineDayHeaders)),
          );
          await finger.moveBy(Offset(0, 40 * by));
          await finger.moveBy(Offset(0, 80 * by));
          await tester.pump();
          final before = pulled();
          check(before).isGreaterThan(10);
          container
              .read(channelMessagesProvider('channel-1').notifier)
              .prependMessage(
                ChannelMessage.fromJson(
                  said('new', 'New', DateTime(2026, 11, 8, 17, 1)),
                ),
              );
          await tester.pump();
          check(pulled()).isCloseTo(before, 0.01);
          await finger.up();
          await tester.pumpAndSettle();
          check(pulled()).isCloseTo(0, 0.01);
        });
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }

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
