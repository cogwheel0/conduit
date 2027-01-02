import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/features/settings/views/settings_columns.dart';
import 'package:conduit/features/settings/views/settings_root_page.dart';
import 'package:conduit/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/user_avatar.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/automations/providers/automation_providers.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit/shared/theme/theme_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';

final class _ApiService extends Mock implements ApiService {}

/// The account as it was read last.
final class _ReadUser extends Notifier<User> {
  @override
  User build() => _user;

  void hasPhoto(String address) => state = _user.copyWith(profileImage: address);
}

/// An account whose profile can be saved.
final class _Account extends _ApiService {
  @override
  ServerConfig get serverConfig => const ServerConfig(
    id: 'home',
    name: 'Home',
    url: 'https://home.example.test',
  );

  /// Answers a save of the profile.
  final answer = Completer<AccountMetadata>();

  @override
  Future<AccountMetadata> getAccountMetadata() async => const AccountMetadata(
    id: 'user-1',
    email: 'user@example.com',
    name: 'user',
    role: 'user',
    isActive: true,
  );

  @override
  Future<AccountMetadata> updateAccountMetadata({
    required String name,
    required String profileImageUrl,
    String? bio,
    String? gender,
    String? dateOfBirth,
    String? timezone,
  }) => answer.future;
}

final class _NoDirect extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

final class _NoLibreChat extends LibreChatRegistryController {
  @override
  Future<LibreChatRegistry> build() async => const LibreChatRegistry();
}

/// Keeps what the root sends instead of acting on it.
final class _RecordingController extends SettingsController {
  final List<(String, Object?)> changes = [];

  @override
  void handle(
    NativeSheetEvent event, {
    SettingsEventSource source = SettingsEventSource.nativeSheet,
  }) {
    if (event case NativeSheetControlChanged(:final id, :final value)) {
      changes.add((id, value));
    }
  }
}

const _user = User(
  id: 'user-1',
  username: 'user',
  email: 'user@example.com',
  role: 'user',
);

Future<_RecordingController> _pumpRoot(
  WidgetTester tester, {
  WorkspaceCapabilities capabilities = const WorkspaceCapabilities(),
  bool calendar = false,
  bool scheduledTasks = false,
  bool personalConnections = false,
  bool chatDataControls = false,
  PersonalConnectionsAccess? personalAccess,
  bool demo = false,
  ApiService? api,
  NotifierProvider<_ReadUser, User>? user,
}) async {
  final controller = _RecordingController();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        settingsControllerProvider.overrideWithValue(controller),
        reviewerModeProvider.overrideWithValue(demo),
        isAuthLoadingProvider2.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(_user),
        currentUserProvider.overrideWith(
          (ref) async => user == null ? _user : ref.watch(user),
        ),
        apiServiceProvider.overrideWithValue(api ?? _ApiService()),
        workspaceCapabilitiesProvider.overrideWith((ref) async => capabilities),
        appSettingsProvider.overrideWithValue(
          AppSettings(advancedFeaturesEnabled: personalAccess != null),
        ),
        calendarAvailableProvider.overrideWithValue(calendar),
        if (personalAccess != null)
          personalConnectionsAccessProvider.overrideWithValue(personalAccess)
        else
          personalConnectionsEntryVisibleProvider.overrideWithValue(
            personalConnections,
          ),
        scheduledTasksEntryVisibleProvider.overrideWithValue(scheduledTasks),
        chatDataControlsEntryVisibleProvider.overrideWithValue(
          chatDataControls,
        ),
        openWebUiAccountsProvider.overrideWith((ref) async => const []),
        directConnectionProfilesProvider.overrideWith(_NoDirect.new),
        libreChatRegistryProvider.overrideWith(_NoLibreChat.new),
        hermesConnectionsProvider.overrideWithValue(const []),
        hermesEnabledProvider.overrideWithValue(false),
        appLocaleProvider.overrideWithValue(null),
      ],
      child: MaterialApp.router(
        routerConfig: GoRouter(
          routes: [
            GoRoute(path: '/', builder: (_, _) => const SettingsRootPage()),
            GoRoute(
              path: Routes.settingsPage,
              name: RouteNames.settingsPage,
              builder: (_, state) => Text('page ${state.pathParameters['id']}'),
            ),
          ],
        ),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return controller;
}

