import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/views/settings_page_view.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;

/// Who is in charge.
final class _InCharge extends Notifier<String> {
  @override
  String build() => 'Ada';

  void becomes(String who) => state = who;
}

final _inCharge = NotifierProvider<_InCharge, String>(_InCharge.new);

final class _Rows extends SettingsPageModule {
  final acted = <String>[];

  @override
  bool ownsPage(String detailId) => false;

  @override
  Future<void> hydrate(String detailId, AppLocalizations l10n) async {}

  @override
  Future<bool> handleChange(
    String id,
    Object? value,
    AppLocalizations l10n,
  ) async {
    acted.add(id);
    return true;
  }
}

void main() {
  for (final native in [false, true]) {
    testWidgets(
      'a question ${native ? 'of the native sheet' : 'on a page'} acts only for '
      'the account it was asked for',
      (tester) async {
        final rows = _Rows();
        final container = ProviderContainer(
          overrides: [
            settingsPageModulesProvider.overrideWithValue([rows]),
            apiServiceProvider.overrideWithValue(null),
            currentUserProvider2.overrideWithValue(
              const User(
                id: 'u',
                username: 'u',
                email: 'u@example.test',
                role: 'user',
              ),
            ),
            chatRefusalOwnerProvider.overrideWith(
              (ref) => ref.watch(_inCharge),
            ),
          ],
        );
        addTearDown(container.dispose);
        const row = NativeSheetItemConfig(
          id: 'forget-all',
          title: 'Forget All',
          destructive: true,
          confirmMessage: 'Forget everything?',
        );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              localizationsDelegates: conduitLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Consumer(
                builder: (_, ref, _) {
                  ref.read(settingsControllerProvider).attach(ref);
                  return SettingsPageView(
                    detail: NativeSheetDetailConfig(
                      id: 'page',
                      title: 'Page',
                      items: const [row],
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final controller = container.read(settingsControllerProvider);
        for (final (changes, acts) in [(true, 0), (false, 1)]) {
          if (native) {
            controller.handle(NativeSheetQuestionShown(row.id));
          } else {
            await tester.tap(find.text('Forget All'));
            await tester.pumpAndSettle();
            expect(find.text('Forget everything?'), findsOneWidget);
          }
          if (changes) container.read(_inCharge.notifier).becomes('Blake');
          await tester.pump();
          if (native) {
            controller.handle(
              NativeSheetControlChanged(id: row.id, value: true),
            );
          } else {
            await tester.tap(find.text('Forget All').last);
          }
          await tester.pumpAndSettle();
          check(rows.acted).length.equals(acts);
        }
      },
    );
  }
}
