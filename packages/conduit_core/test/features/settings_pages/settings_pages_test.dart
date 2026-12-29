import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/settings_pages/device_palette_provider.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart';
import 'package:conduit_core/features/settings_pages/settings_row_fallback.dart';
import 'package:conduit_core/features/tools/providers/tool_sign_in_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/socket_transport_availability.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/persistence_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_theme/conduit_theme.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Settings extends AppSettingsNotifier {
  _Settings(this._initial);
  final AppSettings _initial;

  @override
  AppSettings build() => _initial;
}

/// The models, as the test lets them arrive: each read takes the next
/// answer.
final class _Models extends Models {
  _Models(this._answers);
  final List<Future<List<Model>>> _answers;

  @override
  Future<List<Model>> build() => _answers.removeAt(0);
}

final class _Tools extends ToolsList {
  _Tools(this._read);
  final void Function() _read;

  @override
  Future<List<Tool>> build() async {
    _read();
    return const [Tool(id: 'weather', name: 'Weather')];
  }
}

/// Each account's tools, as the test lets them arrive.
final class _AccountTools extends ToolsList {
  _AccountTools(this._answers);
  final Map<String?, Future<List<Tool>>> _answers;

  @override
  Future<List<Tool>> build() => _answers[ref.watch(_account)]!;
}

/// Tools the user is signed in to, until [_SignOuts] says otherwise.
final class _SignedInTools extends ToolsList {
  _SignedInTools([this._onRefresh]);
  final void Function()? _onRefresh;

  @override
  Future<bool> refresh() async {
    _onRefresh?.call();
    return true;
  }

  @override
  Future<List<Tool>> build() async => const [
    Tool(id: 'server:mcp:ferry', name: 'Ferry desk', signedIn: true),
    Tool(id: 'server:mcp:tides', name: 'Tide tables', needsSignIn: true),
  ];
  void signedOut() => state = const AsyncData([
    Tool(id: 'server:mcp:ferry', name: 'Ferry desk', needsSignIn: true),
  ]);
}

/// Each sign-out takes the next answer; one that works ends the sign-in.
final class _SignOuts extends ToolSignIns {
  _SignOuts(this._answers);
  final List<Completer<void>> _answers;
  final asked = <String>[];

  @override
  Future<void> signOut(String toolId) async {
    asked.add(toolId);
    await _answers.removeAt(0).future;
    (ref.read(toolsListProvider.notifier) as _SignedInTools).signedOut();
  }
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => const Model(
    id: 'sample-model',
    name: 'Sample Model',
    filters: [ToggleFilter(id: 'polite', name: 'Polite')],
  );
}

final _language = NotifierProvider<_Language, String?>(_Language.new);

final class _Language extends Notifier<String?> {
  @override
  String? build() => 'en';
  void choose(String? tag) => state = tag;
}

final _account = NotifierProvider<_Account, String?>(_Account.new);

final class _Account extends Notifier<String?> {
  @override
  String? build() => 'user-1';
  void becomes(String? id) => state = id;
}

const _everyKind = SettingsClient(
  platform: SettingsPlatform.android,
  kinds: {...SettingsRowKind.values},
);

