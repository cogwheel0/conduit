import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/hermes_settings_pages.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:conduit_core/services/settings_service.dart';

const _home = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _work = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

final AppLocalizations _l10n = lookupAppLocalizations(const Locale('en'));

String _key(String connectionId) => Uri.encodeComponent(connectionId);

String _row(String field, String connectionId) =>
    hermesConnectionRowId(field, _key(connectionId));

HermesConnectionsDocument _connections({
  String? workBaseUrl,
  bool workDesktop = false,
  HermesDesktopAuthKind workAuth = HermesDesktopAuthKind.nativePkce,
  String workProfile = 'default',
  bool onlyHome = false,
}) => HermesConnectionsDocument(
  connections: [
    const HermesConnectionProfile(
      id: _home,
      name: 'Home agent',
      baseUrl: 'https://home.example',
      documentTrustPrincipalId: 'aaaaaaaa-0000-4000-8000-000000000000',
    ),
    if (!onlyHome)
      HermesConnectionProfile(
        id: _work,
        name: 'Work agent',
        baseUrl: workBaseUrl ?? 'https://work.example',
        mode: workDesktop
            ? HermesBackendMode.desktopGateway
            : HermesBackendMode.responsesApi,
        desktopAuthKind: workDesktop
            ? workAuth
            : HermesDesktopAuthKind.legacyToken,
        desktopProfile: workProfile,
        documentTrustPrincipalId: 'bbbbbbbb-0000-4000-8000-000000000000',
      ),
  ],
);

void _store({
  bool enabled = true,
  HermesConnectionsDocument? connections,
  PreferredBackend? preferred,
  InMemoryKeyValueStore Function(Map<String, Object?> seed) using =
      InMemoryKeyValueStore.new,
}) {
  PreferencesStore.debugOverride(
    using(<String, Object?>{
      PreferenceKeys.hermesEnabled: enabled,
      PreferenceKeys.hermesConnections: (connections ?? _connections())
          .encode(),
      PreferenceKeys.hermesActiveConnectionId: _home,
      if (preferred != null) PreferenceKeys.preferredBackend: preferred.name,
    }),
  );
}

/// The Hermes pages as Settings drives them: each page registered as the
/// page leading to it does, then filled in as it appears.
final class _Rig {
  _Rig(this.tester, this.container);

  final WidgetTester tester;
  final ProviderContainer container;

  HermesSettingsPages get module => container
      .read(settingsPageModulesProvider)
      .whereType<HermesSettingsPages>()
      .single;

  NativeSheetDetailConfig? page(String id) =>
      container.read(settingsPagesProvider)[id];

  List<NativeSheetItemConfig> rows(String id) {
    final detail = page(id)!;
    return [...detail.items, for (final s in detail.sections) ...s.items];
  }

  NativeSheetItemConfig? row(String pageId, String rowId) =>
      rows(pageId).where((row) => row.id == rowId).firstOrNull;

  Future<void> open(String id) async {
    if (page(id) == null) {
      container.read(settingsPagesProvider.notifier).register([
        NativeSheetDetailConfig(id: id, title: ''),
      ]);
    }
    await settle(module.hydrate(id, _l10n));
  }

  Future<void> change(String id, Object? value) =>
      settle(module.handleChange(id, value, _l10n));

  Future<void> settle(Future<Object?> work) async {
    var done = false;
    unawaited(work.whenComplete(() => done = true));
    for (var i = 0; i < 2000 && !done; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    await work;
  }

  /// Real event-loop turns, for work that goes over a real socket.
  Future<void> settleIo() async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }

}

/// The editor of the saved connection [_work], signed in through the
/// dashboard of [gateway], which also offers native sign-in. For a plain
/// test: the gateway answers over a real socket, so everything runs in the
/// real zone, with no fake clock to advance.
final class _DashboardEditor {
  _DashboardEditor._(this.container, this.browser);

  final ProviderContainer container;
  final _ScriptedBrowser browser;

  static final String page = hermesConnectionPageId(_work);
  static final String offer = _row('switch-to-native', _work);

  HermesSettingsPages get module => container
      .read(settingsPageModulesProvider)
      .whereType<HermesSettingsPages>()
      .single;

  NativeSheetItemConfig? row(String rowId) {
    final detail = container.read(settingsPagesProvider)[page];
    if (detail == null) return null;
    return [
      ...detail.items,
      for (final section in detail.sections) ...section.items,
    ].where((row) => row.id == rowId).firstOrNull;
  }

  Future<HermesConfig> saved() => container
      .read(hermesConfigProvider.notifier)
      .savedConnectionConfig(_work);

  /// Opens the editor, and completes once it shows the offer.
  static Future<_DashboardEditor> open({
    required _OpenGateway gateway,
    required SecureKeyValueStore secrets,
    HermesDashboardBridge? dashboard,
    InMemoryKeyValueStore Function(Map<String, Object?> seed) preferences =
        InMemoryKeyValueStore.new,
  }) async {
    _store(
      using: preferences,
      connections: _connections(
        workBaseUrl: gateway.baseUrl,
        workDesktop: true,
        workAuth: HermesDesktopAuthKind.dashboardCookie,
        // One the gateway does not list: a switch keeps it all the same.
        workProfile: 'travel',
      ),
    );
    final browser = _ScriptedBrowser();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(secrets),
        browserAuthPortProvider.overrideWithValue(browser),
        if (dashboard != null)
          hostHermesDashboardBridgeFactoryProvider.overrideWithValue(
            ({required root, required accessHeaders}) => dashboard,
          ),
      ],
    );
    addTearDown(container.dispose);
    final editor = _DashboardEditor._(container, browser);
    // Hermes has read its connections and their secrets, and settled on the
    // one in use: the editors redraw when it changes.
    await editor.saved();
    final settled = Completer<void>();
    final active = container.listen(hermesActiveConnectionIdProvider, (_, id) {
      if (id == _home && !settled.isCompleted) settled.complete();
    }, fireImmediately: true);
    await settled.future;
    active.close();
    container.read(settingsPagesProvider.notifier).register([
      NativeSheetDetailConfig(id: page, title: ''),
    ]);
    final offered = Completer<void>();
    final listening = container.listen(settingsPagesProvider, (_, _) {
      if (editor.row(offer) != null && !offered.isCompleted) {
        offered.complete();
      }
    });
    await editor.module.hydrate(page, _l10n);
    await offered.future;
    listening.close();
    return editor;
  }
}

/// Once Hermes has read its connections' secrets, as it does on start.
Future<void> _secretsRead(ProviderContainer container) async {
  container.read(hermesConfigProvider);
  final read = Completer<void>();
  final listening = container.listen<bool>(hermesSecretsLoadingProvider, (
    _,
    loading,
  ) {
    if (!loading && !read.isCompleted) read.complete();
  }, fireImmediately: true);
  await read.future;
  listening.close();
}

/// The config controller, noting the first read of stored tokens or turn
/// at renewing asked for once [watch] is set.
final class _TokenTurnsWatched extends HermesConfigController {
  Completer<void>? watch;

  void _asked() {
    final watching = watch;
    if (watching != null && !watching.isCompleted) watching.complete();
  }

  @override
  ({
    HermesDesktopCredentialsWriter write,
    HermesDesktopTokensReader read,
    HermesDesktopTokenGuard guard,
  })
  tokenAccessFor(HermesConfig connection, {bool live = false}) {
    final access = super.tokenAccessFor(connection, live: live);
    return (
      write: access.write,
      read: () {
        _asked();
        return access.read();
      },
      guard: <T>(Future<T> Function() action) {
        _asked();
        return access.guard(action);
      },
    );
  }
}

