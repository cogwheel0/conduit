import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit/core/router/app_router.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart'
    show nativeAccountsDetailId;
import 'package:conduit/features/settings/pages/direct_connection_page_ids.dart';
import 'package:conduit/features/settings/pages/server_address_settings_pages.dart'
    show serverAddressesPageId;
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/views/settings_page_view.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/conduit_core.dart'
    show InMemoryKeyValueStore, InMemorySecureKeyValueStore;
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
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

final class _OpenWebUiPreferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.owui;
}

final class _SignedIn extends AuthStateManager {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated, token: 'token');

  void arrive() => state = const AsyncData(
    AuthState(status: AuthStatus.authenticated, token: 'token'),
  );

  void leave() =>
      state = const AsyncData(AuthState(status: AuthStatus.unauthenticated));
}

const _server = ServerConfig(
  id: 'openwebui',
  name: 'Open WebUI',
  url: 'https://openwebui.example',
  isActive: true,
);

/// The app root as far as Settings needs it: it attaches the controller.
final class _App extends ConsumerStatefulWidget {
  const _App();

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
    // Watched, as the app does: unwatched, it would not follow what the
    // redirects depend on.
    routerConfig: ref.watch(goRouterProvider),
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

/// The app's router and Settings pages, on Direct Connections with
/// [profiles] kept on this device; or, [signedIn] to Open WebUI, on Accounts.
Future<ProviderContainer> _pump(
  WidgetTester tester,
  List<DirectConnectionProfile> profiles, {
  bool signedIn = false,
  Map<String, String> stored = const {},
}) async {
  PreferencesStore.debugOverride(InMemoryKeyValueStore(<String, Object?>{}));
  addTearDown(PreferencesStore.debugReset);
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(
        InMemorySecureKeyValueStore({
          'direct_connection_profiles_v1': DirectConnectionProfilesDocument(
            profiles,
          ).encode(),
          ...stored,
        }),
      ),
      reviewerModeProvider.overrideWithValue(false),
      preferredBackendProvider.overrideWith(
        signedIn ? _OpenWebUiPreferred.new : _DirectPreferred.new,
      ),
      hermesConfigProvider.overrideWith(_NoHermes.new),
      authStateManagerProvider.overrideWith(
        signedIn ? _SignedIn.new : _SignedOut.new,
      ),
      activeServerProvider.overrideWith(
        (ref) async => signedIn ? _server : null,
      ),
      directMcpServersProvider.overrideWithBuild((ref, _) async => const []),
    ],
    retry: (_, _) => null,
  );
  await container.read(directConnectionProfilesProvider.future);
  await container.read(authStateManagerProvider.future);
  await container.read(activeServerProvider.future);
  final router = container.read(goRouterProvider)
    ..go(signedIn ? Routes.accounts : Routes.directConnections);
  addTearDown(() {
    NavigationService.detachRouter();
    router.dispose();
    container.dispose();
  });
  await tester.pumpWidget(
    UncontrolledProviderScope(container: container, child: const _App()),
  );
  await tester.pumpAndSettle();
  check(
    _open(tester),
  ).deepEquals([signedIn ? nativeAccountsDetailId : directConnectionsPageId]);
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

/// Links the system can open Conduit with, whoever made them.
const _links = [
  'conduit-debug://new?text=hello',
  'conduit://new${Routes.chat}?text=hello',
  'conduit://x${Routes.accounts}',
  'conduit://oauth/callback?code=x',
  'conduit:new',
  'https://chat.example.com/c/1',
  '/no/such/page',
];