SettingsPageRequest _page(String id, [SettingsClient client = _everyKind]) =>
    SettingsPageRequest(pageId: id, client: client);

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  var toolReads = 0;
  setUp(() => toolReads = 0);

  test('the symbol table every renderer checks lists each symbol', () {
    final table = jsonDecode(
      File('test/fixtures/settings_symbols.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    check((table['symbols'] as List).cast<String>())
        .unorderedEquals(SettingsSymbol.values.map((symbol) => symbol.sfName));
  });

  ProviderContainer containerWith({
    AppSettings settings = const AppSettings(),
    List<Future<List<Model>>>? models,
    ToolsList Function()? tools,
    bool openWebUi = true,
    bool enforced = false,
    bool temporaryAllowed = true,
    bool websocket = true,
    ToolSignIns? toolSignIns,
    bool imageGeneration = true,
  }) {
    final answers = models ?? [Future.value(const <Model>[])];
    final container = ProviderContainer(
      // A failure is final at once: no retry waits on a timer.
      retry: (_, _) => null,
      overrides: [
        hiveBoxesOpenerProvider.overrideWithValue(
          () => throw StateError('unused'),
        ),
        appSettingsProvider.overrideWith(() => _Settings(settings)),
        modelsProvider.overrideWith(() => _Models(answers)),
        toolsListProvider.overrideWith(
          tools ?? () => _Tools(() => toolReads++),
        ),
        if (toolSignIns != null)
          toolSignInProvider.overrideWith(() => toolSignIns),
        selectedModelProvider.overrideWith(_Selected.new),
        openWebUiAccountAvailableProvider.overrideWithValue(openWebUi),
        openWebUiImageGenerationSwitchedOnProvider.overrideWithValue(
          imageGeneration,
        ),
        temporaryChatEnforcedProvider.overrideWithValue(enforced),
        temporaryChatAllowedProvider.overrideWithValue(temporaryAllowed),
        // As Open WebUI 0.13.4 and later: no connections kept on the server.
        openWebUiDirectConnectionsAvailableProvider.overrideWithValue(false),
        isAuthenticatedProvider2.overrideWith(
          (ref) => ref.watch(_account) != 'user-2',
        ),
        socketTransportOptionsProvider.overrideWithValue(
          SocketTransportAvailability(
            allowPolling: true,
            allowWebsocketOnly: websocket,
          ),
        ),
        apiServiceProvider.overrideWithValue(null),
        currentUserProvider2.overrideWith((ref) {
          final id = ref.watch(_account);
          return id == null
              ? null
              : User(
                  id: id,
                  username: 'sample',
                  email: 'sample@example.test',
                  role: 'user',
                );
        }),
        appLanguageTagProvider.overrideWith((ref) => ref.watch(_language)),
        systemLanguageTagsProvider.overrideWithValue(const ['en-US']),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  /// The pages [request] is answered with, from now on.
  List<SettingsPage?> follow(
    ProviderContainer container,
    SettingsPageRequest request,
  ) {
    final seen = <SettingsPage?>[];
    container.listen(
      settingsPageProvider(request),
      (_, next) => seen.add(next),
      fireImmediately: true,
    );
    return seen;
  }

  List<String> ids(SettingsPage? page) => [
    for (final section in page!.sections)
      for (final row in section.rows) row.id,
  ];

  test(
    'Privacy shows a forced temporary chat without changing the stored default',
    () async {
      final c = containerWith(enforced: true);
      final row = c
          .read(settingsPageProvider(_page('privacy')))!
          .sections
          .single
          .rows
          .single;
      expect(row.disabled, isTrue);
      expect(row.value, const SettingsValue.flag(true));
      await c
          .read(settingsPagesProvider)
          .act('privacy', row.id, const SettingsValue.flag(true));
      expect(c.read(appSettingsProvider).temporaryChatByDefault, isFalse);
      expect(
        (await SettingsService.loadSettings()).temporaryChatByDefault,
        isFalse,
      );
    },
  );

  test('Start Temporary Chats is greyed for an account that may not have '
      'them, unless a model of this device can', () async {
    final direct = DirectModelRegistry().replaceProfileModels(
      DirectConnectionProfile(
        id: 'shed',
        name: 'Shed',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'https://shed.example',
      ),
      [DirectRemoteModel(id: 'local-model')],
    );
    // Settings › Chats is the page the app opens.
    for (final (page, models, usable) in [
      for (final page in ['chats', 'privacy']) ...[
        (page, const [Model(id: 'gpt-5', name: 'GPT-5')], false),
        (page, direct, true),
      ],
    ]) {
      final c = containerWith(
        temporaryAllowed: false,
        settings: AppSettings(temporaryChatByDefault: !usable),
        models: [Future.value(models)],
      );
      final seen = follow(c, _page(page));
      await c.read(modelsProvider.future);
      await c.read(toolsListProvider.future);
      await c.pump();
      final row = seen.last!.sections
          .expand((section) => section.rows)
          .singleWhere((row) => row.id == 'temporary-chat-default');
      expect(row.disabled, !usable, reason: page);
      expect(row.value, const SettingsValue.flag(false));
      await c
          .read(settingsPagesProvider)
          .act(page, row.id, SettingsValue.flag(usable));
      // Kept as it was for when the right comes back.
      expect(c.read(appSettingsProvider).temporaryChatByDefault, isTrue);
    }
  });

  test(
    'LibreChat cannot change the Open WebUI chat default or transport',
    () async {
      final c = containerWith(openWebUi: false);
      await c
          .read(preferredBackendProvider.notifier)
          .set(PreferredBackend.libreChat);
      final pages = c.read(settingsPagesProvider);
      for (final id in ['privacy', 'data', 'data-connection']) {
        final page = c.read(settingsPageProvider(_page(id)))!;
        expect(page.id, id);
        expect(page.sections.first.rows.first.kind, SettingsRowKind.info);
      }
      await pages.act(
        'privacy',
        'temporary-chat-default',
        const SettingsValue.flag(true),
      );
      await pages.act(
        'data',
        'transport-mode',
        const SettingsValue.text('polling'),
      );
      expect(c.read(appSettingsProvider).temporaryChatByDefault, isFalse);
      expect(c.read(appSettingsProvider).socketTransportMode, 'ws');
      final stored = await SettingsService.loadSettings();
      expect(stored.temporaryChatByDefault, isFalse);
      expect(stored.socketTransportMode, 'ws');
    },
  );

  test(
    'Data offers history sync on a server that keeps no connections, and '
    'refuses a stale edit once its account signs out',
    () async {
      final c = containerWith();
      final seen = follow(c, _page('data'));
      const key = 'direct.history-sync';
      expect(ids(seen.last), contains(key));
      await c
          .read(settingsPagesProvider)
          .act('data', key, const SettingsValue.flag(false));
      await c.pump();
      expect(
        seen.last!.sections[1].footer,
        CoreStrings.of('en').directHistoryLocalOnlySubtitle,
      );
      c.read(_account.notifier).becomes('user-2');
      await c.pump();
      expect(ids(seen.last), isNot(contains(key)));
      await c
          .read(settingsPagesProvider)
          .act('data', key, const SettingsValue.flag(true));
      expect(
        c.read(directHistoryPolicyProvider),
        DirectHistoryPolicy.localOnly,
      );
    },
  );

  test(
    'a fixed server mode overrides the preference without rewriting it',
    () async {
      final c = containerWith(websocket: false);
      final page = c.read(settingsPageProvider(_page('data')))!;
      expect(
        page.sections.first.rows.single.subtitle,
        CoreStrings.of('en').transportModePolling,
      );
      await c
          .read(settingsPagesProvider)
          .act('data', 'transport-mode', const SettingsValue.text('polling'));
      expect(c.read(appSettingsProvider).socketTransportMode, 'ws');
      expect((await SettingsService.loadSettings()).socketTransportMode, 'ws');
    },
  );

  test(
    'Accessibility rejects wrong, disabled and out-of-range slider edits',
    () async {
      final c = containerWith();
      final pages = c.read(settingsPagesProvider);
      Future<void> speed(double speed) => pages.act(
        'accessibility',
        'animation-speed',
        SettingsValue.number(speed),
      );
      await speed(1.5);
      await speed(double.nan);
      await speed(3);
      await speed(0.2);
      await pages.act(
        'accessibility',
        'animation-speed',
        const SettingsValue.flag(true),
      );
      await pages.act(
        'accessibility',
        'reduce-motion',
        const SettingsValue.flag(true),
      );
      await speed(1);
      final row = c
          .read(settingsPageProvider(_page('accessibility')))!
          .sections
          .single
          .rows
          .firstWhere((r) => r.id == 'animation-speed');
      expect(row.disabled, isTrue);
      expect(row.value, const SettingsValue.number(1.5));
      expect(await SettingsService.getAnimationSpeed(), 1.5);
      await pages.act(
        'accessibility',
        'reduce-motion',
        const SettingsValue.flag(false),
      );
      await speed(0.5);
      expect(await SettingsService.getAnimationSpeed(), 0.5);
    },
  );

  test('Appearance uses stored phone modes and updates both previews with the palette', () async {
    await PreferencesStore.put(PreferenceKeys.themeMode, 'ThemeMode.dark');
    final c = containerWith();
    final pages = c.read(settingsPagesProvider);
    final seen = follow(c, _page('appearance'));
    SettingsRow tiles() => seen.last!.sections.first.rows.single;
    final old = tiles().options.first;
    expect(tiles().value, const SettingsValue.text('dark'));
    expect(old.swatches, hasLength(4));
    expect(old.darkSwatches, hasLength(4));
    await pages.act(
      'appearance',
      'theme-palette',
      const SettingsValue.text('tangerine'),
    );
    await c.pump();
    final tangerine = kConduitPalettes.singleWhere((p) => p.id == 'tangerine');
    List<int> preview(ThemeVariant v) => [
      v.background,
      v.foreground,
      v.card,
      v.border,
    ];
    expect(tiles().options.first.swatches, preview(tangerine.light));
    expect(tiles().options.first.darkSwatches, preview(tangerine.dark));
    await pages.act(
      'appearance',
      'theme-palette',
      const SettingsValue.text('missing'),
    );
    await pages.act(
      'appearance',
      'theme-light',
      const SettingsValue.text('extra'),
    );
    expect(
      PreferencesStore.getString(PreferenceKeys.themePalette),
      'tangerine',
    );
    expect(
      PreferencesStore.getString(PreferenceKeys.themeMode),
      'ThemeMode.dark',
    );
  });

  test('Appearance offers and takes Device Colors only where they are', () async {
    final c = containerWith();
    final pages = c.read(settingsPagesProvider);
    final seen = follow(c, _page('appearance'));
    SettingsRow picker() => seen.last!.sections[1].rows.first;
    Future<void> choose() async {
      await pages.act(
        'appearance',
        'theme-palette',
        const SettingsValue.text(kDevicePaletteId),
      );
      await c.pump();
    }

    await choose();
    expect(PreferencesStore.getString(PreferenceKeys.themePalette), isNull);
    expect(picker().options, hasLength(kConduitPalettes.length));

    final device = devicePalette(List.filled(kDeviceToneCount, 0x336699))!;
    c.read(devicePaletteProvider.notifier).show(device);
    await choose();
    expect(picker().options.last.label, 'Device Colors');
    expect(picker().value, const SettingsValue.text(kDevicePaletteId));
    expect(
      seen.last!.sections.first.rows.single.options.first.swatches!.first,
      device.light.background,
    );

    // Kept, but not there: as with settings brought from another phone.
    c.read(devicePaletteProvider.notifier).show(null);
    await c.pump();
    expect(picker().value, SettingsValue.text(kDefaultPalette.id));
  });

  test(
    'a transport-only edit updates the live Data page and the socket listener',
    () async {
      final container = containerWith();
      final seen = follow(container, _page('data'));
      final modes = <String>[];
      container.listen(
        appSettingsProvider.select((s) => s.socketTransportMode),
        (_, mode) => modes.add(mode),
      );
      await container
          .read(appSettingsProvider.notifier)
          .setSocketTransportMode('polling');
      await container.pump();
      expect(modes, ['polling']);
      expect(
        seen.last!.sections
            .expand((s) => s.rows)
            .firstWhere((r) => r.id == 'transport-mode')
            .value,
        const SettingsValue.text('polling'),
      );
    },
  );

  test('Chats is loading until the models arrive, keeps its rows through a '
      'refresh, and says so when they cannot be read', () async {
    final first = Completer<List<Model>>();
    final second = Completer<List<Model>>();
    final container = containerWith(models: [first.future, second.future]);
    final seen = follow(container, _page(settingsChatsPageId));
    check(ids(seen.single)).deepEquals(['chats-loading']);

    first.complete(const [Model(id: 'sample-model', name: 'Sample Model')]);
    await container.read(modelsProvider.future);
    await container.read(toolsListProvider.future);
    await pumpEventQueue();
    check(ids(seen.last)).contains('default-model');

    // The tool the server lists and the filter of the model in use are both
    // on offer, so both count.
    await container.read(appSettingsProvider.notifier).setQuickPills([
      'weather',
      'filter:polite',
    ]);
    await pumpEventQueue();
    check(
      seen.last!.sections.first.rows
          .singleWhere((row) => row.id == 'quick-pills')
          .subtitle,
    ).equals(CoreStrings.of('en').quickActionsSelectedCount(2));

    // Read again: the rows stay while the new list is on its way.
    final answered = seen.length;
    container.invalidate(modelsProvider);
    await pumpEventQueue();
    check(container.read(modelsProvider).isLoading).isTrue();
    check(seen).length.equals(answered);

    second.completeError(StateError('unreachable'));
    await pumpEventQueue();
    check(ids(seen.last))
      ..contains('chats-error')
      ..contains('send-on-enter')
      ..not((it) => it.contains('default-model'));
  });

  test('without an Open WebUI account the tools are not asked for', () async {
    final container = containerWith(openWebUi: false);
    final seen = follow(container, _page(settingsChatsPageId));
    await container.read(modelsProvider.future);
    await pumpEventQueue();
    check(ids(seen.last))
      ..contains('default-model')
      ..not((it) => it.contains('quick-pills'));
    check(toolReads).equals(0);
  });

  test('Quick Actions keeps its rows through a refresh, and shows none of '
      "the last account's while the next one's load", () async {
    final next = Completer<List<Tool>>();
    final container = containerWith(
      tools: () => _AccountTools({
        'user-1': Future.value(const [Tool(id: 'weather', name: 'Weather')]),
        'user-2': next.future,
      }),
    );
    final page = container.listen(
      settingsPageProvider(_page(settingsQuickPillsPageId)),
      (_, _) {},
    );
    List<String> titles() => [
      for (final section in page.read()!.sections)
        for (final row in section.rows) row.title,
    ];
    await container.read(toolsListProvider.future);
    check(titles()).contains('Weather');

    container.invalidate(toolsListProvider);
    check(titles()).contains('Weather');
    await container.read(toolsListProvider.future);

    // The account changes, and the app's reset invalidates the list too,
    // before or after anything has read it again.
    container.read(_account.notifier).becomes('user-2');
    container.invalidate(toolsListProvider);
    check(titles()).not((it) => it.contains('Weather'));
    container.invalidate(toolsListProvider);
    check(titles()).not((it) => it.contains('Weather'));

    next.complete(const [Tool(id: 'tides', name: 'Tides')]);
    await container.read(toolsListProvider.future);
    check(titles())
      ..contains('Tides')
      ..not((it) => it.contains('Weather'));
  });

  test('Tool Sign-Ins is there while the user is signed in to a tool, and '
      'signs out of it', () async {
    final strings = CoreStrings.of('en');
    final answers = [Completer<void>(), Completer<void>()];
    final signOuts = _SignOuts([...answers]);
    final container = containerWith(
      tools: _SignedInTools.new,
      toolSignIns: signOuts,
    );
    final chats = follow(container, _page(settingsChatsPageId));
    final seen = follow(container, _page(settingsToolSignInsPageId));
    await container.read(modelsProvider.future);
    await container.read(toolsListProvider.future);
    await pumpEventQueue();
    check(ids(chats.last)).contains(settingsToolSignInsPageId);

    SettingsSection section() => seen.last!.sections.single;
    final row = ids(seen.last).single;
    check(row).endsWith('/server:mcp:ferry');
    check(section().title).equals('Ferry desk');
    check(section().rows.single.confirmMessage)
        .equals(strings.toolSignOutConfirm('Ferry desk'));

    final pages = container.read(settingsPagesProvider);
    // A tool the user is not signed in to has nothing to end.
    await pages.act(
      settingsToolSignInsPageId,
      row.replaceFirst('ferry', 'tides'),
    );
    check(signOuts.asked).isEmpty();

    final refused = pages.act(settingsToolSignInsPageId, row);
    await pumpEventQueue();
    check(section().rows.single.pending).isTrue();
    answers[0].completeError(StateError('unreachable'));
    await refused;
    await pumpEventQueue();
    check(section().rows.single.pending).isFalse();
    check(section().footer).equals(strings.toolSignOutFailed);

    final taken = pages.act(settingsToolSignInsPageId, row);
    await pumpEventQueue();
    check(section().footer).isNull();
    answers[1].complete();
    await taken;
    await pumpEventQueue();
    check(section().rows.single.title).equals(strings.toolSignInsNone);
    check(ids(chats.last)).not((it) => it.contains(settingsToolSignInsPageId));
  });

  test('a Sign Out tapped for one account, or on one visit, says nothing on '
      'the next', () async {
    final answers = [Completer<void>(), Completer<void>()];
    final signOuts = _SignOuts([...answers]);
    final container = containerWith(
      tools: _SignedInTools.new,
      toolSignIns: signOuts,
    );
    final seen = follow(container, _page(settingsToolSignInsPageId));
    await container.read(toolsListProvider.future);
    await pumpEventQueue();
    final row = ids(seen.last).single;
    final pages = container.read(settingsPagesProvider);

    final late = pages.act(settingsToolSignInsPageId, row);
    await pumpEventQueue();
    pages.opened(settingsToolSignInsPageId);
    answers[0].completeError(StateError('unreachable'));
    await late;
    await pumpEventQueue();
    check(seen.last!.sections.single.footer).isNull();
    check(seen.last!.sections.single.rows.single.pending).isFalse();

    // The question was still open as another account took over.
    container.read(_account.notifier).becomes('user-2');
    await pumpEventQueue();
    await pages.act(settingsToolSignInsPageId, row);
    check(signOuts.asked).length.equals(1);
    check(ids(seen.last).single).not((it) => it.equals(row));
  });

  test('Chats reads the tools again as it opens, and lists Tool Sign-Ins '
      'without the models too', () async {
    var reads = 0;
    final container = containerWith(
      models: [Future.error(StateError('no models'))..ignore()],
      tools: () => _SignedInTools(() => reads++),
    );
    final chats = follow(container, _page(settingsChatsPageId));
    await container.read(toolsListProvider.future);
    await pumpEventQueue();
    check(ids(chats.last)).contains(settingsToolSignInsPageId);
    check(reads).equals(0);
    container.read(settingsPagesProvider).opened(settingsChatsPageId);
    check(reads).equals(1);
  });

  test('a page the core does not describe is null', () {
    final container = containerWith();
    for (final id in ['nope', 'chats-more', '']) {
      check(
        because: id,
        container.read(settingsPageProvider(_page(id))),
      ).isNull();
    }
  });

  test('a page is answered again in the new language', () async {
    final container = containerWith();
    final seen = follow(container, _page(settingsMessageActionsPageId));
    check(seen.single!.title).equals(CoreStrings.of('en').messageActionsTitle);

    container.read(_language.notifier).choose('pl');
    await pumpEventQueue();
    check(seen).length.equals(2);
    check(seen.last!.title).equals(CoreStrings.of('pl').messageActionsTitle);
    check(seen.last!.title).not((it) => it.equals(seen.first!.title));

    // Back to following the device.
    container.read(_language.notifier).choose(null);
    await pumpEventQueue();
    check(seen.last!.title).equals(CoreStrings.of('en').messageActionsTitle);
  });

  group('acting on a row', () {
    // What each row does to the settings, from the settings it starts with.
    final cases =
        <
          ({
            String name,
            AppSettings from,
            String page,
            String row,
            SettingsValue? value,
            Object? Function(AppSettings) read,
            Object? expected,
          })
        >[
          for (final (row, read) in <(String, Object? Function(AppSettings))>[
            ('send-on-enter', (s) => s.sendOnEnter),
            ('composer-model-name', (s) => s.showModelNameInComposer),
            ('temporary-chat-default', (s) => s.temporaryChatByDefault),
            ('citation-show-titles', (s) => s.citationShowTitles),
            (
              'disable-haptics-streaming',
              (s) => s.disableHapticsWhileStreaming,
            ),
            ('advanced-features', (s) => s.advancedFeaturesEnabled),
          ])
            (
              name: '$row switches on',
              from: const AppSettings(),
              page: settingsChatsPageId,
              row: row,
              value: const SettingsValue.flag(true),
              read: read,
              expected: true,
            ),
          for (final (row, read) in <(String, Object? Function(AppSettings))>[
            ('composer-notes-button', (s) => s.showComposerNotesButton),
            ('computer-enabled', (s) => s.computerEnabled),
          ])
            (
              name: '$row switches off',
              from: const AppSettings(),
              page: settingsChatsPageId,
              row: row,
              value: const SettingsValue.flag(false),
              read: read,
              expected: false,
            ),
          (
            name: 'a switch sent text changes nothing',
            from: const AppSettings(),
            page: settingsChatsPageId,
            row: 'send-on-enter',
            value: const SettingsValue.text('true'),
            read: (s) => s.sendOnEnter,
            expected: false,
          ),
          (
            name: 'the assistant choice takes one of its options',
            from: const AppSettings(),
            page: settingsChatsPageId,
            row: 'android-assistant-trigger',
            value: const SettingsValue.text('newChat'),
            read: (s) => s.androidAssistantTrigger,
            expected: AndroidAssistantTrigger.newChat,
          ),
          (
            name: 'the assistant choice ignores anything else',
            from: const AppSettings(),
            page: settingsChatsPageId,
            row: 'android-assistant-trigger',
            value: const SettingsValue.text('sing'),
            read: (s) => s.androidAssistantTrigger,
            expected: AndroidAssistantTrigger.overlay,
          ),
          (
            name: 'leaving Automatic starts from the default actions',
            from: const AppSettings(),
            page: settingsMessageActionsPageId,
            row: 'message-actions-automatic',
            value: const SettingsValue.flag(false),
            read: (s) => s.inlineMessageActions,
            expected: defaultInlineMessageActions,
          ),
          (
            name: 'Automatic forgets the chosen actions',
            from: const AppSettings(inlineMessageActions: ['copy']),
            page: settingsMessageActionsPageId,
            row: 'message-actions-automatic',
            value: const SettingsValue.flag(true),
            read: (s) => s.inlineMessageActions,
            expected: null,
          ),
          (
            name: 'Reset forgets them too',
            from: const AppSettings(inlineMessageActions: ['copy']),
            page: settingsMessageActionsPageId,
            row: 'message-actions-reset',
            value: null,
            read: (s) => s.inlineMessageActions,
            expected: null,
          ),
          (
            name: 'an action switched on joins the end',
            from: const AppSettings(inlineMessageActions: ['copy']),
            page: settingsMessageActionsPageId,
            row: 'message-action:share',
            value: const SettingsValue.flag(true),
            read: (s) => s.inlineMessageActions,
            expected: ['copy', 'share'],
          ),
          (
            name: 'an action switched off leaves',
            from: const AppSettings(inlineMessageActions: ['copy', 'share']),
            page: settingsMessageActionsPageId,
            row: 'message-action:copy',
            value: const SettingsValue.flag(false),
            read: (s) => s.inlineMessageActions,
            expected: ['share'],
          ),
          (
            name: 'an action that does not exist is not added',
            from: const AppSettings(inlineMessageActions: ['copy']),
            page: settingsMessageActionsPageId,
            row: 'message-action:sing',
            value: const SettingsValue.flag(true),
            read: (s) => s.inlineMessageActions,
            expected: ['copy'],
          ),
          (
            name: 'an action switched while Automatic changes nothing',
            from: const AppSettings(),
            page: settingsMessageActionsPageId,
            row: 'message-action:share',
            value: const SettingsValue.flag(true),
            read: (s) => s.inlineMessageActions,
            expected: null,
          ),
          (
            name: 'a new order of the same actions is kept',
            from: const AppSettings(
              inlineMessageActions: ['copy', 'tts', 'share'],
            ),
            page: settingsMessageActionsPageId,
            row: 'message-actions-reorder',
            value: const SettingsValue.order([
              'message-action:share',
              'message-action:copy',
              'message-action:tts',
            ]),
            read: (s) => s.inlineMessageActions,
            expected: ['share', 'copy', 'tts'],
          ),
          (
            name:
                'a new order is kept beside a saved action the app no '
                'longer has, which the page does not show',
            from: const AppSettings(
              inlineMessageActions: ['copy', 'tts', 'retired-action'],
            ),
            page: settingsMessageActionsPageId,
            row: 'message-actions-reorder',
            value: const SettingsValue.order([
              'message-action:tts',
              'message-action:copy',
            ]),
            read: (s) => s.inlineMessageActions,
            expected: ['tts', 'copy', 'retired-action'],
          ),
          (
            name: 'an order that drops an action is refused',
            from: const AppSettings(inlineMessageActions: ['copy', 'tts']),
            page: settingsMessageActionsPageId,
            row: 'message-actions-reorder',
            value: const SettingsValue.order(['message-action:tts']),
            read: (s) => s.inlineMessageActions,
            expected: ['copy', 'tts'],
          ),
          (
            name: 'an order that names an action twice is refused',
            from: const AppSettings(inlineMessageActions: ['copy', 'tts']),
            page: settingsMessageActionsPageId,
            row: 'message-actions-reorder',
            value: const SettingsValue.order([
              'message-action:tts',
              'message-action:tts',
            ]),
            read: (s) => s.inlineMessageActions,
            expected: ['copy', 'tts'],
          ),
          (
            name: 'a quick action switched on joins the chosen ones',
            from: const AppSettings(quickPills: ['web']),
            page: settingsQuickPillsPageId,
            row: 'quick-pill:weather',
            value: const SettingsValue.flag(true),
            read: (s) => s.quickPills,
            expected: ['web', 'weather'],
          ),
          (
            name: 'a filter of the model in use can be chosen',
            from: const AppSettings(),
            page: settingsQuickPillsPageId,
            row: 'quick-pill:filter:polite',
            value: const SettingsValue.flag(true),
            read: (s) => s.quickPills,
            expected: ['filter:polite'],
          ),
          (
            name: 'a quick action switched off leaves',
            from: const AppSettings(quickPills: ['web', 'weather']),
            page: settingsQuickPillsPageId,
            row: 'quick-pill:web',
            value: const SettingsValue.flag(false),
            read: (s) => s.quickPills,
            expected: ['weather'],
          ),
          (
            name: 'a tool the server no longer lists is not chosen',
            from: const AppSettings(quickPills: ['web']),
            page: settingsQuickPillsPageId,
            row: 'quick-pill:tides',
            value: const SettingsValue.flag(true),
            read: (s) => s.quickPills,
            expected: ['web'],
          ),
          (
            name: 'Clear chooses none',
            from: const AppSettings(quickPills: ['web', 'weather']),
            page: settingsQuickPillsPageId,
            row: 'quick-pills-clear',
            value: null,
            read: (s) => s.quickPills,
            expected: <String>[],
          ),
          (
            name: 'a row of another page changes nothing',
            from: const AppSettings(),
            page: settingsMessageActionsPageId,
            row: 'send-on-enter',
            value: const SettingsValue.flag(true),
            read: (s) => s.sendOnEnter,
            expected: false,
          ),
        ];
    for (final c in cases) {
      test(c.name, () async {
        final container = containerWith(settings: c.from);
        await container.read(toolsListProvider.future);
        await container.read(settingsPagesProvider).act(c.page, c.row, c.value);
        final actual = c.read(container.read(appSettingsProvider));
        if (c.expected case final List<Object?> list) {
          check(actual).isA<List<Object?>>().deepEquals(list);
        } else {
          check(actual).equals(c.expected);
        }
      });
    }

    test('Clear keeps an Image Generation the server hides', () async {
      final container = containerWith(
        settings: const AppSettings(quickPills: ['web', 'image']),
        imageGeneration: false,
      );
      await container
          .read(settingsPagesProvider)
          .act(settingsQuickPillsPageId, 'quick-pills-clear', null);
      check(container.read(appSettingsProvider).quickPills)
          .deepEquals(['image']);
    });

    test('the page is answered again with what the row changed', () async {
      final container = containerWith();
      await container.read(toolsListProvider.future);
      final seen = follow(container, _page(settingsQuickPillsPageId));
      check(ids(seen.last)).not((it) => it.contains('quick-pills-clear'));

      await container
          .read(settingsPagesProvider)
          .act(
            settingsQuickPillsPageId,
            'quick-pill:web',
            const SettingsValue.flag(true),
          );
      await pumpEventQueue();
      check(ids(seen.last)).contains('quick-pills-clear');
    });

    test('a change still waiting when another account takes over is '
        'dropped', () async {
      final container = containerWith();
      final pages = container.read(settingsPagesProvider);
      // The second waits its turn behind the first.
      final first = pages.act(
        settingsChatsPageId,
        'send-on-enter',
        const SettingsValue.flag(true),
      );
      final second = pages.act(
        settingsChatsPageId,
        'temporary-chat-default',
        const SettingsValue.flag(true),
      );
      container.read(_account.notifier).becomes('user-2');
      await (first, second).wait;

      final settings = container.read(appSettingsProvider);
      check(settings.sendOnEnter).isFalse();
      check(settings.temporaryChatByDefault).isFalse();

      // The new account's own changes are made.
      await pages.act(
        settingsChatsPageId,
        'send-on-enter',
        const SettingsValue.flag(true),
      );
      check(container.read(appSettingsProvider).sendOnEnter).isTrue();
    });
  });

  group('a kind the client cannot draw', () {
    final strings = CoreStrings.of('en');
    SettingsRow row(SettingsRowKind kind, {bool disabled = false}) =>
        SettingsRow(
          id: 'sample',
          title: 'Sample',
          subtitle: 'What it is for',
          symbol: SettingsSymbol.sparkles,
          kind: kind,
          value: const SettingsValue.text('held'),
          disabled: disabled,
        );
    SettingsRow drawn(SettingsRow row, Set<SettingsRowKind> kinds) =>
        settingsRowFor(
          row,
          SettingsClient(platform: SettingsPlatform.ios, kinds: kinds),
          strings,
        );

    // The kind a row falls to, for a client that draws [draws]; null when
    // nothing simpler holds its value.
    const k = SettingsRowKind.values;
    final cases = <(SettingsRowKind, Set<SettingsRowKind>, SettingsRowKind?)>[
      // Drawn as it is.
      for (final kind in k) (kind, {...k}, kind),
      // The floor needs no listing.
      (SettingsRowKind.navigation, {}, SettingsRowKind.navigation),
      (SettingsRowKind.info, {}, SettingsRowKind.info),
      // One step down.
      (
        SettingsRowKind.multilineTextField,
        {SettingsRowKind.textField},
        SettingsRowKind.textField,
      ),
      (
        SettingsRowKind.searchablePicker,
        {SettingsRowKind.dropdown},
        SettingsRowKind.dropdown,
      ),
      (
        SettingsRowKind.dropdown,
        {SettingsRowKind.segment},
        SettingsRowKind.segment,
      ),
      (
        SettingsRowKind.segment,
        {SettingsRowKind.dropdown},
        SettingsRowKind.dropdown,
      ),
      (
        SettingsRowKind.appearanceTiles,
        {SettingsRowKind.segment},
        SettingsRowKind.segment,
      ),
      (
        SettingsRowKind.diffLine,
        {SettingsRowKind.readOnlyText},
        SettingsRowKind.readOnlyText,
      ),
      (
        SettingsRowKind.code,
        {SettingsRowKind.multilineTextField},
        SettingsRowKind.multilineTextField,
      ),
      // Further down, past a kind the client lacks too.
      (
        SettingsRowKind.searchablePicker,
        {SettingsRowKind.segment},
        SettingsRowKind.segment,
      ),
      (
        SettingsRowKind.appearanceTiles,
        {SettingsRowKind.dropdown},
        SettingsRowKind.dropdown,
      ),
      (
        SettingsRowKind.code,
        {SettingsRowKind.textField},
        SettingsRowKind.textField,
      ),
      // Read-only text always reaches the floor.
      (SettingsRowKind.readOnlyText, {}, SettingsRowKind.info),
      (SettingsRowKind.diffLine, {}, SettingsRowKind.info),
      // Nothing simpler holds these.
      for (final kind in [
        SettingsRowKind.toggle,
        SettingsRowKind.slider,
        SettingsRowKind.date,
        SettingsRowKind.time,
        SettingsRowKind.textField,
        SettingsRowKind.secureTextField,
        SettingsRowKind.multilineTextField,
        SettingsRowKind.code,
        SettingsRowKind.dropdown,
        SettingsRowKind.segment,
        SettingsRowKind.searchablePicker,
        SettingsRowKind.appearanceTiles,
      ])
        (kind, {}, null),
      // A secret is not shown in a plain field, whatever else is drawn.
      (
        SettingsRowKind.secureTextField,
        {...k}..remove(SettingsRowKind.secureTextField),
        null,
      ),
    ];
    test('falls to the nearest kind it draws, or says it is not available', () {
      for (final (kind, draws, expected) in cases) {
        final result = drawn(row(kind), draws);
        final because = '$kind for a client drawing $draws';
        if (expected != null) {
          // A comparison's value says which side its line is on and is
          // dropped; text that only reads is its value, which the floor's
          // row shows as its subtitle.
          final from = row(kind);
          final as = kind == expected
              ? from
              : kind == SettingsRowKind.diffLine
              ? from.copyWith(kind: expected, value: null)
              : expected == SettingsRowKind.info
              ? from.copyWith(kind: expected, subtitle: 'held', value: null)
              : from.copyWith(kind: expected);
          check(because: because, result).equals(as);
        } else {
          check(because: because, result).equals(
            SettingsRow(
              id: 'sample',
              title: 'Sample',
              subtitle: strings.settingsRowNotAvailable,
              symbol: SettingsSymbol.sparkles,
              kind: SettingsRowKind.info,
            ),
          );
        }
      }
    });

    test('code that only reads becomes text that only reads', () {
      check(
        drawn(row(SettingsRowKind.code, disabled: true), {
          SettingsRowKind.multilineTextField,
          SettingsRowKind.readOnlyText,
        }).kind,
      ).equals(SettingsRowKind.readOnlyText);
      check(
          drawn(row(SettingsRowKind.code, disabled: true), {
            SettingsRowKind.multilineTextField,
          }),
        )
        ..has((row) => row.kind, 'kind').equals(SettingsRowKind.info)
        ..has((row) => row.subtitle, 'subtitle').equals('held')
        ..has((row) => row.value, 'value').isNull();
    });

    test('a page is answered with the rows its client can draw', () async {
      final container = containerWith();
      await container.read(modelsProvider.future);
      await container.read(toolsListProvider.future);
      final page = container.read(
        settingsPageProvider(
          _page(
            settingsChatsPageId,
            const SettingsClient(
              platform: SettingsPlatform.android,
              kinds: {SettingsRowKind.dropdown},
            ),
          ),
        ),
      )!;
      final rows = {
        for (final section in page.sections)
          for (final row in section.rows) row.id: row,
      };
      // The choice keeps its value and its options under another kind.
      check(rows['android-assistant-trigger']!.kind)
          .equals(SettingsRowKind.dropdown);
      check(rows['android-assistant-trigger']!.options).length.equals(3);
      // A switch has no stand-in: its title, and why it is not drawn.
      check(rows['send-on-enter']!)
        ..has((row) => row.kind, 'kind').equals(SettingsRowKind.info)
        ..has((row) => row.title, 'title').equals(strings.sendOnEnter)
        ..has(
          (row) => row.subtitle,
          'subtitle',
        ).equals(strings.settingsRowNotAvailable);
      check(rows['default-model']!.kind).equals(SettingsRowKind.navigation);
    });
  });
}