Future<_Rig> _pump(
  WidgetTester tester, {
  required SecureKeyValueStore secrets,
  List<Override> overrides = const [],
}) async {
  final container = ProviderContainer(
    retry: (_, _) => null,
    overrides: [secureStorageProvider.overrideWithValue(secrets), ...overrides],
  );
  addTearDown(container.dispose);
  // Hermes reads its connections and their secrets as it starts.
  container.read(hermesConfigProvider);
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
  return _Rig(tester, container);
}

void main() {
  late InMemorySecureKeyValueStore secrets;

  setUp(() {
    secrets = InMemorySecureKeyValueStore({
      'hermes_api_key_v1:$_home': 'home-key',
      'hermes_api_key_v1:$_work': 'work-key',
    });
    _store();
  });
  tearDown(PreferencesStore.debugReset);

  testWidgets('lists the connections, switches on a tap, and edits one from '
      'its menu', (tester) async {
    final rig = await _pump(tester, secrets: secrets);
    await rig.open(hermesSettingsPageId);

    final home = rig.row(hermesSettingsPageId, hermesConnectionPageId(_home))!;
    check(home.checked).isTrue();
    check(home.subtitle!).startsWith(_l10n.hermesActiveConnection);
    final work = rig.row(
      hermesSettingsPageId,
      hermesSettingsRowId('use', _work),
    )!;
    check(work.checked).isFalse();
    // Its menu opens its editor, a page of Settings.
    check(work.rowActions.map((action) => action.id))
        .contains(hermesConnectionPageId(_work));
    check(rig.page(hermesConnectionPageId(_work))).isNotNull();

    await rig.change(hermesSettingsRowId('use', _work), true);
    check(rig.container.read(hermesConfigProvider).connectionId).equals(_work);
    check(rig.container.read(hermesConfigProvider).apiKey).equals('work-key');
    check(rig.row(hermesSettingsPageId, hermesConnectionPageId(_work))!.checked)
        .isTrue();
  });

  testWidgets('the switch says whether Hermes is on, and turns it off', (
    tester,
  ) async {
    _store(preferred: PreferredBackend.hermes);
    final rig = await _pump(tester, secrets: secrets);
    await rig.open(hermesSettingsPageId);
    final enabled = hermesSettingsRowId('enabled');
    check(rig.row(hermesSettingsPageId, enabled)!.value).equals(true);

    await rig.change(enabled, false);

    check(rig.container.read(hermesConfigProvider).enabled).isFalse();
    check(rig.row(hermesSettingsPageId, enabled)!.value).equals(false);
    // Off, with nothing else in use, the backend chooser comes back.
    check(rig.container.read(preferredBackendProvider))
        .equals(PreferredBackend.unset);
  });

  testWidgets("Hermes's chats leave out scheduled agents' runs when its "
      'switch is off', (tester) async {
    _store(preferred: PreferredBackend.hermes);
    final rig = await _pump(tester, secrets: secrets);
    await rig.open(hermesSettingsPageId);
    final show = hermesSettingsRowId('show-scheduled-runs');
    check(rig.row(hermesSettingsPageId, show)!.value).equals(true);

    await rig.change(show, false);

    check(rig.container.read(appSettingsProvider).hermesShowScheduledSessions)
        .isFalse();
    check(rig.row(hermesSettingsPageId, show)!.value).equals(false);
  });

  testWidgets('edits an inactive connection without switching to it', (
    tester,
  ) async {
    final rig = await _pump(tester, secrets: secrets);
    final editor = hermesConnectionPageId(_work);
    await rig.open(editor);
    check(rig.row(editor, _row('name', _work))!.value).equals('Work agent');

    await rig.change(_row('name', _work), 'Office');
    await rig.change(_row('save', _work), true);

    final saved = rig.container
        .read(hermesConnectionsProvider)
        .singleWhere((profile) => profile.id == _work);
    check(saved.name).equals('Office');
    check(saved.nameSource).equals(HermesConnectionNameSource.user);
    // Saving another connection leaves the runtime on the active one.
    check(rig.container.read(hermesConfigProvider).connectionId).equals(_home);
    check(await secrets.read(key: 'hermes_api_key_v1:$_work'))
        .equals('work-key');
    // Done goes back.
    check(rig.container.read(settingsPagesProvider).closeRequests[editor])
        .equals(1);

    await rig.open(editor);
    await rig.change(_row('use', _work), true);
    check(rig.container.read(hermesConfigProvider).connectionId).equals(_work);
    check(rig.row(editor, _row('use', _work))).isNull();

    await rig.change(_row('delete', _work), true);
    check(
      rig.container
          .read(hermesConnectionsProvider)
          .map((profile) => profile.id),
    ).deepEquals([_home]);
    check(rig.container.read(hermesConfigProvider).connectionId).equals(_home);
    check(await secrets.read(key: 'hermes_api_key_v1:$_work')).isNull();
  });

  testWidgets('a connection put in use from its editor is marked in use on '
      'the list under it', (tester) async {
    final rig = await _pump(tester, secrets: secrets);
    await rig.open(hermesSettingsPageId);
    final editor = hermesConnectionPageId(_work);
    await rig.open(editor);
    check(rig.row(hermesSettingsPageId, hermesSettingsRowId('use', _work)))
        .isNotNull();

    await rig.change(_row('use', _work), true);

    check(rig.container.read(hermesConfigProvider).connectionId).equals(_work);
    // In use, the row opens its editor and is checked; the one before is
    // switched to again on a tap.
    check(rig.row(hermesSettingsPageId, editor)?.checked).equals(true);
    final home = rig.row(
      hermesSettingsPageId,
      hermesSettingsRowId('use', _home),
    );
    check(home).isNotNull();
    check(home!.checked).not((it) => it.equals(true));
  });

  testWidgets('a sign-in its server recommends lists the profiles for it', (
    tester,
  ) async {
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = (await tester.runAsync(_OpenGateway.start))!;
    addTearDown(gateway.close);
    _store(
      enabled: false,
      connections: _connections(
        workBaseUrl: gateway.baseUrl,
        workDesktop: true,
      ),
    );
    // Signed in with a token as well as by browser before.
    await secrets.write(
      key: 'hermes_desktop_credentials_v1:$_work',
      value: jsonEncode(
        HermesDesktopCredentials(legacyToken: 'synthetic-token').toJson(),
      ),
    );
    final rig = await _pump(tester, secrets: secrets);
    final editor = hermesConnectionPageId(_work);
    await rig.open(editor);

    // A new address on the same server: it is asked which sign-in it wants
    // (a token) while its profiles are listed for the sign-in chosen before.
    final changing = rig.module.handleChange(
      _row('url', _work),
      '${gateway.baseUrl}/hermes',
      _l10n,
    );
    for (var i = 0; i < 60; i++) {
      await rig.settleIo();
    }
    await changing;

    final profile = rig.row(editor, _row('profile', _work))!;
    check(profile.options.map((option) => option.id)).contains('travel');
  });

  test('a dashboard sign-in is offered native sign-in, and keeps its own '
      'until that one signs in', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = await _OpenGateway.start();
    addTearDown(gateway.close);
    final storage = _LocksAfterNativeTokens({
      'hermes_api_key_v1:$_home': 'home-key',
      'hermes_api_key_v1:$_work': 'work-key',
    }, failingKey: 'hermes_desktop_credentials_v1:$_work');
    final editor = await _DashboardEditor.open(
      gateway: gateway,
      secrets: storage,
    );
    final offer = _DashboardEditor.offer;

    // Closed browser: the dashboard sign-in stays, and so does the offer.
    await editor.module.handleChange(offer, true, _l10n);
    var saved = await editor.saved();
    check(saved.desktopAuthKind).equals(HermesDesktopAuthKind.dashboardCookie);
    check(saved.desktopCredentials?.nativeTokens).isNull();
    check(editor.row(offer)).isNotNull();

    // Signed in, but the connection cannot be read again: a save from the
    // baseline read before it would write over the tokens it stored, so
    // nothing switches until the page reads the connection again.
    final token = _row('legacy-token', _work);
    await editor.module.handleChange(token, 'typed', _l10n);
    await editor.module.handleChange(token, '', _l10n);
    editor.browser.signsIn = true;
    await editor.module.handleChange(offer, true, _l10n);
    check(editor.row('${_DashboardEditor.page}-load-failed')).isNotNull();
    storage.unlock();
    saved = await editor.saved();
    check(saved.desktopAuthKind).equals(HermesDesktopAuthKind.dashboardCookie);
    check(
      saved.desktopCredentials?.nativeTokens?.refreshToken,
    ).equals('refresh-native');
    await editor.module.handleChange(_row('retry-load', _work), true, _l10n);
    check(editor.row(offer)).isNotNull();

    // A name typed first is saved with the switch. The switch is shown
    // edited before it is shown saved: a renderer clears its own edits only
    // on that change, so leaving the page asks nothing.
    await editor.module.handleChange(
      _row('name', _work),
      'Synthetic work agent',
      _l10n,
    );
    final shown = <({bool edited, Object? auth})>[];
    final watching = editor.container.listen(settingsPagesProvider, (_, next) {
      if (next[_DashboardEditor.page] case final page?) {
        shown.add((
          edited: page.edited,
          auth: editor.row(_row('auth', _work))?.value,
        ));
      }
    });
    addTearDown(watching.close);
    await editor.module.handleChange(offer, true, _l10n);
    final switched = shown.indexWhere(
      (page) =>
          page.edited && page.auth == HermesDesktopAuthKind.nativePkce.name,
    );
    check(switched).isGreaterOrEqual(0);
    check(shown.skip(switched).any((page) => !page.edited)).isTrue();
    check(shown.last.edited).isFalse();
    saved = await editor.saved();
    check(saved.name).equals('Synthetic work agent');
    check(saved.desktopAuthKind).equals(HermesDesktopAuthKind.nativePkce);
    check(
      saved.desktopCredentials?.nativeTokens?.refreshToken,
    ).equals('refresh-native');
    check(saved.desktopProfile).equals('travel');
    check(editor.row(offer)).isNull();
  });

  test('the switch to native sign-in saves from a read taken after the '
      'connection changed during it', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = await _OpenGateway.start();
    addTearDown(gateway.close);
    final storage = _RotatesWhileSwitching({
      'hermes_api_key_v1:$_home': 'home-key',
      'hermes_api_key_v1:$_work': 'work-key',
    }, credentials: 'hermes_desktop_credentials_v1:$_work');
    final editor = await _DashboardEditor.open(
      gateway: gateway,
      secrets: storage,
    );
    // Another client rotates the tokens as the switch reads them, which
    // reads the connection again.
    storage.rotated = () => editor.container
        .read(hermesConnectionsRevisionProvider.notifier)
        .bump();
    final token = _row('legacy-token', _work);
    await editor.module.handleChange(token, 'typed', _l10n);
    await editor.module.handleChange(token, '', _l10n);
    editor.browser.signsIn = true;

    await editor.module.handleChange(_DashboardEditor.offer, true, _l10n);

    final saved = await editor.saved();
    check(saved.desktopAuthKind).equals(HermesDesktopAuthKind.nativePkce);
    check(
      saved.desktopCredentials?.nativeTokens?.refreshToken,
    ).equals('refresh-rotated');
  });

  test('a new address sent with the tap withdraws the native sign-in offer '
      'before any browser opens', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = await _OpenGateway.start();
    addTearDown(gateway.close);
    final editor = await _DashboardEditor.open(
      gateway: gateway,
      secrets: secrets,
    );
    final offer = _DashboardEditor.offer;

    await editor.module.handleChange(
      _row('url', _work),
      '${gateway.baseUrl}/elsewhere',
      _l10n,
    );
    await editor.module.handleChange(offer, true, _l10n);

    check(editor.browser.opened).equals(0);
    check(editor.row(offer)).isNull();
    final saved = await editor.saved();
    check(saved.desktopAuthKind).equals(HermesDesktopAuthKind.dashboardCookie);
    check(saved.baseUrl).equals(gateway.baseUrl);

    // Saved there by a dashboard sign-in, which keeps the editor open, the
    // offer the first server made is not the new one's.
    await editor.module.handleChange(
      _row('sign-in-dashboard', _work),
      true,
      _l10n,
    );
    check(
      (await editor.saved()).baseUrl,
    ).equals('${gateway.baseUrl}/elsewhere');
    check(editor.row(offer)).isNull();
    await editor.module.handleChange(offer, true, _l10n);
    check(editor.browser.opened).equals(0);
  });

  test('an access header saved after the offer appeared withdraws it, even '
      'once the draft drops the header', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = await _OpenGateway.start();
    addTearDown(gateway.close);
    final editor = await _DashboardEditor.open(
      gateway: gateway,
      secrets: secrets,
    );
    final offer = _DashboardEditor.offer;

    await editor.module.handleChange(
      _row('header-name', _work),
      'X-Synthetic-Gate',
      _l10n,
    );
    await editor.module.handleChange(
      _row('header-value', _work),
      'gate-value',
      _l10n,
    );
    await editor.module.handleChange(_row('header-add', _work), true, _l10n);
    await editor.module.handleChange(
      _row('sign-in-dashboard', _work),
      true,
      _l10n,
    );
    check((await editor.saved()).accessHeaders).isNotEmpty();
    await editor.module.handleChange(
      hermesConnectionRowId('header-remove', _key(_work), 'X-Synthetic-Gate'),
      true,
      _l10n,
    );

    check(editor.row(offer)).isNull();
    await editor.module.handleChange(offer, true, _l10n);
    check(editor.browser.opened).equals(0);
  });

  test('a second tap during the switch opens no second sign-in', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = await _OpenGateway.start();
    addTearDown(gateway.close);
    final editor = await _DashboardEditor.open(
      gateway: gateway,
      secrets: secrets,
    );
    final offer = _DashboardEditor.offer;
    editor.browser
      ..signsIn = true
      ..whileOpen = () async {
        if (editor.browser.opened != 1) return;
        check(editor.row(offer)?.disabled).equals(true);
        await editor.module.handleChange(offer, true, _l10n);
      };

    await editor.module.handleChange(offer, true, _l10n);

    check(editor.browser.opened).equals(1);
    check((await editor.saved()).desktopAuthKind)
        .equals(HermesDesktopAuthKind.nativePkce);
  });

  test('leaving the editor as the switch starts opens no sign-in', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = await _OpenGateway.start();
    addTearDown(gateway.close);
    final editor = await _DashboardEditor.open(
      gateway: gateway,
      secrets: secrets,
    );
    editor.browser.signsIn = true;

    final switching = editor.module.handleChange(
      _DashboardEditor.offer,
      true,
      _l10n,
    );
    editor.module.pageLeft(_DashboardEditor.page);
    await switching;

    check(editor.browser.opened).equals(0);
    check((await editor.saved()).desktopAuthKind)
        .equals(HermesDesktopAuthKind.dashboardCookie);
  });

  test('a switch that cannot be saved is undone, and a second tap '
      'switches', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = await _OpenGateway.start();
    addTearDown(gateway.close);
    late final _RefusesConnectionsWrite preferences;
    final editor = await _DashboardEditor.open(
      gateway: gateway,
      secrets: secrets,
      preferences: (seed) => preferences = _RefusesConnectionsWrite(seed),
    );
    final offer = _DashboardEditor.offer;
    editor.browser
      ..signsIn = true
      // The browser signs in; only the first save after it cannot be written.
      ..whileOpen = () async =>
          preferences.refusing = editor.browser.opened == 1;

    await editor.module.handleChange(offer, true, _l10n);

    final page = editor.container.read(
      settingsPagesProvider,
    )[_DashboardEditor.page]!;
    check(editor.row(offer)?.disabled).equals(false);
    check(editor.row(_row('delete', _work))?.disabled).equals(false);
    check(page.edited).isFalse();
    check(page.announcement).equals(_l10n.directConnectionSaveFailed);
    check(preferences.refused).isTrue();
    check((await editor.saved()).desktopAuthKind)
        .equals(HermesDesktopAuthKind.dashboardCookie);
    check(gateway.profileListings).equals(0);

    await editor.module.handleChange(offer, true, _l10n);

    check(editor.browser.opened).equals(2);
    check((await editor.saved()).desktopAuthKind)
        .equals(HermesDesktopAuthKind.nativePkce);
  });

  group('a profile listing begun before the switch', () {
    // The dashboard lists the profile the connection keeps when the editor
    // opens; the listing asked again before the switch is held, and lists
    // only `default`.
    Future<(_DashboardEditor, _HeldDashboard, Future<void>)> openWhileListing(
      _OpenGateway gateway,
    ) async {
      final dashboard = _HeldDashboard();
      addTearDown(() {
        if (!dashboard.release.isCompleted) dashboard.release.complete();
      });
      final editor = await _DashboardEditor.open(
        gateway: gateway,
        secrets: secrets,
        dashboard: dashboard,
      );
      dashboard.holdsNext = true;
      // Ends once the editor has taken the held listing's answer.
      final refreshing = editor.module.handleChange(
        _row('refresh-profiles', _work),
        true,
        _l10n,
      );
      await dashboard.held.future;
      return (editor, dashboard, refreshing.then<void>((_) {}));
    }

    test('answering during the sign-in leaves the profile the switch saves, '
        'and the profiles are listed again after it', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final blockedHttp = HttpOverrides.current;
      HttpOverrides.global = _RealHttpOverrides();
      addTearDown(() => HttpOverrides.global = blockedHttp);
      final gateway = await _OpenGateway.start();
      addTearDown(gateway.close);
      final (editor, dashboard, refreshing) = await openWhileListing(gateway);
      editor.browser
        ..signsIn = true
        ..whileOpen = () async {
          dashboard.release.complete();
          await refreshing;
        };

      await editor.module.handleChange(_DashboardEditor.offer, true, _l10n);

      final saved = await editor.saved();
      check(saved.desktopAuthKind).equals(HermesDesktopAuthKind.nativePkce);
      check(saved.desktopProfile).equals('travel');
      // Listed again with the new sign-in, which lists only `default`: the
      // page still shows the profile the connection keeps, as saved.
      check(gateway.profileListings).isGreaterThan(0);
      check(editor.row(_row('profile', _work))?.value).equals('travel');
      check(
        editor.container
            .read(settingsPagesProvider)[_DashboardEditor.page]!
            .edited,
      ).isFalse();
    });

    test('answering after the route changed picks nothing, and the profiles '
        'are listed again over the new route', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final blockedHttp = HttpOverrides.current;
      HttpOverrides.global = _RealHttpOverrides();
      addTearDown(() => HttpOverrides.global = blockedHttp);
      final gateway = await _OpenGateway.start();
      addTearDown(gateway.close);
      final (editor, dashboard, refreshing) = await openWhileListing(gateway);
      final listingsBefore = dashboard.listings;

      final rerouting = editor.module.handleChange(
        _row('tailscale-routing', _work),
        ServerTailscaleRouting.always.storageValue,
        _l10n,
      );
      dashboard.release.complete();
      await refreshing;
      await rerouting;

      check(dashboard.listings).equals(listingsBefore + 1);
      check(editor.row(_row('profile', _work))?.value).equals('travel');
    });

    test('a closed browser leaves nothing listing, and lists again', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final blockedHttp = HttpOverrides.current;
      HttpOverrides.global = _RealHttpOverrides();
      addTearDown(() => HttpOverrides.global = blockedHttp);
      final gateway = await _OpenGateway.start();
      addTearDown(gateway.close);
      final (editor, dashboard, refreshing) = await openWhileListing(gateway);
      final listingsBefore = dashboard.listings;

      await editor.module.handleChange(_DashboardEditor.offer, true, _l10n);

      check(dashboard.listings).equals(listingsBefore + 1);
      check(editor.row(_row('refresh-profiles', _work))?.pending)
          .not((pending) => pending.equals(true));

      // The listing set aside answers late, and picks nothing.
      dashboard.release.complete();
      await refreshing;
      check(editor.row(_row('profile', _work))?.value).equals('travel');
    });
  });

  testWidgets('a change on the Advanced page marks the editor edited', (
    tester,
  ) async {
    final rig = await _pump(tester, secrets: secrets);
    final editor = hermesConnectionPageId(_work);
    await rig.open(editor);
    await rig.open('$hermesConnectionAdvancedPagePrefix${_key(_work)}');
    check(rig.page(editor)!.edited).isFalse();

    await rig.change(_row('self-signed', _work), true);

    check(rig.page(editor)!.edited).isTrue();
  });

  testWidgets('a header with no name says a name is needed', (tester) async {
    final rig = await _pump(tester, secrets: secrets);
    final header = '$hermesConnectionHeaderPagePrefix${_key(_work)}';
    await rig.open(hermesConnectionPageId(_work));
    await rig.open('$hermesConnectionAdvancedPagePrefix${_key(_work)}');
    await rig.open(header);

    await rig.change(_row('header-add', _work), true);

    check(rig.rows(header).map((row) => row.title))
        .contains(_l10n.nameRequired);
  });

  testWidgets('an editor left keeps none of what was typed', (tester) async {
    final rig = await _pump(tester, secrets: secrets);
    final editor = hermesConnectionPageId(_work);
    await rig.open(editor);
    await rig.change(_row('name', _work), 'Office');

    rig.module.pageLeft(editor);
    await rig.open(editor);

    check(rig.row(editor, _row('name', _work))!.value).equals('Work agent');
  });

  testWidgets('tests an inactive connection with its rotated tokens', (
    tester,
  ) async {
    _store(connections: _connections(workDesktop: true));
    await secrets.write(
      key: 'hermes_desktop_credentials_v1:$_work',
      value: jsonEncode(_nativeCredentials('refresh-0').toJson()),
    );
    final gateway = _RecordingGateway();
    final rig = await _pump(
      tester,
      secrets: secrets,
      overrides: [hermesConnectionGatewayProvider.overrideWithValue(gateway)],
    );
    await rig.open(hermesConnectionPageId(_work));
    final notifier = rig.container.read(hermesConfigProvider.notifier);

    // Listing profiles or probing from another client rotates the stored
    // tokens after the editor loaded them.
    final loaded = await notifier.savedConnectionConfig(_work);
    await rig.settle(
      notifier.credentialsWriterFor(loaded)(_nativeCredentials('refresh-1')),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }

    await rig.change(_row('test', _work), true);
    check(gateway.probed.single.desktopCredentials?.nativeTokens?.refreshToken)
        .equals('refresh-1');
  });

  testWidgets('switching waits for the token refresh its editor started', (
    tester,
  ) async {
    // The binding blocks real HTTP; the refresh must really be in flight.
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = (await tester.runAsync(_RotatingGateway.start))!;
    addTearDown(gateway.close);
    // Hermes stays off, so no live client refreshes the tokens itself.
    _store(
      enabled: false,
      connections: _connections(
        workBaseUrl: gateway.baseUrl,
        workDesktop: true,
      ),
    );
    await secrets.write(
      key: 'hermes_desktop_credentials_v1:$_work',
      value: jsonEncode(
        HermesDesktopCredentials(
          nativeTokens: HermesDesktopTokenSet(
            accessToken: 'access-refresh-0',
            refreshToken: 'refresh-0',
            expiresAt: DateTime.utc(2020),
          ),
        ).toJson(),
      ),
    );
    final rig = await _pump(tester, secrets: secrets);

    // Opening the editor lists the connection's profiles, which refreshes
    // its expired tokens.
    final opening = rig.module.hydrate(hermesConnectionPageId(_work), _l10n);
    for (var i = 0; i < 100 && !gateway.refreshing.isCompleted; i++) {
      await rig.settleIo();
    }
    check(gateway.refreshing.isCompleted).isTrue();

    final using = rig.module.handleChange(_row('use', _work), true, _l10n);
    for (var i = 0; i < 5; i++) {
      await rig.settleIo();
    }
    check(rig.container.read(hermesConfigProvider).connectionId).equals(_home);

    gateway.release.complete();
    for (
      var i = 0;
      i < 100 && rig.container.read(hermesConfigProvider).connectionId != _work;
      i++
    ) {
      await rig.settleIo();
    }
    final active = rig.container.read(hermesConfigProvider);
    check(active.connectionId).equals(_work);
    // The switch picked up the replacement tokens; the spent ones would
    // sign the connection out at its next refresh.
    check(active.desktopCredentials?.nativeTokens?.refreshToken)
        .equals('refresh-1');

    await tester.runAsync(gateway.close);
    for (var i = 0; i < 10; i++) {
      await rig.settleIo();
    }
    await tester.runAsync(() => Future.wait([opening, using]));
  });

  testWidgets('switching from the Hermes page waits for the token refresh '
      'its editor started', (tester) async {
    // The binding blocks real HTTP; the refresh must really be in flight.
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = (await tester.runAsync(_RotatingGateway.start))!;
    addTearDown(gateway.close);
    // Hermes stays off, so no live client refreshes the tokens itself.
    _store(
      enabled: false,
      connections: _connections(
        workBaseUrl: gateway.baseUrl,
        workDesktop: true,
      ),
    );
    await secrets.write(
      key: 'hermes_desktop_credentials_v1:$_work',
      value: jsonEncode(
        HermesDesktopCredentials(
          nativeTokens: HermesDesktopTokenSet(
            accessToken: 'access-refresh-0',
            refreshToken: 'refresh-0',
            expiresAt: DateTime.utc(2020),
          ),
        ).toJson(),
      ),
    );
    final rig = await _pump(tester, secrets: secrets);

    // Opening the editor lists the connection's profiles, which refreshes
    // its expired tokens.
    final opening = rig.module.hydrate(hermesConnectionPageId(_work), _l10n);
    for (var i = 0; i < 100 && !gateway.refreshing.isCompleted; i++) {
      await rig.settleIo();
    }
    check(gateway.refreshing.isCompleted).isTrue();

    final using = rig.module.handleChange(
      hermesSettingsRowId('use', _work),
      true,
      _l10n,
    );
    for (var i = 0; i < 5; i++) {
      await rig.settleIo();
    }
    check(rig.container.read(hermesConfigProvider).connectionId).equals(_home);

    gateway.release.complete();
    for (
      var i = 0;
      i < 100 && rig.container.read(hermesConfigProvider).connectionId != _work;
      i++
    ) {
      await rig.settleIo();
    }
    final active = rig.container.read(hermesConfigProvider);
    check(active.connectionId).equals(_work);
    // The switch picked up the replacement tokens; the spent ones would
    // sign the connection out at its next refresh.
    check(active.desktopCredentials?.nativeTokens?.refreshToken)
        .equals('refresh-1');

    await tester.runAsync(gateway.close);
    for (var i = 0; i < 10; i++) {
      await rig.settleIo();
    }
    await tester.runAsync(() => Future.wait([opening, using]));
  });

  testWidgets('a token refresh that ends after its editor closed is kept', (
    tester,
  ) async {
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = (await tester.runAsync(_RotatingGateway.start))!;
    addTearDown(gateway.close);
    _store(
      enabled: false,
      connections: _connections(
        workBaseUrl: gateway.baseUrl,
        workDesktop: true,
      ),
    );
    await secrets.write(
      key: 'hermes_desktop_credentials_v1:$_work',
      value: jsonEncode(
        HermesDesktopCredentials(
          nativeTokens: HermesDesktopTokenSet(
            accessToken: 'access-refresh-0',
            refreshToken: 'refresh-0',
            expiresAt: DateTime.utc(2020),
          ),
        ).toJson(),
      ),
    );
    final rig = await _pump(tester, secrets: secrets);
    final editor = hermesConnectionPageId(_work);

    // Opening the editor lists the connection's profiles, which refreshes
    // its expired tokens; the user leaves before the server answers.
    final opening = rig.module.hydrate(editor, _l10n);
    for (var i = 0; i < 100 && !gateway.refreshing.isCompleted; i++) {
      await rig.settleIo();
    }
    check(gateway.refreshing.isCompleted).isTrue();
    rig.module.pageLeft(editor);

    gateway.release.complete();
    Future<String?> storedRefreshToken() async {
      final stored = await secrets.read(
        key: 'hermes_desktop_credentials_v1:$_work',
      );
      return HermesDesktopCredentials.fromJson(jsonDecode(stored!))
          .nativeTokens
          ?.refreshToken;
    }

    for (var i = 0; i < 100 && await storedRefreshToken() != 'refresh-1'; i++) {
      await rig.settleIo();
    }
    // The server spent refresh-0; keeping it would sign the connection out.
    check(await storedRefreshToken()).equals('refresh-1');

    await tester.runAsync(gateway.close);
    for (var i = 0; i < 10; i++) {
      await rig.settleIo();
    }
    await tester.runAsync(() => opening);
  });

  // Over another route the live client cannot list the profiles, so a
  // client of its own does: it takes turns with the live client's renewal
  // rather than spend the refresh token that renewal is spending.
  test('a listing over a new route waits for the renewal in use', () async {
    final blockedHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttpOverrides();
    addTearDown(() => HttpOverrides.global = blockedHttp);
    final gateway = await _RotatingGateway.start();
    addTearDown(gateway.close);
    _store(
      connections: _connections(
        workBaseUrl: gateway.baseUrl,
        workDesktop: true,
      ),
    );
    await secrets.write(
      key: 'hermes_desktop_credentials_v1:$_work',
      value: jsonEncode(
        HermesDesktopCredentials(
          nativeTokens: HermesDesktopTokenSet(
            accessToken: 'access-refresh-0',
            refreshToken: 'refresh-0',
            expiresAt: DateTime.utc(2020),
          ),
        ).toJson(),
      ),
    );
    final config = _TokenTurnsWatched();
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(secrets),
        hermesConfigProvider.overrideWith(() => config),
      ],
    );
    addTearDown(container.dispose);
    await _secretsRead(container);
    await container
        .read(hermesConfigProvider.notifier)
        .setActiveConnection(_work);
    final module = container
        .read(settingsPageModulesProvider)
        .whereType<HermesSettingsPages>()
        .single;

    // Opening the editor lists the profiles through the live client, which
    // renews the expired tokens; the gateway holds the renewal.
    final opening = module.hydrate(hermesConnectionPageId(_work), _l10n);
    await gateway.refreshing.future;

    final listerAsked = config.watch = Completer<void>();
    final rerouting = module.handleChange(
      _row('tailscale-routing', _work),
      ServerTailscaleRouting.always.storageValue,
      _l10n,
    );
    // The live renewal holds the token until the new route's client asks.
    await listerAsked.future;
    gateway.release.complete();
    await Future.wait([opening, rerouting]);

    check(gateway.refreshTokens).deepEquals(['refresh-0']);
    final stored = await secrets.read(
      key: 'hermes_desktop_credentials_v1:$_work',
    );
    // A refused renewal would have cleared the sign-in.
    check(
      HermesDesktopCredentials.fromJson(
        jsonDecode(stored!),
      ).nativeTokens?.refreshToken,
    ).equals('refresh-1');
  });

  testWidgets('a save that finishes after the editor was left is harmless', (
    tester,
  ) async {
    final persisted = Completer<void>();
    final rig = await _pump(
      tester,
      secrets: secrets,
      overrides: [
        hermesConnectionGatewayProvider.overrideWithValue(
          _RecordingGateway(persistGate: persisted.future),
        ),
      ],
    );
    final editor = hermesConnectionPageId(_work);
    await rig.open(editor);

    final saving = rig.module.handleChange(_row('save', _work), true, _l10n);
    await tester.pump();
    rig.module.pageLeft(editor);
    persisted.complete();
    await rig.settle(saving);

    check(tester.takeException()).isNull();
    // Left, it is not closed again.
    check(rig.container.read(settingsPagesProvider).closeRequests[editor])
        .isNull();
  });

  // The inactive connection's own read failing, and the active connection's
  // failing, which blocks every read until secure storage is retried.
  for (final (failure, failingKey) in [
    ('its secrets', 'hermes_api_key_v1:$_work'),
    ('secure storage', 'hermes_api_key_v1:$_home'),
  ]) {
    testWidgets('retries an inactive connection after $failure failed', (
      tester,
    ) async {
      // Reads of Hermes secrets retry once, so two failures fail one load.
      final flaky = _FailingSecrets(
        {
          'hermes_api_key_v1:$_home': 'home-key',
          'hermes_api_key_v1:$_work': 'work-key',
        },
        failingKey: failingKey,
        failures: 2,
      );
      final rig = await _pump(tester, secrets: flaky);
      final editor = hermesConnectionPageId(_work);
      await rig.open(editor);
      check(rig.row(editor, _row('name', _work))).isNull();
      check(rig.row(editor, _row('retry-load', _work))).isNotNull();

      await rig.change(_row('retry-load', _work), true);

      check(rig.row(editor, _row('name', _work))).isNotNull();
      check(rig.row(editor, _row('retry-load', _work))).isNull();
    });
  }

  testWidgets('an editor whose baseline cannot be read says so and retries', (
    tester,
  ) async {
    final flaky = _FailingSecrets(
      {
        'hermes_api_key_v1:$_home': 'home-key',
        'hermes_api_key_v1:$_work': 'work-key',
      },
      failingKey: 'hermes_api_key_v1:$_home',
      failures: 0,
    );
    final gateway = _RecordingGateway();
    final rig = await _pump(
      tester,
      secrets: flaky,
      overrides: [hermesConnectionGatewayProvider.overrideWithValue(gateway)],
    );
    final editor = hermesConnectionPageId(_home);
    await rig.open(editor);
    check(rig.row(editor, _row('retry-load', _home))).isNull();

    // The edited connection stops being active, and reading its stored
    // baseline fails (reads of Hermes secrets retry once).
    flaky.failures = 2;
    await rig.settle(
      rig.container
          .read(hermesConfigProvider.notifier)
          .setActiveConnection(_work),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    check(rig.row(editor, _row('retry-load', _home))).isNotNull();
    // Done saves nothing without it.
    await rig.change(_row('save', _home), true);
    check(gateway.persisted).isEmpty();

    await rig.change(_row('retry-load', _home), true);
    check(rig.row(editor, _row('retry-load', _home))).isNull();
    await rig.change(_row('save', _home), true);
    check(gateway.persisted).length.equals(1);
  });

  testWidgets('a delete that ends after its page was left still finishes', (
    tester,
  ) async {
    _store(
      connections: _connections(onlyHome: true),
      preferred: PreferredBackend.hermes,
    );
    final cookies = _BlockingCookieJar();
    final rig = await _pump(
      tester,
      secrets: secrets,
      overrides: [cookieJarProvider.overrideWithValue(cookies)],
    );
    final editor = hermesConnectionPageId(_home);
    await rig.open(editor);

    final deleting = rig.module.handleChange(
      _row('delete', _home),
      true,
      _l10n,
    );
    await tester.pump();
    // The user leaves while the deletion signs out of the dashboard.
    rig.module.pageLeft(editor);
    cookies.release.complete(true);
    await rig.settle(deleting);

    check(rig.container.read(hermesConnectionsProvider)).isEmpty();
    // With nothing left, a Hermes-only install goes back to the chooser.
    check(rig.container.read(preferredBackendProvider))
        .equals(PreferredBackend.unset);
    check(tester.takeException()).isNull();
  });

  testWidgets('a Desktop Gateway Sign Out that fails says to check the '
      'connection', (tester) async {
    final config = _SignOutFails();
    final rig = await _pump(
      tester,
      secrets: secrets,
      overrides: [
        hermesConfigProvider.overrideWith(() => config),
        hermesInstalledSkillsProvider.overrideWith((ref) async => const []),
        hermesToolsetsProvider.overrideWith((ref) async => const []),
        hermesServerStatusProvider.overrideWith((ref) async => const {}),
        hermesConnectionsProvider.overrideWithValue(const [
          HermesConnectionProfile(
            id: _home,
            name: 'Home agent',
            baseUrl: 'https://home.example',
            mode: HermesBackendMode.desktopGateway,
            documentTrustPrincipalId: 'aaaaaaaa-0000-4000-8000-000000000000',
          ),
        ]),
      ],
    );
    await rig.open(hermesConnectionPageId(_home));
    // The server's controls are a page of their own: they apply at once.
    final server = '$hermesConnectionServerPagePrefix${_key(_home)}';
    check(rig.row(hermesConnectionPageId(_home), server)).isNotNull();
    await rig.open(server);
    check(rig.row(server, _row('sign-out', _home))).isNotNull();

    await rig.change(_row('sign-out', _home), true);

    check(config.signOuts).equals(1);
    final titles = rig.rows(server).map((row) => row.title);
    check(titles).contains(_l10n.hermesSignOutFailed);
    check(titles).not((it) => it.contains(_l10n.hermesActionFailed));
  });

  testWidgets('a server action is not run once its editor was left while '
      'it was drawn', (tester) async {
    final config = _SignOutFails();
    final rig = await _pump(
      tester,
      secrets: secrets,
      overrides: [
        hermesConfigProvider.overrideWith(() => config),
        settingsSurfaceProvider.overrideWith(_GatedSurface.new),
        hermesInstalledSkillsProvider.overrideWith((ref) async => const []),
        hermesToolsetsProvider.overrideWith((ref) async => const []),
        hermesServerStatusProvider.overrideWith((ref) async => const {}),
        hermesConnectionsProvider.overrideWithValue(const [
          HermesConnectionProfile(
            id: _home,
            name: 'Home agent',
            baseUrl: 'https://home.example',
            mode: HermesBackendMode.desktopGateway,
            documentTrustPrincipalId: 'aaaaaaaa-0000-4000-8000-000000000000',
          ),
        ]),
      ],
    );
    await rig.open(hermesConnectionPageId(_home));
    final server = '$hermesConnectionServerPagePrefix${_key(_home)}';
    await rig.open(server);
    final surface =
        rig.container.read(settingsSurfaceProvider) as _GatedSurface;
    final gate = surface.gate = Completer<void>();

    final signingOut = rig.module.handleChange(
      _row('sign-out', _home),
      true,
      _l10n,
    );
    await tester.pump();
    // The editor is left while its page is drawn busy.
    rig.module.pageLeft(hermesConnectionPageId(_home));
    gate.complete();
    await rig.settle(signingOut);

    check(config.signOuts).equals(0);
  });

  group('hidden chats', () {
    const hidden = HermesSessionSummary(
      id: 'session-1',
      title: 'Garden plans',
      preview: 'Tomatoes first',
    );

    testWidgets('are listed and shown again from their menu', (tester) async {
      final sessions = _HiddenSessions();
      final rig = await _pump(
        tester,
        secrets: secrets,
        overrides: [
          hermesHiddenSessionsProvider.overrideWith((ref) async => [hidden]),
          hermesSessionsProvider.overrideWith(() => sessions),
        ],
      );
      await rig.open(hermesHiddenChatsPageId);
      final row = rig.row(
        hermesHiddenChatsPageId,
        hermesHiddenChatRowId('open', hidden.id),
      )!;
      check(row.title).equals('Garden plans');
      check(row.rowActions.single.id)
          .equals(hermesHiddenChatRowId('unhide', hidden.id));

      await rig.change(hermesHiddenChatRowId('unhide', hidden.id), true);

      check(sessions.unhidden).deepEquals([hidden.id]);
      check(
        rig.row(
          hermesHiddenChatsPageId,
          hermesHiddenChatRowId('open', hidden.id),
        ),
      ).isNull();
    });

    for (final refused in [false, true]) {
      testWidgets('an unhide ${refused ? 'refused' : 'made'} after another '
          'list was read leaves that list as it is', (tester) async {
        final sessions = _HiddenSessions();
        var listed = [hidden];
        final rig = await _pump(
          tester,
          secrets: secrets,
          overrides: [
            hermesHiddenSessionsProvider.overrideWith((ref) async => listed),
            hermesSessionsProvider.overrideWith(() => sessions),
          ],
        );
        await rig.open(hermesHiddenChatsPageId);
        final gate = sessions.gate = Completer<void>();
        final unhiding = rig.module.handleChange(
          hermesHiddenChatRowId('unhide', hidden.id),
          true,
          _l10n,
        );
        await tester.pump();

        // The list is read again (another connection's, say) with a chat by
        // the same id, still hidden there; then the first answer lands.
        listed = [
          const HermesSessionSummary(
            id: 'session-1',
            title: 'Office plans',
            preview: 'Desks first',
          ),
        ];
        await rig.open(hermesHiddenChatsPageId);
        sessions.refuses = refused;
        gate.complete();
        await rig.settle(unhiding);

        final row = rig.row(
          hermesHiddenChatsPageId,
          hermesHiddenChatRowId('open', hidden.id),
        );
        check(row?.title).equals('Office plans');
        check(rig.page(hermesHiddenChatsPageId)!.announcement).isNull();
      });
    }

    testWidgets("opened again, show no chats from the last list while they "
        'are read', (tester) async {
      final later = Completer<List<HermesSessionSummary>>();
      Future<List<HermesSessionSummary>> Function() read = () async => [hidden];
      final rig = await _pump(
        tester,
        secrets: secrets,
        overrides: [hermesHiddenSessionsProvider.overrideWith((ref) => read())],
      );
      await rig.open(hermesHiddenChatsPageId);
      final open = hermesHiddenChatRowId('open', hidden.id);
      check(rig.row(hermesHiddenChatsPageId, open)).isNotNull();

      // Another connection in use, say: its chats are being read.
      read = () => later.future;
      final opening = rig.module.hydrate(hermesHiddenChatsPageId, _l10n);
      await tester.pump();
      check(rig.row(hermesHiddenChatsPageId, open)).isNull();
      later.complete(const []);
      await rig.settle(opening);
    });

    testWidgets('a refusal said on the page is gone once it is left', (
      tester,
    ) async {
      final sessions = _HiddenSessions()..refuses = true;
      final rig = await _pump(
        tester,
        secrets: secrets,
        overrides: [
          hermesHiddenSessionsProvider.overrideWith((ref) async => [hidden]),
          hermesSessionsProvider.overrideWith(() => sessions),
        ],
      );
      await rig.open(hermesHiddenChatsPageId);
      await rig.change(hermesHiddenChatRowId('unhide', hidden.id), true);
      check(rig.rows(hermesHiddenChatsPageId).map((row) => row.title))
          .contains(_l10n.hermesSessionUpdateFailed);

      rig.module.pageLeft(hermesHiddenChatsPageId);
      await rig.open(hermesHiddenChatsPageId);

      check(rig.rows(hermesHiddenChatsPageId).map((row) => row.title))
          .not((it) => it.contains(_l10n.hermesSessionUpdateFailed));
    });

    testWidgets('that cannot be read say so', (tester) async {
      final rig = await _pump(
        tester,
        secrets: secrets,
        overrides: [
          hermesHiddenSessionsProvider.overrideWith(
            (ref) async => throw StateError('offline'),
          ),
        ],
      );
      await rig.open(hermesHiddenChatsPageId);

      check(rig.rows(hermesHiddenChatsPageId).map((row) => row.title))
          .contains(_l10n.hermesHiddenChatsLoadError);
    });
  });
}

