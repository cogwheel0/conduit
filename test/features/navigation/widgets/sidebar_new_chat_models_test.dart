import 'dart:async';

import 'package:conduit/features/navigation/widgets/sidebar_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show startNewChat;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        HermesConfigController,
        hermesConfigProvider,
        hermesSecretsLoadingProvider;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'sidebar_page_test_support.dart';

final class _HermesConfig extends HermesConfigController {
  _HermesConfig(this.apiKey);

  final String? apiKey;

  @override
  HermesConfig build() => HermesConfig(
    enabled: true,
    baseUrl: 'https://agent.example.com',
    apiKey: apiKey,
  );
}

void main() {
  // A Hermes default has the server asked first; without one New Chat starts at once,
  // and says it then, while it is still the chat on show.
  for (final (hermes, left) in [(true, false), (false, false), (false, true)]) {
    testWidgets('Open WebUI creation says when models failed to load (Hermes '
        'default: $hermes, left by then: $left)', (tester) async {
      tester.view.physicalSize = const Size(1024, 768);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final models = Completer<List<Model>>();
      await tester.pumpWidget(
        sidebarTestBuildHarness(
          controllers: SidebarTestSidebarHarnessControllers(),
          settings: AppSettings(
            defaultModel: hermes ? kHermesDefaultModelId : null,
          ),
          pendingModels: models.future,
          shellChat: const Scaffold(body: Text('Chat content')),
        ),
      );
      await tester.pumpAndSettle();
      final page = tester.element(find.byType(SidebarPage));
      final container = ProviderScope.containerOf(page, listen: false);
      final before = container.read(chatPicksSessionProvider);
      await tester.tap(
        find.byKey(const ValueKey<String>('sidebar-create-button')),
      );
      await tester.pump();
      expect(container.read(chatPicksSessionProvider) == before, hermes);
      if (left) startNewChat(container);
      models.completeError(StateError('offline'));
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(page)!;
      expect(
        find.text(l10n.failedToLoadModels),
        left ? findsNothing : findsOneWidget,
      );
      expect(find.text(l10n.noModelsAvailable), findsNothing);
    });
  }

  for (final read in [true, false]) {
    testWidgets('New Chat never goes to Hermes where the server turns out to '
        'have no models (Hermes\'s credentials read: $read)', (tester) async {
      tester.view.physicalSize = const Size(1024, 768);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final models = Completer<List<Model>>();
      await tester.pumpWidget(
        sidebarTestBuildHarness(
          controllers: SidebarTestSidebarHarnessControllers(),
          hermesEnabled: true,
          pendingModels: models.future,
          extraOverrides: [
            hermesConfigProvider.overrideWith(
              () => _HermesConfig(read ? 'key' : null),
            ),
            hermesSecretsLoadingProvider.overrideWithBuild((_, _) => !read),
          ],
          shellChat: const Scaffold(body: Text('Chat content')),
        ),
      );
      await tester.pumpAndSettle();
      final page = tester.element(find.byType(SidebarPage));
      final container = ProviderScope.containerOf(page, listen: false);
      final before = container.read(chatPicksSessionProvider);
      await tester.tap(
        find.byKey(const ValueKey<String>('sidebar-create-button')),
      );
      await tester.pump();
      // The server's list is empty, and only Hermes's agent is left.
      models.complete([hermesSyntheticModel()]);
      await tester.pumpAndSettle();
      expect(container.read(chatPicksSessionProvider), same(before));
      expect(
        find.text(AppLocalizations.of(page)!.noModelsAvailable),
        findsOneWidget,
      );
    });
  }
}
