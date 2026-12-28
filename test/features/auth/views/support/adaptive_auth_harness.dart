import 'dart:async';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/browser_auth_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit/features/auth/views/authentication_route.dart';
import 'package:conduit/features/auth/views/backend_chooser_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/features/auth/views/server_connection_page.dart';
import 'package:conduit/features/direct_connections/views/direct_connection_editor_page.dart';
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit/features/direct_connections/services/apple_pcc_adapter.dart';
import 'package:conduit/features/direct_connections/views/direct_connections_page.dart';
import 'package:conduit/features/hermes/views/hermes_settings_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:conduit/platform/flutter_secure_key_value_store.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/features/direct_connections/providers/apple_pcc_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';

class AdaptiveAuthHarness {
  AdaptiveAuthHarness({
    required this.server,
    this.platform = TargetPlatform.android,
    this.backendConfig = const BackendConfig(),
    this.disableAnimations = false,
    this.textScaler,
    this.appleOnDeviceStatus,
    this.applePccStatus,
    this.accountlessBackendUsable = false,
    this.authActions,
    this.httpsOfPassword,
    this.savedUsername,
    this.savedAuthType,
    this.savedAccountId,
    this.lastSignedInWithPastedToken = false,
    this.serverSays,
    this.addingAccountFrom,
    this.abandonablePendingSignIn = false,
    this.accountsController,
    this.savedServersError,
    this.replyBeingWritten = false,
    this.browserSupported = false,
    this.browserSignInConfig,
    this.chosenBrowserSignIn,
    this.authState,
    this.activeServer,
    this.noServerInUse = false,
    this.savedAccounts = const [],
    this.libreChatAccounts = const [],
    this.saveServerSettings,
  }) {
    when(() => _storage.getSavedCredentials()).thenAnswer((_) async {
      await savedSignInHeld?.future;
      return savedUsername == null
          ? null
          : {
              'username': savedUsername!,
              // The account in use's, whichever server the page is for.
              'serverId': savedAccountId ?? (activeServer ?? server).id,
              'authType': ?savedAuthType,
            };
    });
    when(
      () => _storage.lastSignedInWithPastedToken(server.id),
    ).thenAnswer((_) async => lastSignedInWithPastedToken);
    when(() => _storage.getAuthTokenStrict()).thenAnswer((_) async => '');
    when(() => _storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => _storage.saveLocalUser(null)).thenAnswer((_) async {});
    when(() => _storage.saveLocalUserAvatar(null)).thenAnswer((_) async {});
    when(() => _storage.getReviewerMode()).thenAnswer((_) async => false);
    when(() => _storage.endpointSelection).thenReturn(const {});
    when(
      () => _storage.droppedBrowserSessions,
    ).thenAnswer((_) => const Stream.empty());
    when(
      () => _storage.sweepOrphanBrowserSignInSessions(),
    ).thenAnswer((_) async => const []);
    when(() => _storage.getOpenWebUiRegistryStrict()).thenAnswer((_) async {
      if (savedServersError case final error?) throw error;
      return OpenWebUiRegistry.empty;
    });
    if (authActions != null) {
      // A sign-in attempt first saves the server it was opened for.
      registerFallbackValue(server);
      when(
        () => _storage.selectUnauthenticatedServerConfig(
          any(),
          canCommit: any(named: 'canCommit'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
          joins: any(named: 'joins'),
          onWriting: any(named: 'onWriting'),
          publish: any(named: 'publish'),
        ),
      ).thenAnswer((_) async => true);
      registerFallbackValue(const BackendConfig());
      when(() => _storage.getLocalBackendConfig())
          .thenAnswer((_) async => null);
      when(() => _storage.saveLocalBackendConfig(any()))
          .thenAnswer((_) async => saveServerSettings?.call());
      when(() => _storage.saveLocalTransportOptions(any()))
          .thenAnswer((_) async {});
    }
  }

  final ServerConfig server;

  /// How saving what the server offers goes, as a sign-in begins; null: well.
  final Future<void> Function()? saveServerSettings;
  final TargetPlatform platform;
  final BackendConfig? backendConfig;
  final bool disableAnimations;
  final TextScaler? textScaler;
  final PlatformPccStatus? appleOnDeviceStatus;
  final PlatformPccStatus? applePccStatus;

  /// Whether an Apple, Direct, or Hermes backend already works, as when Open
  /// WebUI is added from settings rather than during first-time setup.
  final bool accountlessBackendUsable;

  /// Replaces the sign-in actions, so a test controls the outcome of an attempt.
  final AuthActions? authActions;

  /// Where the selected server's client found a password has to go, but for
  /// LDAP.
  final String? httpsOfPassword;

  /// The same for LDAP.
  String? httpsOfLdap;

  /// The username of the sign-in saved on the device, if any.
  final String? savedUsername;

  /// The account it is of, when it is not the one in use.
  final String? savedAccountId;

  /// How that saved sign-in was made (`AuthTypes`), when it says.
  final String? savedAuthType;

  /// Whether the account keeps that its last sign-in was a pasted token
  /// whose saved sign-in the core cleared after the server refused it.
  final bool lastSignedInWithPastedToken;

  /// What the server's `/api/config` answers a page opened without it;
  /// null when it cannot be reached. A test may change it between asks.
  BackendConfig? serverSays;

  /// When set, the server's answer waits for it.
  Completer<void>? serverAnswerHeld;

  /// When set, reading the saved sign-in waits for it.
  Completer<void>? savedSignInHeld;

  /// What `/health` answers when `/api/config` gives nothing to read.
  HealthCheckResult serverHealth = HealthCheckResult.unreachable;

  /// The account another one is being added from, if one is.
  final String? addingAccountFrom;

  /// Whether the active account is an added one whose sign-in never
  /// finished, which sign-in pages offer to drop.
  final bool abandonablePendingSignIn;

  /// Replaces the account actions, so a test sees which it asked for.
  final OpenWebUiAccountsController? accountsController;

  /// What reading the saved servers fails with, as a Keychain error does.
  final Object? savedServersError;

  /// Whether a reply is still being written that leaving the active account
  /// would stop.
  final bool replyBeingWritten;

  /// How many times the replies being written were stopped.
  int repliesStopped = 0;

  /// Whether the device has a system browser that can sign in.
  final bool browserSupported;

  /// The browser sign-in settings saved for the server's accounts, if any.
  final BrowserSignInConfig? browserSignInConfig;

  /// Browser sign-in settings chosen on Add Server, handed to the sign-in
  /// page with the server.
  final BrowserSignInConfig? chosenBrowserSignIn;

  /// The auth state the page opens with, as the auth manager left it.
  final AuthState? authState;

  /// The account in use, when it is not the one [server] adds.
  final ServerConfig? activeServer;

  /// Whether no Open WebUI account is in use, as while LibreChat has the chats.
  final bool noServerInUse;

  /// The saved Open WebUI accounts, the one in use among them.
  final List<ServerConfig> savedAccounts;

  /// The saved LibreChat accounts.
  final List<LibreChatAccount> libreChatAccounts;

  /// The account taken into use since the page opened ([switchTo]).
  ServerConfig? _switchedTo;

  /// Takes [account] into use, as a tap on it in Accounts does.
  void switchTo(WidgetTester tester, ServerConfig account) {
    _switchedTo = account;
    ProviderScope.containerOf(tester.element(find.byType(Navigator).first))
        .invalidate(activeServerProvider);
  }

  /// When set, reading the account in use waits for it.
  Completer<void>? activeServerHeld;

  /// When set, whether an added account can be dropped is known only once it
  /// ends, as while something else holds storage's lock.
  Future<void>? abandonableHeld;

  /// The device storage, for a test to see what was saved.
  OptimizedStorageService get storage => _storage;
  final _MockOptimizedStorageService _storage = _MockOptimizedStorageService();
  final ErrorWidgetBuilder _previousErrorWidgetBuilder = ErrorWidget.builder;
  final void Function(FlutterErrorDetails)? _previousFlutterOnError =
      FlutterError.onError;

  /// When set, the route rebuilds the page as the app's router does when the
  /// route's `extra` is gone: with no server or backend config.
  final routeExtraLost = ValueNotifier<bool>(false);

  late GoRouter router;
  bool _disposed = false;


  /// Whether what [signOutUnfinished] left was cleared since.
  bool cleared = false;

  /// An earlier sign-out is unfinished on the device, and the start could
  /// not finish it; whether it [clears] when asked again, once [answers].
  void signOutUnfinished({required bool clears, Future<void>? answers}) {
    var asked = 0;
    registerFallbackValue(() => true);
    when(
      () => _storage.clearAuthDataIf(canClear: any(named: 'canClear'), whose: any(named: 'whose')),
    ).thenAnswer((call) async {
      final first = asked++ == 0;
      if (!first) await answers;
      if (first || !clears) throw StateError('refused');
      return cleared = (call.namedArguments[#canClear] as bool Function())();
    });
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore({PreferenceKeys.incompleteLogoutFence: true}),
    );
    addTearDown(PreferencesStore.debugReset);
  }

  Widget build({required String initialLocation}) {
    PlatformUiCapabilities.debugPlatformOverride = platform;
    router = GoRouter(
      initialLocation: initialLocation,
      routes: [
        GoRoute(
          path: Routes.authentication,
          name: RouteNames.authentication,
          builder: (_, state) => ValueListenableBuilder<bool>(
            valueListenable: routeExtraLost,
            builder: (_, extraLost, _) => switch (state.extra) {
              _ when extraLost => const AuthenticationRoute(),
              final AuthFlowConfig handed => AuthenticationRoute(
                serverConfig: handed.serverConfig,
                backendConfig: handed.backendConfig,
                browserSignIn: handed.browserSignIn,
              ),
              _ => AuthenticationRoute(
                serverConfig: server,
                backendConfig: backendConfig,
                browserSignIn: chosenBrowserSignIn,
              ),
            },
          ),
        ),
        // A stand-in for the in-app SSO page: what matters is leaving it.
        GoRoute(
          path: Routes.ssoAuth,
          name: RouteNames.ssoAuth,
          builder: (_, _) => const Center(child: Text('SSO page')),
        ),
        // A stand-in for the sign-in proxy's page, as the SSO page's.
        GoRoute(
          path: Routes.proxyAuth,
          name: RouteNames.proxyAuth,
          builder: (_, state) => ProxyPageStandIn(
            config: state.extra is ProxyAuthConfig
                ? state.extra as ProxyAuthConfig
                : null,
          ),
        ),
        GoRoute(
          path: Routes.serverConnection,
          name: RouteNames.serverConnection,
          builder: (_, state) => ServerConnectionPage(
            handoff: state.extra is ServerConnectionHandoff
                ? state.extra as ServerConnectionHandoff
                : null,
          ),
        ),
        GoRoute(
          path: Routes.addServer,
          name: RouteNames.addServer,
          builder: (_, state) => ServerConnectionPage(
            addingAccount: true,
            serverId: switch (state.extra) {
              final String serverId => serverId,
              ServerConnectionHandoff(:final serverId) => serverId,
              _ => null,
            },
            handoff: state.extra is ServerConnectionHandoff
                ? state.extra as ServerConnectionHandoff
                : null,
          ),
        ),
        GoRoute(
          path: Routes.backendChooser,
          name: RouteNames.backendChooser,
          builder: (_, _) => const BackendChooserPage(),
        ),
        GoRoute(
          path: Routes.accounts,
          name: RouteNames.accounts,
          builder: (_, _) => const Text('Saved accounts'),
        ),
        GoRoute(
          path: Routes.chat,
          name: RouteNames.chat,
          builder: (_, _) => const SizedBox(key: ValueKey<String>('chat')),
        ),
      ],
    );
    return ProviderScope(
      overrides: [
        if (authActions != null) ...[
          authActionsProvider.overrideWithValue(authActions!),
          // A sign-in attempt first waits for the API client of the selected
          // server.
          apiServiceProvider.overrideWithValue(_selectedServerApi()),
        ],
        // A page opened without what the server offers asks it.
        if (authActions == null && backendConfig == null)
          apiServiceProvider.overrideWith((ref) {
            ref.watch(activeServerProvider);
            return _selectedServerApi();
          }),
        accountlessPrimaryBackendUsableProvider.overrideWithValue(
          accountlessBackendUsable,
        ),
        optimizedStorageServiceProvider.overrideWithValue(_storage),
        openWebUiAccountsProvider.overrideWith(
          (_) async => [
            for (final account in savedAccounts)
              OpenWebUiAccountEntry(
                account: OpenWebUiAccount(id: account.id, serverId: account.id),
                server: OpenWebUiServer(
                  id: account.id,
                  name: account.name,
                  endpoints: [
                    OpenWebUiEndpoint(id: account.id, url: account.url),
                  ],
                ),
                summary: const OpenWebUiAccountSummary(),
                isActive: account.id == (activeServer ?? server).id,
                hasSession: account.id != (activeServer ?? server).id,
              ),
          ],
        ),
        libreChatRegistryProvider.overrideWithBuild(
          (_, _) async => LibreChatRegistry(accounts: libreChatAccounts),
        ),
        if (authState case final state?)
          authStateManagerProvider.overrideWith(() => _AuthStateAs(state)),
        // Only an addition's own sign-in can be abandoned.
        if (addingAccountFrom ??
                (abandonablePendingSignIn ? 'ada-account' : null)
            case final from?)
          accountAdditionOriginProvider.overrideWith(
            () => _AddingAccountFrom(from),
          ),
        // Answered here, not read from the mocked storage: a read that fails
        // keeps the connection page from leaving an addition.
        pendingSignInAbandonableProvider.overrideWith(
          (_) async {
            await abandonableHeld;
            return abandonablePendingSignIn;
          },
        ),
        if (replyBeingWritten) ...[
          accountChangeReplyGuardProvider.overrideWithValue(() => true),
          accountChangeStopRepliesProvider.overrideWithValue(
            () => repliesStopped++,
          ),
        ],
        if (accountsController != null)
          openWebUiAccountsControllerProvider.overrideWithValue(
            accountsController!,
          ),
        activeServerProvider.overrideWith((_) async {
          await activeServerHeld?.future;
          return _switchedTo ??
              activeServer ??
              (noServerInUse ? null : server);
        }),
        if (browserSupported) ...[
          browserAuthPortProvider.overrideWithValue(
            const _SupportedBrowserAuthPort(),
          ),
          browserSignInConfigProvider.overrideWith(
            (ref, account) async => browserSignInConfig,
          ),
        ],
        appleOnDeviceStatusProvider.overrideWith(
          (_) async => appleOnDeviceStatus ?? _unavailableAppleStatus(),
        ),
        applePccStatusProvider.overrideWith(
          (_) async => applePccStatus ?? _unavailableAppleStatus(),
        ),
      ],
      child: MaterialApp.router(
        theme: ThemeData(platform: platform),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: disableAnimations,
            textScaler: textScaler,
          ),
          child: child!,
        ),
        routerConfig: router,
      ),
    );
  }