HermesDesktopCredentials _nativeCredentials(String refreshToken) =>
    HermesDesktopCredentials(
      nativeTokens: HermesDesktopTokenSet(
        accessToken: 'access-$refreshToken',
        refreshToken: refreshToken,
        expiresAt: DateTime.utc(2100),
      ),
    );

final class _RecordingGateway implements HermesConnectionGateway {
  _RecordingGateway({this.persistGate});

  /// When set, saves wait for it.
  final Future<void>? persistGate;
  final List<HermesConfig> probed = <HermesConfig>[];
  final List<HermesConnectionDraft> persisted = <HermesConnectionDraft>[];

  @override
  Future<bool> probe(HermesConfig draft) async {
    probed.add(draft);
    return false;
  }

  @override
  Future<String?> persist(HermesConnectionDraft draft) async {
    await persistGate;
    persisted.add(draft);
    return draft.config.connectionId;
  }

  @override
  Future<void> commitOnboarding(
    HermesConnectionDraft draft, {
    required bool Function() isCurrent,
  }) async {}

  @override
  Future<String?> suggestDisplayName(HermesConfig draft) async => null;
}

/// Secure storage whose [credentials] get rotated native tokens, as another
/// client's renewal stores them, the first time the switch to native sign-in
/// reads them; [rotated] is told.
final class _RotatesWhileSwitching extends InMemorySecureKeyValueStore {
  _RotatesWhileSwitching(super.seed, {required this.credentials});

