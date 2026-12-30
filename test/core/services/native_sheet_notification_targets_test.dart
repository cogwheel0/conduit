import 'dart:async';

import 'package:conduit/core/providers/app_startup_providers.dart';
import 'package:conduit/core/router/app_router.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/notifications/services/local_notification_service.dart';
import 'package:conduit/main.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/platform/quick_actions_service.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/testing.dart'
    show FakeAppLifecycle, FakeUserSettingsServer;
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:conduit_core/features/notifications/models/notification_target.dart';
import 'package:conduit_core/features/notifications/providers/notification_target_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatWakelockCoordinatorProvider;
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConnectionsProvider;
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart' show Scaffold;
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/attached_router.dart';

const _server = ServerConfig(
  id: 'test-server',
  name: 'Test Server',
  url: 'https://example.com',
  isActive: true,
);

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

/// Checks no server addresses: the mocked storage keeps no servers, and a
/// check failing to read them would wait to run again past the test.
class _IdleRoutes extends OpenWebUiRouteResolver {
  @override
  OpenWebUiRouteStatus build() => const OpenWebUiRouteStatus();
}

class _Config extends BackendConfigNotifier {
  _Config(this._config);

  final BackendConfig _config;

  @override
  Future<BackendConfig?> build() async => _config;
}

/// The account's webhook destinations, without a server round trip.
class _Targets extends NotificationTargets {
  _Targets(this._count);

  final int? _count;

  @override
  Future<NotificationTargetsData> build() async {
    final count = _count;
    if (count == null) throw StateError('list unavailable');
    return NotificationTargetsData(
      targets: [
        for (var i = 0; i < count; i++)
          NotificationTarget(
            id: 'target-$i',
            type: NotificationTarget.webhookType,
            enabled: true,
            events: const <String>[],
            delivery: NotificationTarget.deliveryAlways,
          ),
      ],
    );
  }
}

/// Android without "Alarms & reminders", which the service only knows once it
/// has asked.
final class _NoExactAlarms extends LocalNotificationService {
  bool? _allowed;

  @override
  bool? get exactRemindersAllowed => _allowed;

  @override
  Future<bool> canScheduleExactReminders() async => _allowed = false;
}

/// As [_NoExactAlarms], with a reminder sync learning the answer just after
/// the first page read it.
final class _SyncLearnsAfterFirstPage extends _NoExactAlarms {
  @override
  bool? get exactRemindersAllowed {
    final shown = _allowed;
    _allowed = false;
    return shown;
  }
}

final class _Phone implements NotificationPermissionPort {
  NotificationPermission answer = NotificationPermission.notAsked;
  var asked = 0;

  @override
  Future<NotificationPermission?> current() async => answer;

  @override
  Future<void> request() async {
    asked++;
    answer = NotificationPermission.refused;
  }

  @override
  Future<bool> calm({required bool keyboardDown}) async => true;
}

final _applyDetailPatchChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.applyDetailPatch',
  NativeSheetHostApi.pigeonChannelCodec,
);

/// The real app with an Open WebUI account, driven the way the iOS sheet
/// drives it: through [NativeSheetBridge].
final class _NativeSettings {
  _NativeSettings(this.tester);

  final WidgetTester tester;
  final patches = <PlatformNativeSheetApplyDetailPatchRequest>[];

  /// What happens while the sheet takes the next page handed to it.
  Future<void> Function()? whilePatched;

  /// Where the router went: path and the extra it carried, in order.
  final pushed = <({String path, Object? extra})>[];

  List<PlatformNativeSheetItem> items(String detailId) {
    final patch = patches.lastWhere((patch) => patch.detailId == detailId);
    return [
      ...patch.items,
      for (final section in patch.sections) ...section.items,
    ];
  }

  Future<void> detailAppeared(String detailId) async {
    NativeSheetBridge.instance.onDetailAppeared(
      PlatformNativeSheetDetailAppearedEvent(detailId: detailId),
    );
    await tester.pumpAndSettle();
  }

  /// A tap in the native sheet. Rows that close the sheet send their action id
  /// as the control id.
  Future<void> control(String id, Object? value) async {
    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(id: id, value: value),
    );
    await tester.pumpAndSettle();
  }
}

