part of 'hermes_rooms_widget_test.dart';

/// Writing and sending in the live room that [pumpRoom] shows.
void _roomSendingTests(
  Future<void> Function(WidgetTester tester) pumpRoom,
  _FakeRoom Function() room,
  Future<void> Function(WidgetTester tester) unmount,
) {
  testWidgets('completes @mentions and sends', (tester) async {
    await pumpRoom(tester);

    final field = find.byKey(const ValueKey('hermes-room-composer'));
    await tester.enterText(field, 'Hi @sc');
    await tester.pump();
    expect(
      find.byKey(const ValueKey('hermes-room-mention-scout')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('hermes-room-mention-scout')));
    await tester.pump();
    expect(find.text('Hi @scout '), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('hermes-room-send')));
    await tester.pump();
    check(room().sent).deepEquals(['Hi @scout']);
    expect(find.text('Hi @scout '), findsNothing);

    await unmount(tester);
  });

  testWidgets('a message stands in the room at the press, and the next can be '
      'sent meanwhile', (tester) async {
    await pumpRoom(tester);
    room().sendGate = Completer<void>();
    final field = find.byKey(const ValueKey('hermes-room-composer'));
    for (final text in ['First', 'Second']) {
      await tester.enterText(field, text);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-room-send')));
      await tester.pump();
      check(
        tester
            .widget<EditableText>(
              find.descendant(of: field, matching: find.byType(EditableText)),
            )
            .controller
            .text,
      ).equals('');
    }
    check(room().sent).deepEquals(['First', 'Second']);

    final unsent = [
      for (final text in room().sent)
        HermesRoomUnsent(
          send: HermesRoomSend(text: text),
          at: DateTime(2026),
        ),
    ];
    room().show(room().view.copyWith(unsent: unsent));
    await tester.pump();
    expect(find.text('First'), findsOneWidget);
    expect(find.text('Second'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    await unmount(tester);
  });

  testWidgets("a message that wasn't sent says why, and goes again", (
    tester,
  ) async {
    await pumpRoom(tester);
    final failed = HermesRoomUnsent(
      send: HermesRoomSend(text: 'Ship it'),
      at: DateTime(2026),
      state: HermesRoomSendState.failed,
      reason: 'The room is full.',
    );
    room().show(room().view.copyWith(unsent: [failed]));
    await tester.pump();
    expect(find.text('Not sent · The room is full.'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    check(room().again).deepEquals([failed.id]);
    await unmount(tester);
  });
}