  final String credentials;
  void Function()? rotated;
  bool _done = false;

  @override
  Future<String?> read({required String key}) async {
    final switching = StackTrace.current.toString().contains(
      '_switchToNativeSignIn',
    );
    final value = await super.read(key: key);
    if (_done || !switching || key != credentials || value == null) {
      return value;
    }
    if (!value.contains('refresh-native')) return value;
    _done = true;
    await super.write(
      key: key,
      value: value.replaceAll('refresh-native', 'refresh-rotated'),
    );
    rotated?.call();
    return value;
  }
}

/// Secure storage that locks as native tokens are first written to
/// [failingKey]: reads of it throw until [unlock].
/// Preferences that refuse to write the connections once [refusing].
final class _RefusesConnectionsWrite extends InMemoryKeyValueStore {
  _RefusesConnectionsWrite(super.seed);

  bool refusing = false;
  bool refused = false;

  @override
  Future<bool> setString(String key, String value) {
    if (refusing && key == PreferenceKeys.hermesConnections) {
      refused = true;
      throw StateError('preferences unavailable');
    }
    return super.setString(key, value);
  }
}

final class _LocksAfterNativeTokens extends _FailingSecrets {
  _LocksAfterNativeTokens(super.seed, {required super.failingKey})
    : super(failures: 0);

