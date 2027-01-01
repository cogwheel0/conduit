import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/touch_exploration.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/adaptive_selection_sheet.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../support/screen_reader_stops.dart';

void main() {
  Future<void> open(WidgetTester tester, {required bool reads}) async {
    touchExploration.value = reads;
    addTearDown(() => touchExploration.value = null);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showAdaptiveSelectionSheet<void>(
              context: context,
              builder: (_) => AdaptiveSelectionSheet(
                title: 'Effort',
                itemCount: 30,
                itemBuilder: (_, index) => AdaptiveSelectionTile(
                  title: 'Row $index',
                  selected: index == 2,
                  onTap: () {},
                ),
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  testWidgets('a screen reader\'s next page of a sheet brings its next rows, '
      'the first time, too', (tester) async {
    final semantics = tester.ensureSemantics();
    await open(tester, reads: true);
    check(await screenReaderNextPage(tester)).isGreaterThan(0);
    semantics.dispose();
  });

  testWidgets('without one, a sheet opens part of the way', (tester) async {
    await open(tester, reads: false);
    final part = tester.getSize(find.byType(ListView)).height;
    await tester.pumpWidget(const SizedBox());
    await open(tester, reads: true);
    check(tester.getSize(find.byType(ListView)).height).isGreaterThan(part);
  });

  testWidgets('a sheet begins with its title, and nothing nameless closes it', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await open(tester, reads: true);
    final stops = screenReaderStops(tester);
    check(stops.first.label).equals('Effort');
    check(stops.first.flagsCollection.isHeader).isTrue();
    check([
      for (final stop in stops)
        if (stop.hasAction(SemanticsAction.tap) && stop.label.isEmpty) stop,
    ]).isEmpty();
    semantics.dispose();
  });
}
