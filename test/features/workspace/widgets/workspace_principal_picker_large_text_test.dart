import 'dart:async';

import 'package:conduit/features/workspace/widgets/workspace_access_grants.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, Scaffold;

void main() {
  testWidgets(
    'with large text and the keyboard up, the picker scrolls to what '
    'it found and to its button',
    (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(402, 874);
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = 3.1;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            resizeToAvoidBottomInset: false,
            body: Align(
              alignment: Alignment.bottomCenter,
              child: WorkspacePrincipalPicker(
                allowUsers: true,
                allowGroups: true,
                multiple: true,
                directory: WorkspacePrincipalDirectory(
                  searchUsers: (_) async => const [
                    WorkspacePrincipalPreview(
                      id: 'wren',
                      type: WorkspacePrincipalType.user,
                      name: 'Wren',
                    ),
                  ],
                  loadGroups: () async => const [],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final field = find.byType(EditableText);
      await tester.showKeyboard(field);
      tester.view.viewInsets = const FakeViewPadding(bottom: 336);
      await tester.pumpAndSettle();
      await tester.enterText(field, 'wr');
      await tester.pump(const Duration(milliseconds: 301));
      await tester.pumpAndSettle();
      final scroll = find
          .descendant(
            of: find.byType(WorkspacePrincipalPicker),
            matching: find.byType(Scrollable),
          )
          .first;
      final person = find.byKey(const Key('workspace-principal-user-wren'));
      final add = find.byKey(const Key('workspace-principal-add'));
      await tester.scrollUntilVisible(person, 60, scrollable: scroll);
      await tester.tap(person);
      await tester.pumpAndSettle();
      // By drags that begin on what was found.
      for (var i = 0; i < 10 && tester.getRect(add).bottom > 874 - 336; i++) {
        await tester.drag(person, const Offset(0, -80));
        await tester.pumpAndSettle();
      }
      expect(add.hitTestable(), findsOneWidget);
      expect(tester.getRect(add).bottom, lessThanOrEqualTo(874 - 336));
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  testWidgets('with large text and the keyboard up, a search still out shows '
      'its wheel under the field and the button under that', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(402, 874)
      ..viewInsets = const FakeViewPadding(bottom: 336);
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 3.1;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final found = Completer<List<WorkspacePrincipalPreview>>();
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          resizeToAvoidBottomInset: false,
          body: Align(
            alignment: Alignment.bottomCenter,
            child: WorkspacePrincipalPicker(
              allowUsers: true,
              allowGroups: false,
              multiple: true,
              directory: WorkspacePrincipalDirectory(
                searchUsers: (_) => found.future,
                loadGroups: () async => const [],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final field = find.byType(EditableText);
    await tester.enterText(field, 'wr');
    // The wheel turns for as long as the answer is out.
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final add = find.byKey(const Key('workspace-principal-add'));
    final below = tester.getRect(field).bottom;
    expect(tester.getRect(add).top - below, inInclusiveRange(40, 300));

    found.complete(const []);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