  bool _locked = false;

  void unlock() => failures = 0;

  @override
  Future<void> write({required String key, required String? value}) async {
    await super.write(key: key, value: value);
    if (_locked || key != failingKey) return;
    if (value == null || !value.contains('native_tokens')) return;
    _locked = true;
    failures = 1 << 30;
  }
}

/// Secure storage whose first [failures] reads of [failingKey] throw.
final class _FailingSecrets extends InMemorySecureKeyValueStore {
  _FailingSecrets(
    super.seed, {
    required this.failingKey,
    required this.failures,
  });

  final String failingKey;
  int failures;

  @override
  Future<String?> read({required String key}) {
    if (key == failingKey && failures > 0) {
      failures--;
      throw StateError('secure storage unavailable');
    }
    return super.read(key: key);
  }
}

final class _BlockingCookieJar extends NullCookieJarPort {
  final Completer<bool> release = Completer<bool>();

  @override
  Future<bool> clearForOrigin(String origin) => release.future;
}

/// Settings whose next page update waits on [gate] when it is set.
final class _GatedSurface extends SettingsSurface {
  _GatedSurface(super.ref);

  Completer<void>? gate;

  @override
  Future<bool> applyDetail(
    NativeSheetDetailConfig detail, {
    List<NativeSheetDetailConfig> detailSheets = const [],
  }) async {
    final applied = await super.applyDetail(detail, detailSheets: detailSheets);
    final held = gate;
    gate = null;
    await held?.future;
    return applied;
  }
}

