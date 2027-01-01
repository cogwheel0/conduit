import 'dart:ui' as ui;

import 'package:checks/checks.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/features/direct_connections/services/apple_pcc_host.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/features/auth/views/backend_chooser_page.dart';
import 'package:conduit/features/auth/widgets/auth_grouped_form.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit/shared/widgets/utility_components.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit/features/hermes/views/hermes_settings_page.dart';
import 'package:conduit/features/profile/widgets/adaptive_segmented_selector.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/adaptive_auth_harness.dart';

const _testServer = ServerConfig(
  id: 'server-1',
  name: 'Open WebUI',
  url: 'https://open-webui.example',
  isActive: true,
);

const _otherServer = ServerConfig(
  id: 'server-2',
  name: 'Quay',
  url: 'https://quay.example',
);

PlatformPccStatus _appleStatus(PlatformPccAvailability availability) =>
    PlatformPccStatus(
      availability: availability,
      quotaStatus: PlatformPccQuotaStatus.belowLimit,
      quotaLimitReached: false,
      canIncreaseQuota: false,
    );

void main() {
  testWidgets('backend chooser groups available backends with clear copy', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      final harness = AdaptiveAuthHarness(
        server: _testServer,
        platform: TargetPlatform.iOS,
        appleOnDeviceStatus: _appleStatus(PlatformPccAvailability.available),
        applePccStatus: _appleStatus(PlatformPccAvailability.available),
      );
      addTearDown(harness.dispose);

      await tester.pumpWidget(
        harness.build(initialLocation: Routes.backendChooser),
      );
      await tester.pumpAndSettle();

      // The app's identity leads: its icon, name and purpose. The bar's
      // copy of the title stays hidden until the hero scrolls away.
      expect(
        find.byKey(const ValueKey<String>('welcome-app-icon')),
        findsOneWidget,
      );
      expect(find.text('Welcome to Conduit'), findsWidgets);
      expect(
        find.text(
          'Chat with AI on your own server, on this device, or through an API.',
        ),
        findsOneWidget,
      );
      expect(
        find.text('You can add more connections later in Settings.'),
        findsOneWidget,
      );
      expect(find.textContaining('Choose'), findsNothing);
      expect(find.text('Self-Hosted Services'), findsOneWidget);
      expect(find.text('Apple Intelligence'), findsOneWidget);
      expect(find.text('Model APIs'), findsOneWidget);
      expect(find.text('Open WebUI'), findsOneWidget);
      expect(find.text('Model Provider'), findsOneWidget);
      expect(find.text('Apple On-Device'), findsOneWidget);
      expect(find.text('Apple Private Cloud Compute'), findsOneWidget);
      expect(find.text('Hermes Agent'), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.link), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.device_phone_portrait), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.cloud), findsOneWidget);
      expect(find.byIcon(Icons.hub), findsNothing);
      expect(find.byType(Image), findsNWidgets(3));
      expect(
        find.image(const AssetImage('assets/icons/open_webui_tab.png')),
        findsOneWidget,
      );
      expect(
        find.image(const AssetImage('assets/icons/hermes_agent.png')),
        findsOneWidget,
      );
      final openWebUiSemantics = tester.getSemantics(
        find.bySemanticsLabel(
          'Open WebUI. Sign in to your server for synced chats, notes, and more.',
        ),
      );
      expect(
        openWebUiSemantics.getSemanticsData().hasAction(ui.SemanticsAction.tap),
        isTrue,
      );

      // One tile size for brand marks and glyphs alike, and separators that
      // run to the card's trailing edge.
      check(
        tester
            .widgetList<AuthIconTile>(find.byType(AuthIconTile))
            .map((tile) => tile.size)
            .toSet(),
      ).deepEquals({40.0});
      final separator = find.byType(AuthGroupedSeparator).first;
      final card = find.ancestor(
        of: separator,
        matching: find.byType(AuthGroupedCard),
      );
      check(tester.getTopRight(separator).dx)
          .equals(tester.getTopRight(card).dx);

      await harness.unmount(tester);
    } finally {
      semantics.dispose();
    }
  });

  for (final (who, accounts) in [
    ('the accounts that are signed in', [_testServer, _otherServer]),
    ('none where nobody is', [_testServer]),
  ]) {
    testWidgets('the Welcome page that Back leads to offers $who', (
      tester,
    ) async {
      final harness = AdaptiveAuthHarness(
        server: _testServer,
        platform: TargetPlatform.android,
        savedAccounts: accounts,
      );
      addTearDown(harness.dispose);
      await tester.pumpWidget(
        harness.build(initialLocation: Routes.backendChooser),
      );
      await tester.pumpAndSettle();

      final row = find.byKey(const Key('sign-in-accounts'));
      if (accounts.length == 1) return expect(row, findsNothing);
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(find.text('Saved accounts'), findsOneWidget);
    });
  }

  testWidgets('debug chooser shows every backend on unsupported platforms', (
    tester,
  ) async {
    final harness = AdaptiveAuthHarness(
      server: _testServer,
      platform: TargetPlatform.android,
    );
    addTearDown(harness.dispose);

    await tester.pumpWidget(
      harness.build(initialLocation: Routes.backendChooser),
    );
    await tester.pumpAndSettle();

    expect(find.text('Apple Intelligence'), findsOneWidget);
    expect(find.text('Apple On-Device'), findsOneWidget);
    expect(find.text('Apple Private Cloud Compute'), findsOneWidget);
    expect(find.text('Open WebUI'), findsOneWidget);
    expect(find.text('Model Provider'), findsOneWidget);

    await harness.unmount(tester);
  });

  testWidgets('production chooser hides unavailable Apple backends', (
    tester,
  ) async {
    final previousDebugOverride = debugShowAllAppleBackends;
    debugShowAllAppleBackends = false;
    addTearDown(() => debugShowAllAppleBackends = previousDebugOverride);
    final harness = AdaptiveAuthHarness(
      server: _testServer,
      platform: TargetPlatform.iOS,
    );
    addTearDown(harness.dispose);

    await tester.pumpWidget(
      harness.build(initialLocation: Routes.backendChooser),
    );
    await tester.pumpAndSettle();

    expect(find.text('Apple Intelligence'), findsNothing);
    expect(find.text('Apple On-Device'), findsNothing);
    expect(find.text('Apple Private Cloud Compute'), findsNothing);
    expect(find.text('Open WebUI'), findsOneWidget);
    expect(find.text('Model Provider'), findsOneWidget);

    await harness.unmount(tester);
  });

  testWidgets('backend chooser reflows and scrolls with accessibility text', (
    tester,
  ) async {
    usePhoneViewport(tester);
    tester.platformDispatcher.textScaleFactorTestValue = 3.2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final harness = AdaptiveAuthHarness(
      server: _testServer,
      platform: TargetPlatform.iOS,
    );
    addTearDown(harness.dispose);

    await tester.pumpWidget(
      harness.build(initialLocation: Routes.backendChooser),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final hermes = find.text('Hermes Agent');
    await tester.scrollUntilVisible(
      hermes,
      200,
      scrollable: find
          .descendant(
            of: find.byType(UtilityPageScaffold),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pumpAndSettle();
    expect(hermes, findsOneWidget);
    expect(tester.takeException(), isNull);

    await harness.unmount(tester);
  });

  testWidgets(
    'Hermes onboarding has explicit back navigation and adaptive fields',
    (tester) async {
      usePhoneViewport(tester);
      await initializeBackendOnboardingStorage();
      addTearDown(PreferencesStore.debugReset);
      final harness = BackendOnboardingHarness();
      addTearDown(harness.dispose);

      await tester.pumpWidget(
        harness.build(initialLocation: Routes.backendChooser),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('Hermes Agent'));
      await tester.pumpAndSettle();

      check(harness.router.routeInformationProvider.value.uri.path)
          .equals(Routes.hermesSettings);
      check(harness.router.canPop()).isFalse();
      expect(find.byType(UtilityPageScaffold), findsOneWidget);
      expect(
        tester
            .widget<UtilityPageScaffold>(find.byType(UtilityPageScaffold))
            .maxWidth,
        480,
      );
      expect(
        find.byKey(const ValueKey<String>('hermes-onboarding-back-button')),
        findsOneWidget,
      );
      expect(find.byType(AccessibleFormField), findsNWidgets(2));
      expect(find.byType(ConduitInput), findsNothing);
      for (final field in tester.widgetList<AdaptiveTextFormField>(
        find.byType(AdaptiveTextFormField),
      )) {
        check(field.cupertinoDecoration).isNotNull();
        check(field.cupertinoDecoration!.border).isNull();
      }
      await tester.tap(
        find.byKey(const ValueKey<String>('hermes-memory-key-disclosure')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AccessibleFormField), findsNWidgets(3));

      await tester.tap(find.text('Desktop Gateway'));
      await tester.pumpAndSettle();
      final accessHeaders = find.byKey(
        const ValueKey<String>('hermes-access-headers-disclosure'),
      );
      expect(accessHeaders, findsOneWidget);
      check(tester.widget<UtilityDisclosureSection>(accessHeaders).expanded)
          .isFalse();
      await tester.tap(accessHeaders);
      await tester.pumpAndSettle();
      check(tester.widget<UtilityDisclosureSection>(accessHeaders).expanded)
          .isTrue();
      expect(find.text('Header Name'), findsOneWidget);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(HermesSettingsPage)),
      );
      check(container.read(hermesConfigProvider).enabled).isFalse();

      await tester.tap(
        find.byKey(const ValueKey<String>('hermes-onboarding-back-button')),
      );
      await tester.pumpAndSettle();

      check(harness.router.routeInformationProvider.value.uri.path)
          .equals(Routes.backendChooser);
      expect(find.byType(BackendChooserPage), findsOneWidget);
      check(container.read(hermesConfigProvider).enabled).isFalse();
      await harness.unmount(tester);
    },
  );

  testWidgets(
    'Direct onboarding opens the overview and returns to the chooser',
    (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => PlatformUiCapabilities.debugPlatformOverride = null);
      usePhoneViewport(tester);
      await initializeBackendOnboardingStorage();
      addTearDown(PreferencesStore.debugReset);
      final harness = BackendOnboardingHarness();
      addTearDown(harness.dispose);

      await tester.pumpWidget(
        harness.build(initialLocation: Routes.backendChooser),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // The welcome hero and the LibreChat row leave the last row below
      // the fold here.
      await tester.ensureVisible(find.text('Model Provider'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Model Provider'));
      await tester.pumpAndSettle();

      final route = harness.router.routeInformationProvider.value.uri;
      check(route.path).equals(Routes.directConnections);
      check(route.queryParameters['onboarding']).equals('true');
      check(harness.router.canPop()).isFalse();
      expect(find.byType(UtilityPageScaffold), findsOneWidget);
      expect(
        tester
            .widget<UtilityPageScaffold>(find.byType(UtilityPageScaffold))
            .maxWidth,
        480,
      );
      expect(
        find.byKey(const ValueKey<String>('direct-onboarding-back-button')),
        findsOneWidget,
      );
      expect(find.text('No Direct Connections Yet'), findsOneWidget);
      expect(find.text('Apple On-Device'), findsOneWidget);
      expect(find.text('Apple Private Cloud Compute'), findsOneWidget);
      expect(find.text('Direct Connections'), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('finish-direct-onboarding-button')),
        findsOneWidget,
      );
      final navigationBarBottom = tester
          .getBottomLeft(find.byType(ConduitAdaptiveCupertinoNavigationBar))
          .dy;
      final firstSectionTop = tester
          .getTopLeft(find.text('Apple Intelligence'))
          .dy;
      check(firstSectionTop - navigationBarBottom).isLessOrEqual(Spacing.xxxl);

      await tester.tap(
        find.byKey(const ValueKey<String>('direct-onboarding-back-button')),
      );
      await tester.pumpAndSettle();

      check(harness.router.routeInformationProvider.value.uri.path)
          .equals(Routes.backendChooser);
      expect(find.byType(BackendChooserPage), findsOneWidget);
      await harness.unmount(tester);
    },
  );

  testWidgets(
    'Direct onboarding opens retained profiles instead of forcing a new one',
    (tester) async {
      usePhoneViewport(tester);
      await initializeBackendOnboardingStorage();
      addTearDown(PreferencesStore.debugReset);
      FlutterSecureStorage.setMockInitialValues({
        'direct_connection_profiles_v1': DirectConnectionProfilesDocument([
          DirectConnectionProfile(
            id: 'retained-direct',
            name: 'Retained Direct',
            adapterKey: kOpenAiCompatibleAdapterKey,
            baseUrl: 'https://direct.example/v1',
            apiKey: 'secret-key',
          ),
        ]).encode(),
      });
      final harness = BackendOnboardingHarness();
      addTearDown(harness.dispose);

      await tester.pumpWidget(
        harness.build(initialLocation: Routes.backendChooser),
      );
      await tester.pumpAndSettle();

      // The welcome hero and the LibreChat row leave the last row below
      // the fold here.
      await tester.ensureVisible(find.text('Model Provider'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Model Provider'));
      await tester.pumpAndSettle();

      final route = harness.router.routeInformationProvider.value.uri;
      check(route.path).equals(Routes.directConnections);
      check(route.queryParameters['onboarding']).equals('true');
      expect(find.text('Retained Direct'), findsOneWidget);
      expect(find.text('Connect a Provider'), findsNothing);
      await harness.unmount(tester);
    },
  );

  testWidgets('Direct onboarding editor uses adaptive fields and navigation', (
    tester,
  ) async {
    usePhoneViewport(tester);
    await initializeBackendOnboardingStorage();
    addTearDown(PreferencesStore.debugReset);
    final harness = BackendOnboardingHarness();
    addTearDown(harness.dispose);

    await tester.pumpWidget(
      harness.build(
        initialLocation: '${Routes.directConnections}/new?onboarding=true',
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    expect(find.byType(UtilityPageScaffold), findsOneWidget);
    expect(
      tester
          .widget<UtilityPageScaffold>(find.byType(UtilityPageScaffold))
          .maxWidth,
      480,
    );
    expect(
      find.byKey(const ValueKey<String>('direct-editor-back-button')),
      findsOneWidget,
    );
    expect(find.byType(AccessibleFormField), findsNWidgets(3));
    expect(find.byType(ConduitInput), findsNothing);
    expect(find.text('For OpenAI-compatible APIs.'), findsNothing);
    expect(find.text('Connect with an OpenRouter API key.'), findsNothing);
    expect(find.text('Connect to Ollama Cloud with an API key.'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('direct-api-version-field')),
      findsNothing,
    );
    for (final selector in tester.widgetList<AdaptiveSegmentedSelector<Object>>(
      find.byType(AdaptiveSegmentedSelector),
    )) {
      check(selector.showIcons).isFalse();
    }
    for (final field in tester.widgetList<AdaptiveTextFormField>(
      find.byType(AdaptiveTextFormField),
    )) {
      check(field.cupertinoDecoration).isNotNull();
      check(field.cupertinoDecoration!.border).isNull();
    }

    final advancedToggle = find.byKey(
      const ValueKey<String>('direct-advanced-settings-toggle'),
    );
    await tester.ensureVisible(advancedToggle);
    await tester.pumpAndSettle();
    await tester.tap(advancedToggle);
    await tester.pumpAndSettle();

    expect(find.byType(AccessibleFormField), findsNWidgets(5));
    expect(
      find.byKey(const ValueKey<String>('direct-api-version-field')),
      findsOneWidget,
    );
    final addHeaderFinder = find.byKey(
      const ValueKey<String>('add-direct-custom-header-button'),
    );
    check(tester.widget<UtilityRow>(addHeaderFinder).onTap).isNull();
    await tester.enterText(
      find.descendant(
        of: find.byKey(
          const ValueKey<String>('direct-custom-header-name-field'),
        ),
        matching: find.byType(EditableText),
      ),
      'X.Test+Header',
    );
    await tester.pump();
    check(tester.widget<UtilityRow>(addHeaderFinder).onTap).isNotNull();
    await tester.enterText(
      find.descendant(
        of: find.byKey(
          const ValueKey<String>('direct-custom-header-value-field'),
        ),
        matching: find.byType(EditableText),
      ),
      'test-value',
    );
    await tester.pump();
    check(tester.widget<UtilityRow>(addHeaderFinder).onTap).isNotNull();

    expect(find.text('X.Test+Header'), findsOneWidget);
    expect(find.text('test-value'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('utility-route-back-button')),
    );
    await tester.pumpAndSettle();
    check(
      tester
          .widget<ConduitButton>(
            find.byKey(const ValueKey<String>('direct-editor-save-button')),
          )
          .onPressed,
    ).isNull();
    final apiKeyField = tester.widget<AdaptiveTextFormField>(
      find.descendant(
        of: find.byKey(const ValueKey<String>('direct-api-key-field')),
        matching: find.byType(AdaptiveTextFormField),
      ),
    );
    check(apiKeyField.cupertinoDecoration).isNotNull();

    await tester.tap(
      find.byKey(const ValueKey<String>('direct-editor-back-button')),
    );
    await tester.pumpAndSettle();

    final route = harness.router.routeInformationProvider.value.uri;
    check(route.path).equals(Routes.directConnections);
    check(route.queryParameters['onboarding']).equals('true');
    await harness.unmount(tester);
  });
}
