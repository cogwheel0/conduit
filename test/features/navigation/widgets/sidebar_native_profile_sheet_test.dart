import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_sheet_hydration_service.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart'
    show
        nativeAccountSwitchActionId,
        nativeAccountsDetailId,
        nativeDemoLeaveActionId,
        nativeDetailRetryPrefix,
        nativeSignOutActionId;
import 'package:conduit/features/navigation/providers/sidebar_search_providers.dart';
import 'package:conduit/features/navigation/widgets/drawer_shell_page.dart'
    show AppKeyboardShortcuts;
import 'package:conduit/features/navigation/widgets/sidebar_user_pill.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/theme_providers.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart'
    show PlatformUiCapabilities;
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/automations/providers/automation_providers.dart'
    show scheduledTasksEntryVisibleProvider;
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart'
    show calendarAvailableProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatDataControlsEntryVisibleProvider;
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter/services.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockOptimizedStorageService extends Mock
    implements OptimizedStorageService {}

const _ada = User(
  id: 'user-1',
  username: 'ada',
  email: 'ada@example.com',
  name: 'Ada',
  role: 'user',
);

AccountMetadata _profile({
  String id = 'user-1',
  String? bio,
  String name = 'Ada',
  String image = '/avatar.png',
}) => AccountMetadata(
  id: id,
  email: 'ada@example.com',
  name: name,
  role: 'user',
  isActive: true,
  bio: bio,
  gender: 'female',
  dateOfBirth: '1990-01-01',
  profileImageUrl: image,
);

/// An account profile whose refresh finishes when the test says so.
class _Profiles extends AccountProfile {
  _Profiles(this._cached);

  final AccountMetadata? _cached;
  Completer<AccountMetadata?>? pending;
  var refreshes = 0;

  /// What the server answers an edit; refused without.
  FutureOr<AccountMetadata> Function(AccountProfileChange change)? takes;
  final _onTheirWay = <AccountProfileChange>[];

  @override
  (String?, String?, String?) get session =>
      (ref.read(currentUserProvider2)?.id, null, null);

  @override
  AccountProfileChange? refused;

  @override
  void letGo(AccountProfileChange change) =>
      refused = refused?.typedWithout(change);

  @override
  bool get saving => _onTheirWay.isNotEmpty;

  @override
  AccountMetadata withEdits(AccountMetadata profile) =>
      _onTheirWay.fold(profile, (profile, change) => change.on(profile));

  @override
  Future<AccountMetadata> edit(AccountProfileChange change) async {
    _onTheirWay.add(change);
    try {
      await null;
      final saved =
          await (takes?.call(change) ?? (throw StateError('refused')));
      hold(saved);
      return saved;
    } catch (_) {
      refused = change;
      rethrow;
    } finally {
      _onTheirWay.remove(change);
    }
  }

  /// The app has [profile] by now, whoever asked for it.
  void hold(AccountMetadata profile) => state = AsyncData(profile);

  /// Keeps a failed request in the state and returns normally, as the real
  /// [AccountProfile.refresh] does with `AsyncValue.guard`.
  var storesErrors = false;

  @override
  Future<AccountMetadata?> build() async => _cached;

  @override
  Future<void> refresh() async {
    refreshes++;
    final next = pending = Completer<AccountMetadata?>();
    state = const AsyncLoading();
    if (storesErrors) {
      state = await AsyncValue.guard(() => next.future);
      return;
    }
    state = AsyncData(await next.future);
  }
}

final class _DirectPrimary extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.direct;
}

class _SignedInUser extends Notifier<User?> {
  @override
  User? build() => _ada;

  void signIn(User? user) => state = user;
}

final _signedInUser = NotifierProvider<_SignedInUser, User?>(_SignedInUser.new);

final _applyDetailPatchChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.applyDetailPatch',
  NativeSheetHostApi.pigeonChannelCodec,
);

const _nativeSheetChannel = MethodChannel(
  NativeSheetBridge.nativeSheetChannelName,
);

final class _Harness {
  _Harness(this.container, this.profiles);

  final ProviderContainer container;
  final _Profiles profiles;
  final presented = <NativeProfileSheetConfig>[];
  final profileUpdates = <Map<Object?, Object?>>[];
  final patches = <PlatformNativeSheetApplyDetailPatchRequest>[];

  /// Whether the sheet takes a profile or its editors, once it answers.
  Future<bool> Function(Map<Object?, Object?> update) takes = (_) async => true;
}