/// A Desktop Gateway connection whose Sign Out cannot end its dashboard
/// session.
class _SignOutFails extends HermesConfigController {
  var signOuts = 0;

  @override
  HermesConfig build() => HermesConfig(
    enabled: true,
    connectionId: _home,
    baseUrl: 'https://home.example',
    mode: HermesBackendMode.desktopGateway,
    desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
  );

  @override
  Future<void> signOutDesktop() async {
    signOuts++;
    throw StateError('Hermes dashboard cookies could not be cleared.');
  }
}

/// Hermes sessions, recording which were shown again.
final class _HiddenSessions extends HermesSessionsController {
  final List<String> unhidden = [];

  /// Whether the server refuses the next change.
  bool refuses = false;

  /// Holds the next change's answer until completed, when set.
  Completer<void>? gate;

  @override
  Future<List<HermesSessionSummary>> build() async => const [];

  @override
  Future<void> setHidden(HermesSessionSummary session, bool hidden) async {
    final held = gate;
    gate = null;
    await held?.future;
    if (refuses) throw StateError('offline');
    if (!hidden) unhidden.add(session.id);
  }
}

class _RealHttpOverrides extends HttpOverrides {}

/// A Desktop gateway that, under `/hermes`, needs only a token, and whose
/// profiles there answer only once its status was asked for. At its root it
/// offers native sign-in beside the dashboard's.
final class _OpenGateway {
  _OpenGateway._(this._server) {
    _server.listen(_handle);
  }

