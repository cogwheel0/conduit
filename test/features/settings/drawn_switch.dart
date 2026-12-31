import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/features/settings/views/settings_page_view.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:flutter/widgets.dart' show Scrollable, SizedBox, ValueKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;

/// The sides a switch was asked for, answered once [answer] is.
final class AskedSides {
  final sides = <bool>[];
  final answer = Completer<void>();

  /// Whether [on] is still what was asked for last, once it is answered.
  Future<bool> ask(bool on) async {
    sides.add(on);
    final press = sides.length;
    await answer.future;
    return press == sides.length;
  }
}

/// Presses a switch once more, by [press], after [leaves] had another account sign in and
/// before its page was made anew: nothing goes to the next account's item.
Future<void> pressedForNobody(
  AskedSides asked, {
  required Future<void> Function() press,
  required void Function() leaves,
}) async {
  await press();
  check(asked.sides).deepEquals([false]);
  leaves();
  await press();
  check(asked.sides).deepEquals([false]);
  asked.answer.complete();
}

/// Taps row [switchRow] of the drawn page [pageId], whose item is on, three
/// times while the server is asked. Each tap counts, no row comes or goes, and
/// afterwards the page can still be saved.
Future<void> pressesWhileAsked(
  WidgetTester tester,
  ProviderContainer container, {
  required String pageId,
  required String switchRow,
  required AskedSides asked,
}) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Consumer(
          builder: (_, ref, _) {
            ref.read(settingsControllerProvider).attach(ref);
            return switch (ref.watch(settingsPagesProvider)[pageId]) {
              final page? => SettingsPageView(detail: page),
              null => const SizedBox.shrink(),
            };
          },
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  final row = find.byKey(ValueKey<String>('settings-row-$switchRow'));
  await tester.scrollUntilVisible(
    row,
    200,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
  List<String> rows() => [
    for (final section in container.read(settingsPagesProvider)[pageId]!.sections)
      for (final item in section.items) item.id,
  ];
  final before = rows();
  for (final sides in [
    [false],
    [false, true],
    [false, true, false],
  ]) {
    await tester.tap(row, warnIfMissed: false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    check(asked.sides).deepEquals(sides);
    check(rows()).deepEquals(before);
    // A Save can't cross it.
    check(container.read(settingsPagesProvider)[pageId]!.confirmActionId)
        .isNull();
  }
  asked.answer.complete();
  await tester.pumpAndSettle();
  check(container.read(settingsPagesProvider)[pageId]!.confirmActionId)
      .isNotNull();
}
