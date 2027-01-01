import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit/features/release_notes/data/release_notes_repository.dart';
import 'package:conduit/features/release_notes/models/release_note.dart';
import 'package:conduit_core/features/release_notes/release_notes_bootstrap.dart';
import 'package:conduit/features/release_notes/release_notes_coordinator.dart';
import 'package:conduit/features/release_notes/widgets/release_notes_banner.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/shared/services/app_package_info.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugReset();
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
  });

  tearDown(() {
    PreferencesStore.debugReset();
  });

  testWidgets('fresh install stores current version and does not show sheet', (
    tester,
  ) async {
    await tester.pumpWidget(_app(authState: AuthNavigationState.authenticated));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text("What's New"), findsNothing);
    expect(
      PreferencesStore.getString(PreferenceKeys.lastSeenReleaseVersion),
      '3.3.2',
    );
  });

  testWidgets('fresh 4.0.1 install does not show the 4.0 update sheet', (
    tester,
  ) async {
    await captureReleaseNotesInstallProvenance();
    expect(
      PreferencesStore.getBool(
        PreferenceKeys.releaseNotesExistingInstallAtBootstrap,
      ),
      isFalse,
    );
    // Onboarding configures the install after startup; provenance must remain
    // fresh so that first-time users do not receive an update popup.
    await PreferencesStore.put(
      PreferenceKeys.activeServerId,
      'newly-configured-server',
    );

    await tester.pumpWidget(
      _app(
        authState: AuthNavigationState.authenticated,
        packageVersion: '4.0.1',
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text("What's New"), findsNothing);
    expect(
      PreferencesStore.getString(PreferenceKeys.lastSeenReleaseVersion),
      '4.0.1',
    );
  });

  testWidgets('existing install with no marker shows the first 4.0 banner', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.activeServerId: 'existing-server',
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    await captureReleaseNotesInstallProvenance();
    expect(
      PreferencesStore.getBool(
        PreferenceKeys.releaseNotesExistingInstallAtBootstrap,
      ),
      isTrue,
    );

    await tester.pumpWidget(
      _app(
        authState: AuthNavigationState.authenticated,
        packageVersion: '4.0.1',
        showBanner: true,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text("What's New in 4.0.1"), findsOneWidget);
    expect(find.text("What's New"), findsNothing);
    expect(find.text('Welcome to Conduit 4.0.'), findsNothing);
  });

  testWidgets('existing 4.0.0 install shows the bundled 4.0.1 banner', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.lastSeenReleaseVersion: '4.0.0',
      PreferenceKeys.activeServerId: 'existing-server',
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());

    await tester.pumpWidget(
      _app(
        authState: AuthNavigationState.authenticated,
        packageVersion: '4.0.1',
        showBanner: true,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text("What's New in 4.0.1"), findsOneWidget);
    expect(
      PreferencesStore.getString(PreferenceKeys.lastSeenReleaseVersion),
      '4.0.1',
    );
  });

  // What 4.4.0 leaves behind for each. It recorded no version for LibreChat
  // nor for an Apple model.
  final direct = DirectConnectionProfile(
    id: 'pier',
    name: 'Pier',
    adapterKey: 'ollama',
    baseUrl: 'http://pier.example:11434',
  );
  const hermes = HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example/v1',
    apiKey: 'key',
  );
  const signedIn = AuthNavigationState.authenticated;
  const needsLogin = AuthNavigationState.needsLogin;
  for (final (name, stored, ready) in [
    (
      'Open WebUI',
      {PreferenceKeys.lastSeenReleaseVersion: '4.4.0'},
      <Override>[],
    ),
    (
      'LibreChat',
      {PreferenceKeys.preferredBackend: PreferredBackend.libreChat.name},
      [libreChatAuthNavigationStateProvider.overrideWithValue(signedIn)],
    ),
    (
      'Direct',
      {
        PreferenceKeys.lastSeenReleaseVersion: '4.4.0',
        PreferenceKeys.preferredBackend: PreferredBackend.direct.name,
        PreferenceKeys.directConnectionsConfigured: true,
      },
      [
        effectiveDirectConnectionProfilesProvider.overrideWithValue(
          AsyncData([direct]),
        ),
      ],
    ),
    (
      'an Apple model',
      {PreferenceKeys.preferredBackend: PreferredBackend.direct.name},
      [
        effectiveDirectConnectionProfilesProvider.overrideWithValue(
          AsyncData([DirectConnectionProfile.appleOnDevice()]),
        ),
      ],
    ),
    (
      'Hermes',
      {
        PreferenceKeys.lastSeenReleaseVersion: '4.4.0',
        PreferenceKeys.preferredBackend: PreferredBackend.hermes.name,
        PreferenceKeys.hermesEnabled: true,
      },
      [hermesConfigProvider.overrideWithBuild((_, _) => hermes)],
    ),
  ]) {
    testWidgets('an update is told with $name alone', (tester) async {
      SharedPreferences.setMockInitialValues({
        PreferenceKeys.releaseNotesExistingInstallAtBootstrap: false,
        ...stored,
      });
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      await captureReleaseNotesInstallProvenance();

      await tester.pumpWidget(
        _app(
          authState: name == 'Open WebUI' ? signedIn : needsLogin,
          packageVersion: '4.5.0',
          showBanner: true,
          overrides: ready,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text("What's New in 4.5.0"), findsOneWidget);
      expect(
        PreferencesStore.getString(PreferenceKeys.lastSeenReleaseVersion),
        '4.5.0',
      );
    });

    testWidgets('a fresh installation with $name is told nothing', (
      tester,
    ) async {
      await captureReleaseNotesInstallProvenance();
      // Set up after the start.
      for (final MapEntry(:key, :value) in stored.entries) {
        if (key == PreferenceKeys.lastSeenReleaseVersion) continue;
        await PreferencesStore.put(key, value);
      }

      await tester.pumpWidget(
        _app(
          authState: name == 'Open WebUI' ? signedIn : needsLogin,
          packageVersion: '4.5.0',
          showBanner: true,
          overrides: ready,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byKey(releaseNotesBannerKey), findsNothing);
      expect(
        PreferencesStore.getString(PreferenceKeys.lastSeenReleaseVersion),
        '4.5.0',
      );
    });
  }

  testWidgets('LibreChat waits for its own sign-in', (tester) async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.lastSeenReleaseVersion: '3.3.1',
      PreferenceKeys.preferredBackend: PreferredBackend.libreChat.name,
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());

    await tester.pumpWidget(
      _app(
        showBanner: true,
        overrides: [
          libreChatAuthNavigationStateProvider.overrideWithValue(
            AuthNavigationState.needsLogin,
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byKey(releaseNotesBannerKey), findsNothing);
    expect(
      PreferencesStore.getString(PreferenceKeys.lastSeenReleaseVersion),
      '3.3.1',
    );
  });

  testWidgets('does not show before the user is authenticated', (tester) async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.lastSeenReleaseVersion: '3.3.1',
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());

    await tester.pumpWidget(_app(authState: AuthNavigationState.needsLogin));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text("What's New"), findsNothing);
    expect(
      PreferencesStore.getString(PreferenceKeys.lastSeenReleaseVersion),
      '3.3.1',
    );
  });

  testWidgets('authenticated update shows banner without opening sheet', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.lastSeenReleaseVersion: '3.3.1',
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());

    await tester.pumpWidget(
      _app(authState: AuthNavigationState.authenticated, showBanner: true),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text("What's New in 3.3.2"), findsOneWidget);
    expect(find.text("What's New"), findsNothing);
    expect(find.text('Hi, this update is bundled with the app.'), findsNothing);
    expect(find.text('Done'), findsNothing);

    expect(
      PreferencesStore.getString(PreferenceKeys.lastSeenReleaseVersion),
      '3.3.2',
    );
  });

  testWidgets('banner opens the sheet and remains until explicitly closed', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.lastSeenReleaseVersion: '3.3.1',
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());

    await tester.pumpWidget(
      _app(authState: AuthNavigationState.authenticated, showBanner: true),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();

    expect(find.byKey(releaseNotesBannerKey), findsOneWidget);
    expect(find.text("What's New in 3.3.2"), findsOneWidget);
    expect(find.text("What's New"), findsNothing);
    expect(find.text('Done'), findsNothing);
    expect(
      PreferencesStore.getString(
        PreferenceKeys.releaseNotesBannerPreviousVersion,
      ),
      '3.3.1',
    );

    await tester.tap(find.byKey(releaseNotesBannerKey));
    await tester.pumpAndSettle();
    expect(
      find.text('Hi, this update is bundled with the app.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(releaseNotesBannerCloseKey));
    await tester.pumpAndSettle();
    expect(find.byKey(releaseNotesBannerKey), findsNothing);
    expect(
      PreferencesStore.getString(
        PreferenceKeys.releaseNotesBannerPreviousVersion,
      ),
      isNull,
    );
  });

  testWidgets('undismissed chat banner is restored on the next launch', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.lastSeenReleaseVersion: '3.3.2',
      PreferenceKeys.releaseNotesBannerPreviousVersion: '3.3.1',
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());

    await tester.pumpWidget(
      _app(authState: AuthNavigationState.authenticated, showBanner: true),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();

    expect(find.byKey(releaseNotesBannerKey), findsOneWidget);
    expect(find.text("What's New in 3.3.2"), findsOneWidget);
    expect(find.text('Hi, this update is bundled with the app.'), findsNothing);
  });

  testWidgets('undismissed banner reloads its notes after a locale change', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.lastSeenReleaseVersion: '3.3.2',
      PreferenceKeys.releaseNotesBannerPreviousVersion: '3.3.1',
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());

    await tester.pumpWidget(
      _app(authState: AuthNavigationState.authenticated, showBanner: true),
    );
    await tester.pump(const Duration(milliseconds: 100));

    await tester.pumpWidget(
      _app(
        authState: AuthNavigationState.authenticated,
        showBanner: true,
        locale: const Locale('es'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(releaseNotesBannerKey));
    await tester.pumpAndSettle();
    expect(
      find.text('Hola, esta actualización está incluida.'),
      findsOneWidget,
    );
  });

  testWidgets('does not publish notes loaded for an obsolete locale', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.lastSeenReleaseVersion: '3.3.1',
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    final repository = _DeferredReleaseNotesRepository();
    final locale = ValueNotifier(const Locale('en'));
    addTearDown(locale.dispose);

    await tester.pumpWidget(
      _app(
        authState: AuthNavigationState.authenticated,
        showBanner: true,
        repository: repository,
        localeListenable: locale,
      ),
    );
    await tester.pump();
    expect(repository.requestedLocales, [const Locale('en')]);

    locale.value = const Locale('es');
    await tester.pump(const Duration(milliseconds: 100));
    repository.complete(
      const Locale('en'),
      _releaseNotes(intro: 'English notes loaded too late.'),
    );
    await tester.idle();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byKey(releaseNotesBannerKey), findsNothing);
    expect(
      PreferencesStore.getString(PreferenceKeys.lastSeenReleaseVersion),
      '3.3.1',
    );
    expect(find.text('English notes loaded too late.'), findsNothing);
  });

  testWidgets('authenticated iOS banner opens the donation link sheet', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.lastSeenReleaseVersion: '3.3.1',
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());

    await tester.pumpWidget(
      _app(
        authState: AuthNavigationState.authenticated,
        platform: TargetPlatform.iOS,
        showBanner: true,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text("What's New in 3.3.2"), findsOneWidget);
    expect(find.text("What's New"), findsNothing);
    expect(find.text('Buy Me a Coffee'), findsNothing);

    await tester.tap(find.byKey(releaseNotesBannerKey));
    await tester.pumpAndSettle();

    expect(find.text("What's New in 3.3.2"), findsOneWidget);
    expect(find.text("What's New"), findsOneWidget);
    expect(find.text('Buy Me a Coffee'), findsOneWidget);
    expect(find.text('GitHub Sponsors'), findsNothing);

    await tester.pumpAndSettle();
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    expect(
      PreferencesStore.getString(PreferenceKeys.lastSeenReleaseVersion),
      '3.3.2',
    );
  });
}

