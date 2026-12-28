import 'package:dio/dio.dart' show RequestOptions, Response;
import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_sheet_hydration_service.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit/features/settings/pages/server_address_settings_pages.dart'
    show serverAddressesPageId;
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/features/settings/views/settings_page_view.dart';
import 'package:conduit/features/settings/views/settings_profile_editors.dart';
import 'package:conduit/features/settings/views/settings_rows.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/app_package_info.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart'
    as core;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/conduit_core.dart'
    show InMemorySecureKeyValueStore;
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show appLanguageTagProvider;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/models/server_about_info.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, Scaffold;
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter/foundation.dart' show LicenseRegistry;

import '../../support/native_database.dart';

final AppLocalizations _l10n = lookupAppLocalizations(const Locale('en'));

User _user(String id) =>
    User(id: id, username: id, email: '$id@example.com', role: 'user');

AccountMetadata _profile(String bio, {String name = 'Ada'}) => AccountMetadata(
  id: 'a',
  email: 'a@example.com',
  name: name,
  role: 'user',
  isActive: true,
  bio: bio,
);

/// A device's storage that holds no choices yet.
final class _Storage extends Mock implements OptimizedStorageService {
  @override
  Future<bool> getReviewerMode() async => false;
}

/// The API of the one server signed in to; only its identity is read.
final class _Api extends Mock implements ApiService {
  _Api() {
    when(() => serverConfig).thenReturn(
      const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://example.com',
      ),
    );
  }
}

/// The signed-in Open WebUI user, swapped by a test.
final class _SignedIn extends Notifier<User?> {
  _SignedIn(this.initial);

  final User? initial;

  @override
  User? build() => initial;

  void use(User? user) => state = user;
}

/// The account's profile: [cached] until a refresh, which reads [fresh], or
/// fails when there is none.
final class _Profile extends AccountProfile {
  _Profile({required this.cached, this.fresh});

  final AccountMetadata? cached;
  AccountMetadata? fresh;
  final List<({String password, String newPassword})> passwordChanges = [];
  final List<String> savedNames = [];

  /// Holds a password change back until completed, when set.
  Completer<void>? passwordGate;

  /// What a password change is refused with, when set.
  Object? passwordRefusal;

  /// Holds a profile save back until completed, when set.
  Completer<void>? saveGate;

  @override
  Future<AccountMetadata?> build() async => cached;

  @override
  Future<void> refresh() async {
    final fresh = this.fresh;
    state = fresh == null
        ? AsyncError(StateError('offline'), StackTrace.empty)
        : AsyncData(fresh);
  }

  @override
  Future<void> updatePassword({
    required String password,
    required String newPassword,
  }) async {
    passwordChanges.add((password: password, newPassword: newPassword));
    if (passwordRefusal case final refusal?) throw refusal;
    await passwordGate?.future;
  }

  @override
  Future<AccountMetadata> save({
    required String name,
    required String profileImageUrl,
    String? bio,
    String? gender,
    String? dateOfBirth,
    String? timezone,
  }) async {
    savedNames.add(name);
    await saveGate?.future;
    return _profile(bio ?? '', name: name);
  }
}

/// A picker that hands back [photo].
final class _PickedPhoto {
  _PickedPhoto(this.photo);

  final LocalAttachment photo;

  Future<LocalAttachment?> pickImage() async => photo;
}

/// The app root as far as Settings needs it: it attaches the controller.
final class _App extends ConsumerStatefulWidget {
  const _App(this.child);

  final Widget child;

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
  Widget build(BuildContext context) => widget.child;
}

final class _Rig {
  _Rig(this.tester, this.container, this.signedIn, this.profile);

  final WidgetTester tester;
  final ProviderContainer container;
  final NotifierProvider<_SignedIn, User?> signedIn;
  final _Profile profile;

  /// The saved Open WebUI accounts.
  List<OpenWebUiAccountEntry> accounts = const [];

  SettingsPages get pages => container.read(settingsPagesProvider.notifier);

  NativeSheetDetailConfig? page(String id) =>
      container.read(settingsPagesProvider)[id];

  List<NativeSheetItemConfig> rows(String id) => [
    ...page(id)!.items,
    for (final section in page(id)!.sections) ...section.items,
  ];

  /// The accounts ticked on Accounts.
  List<String> ticked() => [
    for (final row in rows(nativeAccountsDetailId))
      if (row.checked) row.title,
  ];

  void signIn(User? user) => container.read(signedIn.notifier).use(user);

  /// A row change from a Settings page, waited on until it is handled.
  Future<void> change(String id, Object? value) async {
    container
        .read(settingsControllerProvider)
        .handle(
          NativeSheetControlChanged(id: id, value: value),
          source: SettingsEventSource.flutter,
        );
    await tester.pumpAndSettle();
  }
}

