import 'package:checks/checks.dart';
import 'package:conduit/features/hermes/widgets/hermes_approval_card.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('both approval actions show progress while resolving', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: HermesApprovalCard(
              state: HermesApprovalState.resolving,
              onDecision: (_) {},
            ),
          ),
        ),
      ),
    );

    final buttons = tester
        .widgetList<ConduitButton>(find.byType(ConduitButton))
        .toList();
    check(buttons).has((items) => items.length, 'length').equals(2);
    check(buttons.every((button) => button.isLoading)).isTrue();
    check(buttons.every((button) => button.onPressed == null)).isTrue();
  });

  testWidgets('says how much of a long command is left out, and that a part is '
      'hidden', (tester) async {
    for (final (hidden, line) in [(4321, findsOneWidget), (0, findsNothing)]) {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: HermesApprovalCard(
                state: HermesApprovalState.pending,
                summary: 'rm -r shed/old…',
                summaryHidden: hidden,
                summaryPartHidden: hidden > 0,
                onDecision: (_) {},
              ),
            ),
          ),
        ),
      );
      expect(find.textContaining('4321'), line);
      expect(find.textContaining('Part of this is hidden'), line);
      // Heard with the command, ahead of it.
      expect(
        find.bySemanticsLabel(
          RegExp(r'^Part of this is hidden.*\n.*4321.*\nrm -r shed/old…$'),
        ),
        line,
      );
    }
  });

  for (final (state, again, said) in [
    (HermesApprovalState.resolving, true, 'Sending your answer…'),
    (HermesApprovalState.unsure, true, 'may or may not'),
    // A Hermes that could take it for the next approval.
    (HermesApprovalState.unsure, false, 'may or may not'),
  ]) {
    testWidgets('folds to the choice while it is ${state.name}, and offers no '
        'other${again ? '' : ', nor the same once more'}', (tester) async {
      var sent = 0;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: HermesApprovalCard(
                state: state,
                summary: 'rm -r shed/old',
                choices: const ['once', 'session', 'always', 'deny'],
                given: 'session',
                onSendAgain: again ? () => sent++ : null,
                onChoice: (_) {},
                onDecision: (_) {},
              ),
            ),
          ),
        ),
      );
      // The answer is first: a long command is cut after three lines.
      expect(find.textContaining('Allow for Session\nrm -r'), findsOneWidget);
      expect(find.textContaining('rm -r shed/old'), findsOneWidget);
      expect(find.textContaining(said), findsOneWidget);
      expect(find.textContaining('Approved'), findsNothing);
      final button = find.byType(ConduitButton);
      if (state == HermesApprovalState.resolving || !again) {
        expect(button, findsNothing);
      } else {
        await tester.tap(button);
        expect(sent, 1);
      }
    });
  }

  testWidgets('sends an advertised approval scope', (tester) async {
    String? choice;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: HermesApprovalCard(
              state: HermesApprovalState.pending,
              choices: const ['once', 'session', 'always', 'deny'],
              onChoice: (value) => choice = value,
              onDecision: (_) {},
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Allow for Session'));
    expect(choice, 'session');
  });

  testWidgets('renders in the shared Cupertino composer surface', (
    tester,
  ) async {
    await tester.pumpWidget(
      CupertinoApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Theme(
          data: AppTheme.light(TweakcnThemes.t3Chat),
          child: HermesApprovalCard(
            state: HermesApprovalState.pending,
            onDecision: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Approval Required'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long request whose answer did not go out says so in the same '
      'height', (tester) async {
    Future<double> height(String? held) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: HermesApprovalCard(
                state: HermesApprovalState.pending,
                summary: [for (var i = 0; i < 60; i++) 'rm shed/$i'].join('\n'),
                held: held,
                onDecision: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return tester.getSize(find.byType(HermesApprovalCard)).height;
    }

    final before = await height(null);
    expect(await height('Not sent.'), before);
    expect(find.text('Not sent.').hitTestable(), findsOneWidget);
  });
}
