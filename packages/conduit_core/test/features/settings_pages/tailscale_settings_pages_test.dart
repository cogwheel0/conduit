import 'dart:async';

import 'package:checks/checks.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart';
import 'package:conduit_core/features/settings_pages/tailscale_settings_pages.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/clipboard_port.dart';
import 'package:conduit_core/ports/external_url_port.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// An obviously fake auth key, looked for wherever it must not be.
const _key = 'tskey-test-not-a-key';

final CoreStrings _en = CoreStrings.of('en');

const _client = SettingsClient(
  platform: SettingsPlatform.ios,
  kinds: {...SettingsRowKind.values},
);

List<List<String>> _ids(SettingsPage page) => [
  for (final section in page.sections) [for (final row in section.rows) row.id],
];

SettingsRow _row(SettingsPage page, String id) =>
    [for (final section in page.sections) ...section.rows]
        .singleWhere((row) => row.id == id);

const _peerOnline = TailscalePeer(
  id: 'peer-1',
  hostName: 'studio',
  dnsName: 'studio.tail-example.ts.net.',
  tailscaleIps: ['100.64.0.2'],
  online: true,
);
const _peerNowhere = TailscalePeer(
  id: 'peer-2',
  hostName: 'ghost',
  dnsName: '',
);

const _connected = TailscaleStatus(
  state: TailscaleConnectionState.connected,
  backendState: 'Running',
  selfIp: '100.64.0.1',
  selfDnsName: 'phone.tail-example.ts.net',
  tailnetName: 'tail-example',
  proxyPort: 1055,
  peers: [_peerOnline, _peerNowhere],
);

final class _Runtime implements TailscaleRuntimePort {
  final StreamController<TailscaleRuntimeEvent> _events =
      StreamController<TailscaleRuntimeEvent>.broadcast();

  @override
  bool isAvailable = true;

  @override
  Stream<TailscaleRuntimeEvent> get events => _events.stream;

  void emit(TailscaleStatus status) =>
      _events.add(TailscaleStatusRuntimeEvent(status));

  @override
  Future<void> start(TailscaleStartParams params) async => startGate?.future;

  /// When set, a start waits for it.
  Completer<void>? startGate;

  @override
  Future<TailscaleStatus?> refreshStatus() async => null;

  @override
  Future<TailscaleRouteAnswer> routeTo(String host, int port) async =>
      TailscaleRouteAnswer.tailnet;

  @override
  void setTailnetOnlyHosts(Map<String, bool>? hosts) {}

  @override
  void rebind() {}

  @override
  Future<void> logout() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() => unawaited(_events.close());
}

/// Secure storage that refuses to save the auth key while [refuseKey].
final class _Secure extends InMemorySecureKeyValueStore {
  bool refuseKey = false;

  /// When set, reading the auth key waits for it.
  Completer<void>? keyReadGate;

  @override
  Future<String?> read({required String key}) async {
    if (key == 'tailscale_auth_key_v1') await keyReadGate?.future;
    return super.read(key: key);
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    if (refuseKey && key == 'tailscale_auth_key_v1') {
      throw StateError('Keychain is busy');
    }
    await super.write(key: key, value: value);
  }
}

final class _Clipboard implements ClipboardPort {
  final List<String> written = [];

  @override
  Future<String?> readText() async => null;

  /// When set, a write waits for it.
  Completer<void>? gate;

  @override
  Future<void> writeText(String text) async {
    await gate?.future;
    written.add(text);
  }
}

final class _Browser implements OpenExternalUrlPort {
  final List<Uri> opened = [];

  @override
  Future<bool> open(Uri url) async {
    opened.add(url);
    return true;
  }
}

/// Every log record, whole.
final class _Logs implements LogSink {
  final List<String> lines = [];

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => lines.add('$scope $message $error');
}

final class _Account extends Notifier<String?> {
  @override
  String? build() => 'a';

  void use(String? id) => state = id;
}

final _account = NotifierProvider<_Account, String?>(_Account.new);

final class _Language extends Notifier<String?> {
  @override
  String? build() => null;

  void use(String? tag) => state = tag;
}

final _language = NotifierProvider<_Language, String?>(_Language.new);

