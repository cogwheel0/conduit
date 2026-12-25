import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/flutter_ui_requests.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('a text question goes when nobody waits for it, from under '
      'another dialog too', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: NavigationService.navigatorKey,
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const SizedBox(),
      ),
    );
    final ended = Completer<void>();
    const host = FlutterUiRequests();
    final answer = host.promptForText(
      title: 'Which berth?',
      until: ended.future,
    );
    await tester.pumpAndSettle();
    unawaited(host.promptForText(title: 'Which lock?'));
    await tester.pumpAndSettle();

    ended.complete();
    await tester.pumpAndSettle();
    expect(await answer, isNull);
    expect(find.text('Which berth?', skipOffstage: false), findsNothing);
    expect(find.text('Which lock?'), findsOneWidget);
  });
}
