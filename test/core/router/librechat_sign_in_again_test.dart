import 'dart:io';

import 'package:conduit/core/router/app_router.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart'
    show nativeAccountSwitchActionId, nativeLibreChatUseActionId;
import 'package:conduit/features/librechat/views/librechat_sign_in_page.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/conduit_core.dart'
    show InMemoryKeyValueStore, InMemorySecureKeyValueStore;
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Secure storage as a device has it: an answer takes a moment, in which the
/// app draws and routes.
final class _SlowStorage extends InMemorySecureKeyValueStore {
  @override
  Future<String?> read({required String key}) async {
    if (key.contains('session')) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    return super.read(key: key);
  }
}

final class _MemoryDatabases implements DatabaseOpenerPort {
  @override
  QueryExecutor open(String serverId) => NativeDatabase.memory();

  @override
  Future<Directory> databaseDirectory() async => Directory.systemTemp;
}

/// One Open WebUI account saved, and in use until it is parked.
final class _Accounts extends Fake implements OptimizedStorageService {
  _Accounts({required this.isOpenWebUiParked});

  @override
  final bool isOpenWebUiParked;

  @override
  Future<String?> getEffectiveActiveServerId() async =>
      isOpenWebUiParked ? null : _server.id;

  @override
  Future<List<ServerConfig>> getServerConfigsStrict() async => [_server];

  @override
  Future<Map<String, String>?> getSavedCredentials() async => null;
}

final class _NoHermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig();
}

final class _OpenWebUiAuth extends AuthStateManager {
  _OpenWebUiAuth({required this.signedIn});

  final bool signedIn;

  @override
  Future<AuthState> build() async => signedIn
      ? const AuthState(status: AuthStatus.authenticated, token: 'token')
      : const AuthState(status: AuthStatus.unauthenticated);

  @override
  Future<bool> parkActiveAccount({String? only}) async => true;

  /// Its session has ended.
  @override
  Future<bool> switchToAccount(String accountId) async {
    state = const AsyncData(AuthState(status: AuthStatus.unauthenticated));
    return false;
  }

  void signIn() => state = const AsyncData(
    AuthState(status: AuthStatus.authenticated, token: 'token'),
  );
}

const _server = ServerConfig(
  id: 'openwebui',
  name: 'Open WebUI',
  url: 'https://openwebui.example',
  isActive: true,
);

/// The app root as far as this needs it.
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
    routerConfig: ref.watch(goRouterProvider),
    localizationsDelegates: conduitLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
  );
}