Future<_Rig> _pump(
  WidgetTester tester, {
  Widget home = const SizedBox(),
  User? user,
  AccountMetadata? cached,
  AccountMetadata? fresh,
  Future<ServerAboutInfo?> Function()? serverAbout,
  List<Override> overrides = const [],
}) async {
  final signedIn = NotifierProvider<_SignedIn, User?>(
    () => _SignedIn(user ?? _user('a')),
  );
  final profile = _Profile(cached: cached, fresh: fresh);
  final container = ProviderContainer(
    // A read that fails stays failed, as the tests expect.
    retry: (_, _) => null,
    overrides: [
      currentUserProvider2.overrideWith((ref) => ref.watch(signedIn)),
      apiServiceProvider.overrideWithValue(_Api()),
      accountProfileProvider.overrideWith(() => profile),
      // By default the server allows a password change.
      serverAboutInfoProvider.overrideWith(
        (ref) => (serverAbout ?? () async => null)(),
      ),
      hermesOnlyModeProvider.overrideWithValue(false),
      packageInfoProvider.overrideWith(
        (ref) async => PackageInfo(
          appName: 'Conduit',
          packageName: 'app.example.settings',
          version: '1.0.0',
          buildNumber: '7',
        ),
      ),
      ...overrides,
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        navigatorKey: NavigationService.navigatorKey,
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: _App(home),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return _Rig(tester, container, signedIn, profile);
}

OpenWebUiAccountEntry _savedAccount(String id, {required bool isActive}) =>
    OpenWebUiAccountEntry(
      account: OpenWebUiAccount(id: id, serverId: 'server', userId: id),
      server: OpenWebUiServer(
        id: 'server',
        name: 'Server',
        endpoints: [OpenWebUiEndpoint(id: 'lan', url: 'https://example.com')],
      ),
      summary: OpenWebUiAccountSummary(name: 'Account $id'),
      isActive: isActive,
      hasSession: true,
    );

/// LibreChat accounts 'one' and 'two', the first in charge.
final class _LibreChat extends LibreChatRegistryController {
  static final _accounts = [
    for (final name in ['one', 'two'])
      LibreChatAccount.forUser(
        const LibreChatServer(baseUrl: 'https://chat.example.com'),
        LibreChatUser(id: name, name: name),
      ),
  ];

  @override
  Future<LibreChatRegistry> build() async {
    await reading?.future;
    return LibreChatRegistry(accounts: _accounts, activeId: _accounts.first.id);
  }

  void add(String name) => state = AsyncData(
    LibreChatRegistry(
      accounts: [
        ..._accounts,
        LibreChatAccount.forUser(
          const LibreChatServer(baseUrl: 'https://chat.example.com'),
          LibreChatUser(id: name, name: name),
        ),
      ],
      activeId: _accounts.first.id,
    ),
  );

  /// While set, the accounts are being read.
  static Completer<void>? reading;

  void useSecond() => state = AsyncData(
    LibreChatRegistry(accounts: _accounts, activeId: _accounts.last.id),
  );
}

/// The first LibreChat account's session.
final class _LibreChatSession extends LibreChatSessionController {
  @override
  Future<LibreChatSessionState> build() async => LibreChatSignedInState(
    _LibreChat._accounts.first,
    LibreChatSessionHandle(
      session: const LibreChatSession(
        accessToken: 'synthetic',
        user: LibreChatUser(id: 'one', name: 'one'),
      ),
      store: SecureLibreChatSessionStore(
        InMemorySecureKeyValueStore(),
        _LibreChat._accounts.first.id,
      ),
      renew: (session) async => session,
    ),
  );

  void ends() =>
      state = AsyncData(LibreChatNeedsSignIn(_LibreChat._accounts.first));
}

/// The models listed, the same for every account.
final class _Listed extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'm1', name: 'Model One'),
  ];
}

/// The language chosen in the app, swapped by a test.
final class _Language extends Notifier<String?> {
  @override
  String? build() => null;

  void use(String? tag) => state = tag;
}

final _language = NotifierProvider<_Language, String?>(_Language.new);

NativeSheetDetailConfig _chats(String title) => NativeSheetDetailConfig(
  id: NativeSheetRoutes.chats,
  title: title,
  items: [NativeSheetItemConfig(id: 'chats-row', title: title)],
);