Future<_Harness> _pump(
  WidgetTester tester, {
  required AccountMetadata? cached,
  Future<List<OpenWebUiAccountEntry>>? accounts,
  List<Override> overrides = const [],
  FocusNode? inputFocus,
  VoidCallback? onPresent,
  // Stands in for the sidebar's header, the account button by default.
  Widget? header,
  // Opens Settings from the app's root, as the app does.
  bool appOpener = false,
  // What the account may do in Workspace; none by default.
  Future<WorkspaceCapabilities>? capabilities,
}) async {
  final storage = _MockOptimizedStorageService();
  when(storage.getThemeMode).thenReturn(null);
  when(storage.getThemePaletteId).thenReturn(null);
  when(storage.getLocaleCode).thenReturn(null);
  when(storage.getReviewerMode).thenAnswer((_) async => false);
  when(() => storage.setLocaleCode(any())).thenAnswer((_) async {});
  final profiles = _Profiles(cached);
  late final _Harness harness;
  final container = ProviderContainer(
    overrides: [
      optimizedStorageServiceProvider.overrideWithValue(storage),
      appSettingsProvider.overrideWithValue(const AppSettings()),
      apiServiceProvider.overrideWithValue(null),
      currentUserProvider2.overrideWith((ref) => ref.watch(_signedInUser)),
      currentUserProvider.overrideWith((ref) async => ref.watch(_signedInUser)),
      hermesOnlyModeProvider.overrideWithValue(false),
      accountProfileProvider.overrideWith(() => profiles),
      workspaceCapabilitiesProvider.overrideWith(
        (ref) => capabilities ?? Future.value(const WorkspaceCapabilities()),
      ),
      calendarAvailableProvider.overrideWithValue(false),
      scheduledTasksEntryVisibleProvider.overrideWithValue(false),
      personalConnectionsEntryVisibleProvider.overrideWithValue(false),
      chatDataControlsEntryVisibleProvider.overrideWithValue(false),
      sidebarNativeProfilePresenterProvider.overrideWithValue((config) async {
        onPresent?.call();
        harness.presented.add(config);
        return true;
      }),
      if (accounts != null)
        openWebUiAccountsProvider.overrideWith((ref) => accounts),
      ...overrides,
    ],
  );
  addTearDown(container.dispose);
  harness = _Harness(container, profiles);

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger
    ..setMockMethodCallHandler(_nativeSheetChannel, (call) async {
      final update = call.arguments as Map<Object?, Object?>;
      harness.profileUpdates.add(update);
      return harness.takes(update);
    })
    ..setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
      message,
    ) async {
      harness.patches.add(
        (message! as List<Object?>).single!
            as PlatformNativeSheetApplyDetailPatchRequest,
      );
      return <Object?>[true];
    });

  await container.read(accountProfileProvider.future);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      // Above the app and its localizations, as `ConduitApp` is.
      child: _AppRoot(
        appOpener: appOpener,
        child: Consumer(
          builder: (context, ref, child) => MaterialApp(
            navigatorKey: NavigationService.navigatorKey,
            locale: ref.watch(appLocaleProvider),
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: AppKeyboardShortcuts(
              child: Scaffold(
                body: Column(
                  children: [
                    if (inputFocus != null) TextField(focusNode: inputFocus),
                    header ?? const SidebarProfileAppBarLeading(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return harness;
}

/// The app's root, which opens Settings for every entry when [appOpener].
class _AppRoot extends ConsumerStatefulWidget {
  const _AppRoot({required this.appOpener, required this.child});

  final bool appOpener;
  final Widget child;

  @override
  ConsumerState<_AppRoot> createState() => _AppRootState();
}

class _AppRootState extends ConsumerState<_AppRoot> {
  VoidCallback? _unregister;

  @override
  void initState() {
    super.initState();
    if (!widget.appOpener) return;
    _unregister = registerAppSettingsOpener(ref);
    ref.read(settingsControllerProvider).attach(ref);
  }

  @override
  void dispose() {
    _unregister?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

Future<void> _pressCommandComma(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.comma);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
  await tester.pump();
  await tester.pump();
}

Future<void> _tapAvatar(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('sidebar-profile-button')));
  await tester.pump();
  await tester.pump();
}

List<String> _itemIds(Iterable<PlatformNativeSheetSection> sections) => [
  for (final section in sections) ...section.items.map((item) => item.id),
];

List<String> _rootItemIds(NativeProfileSheetConfig config) => [
  for (final section in config.sections)
    ...section.items.map((item) => item.id),
];

final _home = OpenWebUiServer(
  id: 'home',
  name: 'Home',
  endpoints: [OpenWebUiEndpoint(id: 'lan', url: 'http://10.0.0.2:3000')],
);

OpenWebUiAccountEntry _savedAccount(String id, {required bool isActive}) =>
    OpenWebUiAccountEntry(
      account: OpenWebUiAccount(id: id, serverId: _home.id),
      server: _home,
      summary: OpenWebUiAccountSummary(name: id),
      isActive: isActive,
      hasSession: true,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    NativeSheetBridge.instance.debugIsIOSOverride = true;
  });

  tearDown(() {
    PreferencesStore.debugReset();
    NativeSheetBridge.instance.debugIsIOSOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(_nativeSheetChannel, null)
      ..setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, null);
  });

  testWidgets('dismisses the chat keyboard before presenting native settings', (
    tester,
  ) async {
    final inputFocus = FocusNode();
    addTearDown(inputFocus.dispose);
    bool? focusedWhenPresented;
    final harness = await _pump(
      tester,
      cached: _profile(),
      inputFocus: inputFocus,
      onPresent: () => focusedWhenPresented = inputFocus.hasFocus,
    );
    inputFocus.requestFocus();
    await tester.pump();
    expect(inputFocus.hasFocus, isTrue);

    await _tapAvatar(tester);
    harness.profiles.pending!.complete(_profile());
    await tester.pump();

    expect(focusedWhenPresented, isFalse);
    expect(inputFocus.hasFocus, isFalse);
  });

  // An account that was there before the demo is not shown in it.
  for (final beside in [true, false]) {
    testWidgets('the demo has an account button, and Settings that are its own '
        '(an account beside it: $beside)', (tester) async {
      final harness = await _pump(
        tester,
        cached: null,
        overrides: [reviewerModeProvider.overrideWithValue(true)],
      );
      if (!beside) {
        harness.container.read(_signedInUser.notifier).signIn(null);
        await tester.pump();
      }
      await _tapAvatar(tester);
      await tester.pumpAndSettle();

      final config = harness.presented.single;
      check(config.profile.displayName).equals('Demo');
      final rows = _rootItemIds(config);
      check(rows).contains(nativeAccountsDetailId);
      check(rows.last).equals(nativeDemoLeaveActionId);
      check(rows).not((it) => it.contains(nativeSignOutActionId));
      check(rows).not((it) => it.contains(NativeSheetRoutes.profile));
    });
  }

  testWidgets('a cached profile opens the sheet before the refresh returns, '
      'and a changed profile is handed to it afterwards', (tester) async {
    final harness = await _pump(tester, cached: _profile(bio: 'Old'));

    await _tapAvatar(tester);

    // Opened at once on the cached copy while the refresh is still out.
    check(harness.presented).length.equals(1);
    check(harness.profiles.refreshes).equals(1);
    check(harness.presented.single.profile.bio).equals('Old');
    check(harness.profileUpdates).isEmpty();

    harness.profiles.pending!.complete(_profile(bio: 'New'));
    await tester.pump();
    await tester.pump();

    check(harness.profileUpdates).length.equals(1);
    check(harness.profileUpdates.single['bio']).equals('New');
    check(harness.profileUpdates.single['gender']).equals('female');
    final profilePage = harness.patches.lastWhere(
      (patch) => patch.detailId == NativeSheetRoutes.profile,
    );
    final about = [for (final section in profilePage.sections) ...section.items]
        .singleWhere((item) => item.id == 'profile-about');
    check(about.subtitle).equals('New');
  });

  testWidgets('an unchanged profile is handed over too, and fills in the '
      'Profile page', (tester) async {
    final harness = await _pump(tester, cached: _profile(bio: 'Same'));

    await _tapAvatar(tester);
    harness.profiles.pending!.complete(_profile(bio: 'Same'));
    await tester.pump();
    await tester.pump();

    check(harness.presented).length.equals(1);
    check(harness.profileUpdates.single['bio']).equals('Same');
    final profilePage = harness.patches.singleWhere(
      (patch) => patch.detailId == NativeSheetRoutes.profile,
    );
    check(_itemIds(profilePage.sections)).contains('profile-details');
    check(profilePage.clearSubtitle).isTrue();
  });

  for (final readFirst in [true, false]) {
    testWidgets('a language chosen in the open sheet reaches its pages, the '
        'open one too, and the profile editors, the profile read '
        '${readFirst ? 'before' : 'after'} it', (tester) async {
      final harness = await _pump(
        tester,
        cached: _profile(bio: 'Same'),
        appOpener: true,
      );
      await _tapAvatar(tester);
      // On an iPad it stands beside the first page.
      await harness.container
          .read(nativeSheetHydrationServiceProvider)
          .openDetail(NativeSheetRoutes.profile);
      Future<void> read() async {
        harness.profiles.pending!.complete(_profile(bio: 'Same'));
        await tester.pump();
        await tester.pump();
      }

      if (readFirst) await read();
      await harness.container
          .read(appLocaleProvider.notifier)
          .setLocale(const Locale('fr'));
      await tester.pump();
      await tester.pump();

      final french = lookupAppLocalizations(const Locale('fr'));
      final root = harness.patches.lastWhere(
        (patch) => patch.detailId == NativeSheetRoutes.profileMenu,
      );
      final pages = {
        for (final page
            in root.detailSheets ?? const <PlatformNativeSheetDetail>[])
          page.id: page,
      };
      check(pages.keys).unorderedEquals([
        for (final page in harness.presented.single.detailSheets) page.id,
      ]);
      check(pages[NativeSheetRoutes.chats]?.title)
          .equals(french.sidebarChatsTab);
      check(pages[NativeSheetRoutes.profile]?.title)
          .equals(french.profileTitle);
      if (!readFirst) await read();
      final open = harness.patches.lastWhere(
        (patch) => patch.detailId == NativeSheetRoutes.profile,
      );
      check(open.title).equals(french.profileTitle);
      check(
            [
              for (final update in harness.profileUpdates)
                ?update['editProfileSheet'],
            ].last,
          )
          .isA<Map<Object?, Object?>>()
          .has((copy) => copy['nameLabel'], 'nameLabel')
          .equals(french.name);

      check(
        open.sections
            .expand((section) => section.items)
            .singleWhere((row) => row.id == 'profile-name')
            .title,
      ).equals(french.name);
    });
  }

  testWidgets('a profile that comes after the page stopped waiting is shown in '
      'another language only with its editors', (tester) async {
    final harness = await _pump(
      tester,
      cached: _profile(bio: 'Old'),
      appOpener: true,
    );
    await _tapAvatar(tester);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    List<Object> bios() => [
      for (final update in harness.profileUpdates) ?update['bio'],
    ];
    harness.profiles.pending!.complete(_profile(bio: 'New'));
    await tester.pump();
    check(bios()).deepEquals(['Old']);

    await harness.container
        .read(appLocaleProvider.notifier)
        .setLocale(const Locale('fr'));
    await tester.pump();
    await tester.pump();

    final page = harness.patches
        .lastWhere((patch) => patch.detailId == NativeSheetRoutes.profileMenu)
        .detailSheets!
        .singleWhere((page) => page.id == NativeSheetRoutes.profile);
    check(
      page.sections
          .expand((section) => section.items)
          .singleWhere((row) => row.id == 'profile-about')
          .subtitle,
    ).equals('New');
    check(bios()).deepEquals(['Old', 'New']);
  });

  group('a language refresh ends with the sheet it was for:', () {
    Future<_Harness> open(WidgetTester tester) async {
      final harness = await _pump(tester, cached: _profile(), appOpener: true);
      await _tapAvatar(tester);
      harness.profiles.pending!.complete(_profile());
      await tester.pump();
      await tester.pump();
      harness.profileUpdates.clear();
      return harness;
    }

    Future<void> choose(
      WidgetTester tester,
      _Harness harness,
      String language,
    ) async {
      await harness.container
          .read(appLocaleProvider.notifier)
          .setLocale(Locale(language));
      await tester.pump();
      await tester.pump();
    }

    testWidgets('one that takes no profile is not asked again', (tester) async {
      final harness = await open(tester);
      harness.takes = (_) async => false;

      await choose(tester, harness, 'fr');
      check(harness.profileUpdates).length.equals(1);
      await choose(tester, harness, 'es');

      check(harness.profileUpdates).length.equals(1);
    });

    testWidgets('closed before its editors arrive, it hands the next one no '
        'page', (tester) async {
      final harness = await open(tester);
      final answer = Completer<bool>();
      harness.takes = (update) async =>
          !update.containsKey('editProfileSheet') || await answer.future;
      await choose(tester, harness, 'fr');
      check(harness.profileUpdates.last.keys).contains('editProfileSheet');

      NativeSheetBridge.instance.onDismissed();
      await tester.pump();
      answer.complete(false);
      await tester.pump();
      await tester.pump();

      await _tapAvatar(tester);
      harness.patches.clear();
      await harness.container
          .read(nativeSheetHydrationServiceProvider)
          .openDetail(NativeSheetRoutes.profile);
      check(harness.patches).isEmpty();

      harness.profiles.pending!.complete(_profile());
      await tester.pump();
      await tester.pump();
    });
  });

  testWidgets('the Profile page offers no editor until the refresh lands, '
      'so none can save the cached copy', (tester) async {
    final harness = await _pump(tester, cached: _profile(bio: 'Old'));

    await _tapAvatar(tester);

    final profilePage = harness.presented.single.detailSheets.singleWhere(
      (detail) => detail.id == NativeSheetRoutes.profile,
    );
    final ids = [
      ...profilePage.items.map((item) => item.id),
      for (final section in profilePage.sections)
        ...section.items.map((item) => item.id),
    ];
    for (final editor in const [
      'profile-photo',
      'profile-name',
      'profile-about',
      'profile-details',
    ]) {
      check(ids).not((it) => it.contains(editor));
    }
    check(harness.patches.where((p) => p.detailId == NativeSheetRoutes.profile))
        .isEmpty();

    harness.profiles.pending!.complete(_profile(bio: 'New'));
    await tester.pump();
    await tester.pump();

    final patched = harness.patches.singleWhere(
      (patch) => patch.detailId == NativeSheetRoutes.profile,
    );
    check(_itemIds(patched.sections)).contains('profile-details');
  });

  testWidgets('a failed refresh fills in the Profile page from the cached '
      'copy', (tester) async {
    final harness = await _pump(tester, cached: _profile(bio: 'Old'));

    await _tapAvatar(tester);
    harness.profiles.pending!.completeError(StateError('offline'));
    await tester.pump();
    await tester.pump();

    check(harness.profileUpdates.single['bio']).equals('Old');
    final profilePage = harness.patches.singleWhere(
      (patch) => patch.detailId == NativeSheetRoutes.profile,
    );
    final about = [for (final section in profilePage.sections) ...section.items]
        .singleWhere((item) => item.id == 'profile-about');
    check(about.subtitle).equals('Old');
  });

  testWidgets('a refresh that keeps its failure in the provider fills in the '
      'Profile page from the cached copy', (tester) async {
    final harness = await _pump(tester, cached: _profile(bio: 'Old'));
    harness.profiles.storesErrors = true;

    await _tapAvatar(tester);
    harness.profiles.pending!.completeError(StateError('offline'));
    await tester.pump();
    await tester.pump();

    check(harness.profileUpdates.single['bio']).equals('Old');
    final profilePage = harness.patches.singleWhere(
      (patch) => patch.detailId == NativeSheetRoutes.profile,
    );
    final about = [for (final section in profilePage.sections) ...section.items]
        .singleWhere((item) => item.id == 'profile-about');
    check(about.subtitle).equals('Old');
  });

  testWidgets('a refresh that lands after another account signed in is '
      'dropped', (tester) async {
    final harness = await _pump(tester, cached: _profile(bio: 'Old'));

    await _tapAvatar(tester);
    harness.container
        .read(_signedInUser.notifier)
        .signIn(_ada.copyWith(id: 'user-2', email: 'grace@example.com'));
    harness.profiles.pending!.complete(_profile(id: 'user-2', bio: 'Grace'));
    await tester.pump();
    await tester.pump();

    check(harness.profileUpdates).isEmpty();
    check(harness.patches.where((p) => p.detailId == NativeSheetRoutes.profile))
        .isEmpty();
  });

  List<String> profilePageIds(NativeProfileSheetConfig sheet) {
    final page = sheet.detailSheets.singleWhere(
      (detail) => detail.id == NativeSheetRoutes.profile,
    );
    return [
      ...page.items.map((item) => item.id),
      for (final section in page.sections)
        ...section.items.map((item) => item.id),
    ];
  }

  testWidgets('with no cached profile the sheet opens at once, and its Profile '
      'page and editors take the one that comes', (tester) async {
    final harness = await _pump(tester, cached: null);

    await _tapAvatar(tester);
    check(profilePageIds(harness.presented.single))
        .deepEquals(['${NativeSheetRoutes.profile}-loading']);

    harness.profiles.pending!.complete(_profile(bio: 'Loaded'));
    await tester.pump();
    await tester.pump();

    check(harness.profiles.refreshes).equals(1);
    check(harness.profileUpdates.single['bio']).equals('Loaded');
    final page = harness.patches.singleWhere(
      (patch) => patch.detailId == NativeSheetRoutes.profile,
    );
    check(_itemIds(page.sections)).contains('profile-details');
  });

  testWidgets('with no profile and no server the sheet stays, its Profile page '
      'says so without an editor, and Retry there loads it', (tester) async {
    final harness = await _pump(tester, cached: null);
    harness.profiles.storesErrors = true;
    List<String> page() {
      final patch = harness.patches.lastWhere(
        (patch) => patch.detailId == NativeSheetRoutes.profile,
      );
      return [
        ...patch.items.map((item) => item.id),
        ..._itemIds(patch.sections),
      ];
    }

    await _tapAvatar(tester);
    harness.profiles.pending!.completeError(StateError('offline'));
    await tester.pump();
    await tester.pump();
    check(harness.presented).length.equals(1);
    const retry = '$nativeDetailRetryPrefix${NativeSheetRoutes.profile}';
    check(page()).deepEquals(['${NativeSheetRoutes.profile}-error', retry]);
    check(harness.profileUpdates).isEmpty();

    unawaited(
      harness.container
          .read(nativeSheetHydrationServiceProvider)
          .retryDetail(
            NativeSheetRoutes.profile,
            lookupAppLocalizations(const Locale('en')),
          ),
    );
    await tester.pump();
    check(page()).deepEquals(['${NativeSheetRoutes.profile}-loading']);
    harness.profiles.pending!.complete(_profile(bio: 'Loaded'));
    await tester.pump();
    await tester.pump();
    // The editors start from the profile: they have it before the page.
    check(harness.profileUpdates.single['bio']).equals('Loaded');
    check(page()).contains('profile-details');
  });

  /// The rows of the Profile page as the sheet last had them.
  List<String> profilePageNow(_Harness harness) {
    final patch = harness.patches.lastWhere(
      (patch) => patch.detailId == NativeSheetRoutes.profile,
    );
    return [...patch.items.map((item) => item.id), ..._itemIds(patch.sections)];
  }

  const unavailable = [
    '${NativeSheetRoutes.profile}-error',
    '$nativeDetailRetryPrefix${NativeSheetRoutes.profile}',
  ];

  testWidgets('a sheet that was handed no profile gets no editor, whoever '
      'loads the page again', (tester) async {
    final harness = await _pump(tester, cached: null);
    harness.profiles.storesErrors = true;
    await _tapAvatar(tester);
    harness.profiles.pending!.completeError(StateError('offline'));
    await tester.pump();
    await tester.pump();

    final hydration = harness.container.read(
      nativeSheetHydrationServiceProvider,
    )..forgetProfileRoot();
    unawaited(
      hydration.retryDetail(
        NativeSheetRoutes.profile,
        lookupAppLocalizations(const Locale('en')),
      ),
    );
    await tester.pump();
    harness.profiles.pending!.complete(_profile(bio: 'Loaded'));
    await tester.pump();
    await tester.pump();

    check(harness.profileUpdates).isEmpty();
    check(profilePageNow(harness)).deepEquals(unavailable);
  });

  testWidgets('asked for again while the sheet is up, which keeps what it was '
      'opened with: it takes the profile before the editors come', (
    tester,
  ) async {
    final harness = await _pump(tester, cached: null);
    var pagesAtUpdate = -1;
    harness.takes = (_) async {
      pagesAtUpdate = harness.patches.length;
      return true;
    };
    await _tapAvatar(tester);
    final first = harness.profiles.pending!;
    harness.profiles.hold(_profile(bio: 'Loaded'));
    await _tapAvatar(tester);
    harness.profiles.pending!.complete(_profile(bio: 'Loaded'));
    await tester.pump();
    await tester.pump();

    check(harness.profileUpdates.single['bio']).equals('Loaded');
    check(profilePageNow(harness)).contains('profile-details');
    check(pagesAtUpdate).equals(0);
    first.complete(null);
    await tester.pump();
  });

  testWidgets('an edit made in the sheet is on its page and in its editors '
      'then; a refused one is said, and the page has what the server has', (
    tester,
  ) async {
    final l10n = lookupAppLocalizations(const Locale('en'));
    final harness = await _pump(
      tester,
      cached: _profile(bio: 'Old'),
      appOpener: true,
    );
    await _tapAvatar(tester);
    harness.profiles.pending!.complete(_profile(bio: 'Old'));
    await tester.pump();
    await tester.pump();
    String? about() => [
      for (final section
          in harness.patches
              .lastWhere((p) => p.detailId == NativeSheetRoutes.profile)
              .sections)
        ...section.items,
    ].singleWhere((item) => item.id == 'profile-about').subtitle;
    Future<void> writes(String bio) async {
      harness.container
          .read(settingsControllerProvider)
          .handle(NativeEditProfileCommitted(AccountProfileChange(bio: bio)));
      await tester.pump();
      await tester.pump();
    }

    harness.profiles.takes = (change) => _profile(bio: change.bio);
    await writes('Counts herons.');
    check(harness.profileUpdates.last['bio']).equals('Counts herons.');
    check(about()).equals('Counts herons.');
    expect(find.text(l10n.artifactSaveFailed), findsNothing);

    harness.profiles.takes = null;
    await writes('Lost');
    expect(find.text(l10n.artifactSaveFailed), findsOneWidget);
    // The one before, while the server is still being read again.
    check(about()).equals('Counts herons.');
    check(harness.profileUpdates.last['bio']).equals('Counts herons.');
    harness.profiles.pending!.complete(_profile(bio: 'From elsewhere'));
    await tester.pump();
    await tester.pump();
    check(harness.profileUpdates.last['bio']).equals('From elsewhere');
    check(about()).equals('From elsewhere');
    // Its editor has the words that were typed.
    check(harness.profileUpdates.last['refusedBio']).equals('Lost');

    // Saved with what the server has, it has them no more, and nothing is sent.
    var sent = 0;
    harness.profiles.takes = (_) {
      sent++;
      return _profile(bio: 'From elsewhere');
    };
    await writes('From elsewhere');
    check(sent).equals(0);
    check(harness.profileUpdates.last['refusedBio']).isNull();

    // Before the server answers, an editor opened again starts from it.
    final answer = Completer<AccountMetadata>();
    harness.profiles.takes = (_) => answer.future;
    await writes('On its way');
    check(harness.profileUpdates.last['bio']).equals('On its way');

    // The photo saved is the one on the card.
    answer.complete(_profile(image: 'data:image/png;base64,AQID'));
    await tester.pump();
    await tester.pump();
    check(harness.profileUpdates.last['avatarBytes']).isNotNull();
  });

  testWidgets('a read after a refused edit that never ends leaves what was '
      'saved since', (tester) async {
    final harness = await _pump(
      tester,
      cached: _profile(bio: 'Old'),
      appOpener: true,
    );
    await _tapAvatar(tester);
    harness.profiles.pending!.complete(_profile(bio: 'Old'));
    await tester.pump();
    await tester.pump();
    harness.container
        .read(settingsControllerProvider)
        .handle(
          const NativeEditProfileCommitted(AccountProfileChange(bio: 'Lost')),
        );
    await tester.pump();
    await tester.pump();
    check(harness.profiles.refreshes).equals(2);

    harness.profiles.hold(_profile(bio: 'Saved since'));
    await tester.pump(const Duration(seconds: 6));
    check(harness.profileUpdates.last['bio']).equals('Saved since');
  });

  testWidgets('a name saved is not put on the card of a sheet opened since', (
    tester,
  ) async {
    final harness = await _pump(tester, cached: _profile(), appOpener: true);
    List<String> cards() => [
      for (final patch in harness.patches)
        if (patch.detailId == NativeSheetRoutes.profileMenu)
          for (final section in patch.sections)
            for (final item in section.items) item.title,
    ];
    for (final again in [false, true]) {
      await _tapAvatar(tester);
      harness.profiles.pending!.complete(_profile());
      await tester.pump();
      await tester.pump();
      final answer = Completer<AccountMetadata>();
      harness.profiles.takes = (_) => answer.future;
      harness.container
          .read(settingsControllerProvider)
          .handle(
            const NativeEditProfileCommitted(
              AccountProfileChange(name: 'Ada B.'),
            ),
          );
      await tester.pump();
      if (again) await _tapAvatar(tester);
      harness.patches.clear();
      answer.complete(_profile(name: 'Ada B.'));
      await tester.pump();
      await tester.pump();
      again
          ? check(cards()).not((titles) => titles.contains('Ada B.'))
          : check(cards()).contains('Ada B.');
    }
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('a sheet that does not take the profile says so, with Retry', (
    tester,
  ) async {
    final harness = await _pump(tester, cached: null);
    harness.takes = (_) async => false;
    await _tapAvatar(tester);
    harness.profiles.pending!.complete(_profile(bio: 'Loaded'));
    await tester.pump();
    await tester.pump();

    check(harness.profileUpdates).length.equals(1);
    check(profilePageNow(harness)).deepEquals(unavailable);
  });

  testWidgets('the first open waits for the saved accounts and lists the '
      'others', (tester) async {
    final accounts = Completer<List<OpenWebUiAccountEntry>>();
    final harness = await _pump(
      tester,
      cached: _profile(),
      accounts: accounts.future,
    );

    await _tapAvatar(tester);
    check(harness.presented).isEmpty();

    accounts.complete([
      _savedAccount('ada', isActive: true),
      _savedAccount('work', isActive: false),
    ]);
    await tester.pump();
    await tester.pump();

    check(harness.presented).length.equals(1);
    final config = harness.presented.single;
    check(_rootItemIds(config)).contains(nativeAccountsDetailId);
    // On the Accounts page the card leads to, the active one with the rest.
    final accountsPage = config.detailSheets.singleWhere(
      (detail) => detail.id == nativeAccountsDetailId,
    );
    final ids = [
      for (final section in accountsPage.sections)
        ...section.items.map((item) => item.id),
    ];
    check(ids).contains('$nativeAccountSwitchActionId:work');
    check(ids).contains('$nativeAccountSwitchActionId:ada');

    // Settle the profile refresh the sheet started behind itself.
    harness.profiles.pending!.complete(_profile());
    await tester.pump();
  });

  // With Direct primary, no Open WebUI user and Hermes in use, the card
  // named the Hermes connection beside Direct's avatar.
  testWidgets('the account card\'s avatar is whom its text names', (
    tester,
  ) async {
    const agent = HermesConnectionProfile(
      id: 'hermes-home',
      name: 'Home agent',
      documentTrustPrincipalId: 'p-home',
      baseUrl: 'http://10.0.0.5:8642',
    );
    final harness = await _pump(
      tester,
      cached: null,
      accounts: Future.value(const []),
      overrides: [
        preferredBackendProvider.overrideWith(_DirectPrimary.new),
        hermesConnectionsProvider.overrideWithValue(const [agent]),
        hermesActiveConnectionIdProvider.overrideWithValue(agent.id),
        hermesActiveConnectionNameProvider.overrideWithValue(agent.name),
        hermesEnabledProvider.overrideWithValue(true),
      ],
    );

    harness.container.read(_signedInUser.notifier).signIn(null);
    await tester.pump();
    await _tapAvatar(tester);
    await tester.pumpAndSettle();

    final config = harness.presented.single;
    final card = config.sections.first.items.first;
    check(card.title).equals('Home agent');
    check(card.usesProfileAvatar).isTrue();
    check(config.profile.displayName).equals('Home agent');
  });

  testWidgets('saved accounts that never load do not hold the sheet back', (
    tester,
  ) async {
    final harness = await _pump(
      tester,
      cached: _profile(),
      accounts: Completer<List<OpenWebUiAccountEntry>>().future,
    );

    await _tapAvatar(tester);
    check(harness.presented).isEmpty();

    await tester.pump(const Duration(seconds: 2));
    await tester.pump();

    check(harness.presented).length.equals(1);
    check(
      _rootItemIds(harness.presented.single)
          .where((id) => id.startsWith(nativeAccountSwitchActionId)),
    ).isEmpty();

    harness.profiles.pending!.complete(_profile());
    await tester.pump();
  });

  group('Settings opens from the app', () {
    setUp(() {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    });
    tearDown(PlatformUiCapabilities.resetDebugOverrides);

    testWidgets('Command-comma presents the native sheet with the sidebar '
        'closed', (tester) async {
      final chatFocus = FocusNode();
      addTearDown(chatFocus.dispose);
      final harness = await _pump(
        tester,
        cached: _profile(),
        appOpener: true,
        // No account button on screen: the sidebar is closed.
        header: Focus(focusNode: chatFocus, child: const Text('Chat')),
      );
      chatFocus.requestFocus();
      await tester.pump();

      await _pressCommandComma(tester);

      check(harness.presented).length.equals(1);
      check(_rootItemIds(harness.presented.single))
          .contains(nativeAccountsDetailId);
      harness.profiles.pending!.complete(_profile());
      await tester.pump();
    });

    testWidgets('Command-comma presents the native sheet while sidebar search '
        'is open', (tester) async {
      final harness = await _pump(
        tester,
        cached: _profile(),
        appOpener: true,
        // Search takes the account button's place in the sidebar header.
        header: const SidebarSearchAppBarLeading(
          hintText: 'Search',
          maxWidth: 300,
        ),
      );
      final search = harness.container.read(
        sidebarSearchFieldFocusNodeProvider,
      );
      search.requestFocus();
      await tester.pump();
      check(search.hasFocus).isTrue();

      await _pressCommandComma(tester);

      check(harness.presented).length.equals(1);
      check(_rootItemIds(harness.presented.single))
          .contains(nativeAccountsDetailId);
      harness.profiles.pending!.complete(_profile());
      await tester.pump();
    });

    testWidgets('Command-K still reaches the shortcuts once the sheet is up', (
      tester,
    ) async {
      final chatFocus = FocusNode();
      addTearDown(chatFocus.dispose);
      final harness = await _pump(
        tester,
        cached: _profile(),
        appOpener: true,
        header: TextField(focusNode: chatFocus),
      );
      chatFocus.requestFocus();
      await tester.pump();

      await _pressCommandComma(tester);
      check(harness.presented).length.equals(1);
      check(chatFocus.hasFocus).isFalse();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();

      check(harness.container.read(sidebarHeaderSearchExpandedProvider))
          .isTrue();
      harness.profiles.pending!.complete(_profile());
      await tester.pump();
    });

    testWidgets('a sheet whose account changed while it loaded is built for '
        'the account in use', (tester) async {
      final accounts = Completer<List<OpenWebUiAccountEntry>>();
      final harness = await _pump(
        tester,
        cached: _profile(),
        accounts: accounts.future,
        appOpener: true,
      );

      await _tapAvatar(tester);
      check(harness.presented).isEmpty();
      harness.container
          .read(_signedInUser.notifier)
          .signIn(
            const User(
              id: 'user-2',
              username: 'grace',
              email: 'grace@example.com',
              name: 'Grace',
              role: 'user',
            ),
          );
      accounts.complete([_savedAccount('ada', isActive: true)]);
      await tester.pump();
      await tester.pump();
      await tester.pump();

      check(harness.presented).length.equals(1);
      check(harness.presented.single.profile.email).equals('grace@example.com');
      harness.profiles.pending?.complete(_profile());
      await tester.pump();
    });

    testWidgets('the first opening waits to learn whether Workspace is '
        'offered', (tester) async {
      // Nothing on screen has asked yet whether the account may manage
      // Workspace when a shortcut opens Settings.
      final capabilities = Completer<WorkspaceCapabilities>();
      final chatFocus = FocusNode();
      addTearDown(chatFocus.dispose);
      final harness = await _pump(
        tester,
        cached: _profile(),
        appOpener: true,
        capabilities: capabilities.future,
        header: Focus(focusNode: chatFocus, child: const Text('Chat')),
      );
      chatFocus.requestFocus();
      await tester.pump();

      await _pressCommandComma(tester);
      check(harness.presented).isEmpty();
      capabilities.complete(
        const WorkspaceCapabilities(models: WorkspaceSectionCapabilities.all),
      );
      await tester.pump();
      await tester.pump();

      check(harness.presented).length.equals(1);
      check(_rootItemIds(harness.presented.single))
          .contains(NativeSheetRoutes.workspace);
      harness.profiles.pending!.complete(_profile());
      await tester.pump();
    });

    testWidgets('the account button and Command-comma open one sheet between '
        'them', (tester) async {
      final accounts = Completer<List<OpenWebUiAccountEntry>>();
      final chatFocus = FocusNode();
      addTearDown(chatFocus.dispose);
      final harness = await _pump(
        tester,
        cached: _profile(),
        accounts: accounts.future,
        inputFocus: chatFocus,
        appOpener: true,
      );
      chatFocus.requestFocus();
      await tester.pump();

      // The first opening waits for the saved accounts; a second request
      // in the meantime joins it rather than presenting again.
      await _pressCommandComma(tester);
      await _tapAvatar(tester);
      accounts.complete([_savedAccount('ada', isActive: true)]);
      await tester.pump();
      await tester.pump();

      check(harness.presented).length.equals(1);
      harness.profiles.pending!.complete(_profile());
      await tester.pump();
    });
  });
}