  ApiService _selectedServerApi() {
    final api = _MockApiService();
    when(() => api.authToken).thenReturn(null);
    when(() => api.httpsOfPassword(ldap: false)).thenReturn(httpsOfPassword);
    when(
      () => api.httpsOfPassword(ldap: true),
    ).thenAnswer((_) => httpsOfLdap);
    when(() => api.serverConfig).thenAnswer((_) => _switchedTo ?? server);
    when(api.verifyAndGetConfig).thenAnswer((_) async {
      await serverAnswerHeld?.future;
      return serverSays;
    });
    when(
      api.checkHealthWithProxyDetection,
    ).thenAnswer((_) async => serverHealth);
    return api;
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    dispose();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    PlatformUiCapabilities.debugPlatformOverride = null;
    router.dispose();
    routeExtraLost.dispose();
    ErrorWidget.builder = _previousErrorWidgetBuilder;
    FlutterError.onError = _previousFlutterOnError;
  }
}

/// A stand-in for the sign-in proxy's page, answering through its config as
/// the page does: Cancel answers nothing, Sign in the proxy's cookie. It
/// keeps the config it opened with when the router builds it again without.
class ProxyPageStandIn extends StatefulWidget {
  const ProxyPageStandIn({super.key, this.config});

  final ProxyAuthConfig? config;

