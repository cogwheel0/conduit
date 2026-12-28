import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/profile/widgets/account_actions.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/conduit_core.dart'
    show InMemoryKeyValueStore, InMemorySecureKeyValueStore;
import 'package:conduit/features/navigation/providers/sidebar_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/route_redirect.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/providers/account_change_superseded.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import '../../support/saved_accounts.dart';

const _home = ServerConfig(
  id: 'home',
  name: 'Home',
  url: 'https://home.example',
);

const _work = ServerConfig(
  id: 'work',
  name: 'Work',
  url: 'https://work.example',
);

final _homeEntry = OpenWebUiAccountEntry(
  account: OpenWebUiAccount(id: _home.id, serverId: 'home-server', userId: 'u'),
  server: OpenWebUiServer(
    id: 'home-server',
    name: 'Home',
    endpoints: [OpenWebUiEndpoint(id: 'lan', url: _home.url)],
  ),
  summary: const OpenWebUiAccountSummary(name: 'Ada'),
  isActive: true,
  hasSession: true,
);

final _ollama = DirectConnectionProfile(
  id: 'direct-profile',
  name: 'Local Ollama',
  adapterKey: 'ollama',
  baseUrl: 'http://localhost:11434',
  manualModelIds: const ['llama3'],
);

/// Next to a usable Direct backend the router lets a user stay on the
/// profile with an Open WebUI account that is not signed in, so switching to
/// one, or signing out into one, has to open its sign-in itself.
void main() {
  // What the router sees of the active account; the accounts controller
  // moves these as a switch or a sign-out does.
  late ServerConfig? active;
  late AuthNavigationState auth;
  late GoRouter router;
  late ProviderContainer app;

  /// Shows a profile whose actions leave [next] active and signed out, after
  /// stopping a reply first when [replyInProgress].
  Future<void> pumpProfile(
    WidgetTester tester, {
    required ServerConfig? next,
    bool replyInProgress = false,
    void Function()? restoring,
    bool libreChat = false,
    String from = Routes.profile,
    ServerConfig inUse = _home,
    OpenWebUiAccountChangeResult restored = OpenWebUiAccountChangeResult.done,
    bool unsent = false,
  }) async {
    active = inUse;
    auth = AuthNavigationState.authenticated;
    late final ProviderContainer container;
    final accounts = _SignedOutHandover(
      replyInProgress: replyInProgress,
      restoring: restoring == null
          ? null
          : () {
              restoring();
              container.invalidate(activeServerProvider);
            },
      restored: restored,
      leave: () {
        active = next;
        auth = AuthNavigationState.needsLogin;
        container.invalidate(activeServerProvider);
      },
    );
    container = ProviderContainer(
      overrides: [
        activeServerProvider.overrideWith((ref) async => active),
        openWebUiAccountsControllerProvider.overrideWithValue(accounts),
        databaseManagerProvider.overrideWithValue(_Unsent(chats: unsent)),
        if (libreChat) ...[
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          secureStorageProvider.overrideWithValue(
            InMemorySecureKeyValueStore(),
          ),
          accountChangeReplyGuardProvider.overrideWithValue(() => false),
          accountChangeStopRepliesProvider.overrideWithValue(() {}),
        ],
        optimizedStorageServiceProvider.overrideWithValue(
          SavedAccounts([_home.id, _work.id]),
        ),
      ],
    );
    addTearDown(container.dispose);
    app = container;
    await container.read(activeServerProvider.future);
    T read<T>(ProviderListenable<T> provider) {
      final seen = <ProviderListenable<Object?>, Object?>{
        reviewerModeProvider: false,
        activeServerProvider: AsyncData<ServerConfig?>(active),
        authNavigationStateProvider: auth,
        preferredBackendProvider: PreferredBackend.direct,
        hermesConfigProvider: const HermesConfig(),
        hermesSecretsLoadingProvider: false,
        effectiveDirectConnectionProfilesProvider:
            AsyncData<List<DirectConnectionProfile>>([_ollama]),
        accountlessPrimaryBackendUsableProvider: true,
        authStateManagerProvider: const AsyncData<AuthState>(
          AuthState(status: AuthStatus.unauthenticated),
        ),
      };
      return seen.containsKey(provider)
          ? seen[provider] as T
          : container.read(provider);
    }

    router = GoRouter(
      initialLocation: from,
      redirect: (context, state) => resolveRouteRedirect(state.uri.path, read),
      routes: [
        for (final path in [Routes.profile, Routes.accounts])
          GoRoute(
            path: path,
            builder: (context, state) => Consumer(
              builder: (context, ref, _) => Column(
                children: [
                  TextButton(
                    onPressed: () =>
                        switchToSavedAccount(context, ref, _work.id),
                    child: const Text('switch'),
                  ),
                  TextButton(
                    onPressed: () =>
                        signOutOfSavedAccount(context, ref, _homeEntry),
                    child: const Text('sign out'),
                  ),
                ],
              ),
            ),
          ),
        GoRoute(
          path: Routes.about,
          builder: (context, state) => const Text('about'),
        ),
        GoRoute(
          path: Routes.authentication,
          builder: (context, state) => const Text('sign in'),
        ),
        GoRoute(
          path: Routes.backendChooser,
          builder: (context, state) => const Text('choose'),
        ),
        GoRoute(
          path: Routes.chat,
          builder: (context, state) => const Text('chat'),
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  bool sidebarClosed() => app.read(sidebarOverlayDismissRequestProvider) > 0;

  String location() => router.routerDelegate.currentConfiguration.uri.path;

  for (final unsent in [false, true]) {
    testWidgets('signing out of an account says first what only it has here '
        '(${unsent ? 'chats' : 'nothing'})', (tester) async {
      await pumpProfile(tester, next: null, unsent: unsent);
      await tester.tap(find.text('sign out'));
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(tester.element(find.text('sign out')))!;
      check(
        find
            .text(
              [
                if (unsent) l10n.signOutDeletesChatsHere,
                l10n.accountsSignOutConfirmMessage,
              ].join('\n\n'),
            )
            .evaluate(),
      ).length.equals(1);
    });
  }

  testWidgets('switching to an account that needs sign-in opens it', (
    tester,
  ) async {
    await pumpProfile(tester, next: _work);

    await tester.tap(find.text('switch'));
    await tester.pumpAndSettle();

    check(location()).equals(Routes.authentication);
    expect(find.text('sign in'), findsOneWidget);
  });

  testWidgets('switching anyway past a reply opens sign-in too', (
    tester,
  ) async {
    await pumpProfile(tester, next: _work, replyInProgress: true);

    await tester.tap(find.text('switch'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Switch Anyway'));
    await tester.pumpAndSettle();

    check(location()).equals(Routes.authentication);
  });

  testWidgets('sent to choosing a backend while the account is restored, the '
      'switch still ends in chat', (tester) async {
    await pumpProfile(
      tester,
      next: _work,
      restoring: () => router.go(Routes.backendChooser),
    );

    await tester.tap(find.text('switch'));
    await tester.pumpAndSettle();

    check(location()).equals(Routes.chat);
  });

  group('from Accounts, with the app never seen loading,', () {
    Future<void> signOut(WidgetTester tester) async {
      await tester.tap(find.text('sign out'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sign Out'));
      await tester.pumpAndSettle();
    }

    testWidgets('a switch that is done opens chat', (tester) async {
      await pumpProfile(
        tester,
        next: _work,
        from: Routes.accounts,
        restoring: () => active = _work,
      );

      await tester.tap(find.text('switch'));
      await tester.pumpAndSettle();

      check(location()).equals(Routes.chat);
      check(sidebarClosed()).isTrue();
    });

    testWidgets('a switch the router followed itself closes the sidebar over '
        'the chat', (tester) async {
      await pumpProfile(
        tester,
        next: _work,
        from: Routes.accounts,
        restoring: () {
          active = _work;
          router.go(Routes.chat);
        },
      );

      await tester.tap(find.text('switch'));
      await tester.pumpAndSettle();

      check(location()).equals(Routes.chat);
      check(sidebarClosed()).isTrue();
    });

    testWidgets('a switch leaves the same page opened for something else as '
        'it is', (tester) async {
      await pumpProfile(
        tester,
        next: _work,
        from: Routes.accounts,
        restoring: () {
          active = _work;
          router.go('${Routes.accounts}?tap=2');
        },
      );

      await tester.tap(find.text('switch'));
      await tester.pumpAndSettle();

      check(location()).equals(Routes.accounts);
      check(sidebarClosed()).isFalse();
    });

    for (final over in [false, true]) {
      testWidgets('a switch back from LibreChat '
          '${over ? 'leaves a page opened meanwhile' : 'opens chat'}', (
        tester,
      ) async {
        PreferencesStore.debugOverride(InMemoryKeyValueStore());
        addTearDown(PreferencesStore.debugReset);
        await pumpProfile(
          tester,
          next: _work,
          from: Routes.accounts,
          libreChat: true,
          restoring: () {
            active = _work;
            if (over) unawaited(router.push(Routes.about));
          },
        );

        await tester.tap(find.text('switch'));
        await tester.pumpAndSettle();

        over
            ? expect(find.text('about'), findsOneWidget)
            : check(location()).equals(Routes.chat);
        check(sidebarClosed()).equals(!over);
      });
    }

    testWidgets('a switch leaves a page opened meanwhile, over Accounts too, '
        'as it is', (tester) async {
      await pumpProfile(
        tester,
        next: _work,
        from: Routes.accounts,
        restoring: () {
          active = _work;
          unawaited(router.push(Routes.about));
        },
      );

      await tester.tap(find.text('switch'));
      await tester.pumpAndSettle();

      expect(find.text('about'), findsOneWidget);
    });

    testWidgets('the account already in use stays on Accounts', (tester) async {
      await pumpProfile(
        tester,
        next: _work,
        from: Routes.accounts,
        restoring: () {},
        restored: OpenWebUiAccountChangeResult.alreadyActive,
      );

      await tester.tap(find.text('switch'));
      await tester.pumpAndSettle();

      check(location()).equals(Routes.accounts);
    });

    testWidgets('a switch another change overtook leaves the page to it', (
      tester,
    ) async {
      await pumpProfile(
        tester,
        next: _work,
        from: Routes.accounts,
        restoring: () => throw const AccountChangeSuperseded(),
      );

      await tester.tap(find.text('switch'));
      await tester.pumpAndSettle();

      check(location()).equals(Routes.accounts);
    });

    testWidgets('a sign-out another account takes over from opens chat', (
      tester,
    ) async {
      await pumpProfile(
        tester,
        next: _work,
        from: Routes.accounts,
        restoring: () => active = _work,
      );

      await signOut(tester);

      check(location()).equals(Routes.chat);
    });

    testWidgets('a sign-out of an account not in use stays on Accounts', (
      tester,
    ) async {
      await pumpProfile(
        tester,
        next: _work,
        from: Routes.accounts,
        inUse: _work,
        restoring: () {},
      );

      await signOut(tester);

      check(location()).equals(Routes.accounts);
    });
  });

  testWidgets('signing out into an account that needs sign-in opens it', (
    tester,
  ) async {
    await pumpProfile(tester, next: _work);

    await tester.tap(find.text('sign out'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sign Out'));
    await tester.pumpAndSettle();

    check(location()).equals(Routes.authentication);
  });

  testWidgets('signing out of the last account carries on without it', (
    tester,
  ) async {
    await pumpProfile(tester, next: null);

    await tester.tap(find.text('sign out'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sign Out'));
    await tester.pumpAndSettle();

    check(location()).equals(Routes.profile);
    expect(find.text('sign in'), findsNothing);
  });
}

/// Leaves another account active and signed out, as the accounts controller
/// reports for one without a session.
class _SignedOutHandover extends Fake implements OpenWebUiAccountsController {
  _SignedOutHandover({
    required this.replyInProgress,
    required this.leave,
    required this.restored,
    this.restoring,
  });

  /// What a change that ran [restoring] answers.
  final OpenWebUiAccountChangeResult restored;

  /// Runs while the account is restored, signed in.
  final void Function()? restoring;

  final bool replyInProgress;
  final void Function() leave;

  Future<OpenWebUiAccountChangeResult> _change(bool force) async {
    if (replyInProgress && !force) {
      return OpenWebUiAccountChangeResult.blockedByActiveReply;
    }
    if (restoring != null) {
      restoring!();
      return restored;
    }
    leave();
    return OpenWebUiAccountChangeResult.needsSignIn;
  }

  @override
  Future<OpenWebUiAccountChangeResult> switchTo(
    String accountId, {
    bool force = false,
    bool Function()? stillFrom,
  }) => _change(force);

  @override
  Future<OpenWebUiAccountChangeResult> signOut(
    String accountId, {
    bool force = false,
  }) => _change(force);
}

/// What [_homeEntry]'s server never got.
final class _Unsent extends DatabaseManager {
  _Unsent({required this.chats});

  final bool chats;

  @override
  Future<KeptOnlyHere> neverSent({String? serverId}) async =>
      (chats: chats && serverId == _home.id, notes: false);
}
