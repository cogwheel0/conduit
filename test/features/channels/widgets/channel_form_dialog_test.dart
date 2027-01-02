import 'package:checks/checks.dart';
import 'package:conduit/features/channels/widgets/channel_form_dialog.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/themed_dialogs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/hint_whole.dart';

/// On iOS 26 the dialog action buttons were native platform views, which
/// `AlertDialog` cannot measure intrinsically: layout threw, and the
/// create-channel and "Remove from knowledge" dialogs drew only their barrier.
/// `AdaptiveButton` keeps its Flutter button inside an `AlertDialog`, which
/// these dialogs' `ConduitTextButton` actions rely on.
void main() {
  setUp(() {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
  });

  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  Future<BuildContext> pumpHost(WidgetTester tester) async {
    late BuildContext hostContext;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: AdaptiveScaffold(
          body: Builder(
            builder: (context) {
              hostContext = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    return hostContext;
  }

  testWidgets('create-channel dialog lays out and returns its form on iOS', (
    tester,
  ) async {
    final context = await pumpHost(tester);
    final result = showCreateChannelFormDialog(context);
    await tester.pumpAndSettle();

    check(tester.takeException()).isNull();
    check(find.byType(TextField).evaluate()).length.equals(2);

    await tester.enterText(find.byType(TextField).first, 'Parity room');
    await tester.tap(find.widgetWithText(ConduitTextButton, 'Create Channel'));
    await tester.pumpAndSettle();

    check((await result)?.name).equals('Parity room');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets("at a large text size a channel's name shows its hint whole", (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(400, 1600)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    showCreateChannelFormDialog(await pumpHost(tester)).ignore();
    await tester.pumpAndSettle();
    await expectHintWhole(tester, find.byType(TextField).first, 'Channel Name');
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a channel form asks before what is filled in goes', (
    tester,
  ) async {
    // The question is the system's own alert there.
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
    PlatformUiCapabilities.debugNativeIOS26Override = false;
    final context = await pumpHost(tester);
    Future<void> beside() async {
      await tester.tapAt(
        tester.getTopLeft(find.byType(ModalBarrier).last) + const Offset(4, 4),
      );
      await tester.pumpAndSettle();
    }

    final l10n = AppLocalizations.of(context)!;
    for (final cancels in [false, true]) {
      final result = showCreateChannelFormDialog(context);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'Who brings what');
      await tester.pump();
      Future<void> closes() => cancels
          ? tester
                .tap(find.widgetWithText(ConduitTextButton, 'Cancel').last)
                .then((_) => tester.pumpAndSettle())
          : beside();
      await closes();
      await tester.tap(find.text(l10n.workspaceEditorKeepEditing));
      await tester.pumpAndSettle();
      check(find.text('Who brings what').evaluate()).isNotEmpty();
      await closes();
      await tester.tap(find.text(l10n.workspaceEditorDiscardConfirm));
      await tester.pumpAndSettle();
      check(await result).isNull();
      check(find.byType(TextField).evaluate()).isEmpty();
    }

    // The switch alone counts too.
    final private = showCreateChannelFormDialog(context);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(AdaptiveSwitch));
    await tester.pumpAndSettle();
    await beside();
    await tester.tap(find.text(l10n.workspaceEditorDiscardConfirm));
    await tester.pumpAndSettle();
    check(await private).isNull();

    final empty = showCreateChannelFormDialog(context);
    await tester.pumpAndSettle();
    await beside();
    check(await empty).isNull();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a themed dialog with a list tile and actions dismisses', (
    tester,
  ) async {
    final context = await pumpHost(tester);
    final result = ThemedDialogs.show<bool>(
      context,
      title: 'Remove file?',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('The file stays in your library.'),
          AdaptiveListTile(
            title: const Text('Also delete the file'),
            trailing: AdaptiveCheckbox(value: false, onChanged: (_) {}),
          ),
        ],
      ),
      actions: [
        ConduitTextButton(text: 'Cancel', onPressed: () {}),
        ConduitTextButton(text: 'Remove', isPrimary: true, onPressed: () {}),
      ],
    );
    await tester.pumpAndSettle();

    check(tester.takeException()).isNull();
    check(find.text('Also delete the file').evaluate()).isNotEmpty();

    check(find.text('Remove file?').evaluate()).isNotEmpty();
    // Tap the dialog's own barrier, in a corner the dialog does not cover.
    await tester.tapAt(
      tester.getTopLeft(find.byType(ModalBarrier).last) + const Offset(4, 4),
    );
    await tester.pumpAndSettle();

    check(await result).isNull();
    check(find.text('Remove file?').evaluate()).isEmpty();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