class _FakeNotesBundle extends CachingAssetBundle {
  static const _document = {
    'notes': [
      {
        'version': '3.3.2',
        'title': 'A more private way to share updates',
        'intro': 'Hi, this update is bundled with the app.',
        'bullets': [
          {'text': 'Baked changelog'},
          {'text': 'Localized copy'},
        ],
      },
      {
        'version': '4.5.0',
        'title': 'Conduit 4.5',
        'intro': 'Welcome to Conduit 4.5.',
        'bullets': [
          {'text': 'For every backend'},
        ],
      },
      {
        'version': '4.0.1',
        'title': 'Conduit 4.0',
        'intro': 'Welcome to Conduit 4.0.',
        'bullets': [
          {'text': 'Local-first chats'},
          {'text': 'Direct and Hermes backends'},
        ],
      },
    ],
  };

  static const _spanishDocument = {
    'notes': [
      {
        'version': '3.3.2',
        'title': 'Novedades',
        'intro': 'Hola, esta actualización está incluida.',
        'bullets': [
          {'text': 'Registro incluido'},
          {'text': 'Texto localizado'},
        ],
      },
    ],
  };

  @override
  Future<ByteData> load(String key) async {
    final document = switch (key) {
      'assets/release_notes/en.json' => _document,
      'assets/release_notes/es.json' => _spanishDocument,
      _ => null,
    };
    if (document != null) {
      return ByteData.sublistView(
        Uint8List.fromList(utf8.encode(jsonEncode(document))),
      );
    }
    throw FlutterError('missing asset: $key');
  }
}