Finder _row(String id) => find.byKey(ValueKey<String>('settings-row-$id'));

void main() {
  testWidgets('the root offers Workspace to an account that may manage it, '
      'as a page of Settings', (tester) async {
    final controller = await _pumpRoot(
      tester,
      capabilities: const WorkspaceCapabilities(
        models: WorkspaceSectionCapabilities.all,
      ),
    );

    await tester.scrollUntilVisible(_row(NativeSheetRoutes.workspace), 300);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(SettingsRootPage)),
    );
    check(
      container
          .read(settingsPagesProvider)
          .contains(NativeSheetRoutes.workspace),
    ).isTrue();

    await tester.tap(_row(NativeSheetRoutes.workspace));
    await tester.pumpAndSettle();

    // It opens the Workspace's page inside Settings, sending nothing that
    // would close Settings.
    check(find.text('page ${NativeSheetRoutes.workspace}').evaluate()).length
        .equals(1);
    check(controller.changes).isEmpty();
  });

  for (final refused in [true, false]) {
    testWidgets('the account has the photo that is being saved, '
        '${refused ? 'and its own again when that is refused' : 'and goes on with it until the account is read again'}', (tester) async {
      final api = _Account();
      final user = NotifierProvider<_ReadUser, User>(_ReadUser.new);
      await _pumpRoot(tester, api: api, user: user);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(SettingsRootPage)),
      );
      final photos = <String?>[];
      void note() => photos.add(
        tester.widget<UserAvatar>(find.byType(UserAvatar).first).imageUrl,
      );
      Future<void> frames() async {
        for (var frame = 0; frame < 5; frame++) {
          await tester.pump();
          note();
        }
      }

      const picked = 'data:image/png;base64,AQID';
      final saving = container
          .read(accountProfileProvider.notifier)
          .edit(const AccountProfileChange(profileImageUrl: picked));
      await frames();
      check(photos.toSet()).deepEquals({picked});

      if (refused) {
        api.answer.completeError(StateError('offline'));
        await check(saving).throws<StateError>();
        await tester.pump();
        note();
        check(photos.last).isNull();
        return;
      }
      api.answer.complete(
        const AccountProfileChange(
          profileImageUrl: picked,
        ).on(await api.getAccountMetadata()),
      );
      await saving;
      await frames();
      // The account is read again only now, with the photo at its address.
      container.read(user.notifier).hasPhoto('https://home.example.test/new.png');
      await frames();
      check(photos.toSet()).deepEquals({
        picked,
        'https://home.example.test/new.png',
      });
      check(photos.last).equals('https://home.example.test/new.png');
    });
  }

  testWidgets('in the demo the root is for the demo, not for the account beside '
      'it: its card leads to Accounts, and Sign out leaves it', (tester) async {
    final controller = await _pumpRoot(tester, demo: true);
    final l10n = lookupAppLocalizations(const Locale('en'));
    check(find.text(l10n.demoBadge).evaluate()).isNotEmpty();
    check(find.text(_user.email).evaluate()).isEmpty();
    check(_row(NativeSheetRoutes.profile).evaluate()).isEmpty();

    await tester.scrollUntilVisible(_row(nativeDemoLeaveActionId), 300);
    await tester.tap(_row(nativeDemoLeaveActionId));
    await tester.pumpAndSettle();
    check(controller.changes.map((change) => change.$1))
        .deepEquals([nativeDemoLeaveActionId]);

    await tester.scrollUntilVisible(_row(nativeAccountsDetailId), -300);
    await tester.tap(_row(nativeAccountsDetailId));
    await tester.pumpAndSettle();
    check(find.text('page $nativeAccountsDetailId').evaluate()).length
        .equals(1);
  });

  testWidgets("the root puts its closed pages in the device's new language, "
      'and leaves an open one to itself', (tester) async {
    void speak(String language) =>
        tester.platformDispatcher.localesTestValue = [Locale(language)];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    speak('en');
    await _pumpRoot(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(SettingsRootPage)),
    );
    NativeSheetDetailConfig page(String id) =>
        container.read(settingsPagesProvider)[id]!;
    final open = page(NativeSheetRoutes.appearance);
    // What the server said of it, which only asking again could.
    final refused = buildNativePasswordDetail(
      lookupAppLocalizations(const Locale('en')),
      passwordChangeEnabled: false,
    );
    container.read(settingsPagesProvider.notifier).register([refused]);
    container
        .read(settingsColumnMoveProvider)
        .routeOpened(
          open.id,
          PageRouteBuilder<void>(pageBuilder: (_, _, _) => const SizedBox()),
        );

    speak('de');
    await tester.pumpAndSettle();
    final german = lookupAppLocalizations(const Locale('de'));
    check(page(NativeSheetRoutes.calendar).title).equals(german.calendarTitle);
    check(identical(page(open.id), open)).isTrue();
    check(identical(page('password'), refused)).isTrue();
  });

  testWidgets('the root leaves Workspace out without access to it', (
    tester,
  ) async {
    await _pumpRoot(tester, capabilities: const WorkspaceCapabilities());

    await tester.scrollUntilVisible(_row(NativeSheetRoutes.helpAbout), 300);

    check(_row(NativeSheetRoutes.workspace).evaluate()).isEmpty();
    // The rows around it are the native root's, in its order.
    check(_row(NativeSheetRoutes.appearance).evaluate()).isNotEmpty();
  });

  testWidgets('the root offers Calendar and the Advanced pages only where '
      'each is available', (tester) async {
    const gated = [
      NativeSheetRoutes.calendar,
      NativeSheetRoutes.scheduledTasks,
      NativeSheetRoutes.personalConnections,
      NativeSheetRoutes.chatDataControls,
    ];
    Future<List<String>> shown() async {
      final ids = <String>[];
      for (final id in gated) {
        if (_row(id).evaluate().isEmpty) {
          await tester
              .dragUntilVisible(
                _row(id),
                find.byType(Scrollable).first,
                const Offset(0, -300),
                maxIteration: 8,
              )
              .catchError((_) {});
        }
        if (_row(id).evaluate().isNotEmpty) ids.add(id);
      }
      return ids;
    }

    await _pumpRoot(tester);
    check(await shown()).isEmpty();

    await _pumpRoot(
      tester,
      calendar: true,
      scheduledTasks: true,
      personalConnections: true,
      chatDataControls: true,
    );
    check(await shown()).deepEquals(gated);
  });

  testWidgets('the root keeps Personal Connections for a server that moved '
      'them to Tether, and leaves them out for one that turned them off', (
    tester,
  ) async {
    final row = _row(NativeSheetRoutes.personalConnections);
    Future<bool> shown() async {
      await tester
          .dragUntilVisible(
            row,
            find.byType(Scrollable).first,
            const Offset(0, -300),
            maxIteration: 8,
          )
          .catchError((_) {});
      return row.evaluate().isNotEmpty;
    }

    await _pumpRoot(
      tester,
      personalAccess: const PersonalConnectionsAccess.blocked(
        PersonalConnectionsBlock.movedToTether,
      ),
    );
    check(await shown()).isTrue();

    await _pumpRoot(
      tester,
      personalAccess: const PersonalConnectionsAccess.blocked(
        PersonalConnectionsBlock.serverDisabled,
      ),
    );
    check(await shown()).isFalse();
  });
}