void main() {
  late FakeLibreChatServer server;
  late ProviderContainer container;
  late LibreChatAccount account;

  Future<void> frames(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  String location() => NavigationService.router.state.matchedLocation;

  /// The app on Accounts, with Kit's LibreChat account saved, its session as
  /// the server gave it, and [preferred] in charge.
  Future<void> open(WidgetTester tester, PreferredBackend preferred) async {
    tester.view
      ..physicalSize = const Size(1080, 2400)
      ..devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    server = FakeLibreChatServer()
      ..addUser(email: 'kit@example.com', password: 'harbour-light');
    container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(_SlowStorage()),
        optimizedStorageServiceProvider.overrideWithValue(
          _Accounts(isOpenWebUiParked: preferred == PreferredBackend.libreChat),
        ),
        databaseOpenerProvider.overrideWithValue(_MemoryDatabases()),
        reviewerModeProvider.overrideWithValue(false),
        hermesConfigProvider.overrideWith(_NoHermes.new),
        authStateManagerProvider.overrideWith(
          () => _OpenWebUiAuth(signedIn: preferred == PreferredBackend.owui),
        ),
        activeServerProvider.overrideWith((ref) async => _server),
        directMcpServersProvider.overrideWithBuild((ref, _) async => const []),
        openWebUiAccountsProvider.overrideWith(
          (ref) async => [
            OpenWebUiAccountEntry(
              account: OpenWebUiAccount(
                id: _server.id,
                serverId: 'home',
                userId: 'wren',
              ),
              server: OpenWebUiServer(
                id: 'home',
                name: 'Open WebUI',
                endpoints: [OpenWebUiEndpoint(id: 'lan', url: _server.url)],
              ),
              summary: const OpenWebUiAccountSummary(name: 'Wren'),
              isActive: preferred == PreferredBackend.owui,
              hasSession: false,
            ),
          ],
        ),
        libreChatHttpAdapterProvider.overrideWithValue(server),
        accountChangeReplyGuardProvider.overrideWithValue(() => false),
        accountChangeStopRepliesProvider.overrideWithValue(() {}),
        endAccountCallsProvider.overrideWithValue((_, {deletes = false}) {}),
      ],
      retry: (_, _) => null,
    );
    await tester.runAsync(() async {
      const at = LibreChatServer(baseUrl: 'https://chat.example.com');
      final auth = LibreChatAuthService(at, adapter: server);
      final signedIn = await auth.signIn(
        email: 'kit@example.com',
        password: 'harbour-light',
      ) as LibreChatSignedIn;
      auth.close();
      account = await container
          .read(libreChatAccountsProvider)
          .saveSignedIn(server: at, session: signedIn.session);
      await container.read(preferredBackendProvider.notifier).set(preferred);
      await container.read(authStateManagerProvider.future);
      await container.read(activeServerProvider.future);
      await container.read(openWebUiAccountsProvider.future);
      await container.read(libreChatSessionProvider.future);
    });
    final router = container.read(goRouterProvider)..go(Routes.accounts);
    addTearDown(() {
      NavigationService.detachRouter();
      router.dispose();
      container.dispose();
    });
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const _App()),
    );
    await frames(tester);
    expect(location(), Routes.accounts);
  }

  /// The server ends the session, and the app hears of it.
  Future<void> endSession(WidgetTester tester) async {
    server.endSessions();
    final handle = container.read(libreChatSessionHandleProvider)!;
    await tester.runAsync(
      () => handle
          .renewAfterRefusal(handle.current!.accessToken)
          .then<void>((_) {}, onError: (Object _) {}),
    );
    await frames(tester);
  }

  Future<void> tapRow(WidgetTester tester, String id) async {
    final row = find.byKey(ValueKey<String>('settings-row-$id'));
    await tester.ensureVisible(row);
    await tester.tap(row);
    await frames(tester);
  }

  Future<void> signIn(WidgetTester tester) async {
    await tester.enterText(
      find.byKey(const Key('librechat-email-field')),
      'kit@example.com',
    );
    await tester.enterText(
      find.byKey(const Key('librechat-password-field')),
      'harbour-light',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('librechat-sign-in')));
    await frames(tester);
  }

  testWidgets('an account whose session has ended opens its chats once it is '
      'signed in to again', (tester) async {
    await open(tester, PreferredBackend.owui);
    await endSession(tester);
    await tapRow(tester, '$nativeLibreChatUseActionId:${account.id}');
    expect(location(), Routes.libreChatSignIn);
    await signIn(tester);
    expect(find.byType(LibreChatSignInPage), findsNothing);
    expect(location(), Routes.chat);
  });

  testWidgets('and so does the one in use whose session ends', (tester) async {
    await open(tester, PreferredBackend.libreChat);
    NavigationService.router.go(Routes.chat);
    await frames(tester);
    await endSession(tester);
    expect(location(), Routes.libreChatSignIn);
    await signIn(tester);
    expect(find.byType(LibreChatSignInPage), findsNothing);
    expect(location(), Routes.chat);
  });

  testWidgets('and so does one signed out of by hand and added again', (
    tester,
  ) async {
    await open(tester, PreferredBackend.owui);
    await tester.runAsync(
      () => container.read(libreChatAccountsProvider).signOut(account.id),
    );
    await frames(tester);
    await tapRow(tester, 'accounts-librechat-add');
    await tester.enterText(
      find.byKey(const Key('librechat-server-field')),
      'https://chat.example.com',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('librechat-continue')));
    await frames(tester);
    await signIn(tester);
    expect(location(), Routes.chat);
    expect(
      container.read(primaryAccountKindProvider),
      PrimaryAccountKind.libreChat,
    );
  });

  testWidgets('and an Open WebUI account whose session has ended, from '
      'LibreChat', (tester) async {
    await open(tester, PreferredBackend.libreChat);
    await tapRow(tester, '$nativeAccountSwitchActionId:${_server.id}');
    expect(location(), Routes.authentication);
    (container.read(authStateManagerProvider.notifier) as _OpenWebUiAuth)
        .signIn();
    await frames(tester);
    expect(location(), Routes.chat);
  });
}