void main() {
  testWidgets('a link opened while the app runs leaves its pages as they '
      'are', (tester) async {
    await _pump(tester, [_profile('a')]);
    _openPage(_pageId('a'));
    await tester.pumpAndSettle();
    final open = _open(tester);
    check(open).length.equals(2);

    const codec = JSONMethodCodec();
    for (final link in _links) {
      Object? taken;
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        SystemChannels.navigation.name,
        codec.encodeMethodCall(
          MethodCall('pushRouteInformation', {'location': link}),
        ),
        (reply) => taken = codec.decodeEnvelope(reply!),
      );
      await tester.pumpAndSettle();
      check(because: link, _open(tester)).deepEquals(open);
      // A link not taken is given back to the system, which has this app
      // open it again.
      check(because: link, taken).equals(true);
    }

    NavigationService.router.pop();
    await tester.pumpAndSettle();
    check(_open(tester)).deepEquals([directConnectionsPageId]);
  });

  testWidgets('a link that starts the app starts it as usual', (tester) async {
    addTearDown(tester.platformDispatcher.clearDefaultRouteNameTestValue);
    for (final link in _links) {
      tester.platformDispatcher.defaultRouteNameTestValue = link;
      final container = ProviderContainer();
      final router = container.read(goRouterProvider);
      check(
        because: link,
        router.routeInformationProvider.value.uri.toString(),
      ).equals(Routes.splash);
      NavigationService.detachRouter();
      router.dispose();
      container.dispose();
    }
  });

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

  testWidgets('Remove on a saved account that cannot be read asks, then takes '
      'it off Accounts and out of the store', (tester) async {
    const stored = {
      'id': 'librechat:tern',
      'server': {'baseUrl': 'https://tide.example.com'},
    };
    final container = await _pump(
      tester,
      const [],
      signedIn: true,
      stored: {
        LibreChatRegistryStore.key: jsonEncode({
          'version': 1,
          'accounts': [stored],
        }),
      },
    );
    final l10n = lookupAppLocalizations(const Locale('en'));
    final entry = find.text(l10n.libreChatAccountUnread);
    final remove = find.text(l10n.browserSignInRemove);
    Future<List<Object?>> saved() async =>
        (jsonDecode(
              (await container
                  .read(secureStorageProvider)
                  .read(key: LibreChatRegistryStore.key))!,
            ) as Map)['accounts']
            as List;
    await tester.scrollUntilVisible(
      remove,
      200,
      scrollable: find
          .descendant(
            of: find.byType(SettingsDetailPage),
            matching: find.byType(Scrollable),
          )
          .first,
    );

    await tester.tap(remove);
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.cancel));
    await tester.pumpAndSettle();
    check(entry.evaluate()).isNotEmpty();
    check(await saved()).deepEquals([stored]);

    await tester.tap(remove);
    await tester.pumpAndSettle();
    await tester.tap(remove.last);
    await tester.pumpAndSettle();
    check(entry.evaluate()).isEmpty();
    check(await saved()).isEmpty();
    check(_open(tester)).deepEquals([nativeAccountsDetailId]);
  });

  testWidgets('signing out leads away from a page of Settings and the one '
      'under it', (tester) async {
    final container = await _pump(tester, const [], signedIn: true);
    NavigationService.router.goNamed(
      RouteNames.settingsPage,
      pathParameters: {'id': directMcpPageId(null)},
    );
    await tester.pumpAndSettle();
    _openPage(_pageId());
    await tester.pumpAndSettle();
    check(_open(tester)).deepEquals([directMcpPageId(null), _pageId()]);

    (container.read(authStateManagerProvider.notifier) as _SignedIn).leave();
    // One frame tells the router; its redirect check follows 50 ms later.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // The sign-in page never settles; its transition ends in a second.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    check(NavigationService.router.state.matchedLocation)
        .equals(Routes.authentication);
    check(_open(tester)).isEmpty();
  });

  // As Settings opens Accounts, over its own pages, and as a link would.
  for (final (how, reach, left) in <(String, void Function(), List<String>)>[
    (
      'from Settings',
      () => _openPage(nativeAccountsDetailId),
      [directMcpPageId(null), nativeAccountsDetailId],
    ),
    (
      'by a link',
      () => NavigationService.router.go(Routes.accounts),
      [nativeAccountsDetailId],
    ),
  ]) {
    testWidgets('a session that ends on Accounts, opened $how, leads to Sign '
        'In, and from there to Accounts and back', (tester) async {
      final container = await _pump(tester, const [], signedIn: true);
      Future<void> frames() async {
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
      }

      final router = NavigationService.router
        ..goNamed(
          RouteNames.settingsPage,
          pathParameters: {'id': directMcpPageId(null)},
        );
      await frames();
      reach();
      await frames();
      check(_open(tester)).deepEquals(left);

      (container.read(authStateManagerProvider.notifier) as _SignedIn).leave();
      await frames();
      check(_open(tester)).isEmpty();
      check(router.state.matchedLocation).equals(Routes.authentication);

      // Its Manage Accounts, and a server's title there.
      final server = serverAddressesPageId(_server.id);
      unawaited(router.push(Routes.accounts));
      await frames();
      _openPage(server);
      await frames();
      check(_open(tester)).deepEquals([nativeAccountsDetailId, server]);
      router.refresh();
      await frames();
      check(_open(tester)).deepEquals([nativeAccountsDetailId, server]);

      for (final open in [
        [nativeAccountsDetailId],
        const <String>[],
      ]) {
        check(await tester.binding.handlePopRoute()).isTrue();
        await frames();
        check(_open(tester)).deepEquals(open);
      }
      check(router.state.matchedLocation).equals(Routes.authentication);

      // A link while signed out ends there too.
      router.go(Routes.accounts);
      await frames();
      router.refresh();
      await frames();
      check(router.state.matchedLocation).equals(Routes.authentication);
    });
  }

  testWidgets('switching to a signed-in account from Sign In leads to the '
      'chat', (tester) async {
    final container = await _pump(tester, const [], signedIn: true);
    final auth = container.read(authStateManagerProvider.notifier) as _SignedIn
      ..leave();
    Future<void> frames() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    final router = NavigationService.router..go(Routes.authentication);
    await frames();
    check(router.state.matchedLocation).equals(Routes.authentication);

    unawaited(router.push(Routes.accounts));
    await frames();
    check(_open(tester)).deepEquals([nativeAccountsDetailId]);

    auth.arrive();
    await frames();
    check(router.state.matchedLocation).equals(Routes.chat);
    check(_open(tester)).isEmpty();
  });
}