void main() {
  testWidgets('another account forgets the pages described for the last one', (
    tester,
  ) async {
    final rig = await _pump(tester);
    rig.pages.register([_chats('Chats of a')]);

    rig.signIn(_user('b'));
    await tester.pumpAndSettle();

    check(rig.page(NativeSheetRoutes.chats)).isNull();
  });

  testWidgets('a page left open as another account takes over describes '
      'itself again', (tester) async {
    final rig = await _pump(
      tester,
      home: const SettingsDetailPage(detailId: NativeSheetRoutes.chats),
    );
    rig.pages.register([_chats('Chats of a')]);
    await tester.pumpAndSettle();
    check(find.text('Chats of a').evaluate()).isNotEmpty();

    rig.signIn(_user('b'));
    await tester.pumpAndSettle();

    // Back on its loading row, until it is filled in for the new account.
    check(find.text('Chats of a').evaluate()).isEmpty();
    check(rig.page(NativeSheetRoutes.chats)).isNotNull();
  });

  testWidgets('Accounts left open ticks the account that took over, once the '
      'accounts are read again', (tester) async {
    var active = 'a';
    Completer<void>? reading;
    final rig = await _pump(
      tester,
      home: const SettingsDetailPage(detailId: nativeAccountsDetailId),
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        openWebUiAccountsProvider.overrideWith((ref) async {
          await reading?.future;
          return [
            for (final id in ['a', 'b'])
              _savedAccount(id, isActive: id == active),
          ];
        }),
      ],
    );
    await rig.container.read(openWebUiAccountsProvider.future);
    await rig.container
        .read(nativeSheetHydrationServiceProvider)
        .openDetail(nativeAccountsDetailId);
    check(rig.ticked()).deepEquals(['Account a']);
    await tester.pumpAndSettle();
    final page = find.byType(SettingsPageView);
    // What is on screen: the title, the rows and how many lead on.
    (int, int, int) drawn() => (
      find.text(_l10n.accountsTitle).evaluate().length,
      find.text('Account a').evaluate().length,
      find
          .byWidgetPredicate((row) => row is SettingsRow && row.navigable)
          .evaluate()
          .length,
    );
    final before = drawn();
    check(before.$2).equals(1);
    check(before.$3).isGreaterThan(0);
    final state = tester.state(page);

    active = 'b';
    final read = reading = Completer<void>();
    rig.container.invalidate(openWebUiAccountsProvider);
    // It stays drawn as it was, frame by frame, while it is described again.
    rig.signIn(_user('b'));
    for (var frame = 0; frame < 6; frame++) {
      await tester.pump();
      check(because: 'frame $frame', drawn()).equals(before);
    }
    check(identical(tester.state(page), state)).isTrue();
    await tester.pumpAndSettle();
    read.complete();
    await tester.pumpAndSettle();
    check(rig.ticked()).deepEquals(['Account b']);
  });

  testWidgets('Add Account fills itself in, opened while Settings has '
      'forgotten its pages and left open as it forgets them', (tester) async {
    final rig = await _pump(
      tester,
      home: const SettingsDetailPage(detailId: nativeAccountsAddItemId),
      overrides: [optimizedStorageServiceProvider.overrideWithValue(_Storage())],
    );
    // Hermes and a provider: the forms that open in Settings.
    final forms = find.byWidgetPredicate(
      (row) => row is SettingsRow && row.navigable,
    );
    check(because: 'opened', forms.evaluate()).length.equals(2);
    rig.signIn(_user('b'));
    await tester.pumpAndSettle();
    check(because: 'left open', forms.evaluate()).length.equals(2);
  });

  group('Accounts left open, with a LibreChat account in charge,', () {
    late _Rig rig;

    Future<void> open(WidgetTester tester) async {
      rig = await _pump(
        tester,
        home: const SettingsDetailPage(detailId: nativeAccountsDetailId),
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(_Storage()),
          openWebUiAccountsProvider.overrideWith((ref) async => rig.accounts),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          libreChatRegistryProvider.overrideWith(_LibreChat.new),
          libreChatSessionProvider.overrideWith(_LibreChatSession.new),
        ],
      );
    }

    _LibreChat registry() =>
        rig.container.read(libreChatRegistryProvider.notifier) as _LibreChat;

    NativeSheetItemConfig one() => rig
        .rows(nativeAccountsDetailId)
        .singleWhere((row) => row.title == 'one');

    testWidgets('ticks the one that took over', (tester) async {
      await open(tester);
      check(rig.ticked()).deepEquals(['one']);

      registry().useSecond();
      await tester.pumpAndSettle();
      check(rig.ticked()).deepEquals(['two']);
    });

    testWidgets('lists one that was added', (tester) async {
      await open(tester);
      registry().add('three');
      await tester.pumpAndSettle();
      check(rig.rows(nativeAccountsDetailId).map((row) => row.title))
          .contains('three');
    });

    testWidgets('offers to sign in once its session ends', (tester) async {
      await open(tester);
      check(one().actionId).isNull();
      (rig.container.read(
        libreChatSessionProvider.notifier,
      ) as _LibreChatSession).ends();
      await tester.pumpAndSettle();
      check(one().actionId).isNotNull();
    });

    testWidgets('puts nothing over the page opened from it', (tester) async {
      await open(tester);
      final server = serverAddressesPageId('server');
      final reading = _LibreChat.reading = Completer<void>();
      addTearDown(() => _LibreChat.reading = null);
      final hydration = rig.container.read(nativeSheetHydrationServiceProvider);
      final accounts = [_savedAccount('a', isActive: false)];
      rig.accounts = accounts;
      rig.container
        ..invalidate(libreChatRegistryProvider)
        ..invalidate(openWebUiAccountsProvider);
      await tester.pump();
      rig.pages.register([
        NativeSheetDetailConfig(id: server, title: 'Read', items: const []),
      ]);
      hydration.stopFollowing(nativeAccountsDetailId);
      reading.complete();
      await tester.pumpAndSettle();
      check(rig.page(server)!.title).equals('Read');
    });
  });

  group("after the device's language changes", () {
    final german = lookupAppLocalizations(const Locale('de'));

    void speak(WidgetTester tester, String language) {
      tester.platformDispatcher.localesTestValue = [Locale(language)];
      addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    }

    final password = buildNativePasswordDetail(
      _l10n,
      passwordChangeEnabled: true,
    );

    testWidgets('a page with text typed on it stays as it is', (tester) async {
      speak(tester, 'en');
      final rig = await _pump(
        tester,
        home: const SettingsDetailPage(detailId: 'password'),
      );
      rig.pages.register([password]);
      await tester.pumpAndSettle();
      final field = find.descendant(
        of: find.byKey(const ValueKey<String>('settings-row-current-password')),
        matching: find.byType(EditableText),
      );
      await tester.enterText(field, 'amber');

      speak(tester, 'de');
      await tester.pumpAndSettle();
      check(identical(rig.page('password'), password)).isTrue();
      check(tester.widget<EditableText>(field).controller.text).equals('amber');
    });

    testWidgets('Change Password keeps its answer, and is in the new one once '
        'opened again', (tester) async {
      speak(tester, 'en');
      final rig = await _pump(
        tester,
        home: const SettingsDetailPage(detailId: 'password'),
      );
      rig.pages.register([
        buildNativePasswordDetail(
          _l10n,
          passwordChangeEnabled: true,
          changed: true,
        ),
      ]);
      await tester.pumpAndSettle();
      final said = rig.page('password');
      speak(tester, 'de');
      await tester.pumpAndSettle();
      check(identical(rig.page('password'), said)).isTrue();

      Future<void> openAgain() async {
        final app = tester.state<NavigatorState>(find.byType(Navigator).first);
        unawaited(
          app.pushReplacement(
            PageRouteBuilder<void>(
              pageBuilder: (_, _, _) =>
                  const SettingsDetailPage(detailId: 'password'),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      // Until the server has said that a change is allowed.
      final shown = <NativeSheetDetailConfig?>[];
      rig.container.listen(
        settingsPagesProvider.select((pages) => pages['password']),
        (_, page) => shown.add(page),
      );
      await openAgain();
      check(shown.first!.items.single.title).equals(german.passwordUpdated);

      // Left with its form in the old one, as after typing.
      rig.pages.register([password]);
      await openAgain();
      check(rig.page('password')!.title).equals(german.changePasswordTitle);
      check(rig.page('password')!.confirmActionId).isNotNull();
      // Worded as Settings first hands it over.
      check(rig.page('password')!.subtitle)
          .equals(german.passwordFieldsRequired);
    });

    testWidgets('a page waits while a change is under way', (tester) async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      speak(tester, 'en');
      final rig = await _pump(
        tester,
        home: const SettingsDetailPage(detailId: NativeSheetRoutes.appearance),
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        ],
      );
      final gate = rig.profile.passwordGate = Completer<void>();
      for (final (id, value) in [
        ('current-password', 'amber'),
        ('new-password', 'basalt'),
        ('confirm-password', 'basalt'),
        (nativePasswordSaveActionId, null),
      ]) {
        await rig.change(id, value);
      }
      speak(tester, 'de');
      await tester.pumpAndSettle();
      String title() => rig.page(NativeSheetRoutes.appearance)!.title;
      check(title()).equals(nativeAppearanceTitle(_l10n));

      gate.complete();
      await tester.pumpAndSettle();
      speak(tester, 'en');
      await tester.pumpAndSettle();
      speak(tester, 'de');
      await tester.pumpAndSettle();
      check(title()).equals(nativeAppearanceTitle(german));
    });

    testWidgets('an open Appearance page is in the new one', (tester) async {
      SharedPreferences.setMockInitialValues({});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
      addTearDown(PreferencesStore.debugReset);
      speak(tester, 'en');
      final rig = await _pump(
        tester,
        home: const SettingsDetailPage(detailId: NativeSheetRoutes.appearance),
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        ],
      );
      List<String> words() => [
        rig.page(NativeSheetRoutes.appearance)!.title,
        for (final row in rig.rows(NativeSheetRoutes.appearance)) row.title,
      ];
      final english = words();
      check(english).length.isGreaterThan(2);
      check(english.first).equals(nativeAppearanceTitle(_l10n));

      speak(tester, 'de');
      await tester.pumpAndSettle();
      check(words().first).equals(nativeAppearanceTitle(german));
      check(words()).length.equals(english.length);
      check(words()).contains(german.themePalette);
    });
  });

  group('Profile opened by itself', () {
    Future<_Rig> open(
      WidgetTester tester, {
      User? user,
      AccountMetadata? cached,
      AccountMetadata? fresh,
    }) async {
      final rig = await _pump(tester, user: user, cached: cached, fresh: fresh);
      // Loaded once already, as the app does on sign-in.
      await rig.container.read(accountProfileProvider.future);
      rig.pages.register([
        buildNativeLoadingDetail(
          l10n: _l10n,
          id: NativeSheetRoutes.profile,
          title: '',
        ),
      ]);
      await rig.container
          .read(nativeSheetHydrationServiceProvider)
          .hydrateFlutterProfileDetail(_l10n);
      return rig;
    }

    String? about(_Rig rig) => rig
        .rows(NativeSheetRoutes.profile)
        .singleWhere((row) => row.id == 'profile-about')
        .subtitle;

    testWidgets('fills in from the profile the server has now', (tester) async {
      final rig = await open(
        tester,
        cached: _profile('Old'),
        fresh: _profile('New'),
      );

      check(about(rig)).equals('New');
    });

    testWidgets('shows the copy the app holds when the refresh fails', (
      tester,
    ) async {
      final rig = await open(tester, cached: _profile('Old'));

      check(about(rig)).equals('Old');
    });

    testWidgets('names the account as its profile does', (tester) async {
      final rig = await open(
        tester,
        user: User(
          id: 'a',
          username: 'ada',
          email: 'a@example.com',
          role: 'user',
        ),
        cached: _profile('Old'),
        fresh: _profile('New', name: 'Ada Lovelace'),
      );

      check(
        rig
            .rows(NativeSheetRoutes.profile)
            .singleWhere((row) => row.id == 'profile-name')
            .subtitle,
      ).equals('Ada Lovelace');
    });

    testWidgets('says it cannot be loaded with no profile at all, and Retry '
        'loads it', (tester) async {
      final rig = await open(tester);
      final rows = rig.rows(NativeSheetRoutes.profile);

      check(rows.first.title).equals(_l10n.unableToLoadProfile);
      rig.profile.fresh = _profile('New');
      await rig.change(rows.last.id, true);
      check(about(rig)).equals('New');
    });
  });

  group('pages the core describes', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    });
    tearDown(PreferencesStore.debugReset);

    Future<_Rig> open(WidgetTester tester, {Widget home = const SizedBox()}) =>
        _pump(
          tester,
          home: home,
          overrides: [
            modelsProvider.overrideWith(_Listed.new),
            appLanguageTagProvider.overrideWith((ref) => ref.watch(_language)),
          ],
        );

    testWidgets("Chat's model-name switch sets whether the message box "
        'names its model', (tester) async {
      final rig = await open(tester);
      await rig.container
          .read(nativeSheetHydrationServiceProvider)
          .hydrateDetail(core.settingsChatsPageId);
      await tester.pumpAndSettle();
      check(rig.container.read(appSettingsProvider).showModelNameInComposer)
          .isFalse();

      await rig.change('composer-model-name', true);

      check(rig.container.read(appSettingsProvider).showModelNameInComposer)
          .isTrue();
    });

    testWidgets("text typed for one account is dropped when another signs "
        'in, though the field holds the same value for both', (tester) async {
      final rig = await open(
        tester,
        home: const SettingsDetailPage(
          detailId: core.settingsImageGenerationModelPageId,
        ),
      );
      await tester.enterText(find.byType(EditableText), 'example/draft');
      await tester.pump();

      // The page is described again for the new account, with the field's
      // same value, the moment Settings forgets it: before any frame, as a
      // page leading to it registers it.
      const id = core.settingsImageGenerationModelPageId;
      final page = rig.page(id)!;
      rig.container.listen(settingsPagesProvider, (previous, next) {
        if (previous?.contains(id) == true && !next.contains(id)) {
          rig.pages.register([page]);
        }
      });
      rig.signIn(_user('b'));
      await tester.pumpAndSettle();

      final field = find.byType(EditableText);
      check(tester.widget<EditableText>(field).controller.text).equals('');
      await tester.showKeyboard(field);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      check(
        rig.container.read(appSettingsProvider).openRouterImageGenerationModel,
      ).isNull();
    });

    testWidgets('text being typed stays when the page arrives again in '
        'another language', (tester) async {
      final rig = await open(
        tester,
        home: const SettingsDetailPage(
          detailId: core.settingsImageGenerationModelPageId,
        ),
      );
      await tester.enterText(find.byType(EditableText), 'example/typed');
      await tester.pump();

      rig.container.read(_language.notifier).use('de');
      await tester.pumpAndSettle();

      final german = lookupAppLocalizations(const Locale('de'));
      check(rig.page(core.settingsImageGenerationModelPageId)!.title)
          .equals(german.defaultImageGenerationModel);
      String typed() => tester
          .widget<EditableText>(find.byType(EditableText))
          .controller
          .text;
      check(typed()).equals('example/typed');
      check(
        rig.container.read(appSettingsProvider).openRouterImageGenerationModel,
      ).isNull();

      // Done, then more typed and not yet done: that stays too.
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      check(
        rig.container.read(appSettingsProvider).openRouterImageGenerationModel,
      ).equals('example/typed');
      await tester.enterText(find.byType(EditableText), 'example/again');
      await tester.pump();

      rig.container.read(_language.notifier).use('en');
      await tester.pumpAndSettle();

      check(rig.page(core.settingsImageGenerationModelPageId)!.title)
          .equals(_l10n.defaultImageGenerationModel);
      check(typed()).equals('example/again');
    });

    testWidgets("a default model chosen goes to the core by the core's own "
        'option ids', (tester) async {
      final rig = await open(tester);
      await rig.container
          .read(nativeSheetHydrationServiceProvider)
          .hydrateDetail(core.settingsDefaultModelPageId);
      await tester.pumpAndSettle();

      await rig.change(core.settingsDefaultModelPageId, 'model:m1');
      check(rig.container.read(appSettingsProvider).defaultModel).equals('m1');

      await rig.change(core.settingsDefaultModelPageId, 'server-choice');
      check(rig.container.read(appSettingsProvider).defaultModel).isNull();
    });
  });

  testWidgets("About keeps the rows that need no server when the server's "
      'details cannot be read', (tester) async {
    final rig = await _pump(
      tester,
      serverAbout: () async => throw StateError('offline'),
    );
    rig.pages.register([
      buildNativeLoadingDetail(
        l10n: _l10n,
        id: NativeSheetRoutes.about,
        title: '',
      ),
    ]);

    await rig.container
        .read(nativeSheetHydrationServiceProvider)
        .hydrateDetail(NativeSheetRoutes.about);

    final rows = rig.rows(NativeSheetRoutes.about);
    check(rows.singleWhere((row) => row.id == 'server-name').subtitle)
        .equals(_l10n.serverInfoUnavailable);
    check(rows.map((row) => row.id)).deepEquals([
      'app-version',
      'server-name',
      'server-version',
      NativeSheetRoutes.releaseNotesManual,
      'github',
      NativeSheetRoutes.openSourceLicenses,
    ]);
  });

  testWidgets('licenses that cannot be read say so, and are read again on '
      'the next visit', (tester) async {
    LicenseRegistry.addLicense(() => Stream.error(StateError('unreadable')));
    addTearDown(LicenseRegistry.reset);
    final rig = await _pump(tester);
    rig.pages.register([
      buildNativeLoadingDetail(
        l10n: _l10n,
        id: NativeSheetRoutes.openSourceLicenses,
        title: '',
      ),
    ]);
    final hydration = rig.container.read(nativeSheetHydrationServiceProvider);

    await tester.runAsync(
      () => hydration.hydrateDetail(NativeSheetRoutes.openSourceLicenses),
    );
    check(rig.rows(NativeSheetRoutes.openSourceLicenses).single.title)
        .equals(_l10n.errorMessage);

    LicenseRegistry.reset();
    await tester.runAsync(
      () => hydration.hydrateDetail(NativeSheetRoutes.openSourceLicenses),
    );
    check(
      rig.rows(NativeSheetRoutes.openSourceLicenses).map((row) => row.title),
    ).not((titles) => titles.contains(_l10n.errorMessage));
  });

  group('Change Password', () {
    testWidgets('nothing is sent until Done, and Done sends it once', (
      tester,
    ) async {
      final rig = await _pump(tester);
      rig.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);
      check(rig.page('password')!.confirmActionId)
          .equals(nativePasswordSaveActionId);
      await rig.change('current-password', 'old');
      await rig.change('new-password', 'next');
      await rig.change('confirm-password', 'next');
      check(rig.profile.passwordChanges).isEmpty();

      // Left with all three filled, as Back leaves it: nothing goes.
      rig.container.read(settingsControllerProvider).pageClosed('password');
      await tester.pumpAndSettle();
      check(rig.profile.passwordChanges).isEmpty();

      await rig.change('current-password', 'old');
      await rig.change('new-password', 'next');
      await rig.change('confirm-password', 'next');
      await rig.change(nativePasswordSaveActionId, true);
      await rig.change(nativePasswordSaveActionId, true);

      check(rig.profile.passwordChanges)
          .deepEquals([(password: 'old', newPassword: 'next')]);
      // The second Done found nothing typed: the outcome stays, with no
      // Done left to tap.
      check(rig.rows('password').single.title).equals(_l10n.passwordUpdated);
      check(rig.page('password')!.confirmActionId).isNull();
    });

    testWidgets('a password that was not sent, as the server leads to https, '
        'says so', (tester) async {
      final rig = await _pump(tester);
      rig.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);
      rig.profile.passwordRefusal = PasswordNeedsHttps(
        'https://chat.example',
        Response(requestOptions: RequestOptions(), statusCode: 301),
      );
      await rig.change('current-password', 'old');
      await rig.change('new-password', 'next');
      await rig.change('confirm-password', 'next');
      await rig.change(nativePasswordSaveActionId, true);
      check(rig.page('password')!.subtitle)
          .equals(_l10n.serverRedirectingHttps);
    });

    testWidgets('a change made lets AutoFill save the new password; a '
        'refused one saves nothing', (tester) async {
      final saves = <Object?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.textInput,
        (call) async {
          if (call.method == 'TextInput.finishAutofillContext') {
            saves.add(call.arguments);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.textInput,
          null,
        ),
      );
      final rig = await _pump(tester);
      rig.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);

      await rig.change('current-password', 'old');
      await rig.change('new-password', 'next');
      await rig.change('confirm-password', 'other');
      await rig.change(nativePasswordSaveActionId, true);
      await rig.change('current-password', 'old');
      await rig.change('new-password', 'next');
      await rig.change('confirm-password', 'next');
      await rig.change(nativePasswordSaveActionId, true);

      check(saves).deepEquals([false, true]);
    });

    testWidgets('a change answered after its page was opened again leaves '
        "the new form's AutoFill alone", (tester) async {
      final ends = <Object?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.textInput,
        (call) async {
          if (call.method == 'TextInput.finishAutofillContext') {
            ends.add(call.arguments);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.textInput,
          null,
        ),
      );
      final rig = await _pump(tester);
      rig.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);
      final gate = rig.profile.passwordGate = Completer<void>();
      await rig.change('current-password', 'old');
      await rig.change('new-password', 'next');
      await rig.change('confirm-password', 'next');
      await rig.change(nativePasswordSaveActionId, true);

      // Left and opened again while the change is still on its way.
      rig.container.read(settingsControllerProvider).pageClosed('password');
      rig.container
          .read(settingsControllerProvider)
          .handle(
            const NativeSheetDetailAppeared(detailId: 'password'),
            source: SettingsEventSource.flutter,
          );
      gate.complete();
      await tester.pumpAndSettle();

      check(ends).isEmpty();
    });

    testWidgets('a Done with nothing typed leaves what the page says', (
      tester,
    ) async {
      final rig = await _pump(tester);
      rig.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);
      await rig.change('current-password', 'old');
      await rig.change('new-password', 'first');
      await rig.change('confirm-password', 'second');
      await rig.change(nativePasswordSaveActionId, true);
      check(rig.page('password')!.subtitle).equals(_l10n.passwordsDoNotMatch);

      // Tapped again, with nothing typed since.
      await rig.change(nativePasswordSaveActionId, true);

      check(rig.page('password')!.subtitle).equals(_l10n.passwordsDoNotMatch);
      check(rig.profile.passwordChanges).isEmpty();
    });

    testWidgets('a page opened from a link gets its Done; a server that '
        'refuses changes shows none, and its Done brings no form back', (
      tester,
    ) async {
      final rig = await _pump(
        tester,
        serverAbout: () async => const ServerAboutInfo(
          name: 'Server',
          version: '1.0',
          enablePasswordChangeForm: true,
        ),
      );
      rig.pages.register([
        buildNativeLoadingDetail(l10n: _l10n, id: 'password', title: ''),
      ]);
      await rig.container
          .read(nativeSheetHydrationServiceProvider)
          .hydrateDetail('password');
      await tester.pumpAndSettle();
      check(rig.page('password')!.confirmActionId)
          .equals(nativePasswordSaveActionId);

      final refusing = await _pump(
        tester,
        serverAbout: () async => const ServerAboutInfo(
          name: 'Server',
          version: '1.0',
          enablePasswordChangeForm: false,
        ),
      );
      refusing.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);
      await refusing.container
          .read(nativeSheetHydrationServiceProvider)
          .hydrateDetail('password');
      await tester.pumpAndSettle();
      check(refusing.page('password')!.confirmActionId).isNull();

      await refusing.change(nativePasswordSaveActionId, true);
      check(refusing.rows('password').map((row) => row.id))
          .not((ids) => ids.contains('current-password'));
    });

    testWidgets('a typed field asks before it is left; a page whose change '
        'went through has nothing to lose', (tester) async {
      final rig = await _pump(tester);
      final form = buildNativePasswordDetail(
        _l10n,
        passwordChangeEnabled: true,
      );
      rig.pages.register([form]);
      check(form.discardPrompt).isNotNull();

      await rig.change('current-password', 'old');
      await rig.change('new-password', 'next');
      await rig.change('confirm-password', 'next');
      await rig.change(nativePasswordSaveActionId, true);

      final changed = rig.page('password')!;
      check(changed.discardPrompt).isNull();
      check(changed.confirmActionId).isNull();
      check(changed.items.map((row) => row.title))
          .deepEquals([_l10n.passwordUpdated]);
    });

    testWidgets('Settings forgets the pages it drew once the sheet closes, '
        'as the sheet does', (tester) async {
      final rig = await _pump(tester);
      rig.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);

      rig.container
          .read(settingsControllerProvider)
          .handle(const NativeSheetDismissed());

      check(rig.page('password')).isNull();
    });

    testWidgets('new passwords that differ say so, and nothing is sent', (
      tester,
    ) async {
      final rig = await _pump(tester);
      rig.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);

      await rig.change('current-password', 'old');
      await rig.change('new-password', 'first');
      await rig.change('confirm-password', 'second');
      await rig.change(nativePasswordSaveActionId, true);

      check(rig.profile.passwordChanges).isEmpty();
      check(rig.page('password')!.subtitle).equals(_l10n.passwordsDoNotMatch);
      // Refused, the form stays for another try, Done and all.
      check(rig.page('password')!.confirmActionId)
          .equals(nativePasswordSaveActionId);
      check(rig.rows('password').map((row) => row.id))
          .contains('current-password');
    });

    testWidgets('a password typed on an earlier visit is not used', (
      tester,
    ) async {
      final rig = await _pump(tester);
      rig.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);
      await rig.change('current-password', 'left behind');

      // Opened again.
      rig.container
          .read(settingsControllerProvider)
          .handle(
            const NativeSheetDetailAppeared(detailId: 'password'),
            source: SettingsEventSource.flutter,
          );
      await rig.change('new-password', 'next');
      await rig.change('confirm-password', 'next');
      await rig.change(nativePasswordSaveActionId, true);
      check(rig.profile.passwordChanges).isEmpty();

      await rig.change('current-password', 'old');
      await rig.change('new-password', 'next');
      await rig.change('confirm-password', 'next');
      await rig.change(nativePasswordSaveActionId, true);
      check(rig.profile.passwordChanges)
          .deepEquals([(password: 'old', newPassword: 'next')]);
      check(rig.rows('password').single.title).equals(_l10n.passwordUpdated);
    });

    testWidgets('a change sent on a visit since left does not report on the '
        'next', (tester) async {
      final rig = await _pump(tester);
      rig.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);
      final gate = rig.profile.passwordGate = Completer<void>();
      await rig.change('current-password', 'old');
      await rig.change('new-password', 'next');
      await rig.change('confirm-password', 'next');
      await rig.change(nativePasswordSaveActionId, true);
      check(rig.profile.passwordChanges).length.equals(1);

      // Left and opened again while the change is still on its way.
      rig.container.read(settingsControllerProvider).pageClosed('password');
      rig.container
          .read(settingsControllerProvider)
          .handle(
            const NativeSheetDetailAppeared(detailId: 'password'),
            source: SettingsEventSource.flutter,
          );
      gate.complete();
      await tester.pumpAndSettle();

      check(rig.page('password')!.subtitle).isNull();
    });

    testWidgets("the last account's answer about password changes is not "
        "put on the next one's page", (tester) async {
      final answer = Completer<ServerAboutInfo?>();
      final rig = await _pump(tester, serverAbout: () => answer.future);
      final form = buildNativePasswordDetail(
        _l10n,
        passwordChangeEnabled: true,
      );
      rig.pages.register([form]);
      final asking = rig.container
          .read(nativeSheetHydrationServiceProvider)
          .hydrateDetail('password');
      await tester.pump();

      // Another account signs in and its page is described before the
      // last account's server answers.
      rig.signIn(_user('b'));
      await tester.pump();
      rig.pages.register([form]);
      answer.complete(
        const ServerAboutInfo(
          name: 'Server',
          version: '1.0',
          enablePasswordChangeForm: false,
        ),
      );
      await asking;
      await tester.pumpAndSettle();

      check(rig.rows('password').map((row) => row.id))
          .contains('current-password');
    });

    testWidgets("a change typed on the last account's page is not sent once "
        'another takes over', (tester) async {
      final rig = await _pump(tester);
      rig.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);
      final gate = rig.profile.passwordGate = Completer<void>();
      await rig.change('current-password', 'old');
      await rig.change('new-password', 'next');
      await rig.change('confirm-password', 'next');
      await rig.change(nativePasswordSaveActionId, true);

      // Typed again and Done while the first change is on its way, then
      // another account signs in before those wait their turn.
      for (final (id, value) in [
        ('current-password', 'next'),
        ('new-password', 'later'),
        ('confirm-password', 'later'),
        (nativePasswordSaveActionId, true),
      ]) {
        rig.container
            .read(settingsControllerProvider)
            .handle(
              NativeSheetControlChanged(id: id, value: value),
              source: SettingsEventSource.flutter,
            );
      }
      rig.signIn(_user('b'));
      gate.complete();
      await tester.pumpAndSettle();

      check(rig.profile.passwordChanges)
          .deepEquals([(password: 'old', newPassword: 'next')]);
    });

    testWidgets('a page left open as another account takes over gets its '
        'form back', (tester) async {
      final rig = await _pump(
        tester,
        home: const SettingsDetailPage(detailId: 'password'),
      );
      rig.pages.register([
        buildNativePasswordDetail(_l10n, passwordChangeEnabled: true),
      ]);
      await tester.pumpAndSettle();

      rig.signIn(_user('b'));
      await tester.pumpAndSettle();

      check(rig.rows('password').map((row) => row.id))
          .contains('current-password');
    });
  });

  group('Profile editors', () {
    /// A Profile page whose Name row opens its editor.
    Future<_Rig> open(WidgetTester tester, {AccountMetadata? fresh}) async {
      final rig = await _pump(
        tester,
        cached: _profile('Old'),
        fresh: fresh,
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => GestureDetector(
              onTap: () =>
                  editSettingsProfileField(context, ref, 'profile-name'),
              child: const Text('Name'),
            ),
          ),
        ),
      );
      await rig.container.read(accountProfileProvider.future);
      return rig;
    }

    Future<void> rename(WidgetTester tester, String name) async {
      await tester.tap(find.text('Name'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), name);
    }

    Future<void> save(WidgetTester tester) async {
      await tester.tap(find.text(_l10n.save));
      await tester.pumpAndSettle();
      // The message the edit ends with goes away by itself.
      await tester.pump(const Duration(seconds: 5));
    }

    testWidgets('edit the copy kept while its refresh failed', (tester) async {
      final rig = await open(tester);
      await rig.container.read(accountProfileProvider.notifier).refresh();
      check(rig.container.read(accountProfileProvider).hasError).isTrue();

      await rename(tester, 'Grace');
      await save(tester);

      check(rig.profile.savedNames).deepEquals(['Grace']);
    });

    testWidgets("a save that lands after another account took over is not "
        "put on that account's page", (tester) async {
      final rig = await open(tester);
      final gate = rig.profile.saveGate = Completer<void>();
      await rename(tester, 'Grace');
      await tester.tap(find.text(_l10n.save));
      await tester.pumpAndSettle();
      check(rig.profile.savedNames).deepEquals(['Grace']);

      rig.signIn(_user('b'));
      await tester.pump();
      rig.pages.register([
        buildNativeLoadingDetail(
          l10n: _l10n,
          id: NativeSheetRoutes.profile,
          title: '',
        ),
      ]);
      gate.complete();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));

      check(rig.rows(NativeSheetRoutes.profile).map((row) => row.id))
          .not((ids) => ids.contains('profile-name'));
    });

    // The picker hands back a photo it compressed into a JPEG of its own;
    // the editor read it into the avatar and left it on disk.
    testWidgets('a photo picked for the avatar leaves no copy behind', (
      tester,
    ) async {
      final picked = Directory.systemTemp.createTempSync('conduit_img_');
      addTearDown(() {
        if (picked.existsSync()) picked.deleteSync(recursive: true);
      });
      final photo = File('${picked.path}/converted.jpg')
        ..writeAsBytesSync([1, 2, 3]);
      Future<void>? edit;
      final rig = await _pump(
        tester,
        cached: _profile('Old'),
        overrides: [
          fileAttachmentServiceProvider.overrideWithValue(
            _PickedPhoto(LocalAttachment(file: photo, displayName: 'me.jpg')),
          ),
        ],
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => GestureDetector(
              onTap: () => edit = editSettingsProfileField(
                context,
                ref,
                'profile-photo',
              ),
              child: const Text('Photo'),
            ),
          ),
        ),
      );
      await rig.container.read(accountProfileProvider.future);

      await tester.tap(find.text('Photo'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_l10n.uploadFromDevice));
      // The editor reads the photo from disk and removes the copy.
      await pumpDatabaseOperation(tester, () => edit!);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));

      check(rig.profile.savedNames).deepEquals(['Ada']);
      check(picked.existsSync()).isFalse();
    });

    testWidgets('save nothing once another account took over', (tester) async {
      final rig = await open(tester);

      await rename(tester, 'Grace');
      rig.signIn(_user('b'));
      await tester.pump();
      await save(tester);

      check(rig.profile.savedNames).isEmpty();
    });
  });
}