  @override
  State<ProxyPageStandIn> createState() => _ProxyPageStandInState();
}

class _ProxyPageStandInState extends State<ProxyPageStandIn> {
  ProxyAuthConfig? _config;

  @override
  void initState() {
    super.initState();
    _config = widget.config;
  }

  void _leave(ProxyAuthResult? result) {
    _config?.onFinished?.call(result);
    context.pop(result);
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      const Text('Proxy page'),
      AdaptiveButton(label: 'Cancel', onPressed: () => _leave(null)),
      AdaptiveButton(
        label: 'Sign in',
        onPressed: () => _leave(
          const ProxyAuthResult.success(cookies: {'proxy_session': 'signed'}),
        ),
      ),
    ],
  );
}

/// A system browser that is there, and never asked: the sign-in actions are
/// replaced in the tests that sign in.
final class _SupportedBrowserAuthPort implements BrowserAuthPort {
  const _SupportedBrowserAuthPort();

  @override
  bool get isSupported => true;

  @override
  Future<BrowserAuthResult> authorize(
    Uri url, {
    required Uri redirectUri,
    bool preferEphemeral = false,
  }) async => const BrowserAuthResult.cancelled();

  @override
  Future<void> cancel() async {}
}

final class _AddingAccountFrom extends AccountAdditionOrigin {
  _AddingAccountFrom(this.accountId);