  static Future<_OpenGateway> start() async =>
      _OpenGateway._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  final Completer<void> _statusAnswered = Completer<void>();

  /// The profile listings asked at the root, as native sign-in asks them.
  int profileListings = 0;

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  Future<void> _handle(HttpRequest request) async {
    request.response.headers.contentType = ContentType.json;
    switch (request.uri.path) {
      case '/hermes/api/status':
        request.response.write('{"auth_required":false}');
        await request.response.close();
        if (!_statusAnswered.isCompleted) _statusAnswered.complete();
        return;
      case '/hermes/api/profiles':
        await _statusAnswered.future;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        request.response.write('{"profiles":[{"name":"travel"}]}');
      case '/api/status':
        request.response.write(
          '{"auth_required":true,"auth_flows":["cookie","native_pkce"]}',
        );
      case '/auth/native/token':
        request.response.write(
          jsonEncode({
            'access_token': 'access-native',
            'refresh_token': 'refresh-native',
            'expires_at': DateTime.utc(2100).millisecondsSinceEpoch ~/ 1000,
          }),
        );
      case '/api/profiles':
        profileListings++;
        request.response.write('{"profiles":[{"name":"default"}]}');
      default:
        request.response.statusCode = HttpStatus.notFound;
    }
    await request.response.close();
  }