void main() {
  group('the page', () {
    SettingsPage page(
      TailscaleStatus status, {
      TailscaleConfig config = const TailscaleConfig(),
      Map<String, String> draft = const {},
      TailscalePageNotices notices = const TailscalePageNotices(),
    }) => buildTailscalePage(
      _en,
      snapshot: TailscaleSnapshot(
        config: config,
        status: status,
        initialized: true,
      ),
      draft: draft,
      notices: notices,
    );

    test('without the engine, the switch is off and says why', () {
      final shown = page(const TailscaleStatus.unavailable());
      final toggle = _row(shown, 'tailscale.enabled');
      check(toggle.kind).equals(SettingsRowKind.toggle);
      check(toggle.disabled).isTrue();
      check(shown.sections.first.footer)
          .isNotNull()
          .startsWith(_en.tailscaleUnavailableDescription);
      check(shown.id).equals(settingsTailscalePageId);
      check(shown.title).equals(_en.tailscaleTitle);
    });

    test('connected: its details, the devices, a saved key and sign out', () {
      final shown = page(
        _connected,
        config: const TailscaleConfig(enabled: true, hasAuthKey: true),
      );
      check(_ids(shown)).deepEquals([
        [
          'tailscale.enabled',
          'tailscale.info.tailnet',
          'tailscale.info.ip',
          'tailscale.info.dns',
          'tailscale.refresh',
        ],
        [
          'tailscale.hostname',
          'tailscale.control-url',
          'tailscale.auth-key',
          'tailscale.save',
          'tailscale.clear-auth-key',
        ],
        ['tailscale.peer:peer-1', 'tailscale.peer:peer-2'],
        ['tailscale.sign-out'],
      ]);
      final online = _row(shown, 'tailscale.peer:peer-1');
      check(online.symbolTint).equals(SettingsSymbolTint.positive);
      check(online.disabled).isFalse();
      final nowhere = _row(shown, 'tailscale.peer:peer-2');
      check(nowhere.symbolTint).isNull();
      check(nowhere.disabled).isTrue();
      final key = _row(shown, 'tailscale.auth-key');
      check(key.kind).equals(SettingsRowKind.secureTextField);
      check(key.value).equals(const SettingsValue.text(''));
      check(key.placeholder).equals('••••••••••••');
      check(shown.sections[1].footer)
          .isNotNull()
          .contains(_en.tailscaleAuthKeySaved);
      check(_row(shown, 'tailscale.sign-out').confirmMessage)
          .equals(_en.tailscaleSignOutConfirmMessage);
    });

    test('an unfinished sign-out is said in the app\'s words', () {
      const raw = 'Bad state: control plane refused logout';
      for (final enabled in [false, true]) {
        final footer = page(
          const TailscaleStatus().copyWith(errorMessage: raw),
          config: TailscaleConfig(enabled: enabled),
        ).sections.first.footer!;
        check(because: 'on: $enabled', (
          footer.contains(_en.tailscaleSignOutUnfinished),
          footer.contains(raw),
        )).equals((!enabled, enabled));
      }
    });

    test('waiting to sign in offers the link and a copy of it', () {
      final shown = page(
        const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
          authUrl: 'https://login.example.com/a/abc',
        ),
      );
      check(shown.sections[1].title).equals(_en.tailscaleStatusNeedsLogin);
      check(_ids(shown)[1])
          .deepEquals(['tailscale.sign-in', 'tailscale.copy-auth-url']);
      check(_row(shown, 'tailscale.sign-in').accent).isTrue();
    });

    test('starting shows the switch working; saving shows Save working and '
        'holds the fields', () {
      check(
        _row(
          page(const TailscaleStatus(state: TailscaleConnectionState.starting)),
          'tailscale.enabled',
        ).pending,
      ).isTrue();
      final saving = page(
        const TailscaleStatus(),
        notices: const TailscalePageNotices(saving: true),
      );
      check(_row(saving, 'tailscale.save').pending).isTrue();
      for (final id in [
        'tailscale.hostname',
        'tailscale.control-url',
        'tailscale.auth-key',
        'tailscale.save',
      ]) {
        check(because: id, _row(saving, id).disabled).isTrue();
      }
    });

    test('a draft shows over what is saved; a key typed shows only as dots, '
        'and is not called saved', () {
      final shown = page(
        const TailscaleStatus(),
        config: const TailscaleConfig(hostname: 'saved-name'),
        draft: const {
          'tailscale.hostname': 'typed-name',
          'tailscale.auth-key': _key,
        },
      );
      check(_row(shown, 'tailscale.hostname').value)
          .equals(const SettingsValue.text('typed-name'));
      final key = _row(shown, 'tailscale.auth-key');
      check(key.value).equals(const SettingsValue.text(''));
      check(key.placeholder).equals('••••••••••••');
      check(shown.toString()).not((it) => it.contains(_key));
      check(shown.sections[1].footer ?? '')
          .not((it) => it.contains(_en.tailscaleAuthKeySaved));
      final empty = page(const TailscaleStatus());
      check(_row(empty, 'tailscale.auth-key').placeholder)
          .equals(_en.tailscaleAuthKeyHint);
    });
  });

  group('over the providers', () {
    late _Runtime runtime;
    late _Secure secure;
    late _Clipboard clipboard;
    late _Browser browser;
    late _Logs logs;
    late ProviderContainer container;
    late List<SettingsPage?> seen;

    /// The app's providers over this test's fakes.
    ProviderContainer newContainer() => ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(secure),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
        clipboardPortProvider.overrideWithValue(clipboard),
        openExternalUrlProvider.overrideWithValue(browser),
        apiServiceProvider.overrideWithValue(null),
        currentUserProvider2.overrideWith((ref) {
          final id = ref.watch(_account);
          return id == null
              ? null
              : User(
                  id: id,
                  username: id,
                  email: '$id@example.test',
                  role: 'user',
                );
        }),
        appLanguageTagProvider.overrideWith((ref) => ref.watch(_language)),
        systemLanguageTagsProvider.overrideWithValue(const ['en']),
      ],
    );

    setUp(() {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      runtime = _Runtime();
      secure = _Secure();
      clipboard = _Clipboard();
      browser = _Browser();
      logs = _Logs();
      DebugLogger.sink = logs;
      container = newContainer();
      container.read(settingsPagesProvider).opened(settingsTailscalePageId);
      seen = [];
      container.listen(
        settingsPageProvider(
          const SettingsPageRequest(
            pageId: settingsTailscalePageId,
            client: _client,
          ),
        ),
        (_, next) => seen.add(next),
        fireImmediately: true,
      );
    });

    tearDown(() {
      // Nothing shown or logged ever held the key.
      check(seen.toString()).not((it) => it.contains(_key));
      check(logs.lines.join('\n')).not((it) => it.contains(_key));
      container.dispose();
      runtime.dispose();
      DebugLogger.sink = const NullLogSink();
      PreferencesStore.debugReset();
    });

    SettingsPage shown() => seen.last!;

    Future<void> act(String rowId, [SettingsValue? value]) async {
      await container
          .read(settingsPagesProvider)
          .act(settingsTailscalePageId, rowId, value);
      await pumpEventQueue();
    }

    test('Save stores what was typed, trimmed, then shows it saved', () async {
      await pumpEventQueue();
      await act('tailscale.hostname', const SettingsValue.text(' my-phone '));
      await act('tailscale.auth-key', const SettingsValue.text(' $_key '));
      check(_row(shown(), 'tailscale.hostname').value)
          .equals(const SettingsValue.text(' my-phone '));

      await act('tailscale.save');

      check(await secure.read(key: 'tailscale_auth_key_v1')).equals(_key);
      final config = container.read(tailscaleControllerProvider).config;
      check(config.hostname).equals('my-phone');
      check(config.hasAuthKey).isTrue();
      check(_row(shown(), 'tailscale.hostname').value)
          .equals(const SettingsValue.text('my-phone'));
      check(shown().sections[1].footer)
          .isNotNull()
          .contains(_en.tailscaleSettingsSaved);
    });

    for (final resetWithoutSavedKey in const [false, true]) {
      test(
        '${resetWithoutSavedKey ? 'signing out without a saved key' : 'clearing the saved key'} '
        'drops a key typed in another window, which keeps its other fields',
        () async {
          await pumpEventQueue();
          if (resetWithoutSavedKey) {
            await act('tailscale.enabled', const SettingsValue.flag(true));
            check(container.read(tailscaleControllerProvider).config.hasAuthKey)
                .isFalse();
          } else {
            await act('tailscale.auth-key', const SettingsValue.text(_key));
            await act('tailscale.save');
          }
          final other = SettingsWindowVisit();
          final page = container.listen(
            windowSettingsPageProvider((
              const SettingsPageRequest(
                pageId: settingsTailscalePageId,
                client: _client,
              ),
              'en',
              other,
            )),
            (_, _) {},
          );
          addTearDown(page.close);
          Future<void> actThere(String rowId, [SettingsValue? value]) async {
            await container
                .read(settingsPagesProvider)
                .act(settingsTailscalePageId, rowId, value, null, other);
            await pumpEventQueue();
          }

          await actThere('tailscale.auth-key', const SettingsValue.text(_key));
          await actThere(
            'tailscale.hostname',
            const SettingsValue.text('my-mac'),
          );
          await act(
            resetWithoutSavedKey
                ? 'tailscale.sign-out'
                : 'tailscale.clear-auth-key',
          );
          await actThere('tailscale.save');

          check(await secure.read(key: 'tailscale_auth_key_v1')).isNull();
          final config = container.read(tailscaleControllerProvider).config;
          check(config.hasAuthKey).isFalse();
          check(config.hostname).equals('my-mac');
        },
      );
    }

    test('a Save that fails keeps what was typed and says so', () async {
      await pumpEventQueue();
      secure.refuseKey = true;
      await act('tailscale.hostname', const SettingsValue.text('my-phone'));
      await act('tailscale.auth-key', const SettingsValue.text(_key));

      await act('tailscale.save');

      check(shown().sections[1].footer).isNotNull().contains(_en.errorMessage);
      check(_row(shown(), 'tailscale.hostname').value)
          .equals(const SettingsValue.text('my-phone'));
      check(_row(shown(), 'tailscale.auth-key').placeholder)
          .equals('••••••••••••');
      check(_row(shown(), 'tailscale.save').pending).isFalse();
    });

    test('a draft stays through a language change, and goes with another '
        'account or a new visit', () async {
      await pumpEventQueue();
      await act('tailscale.hostname', const SettingsValue.text('my-phone'));

      container.read(_language.notifier).use('de');
      await pumpEventQueue();
      check(shown().title).equals(CoreStrings.of('de').tailscaleTitle);
      check(_row(shown(), 'tailscale.hostname').value)
          .equals(const SettingsValue.text('my-phone'));

      container.read(_account.notifier).use('b');
      await pumpEventQueue();
      check(_row(shown(), 'tailscale.hostname').value)
          .equals(const SettingsValue.text(''));

      await act('tailscale.hostname', const SettingsValue.text('my-phone'));
      container.read(settingsPagesProvider).opened(settingsTailscalePageId);
      await pumpEventQueue();
      check(_row(shown(), 'tailscale.hostname').value)
          .equals(const SettingsValue.text(''));
    });

    test('copying the sign-in link and a device address use the clipboard, '
        'and say so', () async {
      await pumpEventQueue();
      runtime.emit(
        const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
          authUrl: 'https://login.example.com/a/abc',
        ),
      );
      await pumpEventQueue();
      await act('tailscale.copy-auth-url');
      check(clipboard.written).deepEquals(['https://login.example.com/a/abc']);
      check(shown().sections[1].footer).equals(_en.copiedToClipboard);

      runtime.emit(_connected);
      await pumpEventQueue();
      await act('tailscale.peer:peer-1');
      check(clipboard.written.last)
          .equals('https://studio.tail-example.ts.net');
      check(shown().sections[2].footer)
          .isNotNull()
          .contains(_en.tailscaleAddressCopied);
    });

    test('Sign In opens only a web link, and logs a refusal without its '
        'query', () async {
      await pumpEventQueue();
      for (final link in [
        'conduit://login.example.com/a/abc?token=refused-secret',
        'javascript:alert(1)',
        'https:///a/abc',
        // A control server of one's own may be plain http.
        'http://headscale.example.test/a/abc',
        'https://login.example.com/a/abc',
      ]) {
        runtime.emit(
          TailscaleStatus(
            state: TailscaleConnectionState.needsLogin,
            authUrl: link,
          ),
        );
        await pumpEventQueue();
        await act('tailscale.sign-in');
      }
      check(browser.opened).deepEquals([
        Uri.parse('http://headscale.example.test/a/abc'),
        Uri.parse('https://login.example.com/a/abc'),
      ]);
      check(logs.lines.join('\n')).not((it) => it.contains('refused-secret'));
      check(logs.lines.where((line) => line.contains('sign-in-refused'))).length
          .equals(3);
    });

    test('until the saved settings are read, the page waits, and a Save '
        'does not write blanks over them', () async {
      await pumpEventQueue();
      // The app starting: settings saved on an earlier run, and reading them
      // slow.
      await PreferencesStore.putChecked('tailscale_hostname_v1', 'saved-name');
      await PreferencesStore.putChecked(
        'tailscale_control_url_v1',
        'https://control.example.com',
      );
      secure.keyReadGate = Completer<void>();
      final starting = newContainer();
      addTearDown(starting.dispose);
      final pages = starting.read(settingsPagesProvider);
      pages.opened(settingsTailscalePageId);
      final shownThen = <SettingsPage?>[];
      starting.listen(
        settingsPageProvider(
          const SettingsPageRequest(
            pageId: settingsTailscalePageId,
            client: _client,
          ),
        ),
        (_, next) => shownThen.add(next),
        fireImmediately: true,
      );
      await pumpEventQueue();
      check(_ids(shownThen.last!)).deepEquals([
        ['tailscale-loading'],
      ]);

      final saving = pages.act(settingsTailscalePageId, 'tailscale.save');
      await pumpEventQueue();
      secure.keyReadGate!.complete();
      await saving;
      await pumpEventQueue();

      final config = starting.read(tailscaleControllerProvider).config;
      check(config.hostname).equals('saved-name');
      check(config.controlUrl).equals('https://control.example.com');
      check(_row(shownThen.last!, 'tailscale.hostname').value)
          .equals(const SettingsValue.text('saved-name'));
    });

    test('a key and a Save sent on one visit and still waiting when the page '
        'is opened again are dropped', () async {
      await pumpEventQueue();
      runtime.startGate = Completer<void>();
      final pages = container.read(settingsPagesProvider);
      final waiting = [
        // Turning it on waits for the node to start.
        pages.act(
          settingsTailscalePageId,
          'tailscale.enabled',
          const SettingsValue.flag(true),
        ),
        pages.act(
          settingsTailscalePageId,
          'tailscale.auth-key',
          const SettingsValue.text(_key),
        ),
        pages.act(settingsTailscalePageId, 'tailscale.save'),
      ];
      await pumpEventQueue();
      pages.opened(settingsTailscalePageId);
      runtime.startGate!.complete();
      await Future.wait(waiting);
      await pumpEventQueue();

      check(await secure.read(key: 'tailscale_auth_key_v1')).isNull();
      check(_row(shown(), 'tailscale.auth-key').placeholder)
          .equals(_en.tailscaleAuthKeyHint);
    });

    test('a copy that finishes after the page was opened again says nothing '
        'on the new visit', () async {
      await pumpEventQueue();
      runtime.emit(_connected);
      await pumpEventQueue();
      clipboard.gate = Completer<void>();
      final copying = container
          .read(settingsPagesProvider)
          .act(settingsTailscalePageId, 'tailscale.peer:peer-1');
      await pumpEventQueue();
      container.read(settingsPagesProvider).opened(settingsTailscalePageId);
      clipboard.gate!.complete();
      await copying;
      await pumpEventQueue();

      check(clipboard.written)
          .deepEquals(['https://studio.tail-example.ts.net']);
      check(shown().sections[2].footer ?? '')
          .not((it) => it.contains(_en.tailscaleAddressCopied));
    });
  });
}