  final String accountId;

  @override
  PrimaryAccountRef? build() => PrimaryAccountRef.openWebUi(accountId);
}

PlatformPccStatus _unavailableAppleStatus() => PlatformPccStatus(
  availability: PlatformPccAvailability.unavailable,
  quotaStatus: PlatformPccQuotaStatus.unknown,
  quotaLimitReached: false,
  canIncreaseQuota: false,
);

class BackendOnboardingHarness {
  BackendOnboardingHarness() {
    router = GoRouter(
      routes: [
        GoRoute(
          path: Routes.backendChooser,
          name: RouteNames.backendChooser,
          builder: (_, _) => const BackendChooserPage(),
        ),
        GoRoute(
          path: Routes.hermesSettings,
          name: RouteNames.hermesSettings,
          builder: (_, state) =>
              HermesSettingsPage(isOnboarding: state.extra == true),
        ),
        GoRoute(
          path: Routes.directConnections,
          name: RouteNames.directConnections,
          // Onboarding's: Settings keeps Direct in pages of its own.
          builder: (_, _) => const DirectConnectionsPage(),
        ),
        GoRoute(
          path: Routes.directConnectionEditor,
          name: RouteNames.directConnectionEditor,
          builder: (_, state) => DirectConnectionEditorPage(
            mode: DirectConnectionEditorMode.fromRoute(
              profileId: state.pathParameters['id']!,
              source: DirectConnectionEditorSource.local,
            ),
            isOnboarding: true,
            entry: state.uri.queryParameters['entry'] == 'chooser'
                ? DirectEditorEntry.chooser
                : DirectEditorEntry.overview,
          ),
        ),
      ],
    );
  }

