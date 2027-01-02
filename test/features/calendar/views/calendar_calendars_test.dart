import 'dart:async';

import 'package:conduit/features/calendar/views/calendar_sheet_frame.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:flutter/widgets.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'calendar_harness.dart';

void main() {
  group('calendars', () {
    testWidgets('only the account\'s own calendar can be made its default', (
      tester,
    ) async {
      final session = await pumpCalendar(
        tester,
        configureWire: (wire) => wire.calendars.add(
          calendarJson('cal-work', 'user-1', name: 'Work'),
        ),
      );

      await openCalendars(tester);

      // The other owner's default and a shared calendar get no button, and the
      // account's current default has nothing to offer.
      expect(
        find.byKey(const Key('calendar-make-default-cal-ro')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('calendar-make-default-cal-rw')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('calendar-make-default-cal-mine')),
        findsNothing,
      );

      final gate = session.wire.holdWrites = Completer<void>();
      await tester.tap(find.byKey(const Key('calendar-make-default-cal-work')));
      await tester.pumpAndSettle();
      // Shown before the server has it, and the one before can be chosen again.
      expect(
        find.byKey(const Key('calendar-make-default-cal-work')),
        findsNothing,
      );
      expect(
        tester
            .widget<ConduitButton>(
              find.byKey(const Key('calendar-make-default-cal-mine')),
            )
            .onPressed,
        isNotNull,
      );
      gate.complete();
      await tester.pumpAndSettle();

      final write = session.wire.writes.single;
      expect(write.uri.path, '/api/v1/calendars/cal-work/default');
      // Another owner's default stays theirs.
      expect(
        session.wire.calendars.firstWhere(
          (c) => c['id'] == 'cal-ro',
        )['is_default'],
        isTrue,
      );
    });

    testWidgets('the scheduled-tasks calendar can be hidden but not made a '
        'default', (tester) async {
      await pumpCalendar(
        tester,
        configureWire: (wire) => wire.virtualCalendar = true,
      );

      await openCalendars(tester);

      expect(
        find.byKey(Key('calendar-row-$scheduledTasksCalendarId')),
        findsOneWidget,
      );
      expect(
        find.byKey(Key('calendar-make-default-$scheduledTasksCalendarId')),
        findsNothing,
      );
    });

    testWidgets('a new calendar is behind an add row, and its colours are '
        'named buttons', (tester) async {
      final session = await pumpCalendar(tester);
      await openCalendars(tester);

      expect(find.byKey(const Key('calendar-new-name')), findsNothing);
      await tester.tap(find.byKey(const Key('calendar-new-calendar')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('calendar-new-name')), findsOneWidget);

      final green = find.byKey(const Key('calendar-new-color-#22c55e'));
      expect(tester.getSize(green).height, greaterThanOrEqualTo(44));
      expect(
        tester.getSemantics(green),
        isSemantics(
          label: 'Green',
          isButton: true,
          isSelected: false,
          hasSelectedState: true,
        ),
      );
      await tester.tap(green);
      await tester.pump();
      expect(
        tester.getSemantics(green),
        isSemantics(isSelected: true, hasSelectedState: true),
      );

      await tester.enterText(find.byKey(const Key('calendar-new-name')), 'Gym');
      await tester.pump();
      await tester.tap(find.byKey(const Key('calendar-create-calendar')));
      await tester.pumpAndSettle();

      expect(session.wire.writes.single.data, {
        'name': 'Gym',
        'color': '#22c55e',
      });
      // The form folds away again once the calendar exists.
      expect(find.byKey(const Key('calendar-new-name')), findsNothing);
    });

    testWidgets('a new calendar with a name asks before it goes', (
      tester,
    ) async {
      await pumpCalendar(tester);
      final name = find.byKey(const Key('calendar-new-name'));
      final frame = find.byType(CalendarSheetFrame);
      for (final pulled in [false, true]) {
        Future<void> closes() async {
          if (pulled) {
            await tester.flingFrom(
              tester.getRect(frame).topCenter + const Offset(0, 12),
              const Offset(0, 400),
              1500,
            );
          } else {
            await tester.tapAt(const Offset(10, 10));
          }
          await tester.pumpAndSettle();
        }

        await openCalendars(tester);
        await tester.tap(find.byKey(const Key('calendar-new-calendar')));
        await tester.pumpAndSettle();
        await tester.enterText(name, 'Gym');
        await tester.pump();
        await closes();
        final l10n = AppLocalizations.of(tester.element(name))!;
        await tester.tap(find.text(l10n.workspaceEditorKeepEditing));
        await tester.pumpAndSettle();
        expect(find.text('Gym'), findsOneWidget);
        await closes();
        await tester.tap(find.text(l10n.workspaceEditorDiscardConfirm));
        await tester.pumpAndSettle();
        expect(frame, findsNothing);
      }
      await openCalendars(tester);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(frame, findsNothing);
    });

    testWidgets('a colour chosen for a new calendar asks too, until the form is '
        'cancelled', (tester) async {
      await pumpCalendar(tester);
      await openCalendars(tester);
      final frame = find.byType(CalendarSheetFrame);
      final l10n = AppLocalizations.of(tester.element(frame))!;
      await tester.tap(find.byKey(const Key('calendar-new-calendar')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('calendar-new-color-#22c55e')));
      await tester.pump();
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.workspaceEditorKeepEditing));
      await tester.pumpAndSettle();
      expect(frame, findsOneWidget);

      await tester.tap(find.byKey(const Key('calendar-new-cancel')));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(frame, findsNothing);
    });

    testWidgets('on iOS 26 a colour from the system picker is written like '
        'the presets', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
      PlatformUiCapabilities.debugNativeIOS26Override = true;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      final session = await pumpCalendar(tester);
      await openCalendars(tester);
      await tester.tap(find.byKey(const Key('calendar-new-calendar')));
      await tester.pumpAndSettle();

      final well = find.byKey(const Key('calendar-new-color-custom'));
      // The picker reports an opaque sRGB colour; it may be any one.
      tester.widget<CNColorWell>(well).onChanged(const Color(0xFF0A7B3C));
      await tester.pump();
      expect(
        tester.getSemantics(
          find.byKey(const Key('calendar-new-color-#3b82f6')),
        ),
        isSemantics(isSelected: false, hasSelectedState: true),
      );
      expect(tester.widget<CNColorWell>(well).color, const Color(0xFF0A7B3C));

      await tester.enterText(find.byKey(const Key('calendar-new-name')), 'Gym');
      await tester.pump();
      await tester.tap(find.byKey(const Key('calendar-create-calendar')));
      await tester.pumpAndSettle();

      expect(session.wire.writes.single.data, {
        'name': 'Gym',
        'color': '#0a7b3c',
      });
    });
  });
}
