import 'package:conduit/features/chat/widgets/retry_notice.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('with a screen reader only the last failure waits, and it goes '
      'once it is over, another notice staying', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(accessibleNavigation: true),
          child: child!,
        ),
        home: const Scaffold(body: Text('Chat')),
      ),
    );
    final context = tester.element(find.text('Chat'));
    final notice = RetryNotice();
    notice.show(context, 'Failed once', onRetry: () {});
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 30));
    expect(find.text('Failed once'), findsOneWidget);
    AdaptiveSnackBar.show(
      context,
      message: 'Archived',
      action: 'Undo',
      onActionPressed: () {},
    );
    notice.show(context, 'Failed twice', onRetry: () {});
    notice.show(context, 'Failed again', onRetry: () {});
    await tester.pumpAndSettle();
    expect(find.text('Failed once'), findsNothing);
    expect(find.text('Archived'), findsOneWidget);

    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(find.text('Failed twice'), findsNothing);
    expect(find.text('Failed again'), findsOneWidget);
    notice.close();
    await tester.pumpAndSettle();
    expect(find.text('Failed again'), findsNothing);
  });
}