  late final GoRouter router;
  bool _disposed = false;

  Widget build({required String initialLocation}) {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    router.go(initialLocation);
    return ProviderScope(
      overrides: [
        secureStorageProvider.overrideWithValue(FlutterSecureKeyValueStore()),
        // The host test platform is never iOS; keep the Apple rows reachable so
        // onboarding coverage still exercises them.
        applePccPlatformSupportedProvider.overrideWithValue(true),
        applePccAdapterProvider.overrideWithValue(
          ApplePccAdapter(host: _AvailablePccHost()),
        ),
        appleOnDeviceStatusProvider.overrideWith(
          (_) async => _unavailableAppleStatus(),
        ),
        applePccStatusProvider.overrideWith(
          (_) async => _unavailableAppleStatus(),
        ),
      ],
      child: MaterialApp.router(
        theme: ThemeData(platform: TargetPlatform.iOS),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        routerConfig: router,
      ),
    );
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    dispose();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    PlatformUiCapabilities.debugPlatformOverride = null;
    router.dispose();
  }
}

/// Answers status probes instantly so Apple discovery never leaves a pending
/// platform-channel timer behind in widget tests.
final class _AvailablePccHost extends UnavailableApplePccHost {
  @override
  Future<PlatformPccStatus> getStatus(PlatformAppleModel model) async =>
      PlatformPccStatus(
        availability: PlatformPccAvailability.available,
        quotaStatus: PlatformPccQuotaStatus.belowLimit,
        quotaLimitReached: false,
        canIncreaseQuota: false,
      );
}

Future<void> initializeBackendOnboardingStorage() async {
  SharedPreferences.setMockInitialValues({});
  PreferencesStore.debugReset();
  PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
  FlutterSecureStorage.setMockInitialValues({});
}

void usePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(375, 812);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

class _MockApiService extends Mock implements ApiService {}

class _MockOptimizedStorageService extends Mock
    implements OptimizedStorageService {}

/// The auth manager as some earlier step left it.
final class _AuthStateAs extends AuthStateManager {
  _AuthStateAs(this.initial);

  final AuthState initial;

  @override
  Future<AuthState> build() async => initial;
}