Future<_NativeSettings> _pumpApp(
  WidgetTester tester, {
  bool advanced = true,
  bool serverEnabled = true,
  Map<String, dynamic> permissions = const {
    'features': {'webhooks': true},
  },
  int? targetCount = 0,
  bool signedIn = true,
  bool notificationsOn = true,
  bool calendar = false,
  bool hermes = false,
  LocalNotificationService? notifications,
  NotificationPermissionPort permission = const NullNotificationPermissionPort(),
  AppLifecyclePort lifecycle = const StaticAppLifecycle(),
  FakeUserSettingsServer? settings,
}) async {
  if (advanced) {
    await PreferencesStore.put(PreferenceKeys.advancedFeaturesEnabled, true);
  }
  if (notificationsOn) {
    await PreferencesStore.put(PreferenceKeys.notificationsEnabled, true);
  }
  final native = _NativeSettings(tester);
  final api = ApiService(
    serverConfig: _server,
    workerManager: WorkerManager(),
    authToken: 'token',
  )
    ..dio.httpClientAdapter = settings ?? FakeUserSettingsServer({});
  addTearDown(api.dispose);
  final storage = _MockOptimizedStorageService();
  when(storage.getThemeMode).thenReturn(null);
  when(storage.getThemePaletteId).thenReturn(null);
  when(storage.getLocaleCode).thenReturn(null);
  when(storage.getReviewerMode).thenAnswer((_) async => false);
  when(storage.getServerConfigs).thenAnswer((_) async => const [_server]);
  when(storage.getServerConfigsStrict).thenAnswer((_) async => const [_server]);
  when(storage.getActiveServerId).thenAnswer((_) async => _server.id);
  when(() => storage.isUncommittedServerConfigCandidate(any()))
      .thenReturn(false);

  Widget routePage(String name) => Scaffold(body: Text(name));
  final router = GoRouter(
    navigatorKey: NavigationService.navigatorKey,
    routes: [
      GoRoute(path: '/', builder: (_, _) => routePage('home')),
      GoRoute(
        path: Routes.notificationSettings,
        name: RouteNames.notificationSettings,
        builder: (_, state) {
          native.pushed.add((path: state.uri.path, extra: state.extra));
          return routePage('notifications page');
        },
      ),
    ],
  );
  // The real router provider attaches itself; this stand-in must as well, or
  // a native action has no router to navigate.
  attachRouterForTest(router);
  addTearDown(router.dispose);
  final container = ProviderContainer(
    overrides: [
      optimizedStorageServiceProvider.overrideWithValue(storage),
      modelsProvider.overrideWith(_NoModels.new),
      apiServiceProvider.overrideWithValue(api),
      // Signed in to it, as the user above, unless the test says otherwise.
      openWebUiAccountAvailableProvider.overrideWithValue(signedIn),
      currentUserProvider2.overrideWithValue(
        const User(
          id: 'user-1',
          username: 'user',
          email: 'user@example.com',
          role: 'user',
        ),
      ),
      backendConfigProvider.overrideWith(
        () => _Config(
          BackendConfig(
            serverId: _server.id,
            enableUserWebhooks: serverEnabled,
          ),
        ),
      ),
      userPermissionsProvider.overrideWith((ref) async => permissions),
      if (calendar) calendarAccessProvider.overrideWithValue(true),
      hermesConnectionsProvider.overrideWithValue([
        if (hermes)
          const HermesConnectionProfile(
            id: 'hermes-home',
            name: 'Home agent',
            documentTrustPrincipalId: 'p-home',
            baseUrl: 'http://10.0.0.5:8642',
          ),
      ]),
      notificationPermissionPortProvider.overrideWithValue(permission),
      appLifecycleProvider.overrideWithValue(lifecycle),
      if (notifications != null)
        localNotificationServiceProvider.overrideWithValue(notifications),
      notificationTargetsProvider.overrideWith(() => _Targets(targetCount)),
      appStartupFlowProvider.overrideWith(_IdleStartup.new),
      quickActionsCoordinatorProvider.overrideWith(_IdleQuickActions.new),
      openWebUiRouteResolverProvider.overrideWith(_IdleRoutes.new),
      userScopedProviderCleanupProvider.overrideWithValue(null),
      chatWakelockCoordinatorProvider.overrideWithValue(null),
      goRouterProvider.overrideWithValue(router),
    ],
  );
  addTearDown(container.dispose);

  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
        message,
      ) async {
        native.patches.add(
          (message! as List<Object?>).single!
              as PlatformNativeSheetApplyDetailPatchRequest,
        );
        final meanwhile = native.whilePatched;
        native.whilePatched = null;
        await meanwhile?.call();
        return <Object?>[true];
      });

  await tester.pumpWidget(
    UncontrolledProviderScope(container: container, child: const ConduitApp()),
  );
  await tester.pumpAndSettle();
  await container.read(activeServerProvider.future);
  return native;
}

