import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/timeline_day_headers.dart';
import 'package:conduit_core/utils/recency_sections.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _app(Widget child) => MaterialApp(
  theme: AppTheme.light(TweakcnThemes.t3Chat),
  localizationsDelegates: conduitLocalizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(body: child),
);

Finder _separators() => find.descendant(
  of: find.byType(ListView),
  matching: find.byType(TimelineDayLabel),
);

class _Probe extends StatefulWidget {
  const _Probe();

  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  @override
  Widget build(BuildContext context) => const SizedBox(height: 40);
}

void main() {
  testWidgets('a row keeps its message state as its separator comes and goes', (
    tester,
  ) async {
    final day = TimelineDay(DateTime(2026, 11, 8), TimelineDayKind.today);
    final now = DateTime(2026, 11, 8, 12);

    Future<void> pump(TimelineDayPlace? place) => tester.pumpWidget(
      _app(
        TimelineDayHeaders(
          stickTop: 0,
          builder: (context, _) => ListView(
            children: [
              TimelineDayRow(
                key: const ValueKey('row'),
                place: place,
                now: now,
                child: const _Probe(),
              ),
            ],
          ),
        ),
      ),
    );

    await pump((day: day, startsDay: true));
    final state = tester.state<_ProbeState>(find.byType(_Probe));
    check(_separators().evaluate()).length.equals(1);

    for (final place in <TimelineDayPlace?>[
      (day: day, startsDay: false),
      (day: day, startsDay: true),
      null,
      (day: day, startsDay: true),
      null,
      (day: day, startsDay: false),
    ]) {
      await pump(place);
      check(_separators().evaluate()).length
          .equals(place?.startsDay ?? false ? 1 : 0);
      check(
        identical(tester.state<_ProbeState>(find.byType(_Probe)), state),
        because: 'separator $place',
      ).isTrue();
    }
  });

  testWidgets('scrolling inside a row does not show the stuck label', (
    tester,
  ) async {
    final day = TimelineDay(DateTime(2026, 11, 8), TimelineDayKind.today);
    final now = DateTime(2026, 11, 8, 12);
    await tester.pumpWidget(
      _app(
        TimelineDayHeaders(
          stickTop: 0,
          builder: (context, _) => ListView(
            children: [
              for (var index = 0; index < 30; index++)
                TimelineDayRow(
                  key: ValueKey('row-$index'),
                  place: (day: day, startsDay: index == 0),
                  now: now,
                  child: index == 3
                      ? const SingleChildScrollView(
                          key: ValueKey('wide'),
                          scrollDirection: Axis.horizontal,
                          child: SizedBox(width: 2000, height: 60),
                        )
                      : const SizedBox(height: 60),
                ),
            ],
          ),
        ),
      ),
    );
    double shown() => tester
        .widget<AnimatedOpacity>(find.byKey(timelineDayStuckFadeKey))
        .opacity;

    final sideways = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('wide'))),
    );
    await sideways.moveBy(const Offset(-80, 0));
    await tester.pump();
    check(shown()).equals(0);
    await sideways.up();
    await tester.pumpAndSettle();

    final down = await tester.startGesture(const Offset(200, 400));
    await down.moveBy(const Offset(0, -80));
    await tester.pump();
    check(shown()).equals(1);
    await down.up();
    await tester.pumpAndSettle();
  });

  testWidgets('labels move on at midnight, and on coming back to the app', (
    tester,
  ) async {
    final binding = tester.binding;
    final start = binding.clock.now();
    var jumped = Duration.zero;
    final base = DateTime(2026, 11, 8, 23, 30);
    await withClock(
      Clock(() => base.add(binding.clock.now().difference(start) + jumped)),
      () async {
        var builds = 0;
        await tester.pumpWidget(
          _app(
            TimelineDayHeaders(
              stickTop: 0,
              builder: (context, now) {
                builds++;
                final days = timelineDays([DateTime(2026, 11, 8, 9)], now: now);
                return ListView(
                  children: [
                    TimelineDayRow(
                      place: days.single,
                      now: now,
                      child: const SizedBox(height: 40),
                    ),
                  ],
                );
              },
            ),
          ),
        );
        String label() => tester
            .widget<Text>(
              find.descendant(of: _separators(), matching: find.byType(Text)),
            )
            .data!;
        void leave() {
          for (final state in [
            AppLifecycleState.inactive,
            AppLifecycleState.hidden,
            AppLifecycleState.paused,
          ]) {
            binding.handleAppLifecycleStateChanged(state);
          }
        }

        void comeBack() {
          for (final state in [
            AppLifecycleState.hidden,
            AppLifecycleState.inactive,
            AppLifecycleState.resumed,
          ]) {
            binding.handleAppLifecycleStateChanged(state);
          }
        }

        check(label()).equals('Today');

        await tester.pump(const Duration(minutes: 29));
        check(label()).equals('Today');
        check(builds).equals(1);

        await tester.pump(const Duration(minutes: 1));
        check(label()).equals('Yesterday');
        check(builds).equals(2);

        // Away overnight, with the timer not run: coming back rewords it.
        leave();
        jumped = const Duration(days: 1);
        comeBack();
        await tester.pump();
        check(label()).equals('Sunday, November 8');

        // Coming back on the same day changes nothing.
        final before = builds;
        leave();
        comeBack();
        await tester.pump();
        check(builds).equals(before);
      },
    );
  });
}