class _DeferredReleaseNotesRepository extends ReleaseNotesRepository {
  final requestedLocales = <Locale>[];
  final _loads = <Locale, Completer<List<ReleaseNote>>>{};

  @override
  Future<List<ReleaseNote>> load(Locale locale) {
    requestedLocales.add(locale);
    return (_loads[locale] ??= Completer<List<ReleaseNote>>()).future;
  }

  void complete(Locale locale, List<ReleaseNote> notes) {
    _loads[locale]!.complete(notes);
  }
}

List<ReleaseNote> _releaseNotes({required String intro}) => [
  ReleaseNote(
    version: '3.3.2',
    title: 'Localized release',
    intro: intro,
    bullets: const ['Localized feature'],
  ),
];

Widget _app({
  AuthNavigationState authState = AuthNavigationState.needsLogin,
  List<Override> overrides = const [],
  TargetPlatform platform = TargetPlatform.android,
  bool showBanner = false,
  String packageVersion = '3.3.2',
  Locale locale = const Locale('en'),
  ReleaseNotesRepository? repository,
  ValueListenable<Locale>? localeListenable,
}) {
  final coordinator = ReleaseNotesCoordinator(
    repository:
        repository ?? ReleaseNotesRepository(bundle: _FakeNotesBundle()),
    child: Scaffold(
      body: showBanner
          ? const Column(children: [Text('Home'), ReleaseNotesBanner()])
          : const Text('Home'),
    ),
  );
  final home = localeListenable == null
      ? coordinator
      : ValueListenableBuilder<Locale>(
          valueListenable: localeListenable,
          child: coordinator,
          builder: (context, activeLocale, child) => Localizations.override(
            context: context,
            locale: activeLocale,
            child: child,
          ),
        );

  final app = MaterialApp(
    theme: ThemeData(platform: platform),
    locale: locale,
    navigatorKey: NavigationService.navigatorKey,
    localizationsDelegates: conduitLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: home,
  );

  return ProviderScope(
    overrides: [
      authNavigationStateProvider.overrideWithValue(authState),
      ...overrides,
      packageInfoProvider.overrideWith(
        (ref) async => PackageInfo(
          appName: 'Conduit',
          packageName: 'app.cogwheel.conduit',
          version: packageVersion,
          buildNumber: '132',
        ),
      ),
    ],
    child: app,
  );
}
