import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/providers/app_startup_providers.dart';
import 'package:conduit/core/router/app_router.dart';
import 'package:conduit/core/utils/current_localizations.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/main.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/platform/quick_actions_service.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/theme_providers.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatWakelockCoordinatorProvider;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockOptimizedStorageService extends Mock
    implements OptimizedStorageService {}

class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => const <Model>[];
}

class _IdleStartup extends AppStartupFlow {
  @override
  FutureOr<void> build() {}

  @override
  void start() {}
}

class _IdleQuickActions extends QuickActionsCoordinator {
  @override
  FutureOr<void> build() {}
}

class _IdleRoutes extends OpenWebUiRouteResolver {
  @override
  OpenWebUiRouteStatus build() => const OpenWebUiRouteStatus();
}

/// The real app, its language kept in the preferences as on a device.
Future<ProviderContainer> _pumpApp(WidgetTester tester) async {
  final storage = _MockOptimizedStorageService();
  when(storage.getThemeMode).thenReturn(null);
  when(storage.getThemePaletteId).thenReturn(null);
  when(storage.getLocaleCode)
      .thenAnswer((_) => PreferencesStore.getString(PreferenceKeys.localeCode));
  when(() => storage.setLocaleCode(any())).thenAnswer(
    (call) => PreferencesStore.put(
      PreferenceKeys.localeCode,
      call.positionalArguments.single,
    ),
  );
  when(storage.getReviewerMode).thenAnswer((_) async => false);
  when(storage.getServerConfigs).thenAnswer((_) async => const []);
  when(storage.getServerConfigsStrict).thenAnswer((_) async => const []);
  when(storage.getActiveServerId).thenAnswer((_) async => null);
  final container = ProviderContainer(
    overrides: [
      optimizedStorageServiceProvider.overrideWithValue(storage),
      modelsProvider.overrideWith(_NoModels.new),
      apiServiceProvider.overrideWithValue(null),
      appStartupFlowProvider.overrideWith(_IdleStartup.new),
      quickActionsCoordinatorProvider.overrideWith(_IdleQuickActions.new),
      openWebUiRouteResolverProvider.overrideWith(_IdleRoutes.new),
      userScopedProviderCleanupProvider.overrideWithValue(null),
      chatWakelockCoordinatorProvider.overrideWithValue(null),
      goRouterProvider.overrideWithValue(
        GoRouter(
          navigatorKey: NavigationService.navigatorKey,
          routes: [
            GoRoute(path: '/', builder: (_, _) => const SizedBox.shrink()),
          ],
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(container: container, child: const ConduitApp()),
  );
  await tester.pumpAndSettle();
  return container;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    PreferencesStore.debugReset();
    PlatformUiCapabilities.debugPlatformOverride = null;
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('choosing System follows the device on ${platform.name}, in an '
        'app started in a chosen language', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = platform;
      tester.platformDispatcher.localesTestValue = const [Locale('en', 'US')];
      addTearDown(tester.platformDispatcher.clearLocalesTestValue);
      SharedPreferences.setMockInitialValues({PreferenceKeys.localeCode: 'fr'});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      final container = await _pumpApp(tester);

      void checkLanguage(String when, String language) => check(
        because: when,
        AppLocalizations.of(NavigationService.context!)!.localeName,
      ).equals(language);

      Future<void> choose(Locale? locale) async {
        await container.read(appLocaleProvider.notifier).setLocale(locale);
        await tester.pumpAndSettle();
      }

      checkLanguage('started in French', 'fr');
      check(currentAppLocalizations().localeName).equals('fr');
      await choose(null);
      checkLanguage('System chosen', 'en');
      // Read outside the widgets, from the test host's own languages: en.
      check(currentAppLocalizations().localeName).equals('en');

      tester.platformDispatcher.localesTestValue = const [
        Locale('pt', 'BR'),
        Locale('de', 'DE'),
      ];
      await tester.pumpAndSettle();
      checkLanguage('device changed under System', 'de');

      await choose(const Locale('fr'));
      tester.platformDispatcher.localesTestValue = const [Locale('es')];
      await tester.pumpAndSettle();
      checkLanguage('device changed under French', 'fr');
      await choose(null);
      checkLanguage('System chosen again', 'es');
    });
  }
}