  Future<void> close() => _server.close(force: true);
}

/// The dashboard's WebView, signed in. It lists `travel` and `default`,
/// except the listing asked once [holdsNext] is set: that one waits for
/// [release] and lists only `default`.
final class _HeldDashboard implements HermesDashboardBridge {
  bool holdsNext = false;
  final Completer<void> held = Completer<void>();
  final Completer<void> release = Completer<void>();
  int listings = 0;

  @override
  Future<({int status, String body})> request(
    String method,
    Uri url, {
    String? body,
    bool urgent = false,
    bool Function()? beforeSend,
  }) async {
    if (!url.path.endsWith('/profiles')) return (status: 404, body: '{}');
    listings++;
    if (holdsNext && !held.isCompleted) {
      held.complete();
      await release.future;
      return (status: 200, body: '{"profiles":[{"name":"default"}]}');
    }
    return (
      status: 200,
      body: '{"profiles":[{"name":"travel"},{"name":"default"}]}',
    );
  }

  @override
  Future<void> reload() async {}

  @override
  Future<void> close() async {}
}

/// The system browser's sign-in sheet: closed by the user, or, once
/// [signsIn], signed in, which sends the gateway's redirect to the app's
/// loopback listener.
final class _ScriptedBrowser implements BrowserAuthPort {
  bool signsIn = false;

  /// Runs while the sign-in sheet is open.
  Future<void> Function()? whileOpen;

  /// How many sign-ins were shown.
  int opened = 0;

  @override
  bool get isSupported => true;

  @override
  Future<BrowserAuthResult> authorize(
    Uri url, {
    required Uri redirectUri,
    bool preferEphemeral = false,
  }) async {
    opened++;
    await whileOpen?.call();
    if (!signsIn) return const BrowserAuthResult.cancelled();
    final callback = Uri.parse(url.queryParameters['redirect_uri']!).replace(
      queryParameters: {
        'code': 'native-code',
        'state': url.queryParameters['state']!,
      },
    );
    final client = HttpClient();
    try {
      final request = await client.getUrl(callback);
      request.followRedirects = false;
      final response = await request.close();
      await response.drain<void>();
      return BrowserAuthResult(
        outcome: BrowserAuthOutcome.success,
        callbackUri: Uri.parse(
          response.headers.value(HttpHeaders.locationHeader)!,
        ),
      );
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> cancel() async {}
}

/// A Desktop gateway whose first token refresh waits for [release]. Each
/// refresh spends the refresh token it replaces.
final class _RotatingGateway {
  _RotatingGateway._(this._server) {
    _server.listen(_handle);
  }

  static Future<_RotatingGateway> start() async => _RotatingGateway._(
    await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
  );

  final HttpServer _server;
  final Completer<void> refreshing = Completer<void>();
  final Completer<void> release = Completer<void>();
  final Set<String> _spent = <String>{};

  /// Every refresh token sent, spent or not.
  final List<String> refreshTokens = <String>[];

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  Future<void> _handle(HttpRequest request) async {
    request.response.headers.contentType = ContentType.json;
    switch (request.uri.path) {
      case '/api/status':
        request.response.write('{"auth_required":true}');
      case '/auth/native/refresh':
        final body = jsonDecode(await utf8.decodeStream(request)) as Map;
        final refreshToken = body['refresh_token'] as String;
        refreshTokens.add(refreshToken);
        if (!_spent.add(refreshToken)) {
          request.response.statusCode = HttpStatus.unauthorized;
          break;
        }
        if (!refreshing.isCompleted) {
          refreshing.complete();
          await release.future;
        }
        request.response.write(
          jsonEncode({
            'access_token': 'access-refresh-1',
            'refresh_token': 'refresh-1',
            'expires_at': DateTime.utc(2100).millisecondsSinceEpoch ~/ 1000,
          }),
        );
      case '/api/profiles':
        request.response.write('{"profiles":[{"name":"default"}]}');
      default:
        request.response.statusCode = HttpStatus.notFound;
    }
    await request.response.close();
  }

  Future<void> close() => _server.close(force: true);
}
