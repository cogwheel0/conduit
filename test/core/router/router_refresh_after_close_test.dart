import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/router/app_router.dart';
import 'package:conduit/features/settings/pages/direct_connection_page_ids.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/views/settings_page_view.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/flutter_secure_key_value_store.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/conduit_core.dart' show InMemoryKeyValueStore;
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

final class _DirectPreferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.direct;

  @override
  Future<void> set(PreferredBackend backend) async => state = backend;
}

final class _NoHermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig();
}

final class _SignedOut extends AuthStateManager {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.unauthenticated);
}

/// The app root as far as Settings needs it: it attaches the controller.
final class _App extends ConsumerStatefulWidget {
  const _App(this.router);

  final GoRouter router;

  @override
  ConsumerState<_App> createState() => _AppState();
}

final class _AppState extends ConsumerState<_App> {
  @override
  void initState() {
    super.initState();
    ref.read(settingsControllerProvider).attach(ref);
  }

  @override
  Widget build(BuildContext context) => MaterialApp.router(
    routerConfig: widget.router,
    localizationsDelegates: conduitLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
  );
}

DirectConnectionProfile _profile(String id) => DirectConnectionProfile(
  id: id,
  name: 'Provider $id',
  adapterKey: 'openai-compatible',
  baseUrl: 'https://$id.example/v1',
  manualModelIds: const ['model'],
);

String _pageId([String? profileId]) =>
    directConnectionPageId(DirectConnectionEditorSource.local, profileId);

/// The pages of Settings open now, first to top.
List<String> _open(WidgetTester tester) => [
  for (final page in tester.widgetList<SettingsDetailPage>(
    find.byType(SettingsDetailPage, skipOffstage: false),
  ))
    page.detailId,
];

/// The app's router and Settings pages, on Direct Connections, with
/// [profiles] kept on this device.
Future<ProviderContainer> _pump(
  WidgetTester tester,
  List<DirectConnectionProfile> profiles,
) async {
  PreferencesStore.debugOverride(InMemoryKeyValueStore(<String, Object?>{}));
  addTearDown(PreferencesStore.debugReset);
  FlutterSecureStorage.setMockInitialValues({
    'direct_connection_profiles_v1': DirectConnectionProfilesDocument(profiles)
        .encode(),
  });
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
      reviewerModeProvider.overrideWithValue(false),
      preferredBackendProvider.overrideWith(_DirectPreferred.new),
      hermesConfigProvider.overrideWith(_NoHermes.new),
      authStateManagerProvider.overrideWith(_SignedOut.new),
      activeServerProvider.overrideWith((ref) async => null),
      directMcpServersProvider.overrideWithBuild((ref, _) async => const []),
    ],
    retry: (_, _) => null,
  );
  await container.read(directConnectionProfilesProvider.future);
  await container.read(authStateManagerProvider.future);
  await container.read(activeServerProvider.future);
  final router = container.read(goRouterProvider)..go(Routes.directConnections);
  addTearDown(() {
    NavigationService.detachRouter();
    router.dispose();
    container.dispose();
  });
  await tester.pumpWidget(
    UncontrolledProviderScope(container: container, child: _App(router)),
  );
  await tester.pumpAndSettle();
  check(_open(tester)).deepEquals([directConnectionsPageId]);
  return container;
}

void _openPage(String id) => unawaited(
  NavigationService.router.pushNamed(
    RouteNames.settingsPage,
    pathParameters: {'id': id},
  ),
);

/// Taps Delete on the open page of provider [id], which asks first.
Future<void> _askToDelete(WidgetTester tester, String id) async {
  final key = directConnectionEditorKey(DirectConnectionEditorSource.local, id);
  final delete = find.byKey(
    ValueKey<String>('settings-row-${directConnectionRowId('delete', key)}'),
  );
  await tester.scrollUntilVisible(
    delete,
    200,
    scrollable: find
        .descendant(
          of: find.byType(SettingsDetailPage),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await tester.tap(delete);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a Direct connection saved closes its page for good', (
    tester,
  ) async {
    final container = await _pump(tester, [_profile('one')]);
    _openPage(_pageId());
    await tester.pumpAndSettle();
    check(_open(tester)).deepEquals([directConnectionsPageId, _pageId()]);

    await tester.enterText(find.byType(EditableText).last, 'home-secret');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.check));
    // The next frame comes only after the redirects are checked again.
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();

    check(container.read(directConnectionProfilesProvider).requireValue).length
        .equals(2);
    check(_open(tester)).deepEquals([directConnectionsPageId]);
  });

  testWidgets('a Direct connection deleted closes its page for good', (
    tester,
  ) async {
    final container = await _pump(tester, [_profile('one'), _profile('two')]);
    _openPage(_pageId('two'));
    await tester.pumpAndSettle();

    await _askToDelete(tester, 'two');
    await tester.tap(find.text('Delete').last);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();

    check(container.read(directConnectionProfilesProvider).requireValue).length
        .equals(1);
    check(_open(tester)).deepEquals([directConnectionsPageId]);
  });
}
