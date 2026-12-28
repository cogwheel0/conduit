import 'dart:async';

import 'package:conduit/features/chat/widgets/chat_comparison_widgets.dart';
import 'package:conduit/features/chat/widgets/model_selector_sheet.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/services/comparison_features.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/temporary_folder.dart';

class _FixedPersonalization extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

class _NoProfiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

void main() {
  const alpha = Model(id: 'alpha', name: 'Alpha');
  const beta = Model(id: 'beta', name: 'Beta');

  // Sheets keep a running animation, so the page never "settles".
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 400));
    }
  }

  testWidgets('the setup says which of the two alone uses a switch that is on, '
      'for the models chosen last', (tester) async {
    useTemporaryFolder();
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        selectedModelProvider.overrideWithValue(alpha),
        activeConversationProvider.overrideWithBuild((_, _) => null),
        apiServiceProvider.overrideWithValue(
          ApiService(
            serverConfig: const ServerConfig(
              id: 'compare',
              name: 'compare',
              url: 'https://compare.example.test',
            ),
            workerManager: WorkerManager(),
          ),
        ),
        reviewerModeProvider.overrideWithValue(false),
        personalizationSettingsProvider.overrideWith(_FixedPersonalization.new),
        directConnectionProfilesProvider.overrideWith(_NoProfiles.new),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final asked = <Completer<ComparisonFeatures>>[];
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ComparisonSetupSheet(
              models: const [alpha, beta],
              initialFirst: alpha,
              featuresOf: (models) {
                asked.add(Completer());
                return asked.last.future;
              },
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    Future<void> pickSecond(String name) async {
      await tester.tap(find.byKey(const ValueKey<String>('comparison-slot-1')));
      await settle(tester);
      // A chat that has to be seen closes the model list.
      final list = tester.element(find.byType(ModelSelectorSheet));
      expect(ModalRoute.of(list)!.settings, isA<ClosesForChat>());
      await tester.tap(
        find.descendant(
          of: find.byType(ModelSelectorSheet),
          matching: find.text(name),
        ),
      );
      await settle(tester);
    }

    final l10n = AppLocalizationsEn();
    final searches = find.text(l10n.chatCompareOnlySearches('Beta'));
    final draws = find.text(l10n.chatCompareOnlyDraws('Alpha'));
    await pickSecond('Beta');
    asked.single.complete((webSearch: ['beta'], images: ['alpha']));
    await settle(tester);
    expect(searches, findsOneWidget);
    expect(draws, findsOneWidget);

    // The same model twice, answered only after the next choice.
    await pickSecond('Alpha');
    expect(searches, findsNothing);
    await pickSecond('Beta');
    asked[2].complete((webSearch: ['beta'], images: const <String>[]));
    asked[1].complete(noComparisonFeatures);
    await settle(tester);
    expect(searches, findsOneWidget);
    expect(draws, findsNothing);

    // On a small phone with large text, Compare is still on the screen.
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(320, 568);
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await settle(tester);
    expect(
      tester.getRect(find.text(l10n.chatCompareStart)).bottom,
      lessThanOrEqualTo(568),
    );
  });
}
