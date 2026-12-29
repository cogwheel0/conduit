import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit/features/settings/pages/workspace_page_ids.dart';
import 'package:conduit/features/settings/pages/workspace_settings_pages.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final AppLocalizations _l10n = lookupAppLocalizations(const Locale('en'));

void main() {
  late bool away;
  late int asked;

  /// Settings on the Workspace page, where what the account may do takes the
  /// server a second to say.
  Future<({ProviderContainer container, List<String> Function() rows})> open(
    WidgetTester tester,
  ) async {
    away = true;
    asked = 0;
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        workspaceCapabilitiesProvider.overrideWith((ref) async {
          asked++;
          await Future<void>.delayed(const Duration(seconds: 1));
          return away
              ? throw Exception('Service Unavailable')
              : WorkspaceCapabilities.all;
        }),
      ],
    );
    addTearDown(container.dispose);
    container.read(settingsPagesProvider.notifier).register([
      buildNativeLoadingDetail(l10n: _l10n, id: workspaceHubPageId, title: ''),
    ]);
    unawaited(
      container
          .read(settingsPageModulesProvider)
          .firstWhere((module) => module.ownsPage(workspaceHubPageId))
          .hydrate(workspaceHubPageId, _l10n),
    );
    await tester.pump();
    return (
      container: container,
      rows: () {
        final page = container.read(settingsPagesProvider)[workspaceHubPageId]!;
        return [
          for (final row in [
            ...page.items,
            for (final section in page.sections) ...section.items,
          ])
            row.title,
        ];
      },
    );
  }

  final failed = [_l10n.workspaceLoadFailed];
  final loading = [buildNativeLoadingItem(_l10n, id: 'any').title];

  testWidgets('the Workspace says at once that it could not be read, and '
      'stays so while it is tried again, until it is there', (tester) async {
    final page = await open(tester);
    check(page.rows()).deepEquals(loading);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    for (var frame = 0; frame < 100; frame++) {
      check(because: 'frame $frame', page.rows()).deepEquals(failed);
      await tester.pump(const Duration(milliseconds: 100));
    }
    check(asked).isGreaterThan(3);

    away = false;
    await tester.pump(const Duration(seconds: 8));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    check(page.rows()).contains(_l10n.workspaceModels);
  });

  testWidgets('Retry on the Workspace loads until it is answered', (
    tester,
  ) async {
    final page = await open(tester);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 50));
    for (final stillAway in [true, false]) {
      away = stillAway;
      final before = asked;
      for (final module in page.container.read(settingsPageModulesProvider)) {
        if (await module.handleChange(
          workspaceRowId('gate-retry', 'hub'),
          true,
          _l10n,
        )) {
          break;
        }
      }
      await tester.pump();
      check(asked).equals(before + 1);
      check(page.rows()).deepEquals(loading);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      if (stillAway) {
        check(page.rows()).deepEquals(failed);
      } else {
        check(page.rows()).contains(_l10n.workspaceModels);
      }
    }
    // No try is left behind.
    await tester.pump(const Duration(minutes: 2));
  });
}
