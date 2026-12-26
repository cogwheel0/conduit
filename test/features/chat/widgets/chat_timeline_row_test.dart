import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_row.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/features/chat/widgets/transcript_time_line.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart' hide check;
import 'package:material_ui/material_ui.dart';

const _lead = 30.0;

/// A row's content, which counts how often it was made.
class _Row extends StatefulWidget {
  const _Row(this.id, this.made);

  final String id;
  final List<String> made;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  @override
  void initState() {
    super.initState();
    widget.made.add(widget.id);
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    // The first is the one the list holds: it fills the middle of the screen.
    height: widget.id == 'm-20' ? 400 : 60,
    child: Text(widget.id, key: ValueKey('text-${widget.id}')),
  );
}

void main() {
  for (final dragged in [false, true]) {
    testWidgets('the words on screen stay where they are when a line comes or '
        'goes above them as older messages load'
        '${dragged ? ', with a finger on them' : ''}', (tester) async {
      final controller = ChatTimelineViewportController();
      final made = <String>[];
      var ids = [for (var i = 20; i < 40; i++) 'm-$i'];
      var leads = <String>{};
      late StateSetter change;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                change = setState;
                final (rows, above) = (ids, leads);
                return ChatTimelineViewport(
                  controller: controller,
                  ownerGeneration: 1,
                  messageIds: rows,
                  rowRebuildKeys: [for (final id in rows) above.contains(id)],
                  topContentInset: 40,
                  bottomPadding: 80,
                  horizontalPadding: 16,
                  cacheExtent: 600,
                  physics: const AlwaysScrollableScrollPhysics(),
                  maintainVisibleAnchor: true,
                  followLatest: false,
                  pinAutomatic: false,
                  hideUntilSettled: false,
                  onPointerDown: () {},
                  onUserDragStart: () {},
                  onUserDragEnd: () {},
                  onMetricsChanged: (_) {},
                  onPinEndSpaceChanged: (_) {},
                  onTrailingRefresh: () async {},
                  onNativeScrollToTop: () async {},
                  rowBuilder: (context, index) => ChatTimelineRow(
                    lead: above.contains(rows[index])
                        ? SizedBox(
                            key: ValueKey('lead-${rows[index]}'),
                            height: _lead,
                          )
                        : null,
                    child: _Row(rows[index], made),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final toOldest = controller.animateToOldest(
        duration: const Duration(milliseconds: 100),
        curve: Curves.linear,
      );
      await tester.pumpAndSettle();
      await toOldest;

      Finder text(int i) => find.byKey(ValueKey('text-m-$i'));
      List<double> tops() => [
        for (var i = 20; i < 23; i++) tester.getTopLeft(text(i)).dy,
      ];
      final TestGesture? finger;
      if (dragged) {
        finger = await tester.startGesture(const Offset(200, 300));
        await finger.moveBy(const Offset(0, -40));
        await finger.moveBy(const Offset(0, -20));
        await tester.pump();
      } else {
        finger = null;
      }
      final before = tops();
      made.clear();
      Future<void> stays(String what) async {
        // In the very first frame too: nothing moves and comes back.
        for (var frame = 0; frame < 4; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          final now = tops();
          for (var i = 0; i < now.length; i++) {
            check(
              because: '$what, frame $frame, row $i',
              now[i],
            ).isCloseTo(before[i], 1);
          }
        }
      }

      // An older page says that a day starts with the first row there was.
      change(() {
        ids = [for (var i = 10; i < 40; i++) 'm-$i'];
        leads = {'m-10', 'm-20'};
      });
      await stays('a line comes');
      check(
        tester
            .getBottomLeft(
              find.byKey(const ValueKey('lead-m-20'), skipOffstage: false),
            )
            .dy,
      ).isCloseTo(tester.getTopLeft(text(20)).dy, 1);
      // The held row itself is not made anew.
      check(made).not((it) => it.contains('m-20'));

      change(() => leads = {'m-10'});
      await stays('the line goes');
      check(made).not((it) => it.contains('m-20'));
      await finger?.up();
      await tester.pumpAndSettle();
    });
  }

  testWidgets('a line says Today until midnight, then Yesterday', (
    tester,
  ) async {
    var now = DateTime(2026, 11, 8, 23, 59);
    await withClock(Clock(() => now), () async {
      Widget line(DateTime at, {bool wide = false}) => MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: wide),
          child: child!,
        ),
        home: TranscriptTimeLine(at),
      );
      await tester.pumpWidget(line(DateTime(2026, 11, 8, 14, 2)));
      expect(find.text('Today · 2:02\u202fPM'), findsOneWidget);
      now = DateTime(2026, 11, 9);
      await tester.pump(const Duration(minutes: 1));
      expect(find.text('Yesterday · 2:02\u202fPM'), findsOneWidget);
      await tester.pumpWidget(line(DateTime(2026, 11, 1, 14, 2), wide: true));
      expect(find.text('Sunday, November 1 · 14:02'), findsOneWidget);
    });
  });
}