const _detail = NativeSheetRoutes.notificationSettings;
const _localToggles = [
  'notifications-enabled',
  'push-enabled',
  'push-auto-update',
  'push-privacy',
  'notification-in-app-banner',
  'notification-system',
  'notification-sound',
  'notification-sound-always',
  'notification-chat',
  'notification-waiting',
  'notification-channel',
  'notification-owui-scheduled',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() => registerFallbackValue(_server));

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    NativeSheetBridge.instance.debugIsIOSOverride = true;
  });

  tearDown(() {
    PreferencesStore.debugReset();
    NativeSheetBridge.instance.debugIsIOSOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, null);
  });

  testWidgets('a permitted account with Advanced on is offered the Webhook '
      'destinations row beside the local toggles', (tester) async {
    final native = await _pumpApp(tester);

    await native.detailAppeared(_detail);

    final ids = native.items(_detail).map((item) => item.id).toList();
    expect(ids, containsAll(_localToggles));
    final row = native
        .items(_detail)
        .singleWhere((item) => item.id == 'notification-targets');
    expect(row.title, 'Webhook Destinations');
    // The row opens the destinations' page inside the sheet.
    expect(row.dismissOnSelect, isFalse);
    expect(
      native.patches.last.detailSheets!.map((page) => page.id),
      contains('notification-targets'),
    );
    expect(row.sfSymbol, 'bell.and.waves.left.and.right');
    expect(row.subtitle, 'None');
    // What destinations are lives under the row, not in its subtitle.
    final group = native.patches.last.sections.last;
    expect(group.items.single.id, 'notification-targets');
    expect(
      group.footer,
      'Your Open WebUI server sends events to these URLs, even while this '
      'app is closed.',
    );
  });

  testWidgets('without a signed-in account there are no channels or account '
      'scheduled tasks to notify, but a Hermes connection has its tasks', (
    tester,
  ) async {
    final native = await _pumpApp(tester, signedIn: false, hermes: true);

    await native.detailAppeared(_detail);

    final ids = native.items(_detail).map((item) => item.id).toList();
    expect(ids, isNot(contains('notification-channel')));
    expect(ids, isNot(contains('notification-owui-scheduled')));
    expect(ids, contains('notification-scheduled'));
  });

  testWidgets('the local toggles show before the destinations group is added', (
    tester,
  ) async {
    final native = await _pumpApp(tester, targetCount: 2);

    await native.detailAppeared(_detail);

    final patches = native.patches.where((p) => p.detailId == _detail).toList();
    expect(patches, hasLength(2));
    List<String> ids(PlatformNativeSheetApplyDetailPatchRequest patch) => [
      for (final section in patch.sections) ...section.items.map((i) => i.id),
    ];
    expect(ids(patches.first), _localToggles);
    expect(ids(patches.last), [..._localToggles, 'notification-targets']);
    expect(native.items(_detail).last.subtitle, '2 destinations');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final early in [false, true]) {
    testWidgets("the page shows this phone's switch at once, and the account's as "
        'soon as its server has told it'
        "${early ? ', also while the page is handed over' : ''}", (tester) async {
      await PreferencesStore.put(PreferenceKeys.activeServerId, _server.id);
      await PreferencesStore.put(
        accountScopedPreferenceKey(
          PreferenceKeys.notificationsEnabled,
          _server.id,
        ),
        true,
      );
      final server = FakeUserSettingsServer({
        'ui': {'notificationEnabled': false},
      })..gateFirstGet();
      final native = await _pumpApp(tester, settings: server, permissions: const {});
      Object? shown() => native
          .items(_detail)
          .singleWhere((item) => item.id == 'notifications-enabled')
          .value;

      final container = ProviderScope.containerOf(
        tester.element(find.byType(ConduitApp)),
      );
      if (early) {
        native.whilePatched = () async {
          final read = container.read(personalizationSettingsProvider.future);
          server.releaseFirstGet.complete();
          await read;
        };
      }
      await native.detailAppeared(_detail);
      expect(server.firstGetEntered.isCompleted, isTrue);
      if (!early) {
        expect(shown(), true);
        server.releaseFirstGet.complete();
      }
      await tester.pumpAndSettle();
      expect(shown(), false);
    });
  }

  // Android switches each kind of notification off in its own settings,
  // which the page opens; iOS keeps one switch per app there.
  testWidgets('on Android the master switch is followed by the system '
      'notification settings', (tester) async {
    final native = await _pumpApp(
      tester,
      advanced: false,
      notificationsOn: false,
    );

    await native.detailAppeared(_detail);

    final patch = native.patches.lastWhere((p) => p.detailId == _detail);
    expect(patch.sections.first.items.map((item) => item.id), [
      'notifications-enabled',
      'notification-system-settings',
    ]);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  // The account can have them on before anybody was asked on this phone.
  testWidgets('the page asks the phone, and says under the switch while it '
      'refuses, with the way to its settings', (tester) async {
    final phone = _Phone();
    final lifecycle = FakeAppLifecycle();
    addTearDown(lifecycle.dispose);
    final native = await _pumpApp(
      tester,
      permission: phone,
      lifecycle: lifecycle,
    );
    List<(String, Object?)> master() => [
      for (final item
          in native.patches
              .lastWhere((p) => p.detailId == _detail)
              .sections
              .first
              .items)
        (item.id, item.value ?? item.subtitle),
    ];
    final said = lookupAppLocalizations(const Locale('en'));
    final android = defaultTargetPlatform == TargetPlatform.android;
    expect(phone.asked, 0);

    await native.detailAppeared(_detail);
    expect(phone.asked, 1);
    expect(master(), [
      ('notifications-enabled', true),
      ('notification-system-settings', said.notificationsPermissionDenied),
    ]);

    phone.answer = NotificationPermission.allowed;
    lifecycle
      ..emit(AppLifecyclePhase.paused)
      ..emit(AppLifecyclePhase.resumed);
    await tester.pumpAndSettle();
    expect(master(), [
      ('notifications-enabled', true),
      if (android)
        (
          'notification-system-settings',
          said.notificationSystemSettingsDescription,
        ),
    ]);
    expect(phone.asked, 1);
  }, variant: const TargetPlatformVariant({
    TargetPlatform.iOS,
    TargetPlatform.android,
  }));

  // With notifications off the options under the switch could not do
  // anything, so only the switch shows, as in Settings, and push, which is
  // turned off on its own.
  testWidgets('with notifications off only the switch and push show, the '
      'switch explained by its footer', (tester) async {
    final native = await _pumpApp(
      tester,
      advanced: false,
      notificationsOn: false,
    );

    await native.detailAppeared(_detail);

    final patch = native.patches.lastWhere((p) => p.detailId == _detail);
    expect(patch.sections, hasLength(2));
    expect(patch.sections.last.items.first.id, 'push-enabled');
    final master = patch.sections.first;
    expect(master.items.map((item) => item.id), ['notifications-enabled']);
    expect(master.items.single.value, isFalse);
    expect(master.items.single.subtitle, isNull);
    expect(master.footer, isNotNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  // Hermes, Direct and LibreChat go by the phone's own switch, which the account's can
  // differ from.
  for (final (account, others) in [(true, false), (false, true)]) {
    testWidgets('with a Hermes connection beside an account whose notifications are '
        '${account ? 'on' : 'off'}, the page shows that the others\' are '
        '${others ? 'on' : 'off'}, and changes only those', (tester) async {
      final accountKey = accountScopedPreferenceKey(
        PreferenceKeys.notificationsEnabled,
        _server.id,
      );
      await PreferencesStore.put(PreferenceKeys.activeServerId, _server.id);
      await PreferencesStore.put(accountKey, account);
      await PreferencesStore.put(PreferenceKeys.notificationsEnabled, others);
      final server = FakeUserSettingsServer({});
      int writes() =>
          server.log.where((request) => request.method == 'POST').length;
      final native = await _pumpApp(
        tester,
        notificationsOn: false,
        hermes: true,
        settings: server,
      );
      await native.detailAppeared(_detail);
      Object? value(String id) =>
          native.items(_detail).singleWhere((item) => item.id == id).value;
      List<String> ids() =>
          native.items(_detail).map((item) => item.id).toList();
      expect(value('notifications-enabled'), account);
      expect(value('notification-other-chats'), others);
      // What either needs stays; what only one has goes with it.
      expect(ids(), containsAll(['notification-system', 'notification-chat']));
      Matcher shownIf(bool on) => on ? contains(anything) : isEmpty;
      Iterable<String> only(String id) => ids().where((other) => other == id);
      expect(only('notification-channel'), shownIf(account));
      expect(only('notification-scheduled'), shownIf(others));

      for (final now in [!others, others]) {
        await native.control('notification-other-chats', now);
        expect(value('notification-other-chats'), now);
        expect(value('notifications-enabled'), account);
        expect(PreferencesStore.getBool(accountKey), account);
        expect(only('notification-scheduled'), shownIf(now));
        expect(
          only('notification-system'),
          shownIf(account || now),
        );
      }
      expect(writes(), 0, reason: 'the account is told of a switch not its own');
      await native.control('notifications-enabled', !account);
      expect(writes(), 1);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }

  testWidgets('without another backend, or without an account, there is one '
      'switch', (tester) async {
    for (final signedIn in [true, false]) {
      final native = await _pumpApp(
        tester,
        signedIn: signedIn,
        hermes: !signedIn,
      );
      await native.detailAppeared(_detail);
      expect(
        native.items(_detail).map((item) => item.id),
        isNot(contains('notification-other-chats')),
      );
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  // A reminder sync asks only once it has read the agenda, which may not have
  // happened by the time the page opens.
  testWidgets('on Android the page asks whether calendar reminders can fire '
      'on the minute, and offers Exact Timing when they cannot', (
    tester,
  ) async {
    final native = await _pumpApp(
      tester,
      advanced: false,
      calendar: true,
      // A sync may also learn the answer while the first page is drawn.
      notifications: _SyncLearnsAfterFirstPage(),
    );

    await native.detailAppeared(_detail);

    expect(
      native.items(_detail).map((item) => item.id),
      contains('notification-calendar-exact'),
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('an unreadable list leaves the row without a count', (
    tester,
  ) async {
    final native = await _pumpApp(tester, targetCount: null);

    await native.detailAppeared(_detail);

    final row = native.items(_detail).last;
    expect(row.id, 'notification-targets');
    expect(row.subtitle, isNull);
  });

  group('without a row', () {
    // Each is a reason the account is not offered webhook destinations. The
    // local toggles must be unaffected, and a stale tap must go nowhere.
    final cases =
        <
          String,
          ({
            bool advanced,
            bool serverEnabled,
            Map<String, dynamic> permissions,
          })
        >{
          'Advanced off': (
            advanced: false,
            serverEnabled: true,
            permissions: const {
              'features': {'webhooks': true},
            },
          ),
          'server flag off': (
            advanced: true,
            serverEnabled: false,
            permissions: const {
              'features': {'webhooks': true},
            },
          ),
          'permission missing': (
            advanced: true,
            serverEnabled: true,
            permissions: const {},
          ),
        };

    for (final MapEntry(:key, :value) in cases.entries) {
      testWidgets(key, (tester) async {
        final native = await _pumpApp(
          tester,
          advanced: value.advanced,
          serverEnabled: value.serverEnabled,
          permissions: value.permissions,
        );

        await native.detailAppeared(_detail);

        final ids = native.items(_detail).map((item) => item.id).toList();
        expect(ids, containsAll(_localToggles));
        expect(ids, isNot(contains('notification-targets')));

        // A page opened from a row gone stale says so and reads nothing.
        await native.detailAppeared('notification-targets');

        expect(native.pushed, isEmpty);
        expect(
          native.items('notification-targets').map((item) => item.title),
          ["That option isn't available right now."],
        );
      });
    }
  });
}
