part of 'hermes_rooms_widget_test.dart';

/// The room's sheet, over the page that [pumpRoom] shows.
void _roomInfoTests(
  Future<void> Function(WidgetTester tester, HermesRoomView view) pumpRoom,
  _FakeRoom Function() room,
  Future<void> Function(WidgetTester tester) unmount,
) {
  HermesRoomView settingsView() => HermesRoomView(
    loaded: true,
    snapshot: HermesRoomState(
      room: _room,
      context: const HermesRoomContext(
        purpose: 'Plan the week',
        routing: HermesRoomRouting.everyone,
      ),
      driver: const HermesRoomDriverStatus(
        routingModes: {
          HermesRoomRouting.everyone,
          HermesRoomRouting.lead,
          HermesRoomRouting.auto,
        },
      ),
    ),
  );

  for (final pulled in [false, true]) {
    testWidgets('room info asks before what is typed goes with a '
        '${pulled ? 'pull' : 'tap beside it'}', (tester) async {
      await pumpRoom(tester, settingsView());
      await tester.tap(find.byKey(const ValueKey('hermes-room-title')));
      await tester.pumpAndSettle();
      final notes = find.byKey(const ValueKey('hermes-room-notes'));
      Future<void> closes() async {
        if (pulled) {
          final sheet = tester.getRect(find.byType(HermesRoomInfoSheet));
          await tester.flingFrom(
            sheet.topCenter + const Offset(0, 12),
            const Offset(0, 500),
            1500,
          );
        } else {
          await tester.tapAt(const Offset(10, 10));
        }
        await tester.pumpAndSettle();
      }

      final l10n = AppLocalizationsEn();
      await tester.enterText(notes, 'Keep it short');
      await tester.pump();
      await closes();
      await tester.tap(find.text(l10n.workspaceEditorKeepEditing));
      await tester.pumpAndSettle();
      expect(find.text('Keep it short'), findsOneWidget);
      await closes();
      await tester.tap(find.text(l10n.workspaceEditorDiscardConfirm));
      await tester.pumpAndSettle();
      expect(notes, findsNothing);

      await tester.tap(find.byKey(const ValueKey('hermes-room-title')));
      await tester.pumpAndSettle();
      expect(find.text('Keep it short'), findsNothing);
      await closes();
      expect(notes, findsNothing);
      await unmount(tester);
    });
  }

  testWidgets('room info saves purpose, notes and a lead', (tester) async {
    await pumpRoom(tester, settingsView());

    await tester.tap(find.byKey(const ValueKey('hermes-room-title')));
    await tester.pumpAndSettle();
    expect(find.text('Plan the week'), findsWidgets);
    ConduitButton save() => tester.widget<ConduitButton>(
      find.byKey(const ValueKey('hermes-room-save')),
    );
    check(save().onPressed).isNull();

    // 251 two-code-point emoji (251 graphemes, 502 code points) truncate to
    // Hermes' 500-code-point limit so Save stays enabled.
    const heart = '\u2764\uFE0F';
    final purposeField = find.byKey(const ValueKey('hermes-room-purpose'));
    await tester.enterText(purposeField, heart * 251);
    await tester.pump();
    final enteredPurpose = tester
        .widget<AdaptiveTextField>(purposeField)
        .controller!
        .text;
    check(enteredPurpose).equals(heart * 250);
    check(enteredPurpose.runes.length)
        .equals(kMaxHermesRoomPurposeCharacters);
    check(save().onPressed).isNotNull();
    if (defaultTargetPlatform == TargetPlatform.android) {
      await _composePastLimit(
        tester,
        purposeField,
        kMaxHermesRoomPurposeCharacters,
      );
    }
    await tester.enterText(purposeField, 'Plan the week');
    await tester.pump();

    await tester.enterText(
      find.byKey(const ValueKey('hermes-room-notes')),
      'Keep it short',
    );
    await tester.tap(find.text('Lead Bot'));
    await tester.pump();
    await _scrollTo(tester, 'hermes-room-member-scout');
    await tester.tap(find.byKey(const ValueKey('hermes-room-member-scout')));
    await tester.pump();
    await _scrollTo(tester, 'hermes-room-save');
    final answer = room().saveGate = Completer<void>();
    await tester.tap(find.byKey(const ValueKey('hermes-room-save')));
    await tester.pump();
    // It counts as saved with the press; refused, it can be saved again.
    check(save().onPressed).isNull();
    answer.completeError(StateError('no'));
    await tester.pumpAndSettle();
    check(save().onPressed).isNotNull();
    room().saveGate = null;
    await tester.tap(find.byKey(const ValueKey('hermes-room-save')));
    await tester.pump();
    final saved = room().saved[1];
    check(saved.purpose).equals('Plan the week');
    check(saved.notes).equals('Keep it short');
    check(saved.routing).equals(HermesRoomRouting.lead);
    check(saved.leadMemberId).equals('scout');

    await unmount(tester);
  });

  for (final (what, change) in <(String, Future<void> Function(WidgetTester)?)>[
    ('as it was refused', null),
    (
      'who answers was changed since',
      (tester) => tester.tap(find.text('Lead Bot')),
    ),
    (
      'more was typed before the refusal',
      (tester) => tester.enterText(
        find.byKey(const ValueKey('hermes-room-notes')),
        'Keep it short, and kind',
      ),
    ),
  ]) {
    final early = what.endsWith('before the refusal');
    testWidgets('room info that was refused closes '
        '${change == null ? 'without a question' : 'with one'}: $what', (
      tester,
    ) async {
      await pumpRoom(tester, settingsView());
      await tester.tap(find.byKey(const ValueKey('hermes-room-title')));
      await tester.pumpAndSettle();
      final notes = find.byKey(const ValueKey('hermes-room-notes'));
      await tester.enterText(notes, 'Keep it short');
      await tester.pump();
      await _scrollTo(tester, 'hermes-room-save');
      final answer = room().saveGate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('hermes-room-save')));
      await tester.pump();
      if (early) await change!(tester);
      answer.completeError(StateError('no'));
      await tester.pumpAndSettle();
      if (!early) await change?.call(tester);
      await tester.pump();

      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      final asks = find.text(AppLocalizationsEn().workspaceEditorDiscardTitle);
      expect(asks, change == null ? findsNothing : findsOneWidget);
      if (change == null) {
        expect(notes, findsNothing);
        await tester.tap(find.byKey(const ValueKey('hermes-room-title')));
        await tester.pumpAndSettle();
        expect(find.text('Keep it short'), findsOneWidget);
      }
      await unmount(tester);
    });
  }

  testWidgets('disbanding asks first', (tester) async {
    await pumpRoom(tester, settingsView());

    await tester.tap(find.byKey(const ValueKey('hermes-room-title')));
    await tester.pumpAndSettle();
    await _scrollTo(tester, 'hermes-room-disband');
    await tester.tap(find.byKey(const ValueKey('hermes-room-disband')));
    await tester.pumpAndSettle();
    check(room().disbanded).equals(0);
    expect(find.text('Disband “Daily standup”?'), findsOneWidget);

    await tester.tap(find.text('Disband Room').last);
    await tester.pumpAndSettle();
    check(room().disbanded).equals(1);

    await unmount(tester);
  });

  testWidgets('a purpose refused once the sheet is open again is said there, and '
      'can be saved again', (tester) async {
    final l10n = lookupAppLocalizations(const Locale('en'));
    for (final typesOn in [false, true]) {
      await pumpRoom(tester, settingsView());
      final field = find.byKey(const ValueKey('hermes-room-purpose'));
      String shown() => tester.widget<AdaptiveTextField>(field).controller!.text;
      bool canSave() =>
          tester
              .widget<ConduitButton>(
                find.byKey(const ValueKey('hermes-room-save')),
              )
              .onPressed !=
          null;
      Future<void> open() async {
        await tester.tap(find.byKey(const ValueKey('hermes-room-title')));
        await tester.pumpAndSettle();
      }

      await open();
      await tester.enterText(field, 'Plan the month');
      await tester.pump();
      final answer = room().saveGate = Completer<void>();
      await _scrollTo(tester, 'hermes-room-save');
      await tester.tap(find.byKey(const ValueKey('hermes-room-save')));
      Navigator.of(
        tester.element(find.byKey(const ValueKey('hermes-room-save'))),
      ).pop();
      await tester.pumpAndSettle();
      await open();
      check(shown()).equals('Plan the month');
      if (typesOn) await tester.enterText(field, 'Plan the year');
      await tester.pump();
      check(canSave()).equals(typesOn);

      answer.completeError(StateError('no'));
      await tester.pump();
      await tester.pump();
      final typed = typesOn ? 'Plan the year' : 'Plan the month';
      check(shown()).equals(typed);
      check(canSave()).isTrue();
      await _scrollTo(tester, 'hermes-room-save');
      expect(find.text(l10n.hermesRoomActionFailed), findsWidgets);

      room().saveGate = null;
      await tester.tap(find.byKey(const ValueKey('hermes-room-save')));
      await tester.pump();
      check(room().saved.last.purpose).equals(typed);
      check(canSave()).isFalse();
      await unmount(tester);
    }
  });

  testWidgets('a purpose that was typed before the room was left, and is refused now, is '
      'in the sheet, unless something newer is', (tester) async {
    for (final typesOn in [false, true]) {
      await pumpRoom(tester, settingsView());
      final field = find.byKey(const ValueKey('hermes-room-purpose'));
      await tester.tap(find.byKey(const ValueKey('hermes-room-title')));
      await tester.pumpAndSettle();
      if (typesOn) await tester.enterText(field, 'Plan the year');
      room().show(
        room().view.copyWith(
          unsaved: () => (
            context: const HermesRoomContext(
              purpose: 'Plan the month',
              routing: HermesRoomRouting.everyone,
            ),
            error: StateError('no'),
          ),
        ),
      );
      await tester.pump();
      check(tester.widget<AdaptiveTextField>(field).controller!.text)
          .equals(typesOn ? 'Plan the year' : 'Plan the month');
      await unmount(tester);
    }
  });

  testWidgets('a room that is not disbanded after all is said by name', (
    tester,
  ) async {
    final l10n = lookupAppLocalizations(const Locale('en'));
    await pumpRoom(tester, settingsView());
    await tester.tap(find.byKey(const ValueKey('hermes-room-title')));
    await tester.pumpAndSettle();
    final answer = room().disbandGate = Completer<void>();
    await _scrollTo(tester, 'hermes-room-disband');
    await tester.tap(find.byKey(const ValueKey('hermes-room-disband')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Disband Room').last);
    await tester.pumpAndSettle();
    final said = find.textContaining(l10n.deleteRefused('Daily standup'));
    expect(said, findsNothing);
    answer.completeError(StateError('no'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(said, findsWidgets);
    await unmount(tester);
  });
}
