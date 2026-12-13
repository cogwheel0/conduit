import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart'
    as core;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/socket_transport_availability.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/event_bus.dart';
import 'package:conduit_services/src/settings_pages_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Node extends TailscaleController {
  @override
  TailscaleSnapshot build() => const TailscaleSnapshot(initialized: true);

  @override
  Future<void> bootstrap() async {}
}

final _account = NotifierProvider<_Account, String>(_Account.new);

final class _Account extends Notifier<String> {
  @override
  String build() => 'first';
  void switchAccount() => state = 'second';
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();
}

final class _Models extends Models {
  @override
  Future<List<Model>> build() async => const <Model>[];
}

final class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const <Tool>[];
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => null;
}

final _language = NotifierProvider<_Language, String?>(_Language.new);

final class _Language extends Notifier<String?> {
  @override
  String? build() => 'en';
  void choose(String? tag) => state = tag;
}

SettingsPageOpen _open(
  String pageId, {
  List<SettingsRowKind> kinds = SettingsRowKind.values,
}) => SettingsPageOpen(
  pageId: pageId,
  platform: SettingsPlatform.ios,
  kinds: kinds,
);

List<String> _ids(SettingsPage page) => [
  for (final section in page.sections)
    for (final row in section.rows) row.id,
];

void main() {
  late ProviderContainer container;
  late EventBus events;
  late SettingsPagesService service;

  /// The pages [sessionId] is told have changed, from now on.
  List<SettingsPage> attach(String sessionId) {
    final told = <SettingsPage>[];
    events.attach(sessionId, (envelope) {
      check(envelope.event).equals(ConduitEvents.settingsPagesChanged);
      check(envelope.scope).isNull();
      told.add(SettingsPage.fromJson(envelope.payload));
    });
    return told;
  }

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    container = ProviderContainer(
      overrides: [
        hiveBoxesOpenerProvider.overrideWithValue(
          () => throw StateError('unused'),
        ),
        appSettingsProvider.overrideWith(_Settings.new),
        modelsProvider.overrideWith(_Models.new),
        toolsListProvider.overrideWith(_Tools.new),
        selectedModelProvider.overrideWith(_Selected.new),
        openWebUiAccountAvailableProvider.overrideWithValue(true),
        openWebUiDirectConnectionsAvailableProvider.overrideWithValue(true),
        socketTransportOptionsProvider.overrideWithValue(
          const SocketTransportAvailability(
            allowPolling: true,
            allowWebsocketOnly: true,
          ),
        ),
        apiServiceProvider.overrideWithValue(null),
        currentUserProvider2.overrideWith((ref) => null),
        appLanguageTagProvider.overrideWith((ref) => ref.watch(_language)),
        systemLanguageTagsProvider.overrideWithValue(const ['en-US']),
      ],
    );
    addTearDown(container.dispose);
    await container.read(modelsProvider.future);
    await container.read(toolsListProvider.future);
    events = EventBus();
    service = SettingsPagesService(container, events: events);
    addTearDown(service.close);
  });

  Future<void> setQuickPills(List<String> pills) async {
    await container.read(appSettingsProvider.notifier).setQuickPills(pills);
    await pumpEventQueue();
  }

  for (final (page, row, value) in [
    ('privacy', 'temporary-chat-default', const SettingsValue(flag: true)),
    ('data', 'transport-mode', const SettingsValue(text: 'polling')),
    ('appearance', 'theme-palette', const SettingsValue(text: 'claude')),
    ('accessibility', 'animation-speed', const SettingsValue(number: 1.5)),
  ]) {
    test(
      '$page announces once to a capable observer and never to the actor or fallback',
      () async {
        final actor = attach('actor');
        final observer = attach('observer');
        final limited = attach('limited');
        final original = service.open('actor', _open(page));
        service.open('observer', _open(page));
        final fallback = service.open('limited', _open(page, kinds: const []));
        final edit = SettingsPageAct(pageId: page, rowId: row, value: value);
        expect(await service.act('limited', edit), fallback);
        expect(service.open('actor', _open(page)), original);
        final answer = await service.act('actor', edit);
        expect(
          answer.sections
              .expand((s) => s.rows)
              .firstWhere((r) => r.id == row)
              .value,
          value,
        );
        expect(await service.act('actor', edit), answer);
        await container.pump();
        expect(actor, isEmpty);
        expect(observer, [answer]);
        expect(limited, isEmpty);
      },
    );
  }

  test(
    'Appearance retains swatches and selected values when drawn as dropdowns',
    () {
      final page = service.open(
        'phone',
        _open('appearance', kinds: const [SettingsRowKind.dropdown]),
      );
      final scheme = page.sections.first.rows.single;
      expect(scheme.kind, SettingsRowKind.dropdown);
      expect(scheme.options.first.darkSwatches, hasLength(4));
      expect(scheme.value?.text, 'system');
      final palette = page.sections[1].rows.first;
      expect(palette.kind, SettingsRowKind.dropdown);
      expect(palette.options.map((o) => o.id), contains(palette.value?.text));
    },
  );

  test('a change reaches each session that has the page open, whole and '
      'once, and no other', () async {
    final first = attach('first');
    final second = attach('second');
    final elsewhere = attach('elsewhere');

    final opened = service.open('first', _open('quick-pills'));
    check(_ids(opened)).deepEquals(['quick-pill:web', 'quick-pill:image']);
    service.open('second', _open('quick-pills'));
    // Another page, which this change does not touch.
    service.open('elsewhere', _open('message-actions'));
    check(first).isEmpty();

    await setQuickPills(['web']);
    for (final told in [first, second]) {
      check(told).length.equals(1);
      check(
        _ids(told.single),
      ).deepEquals(['quick-pill:web', 'quick-pill:image', 'quick-pills-clear']);
      check(told.single.sections.first.rows.first.value)
          .equals(const SettingsValue(flag: true));
    }
    check(elsewhere).isEmpty();

    // The same again is not a change.
    await setQuickPills(['web']);
    check(first).length.equals(1);
  });

  test('an act answers with the page after it, announced only to the other '
      'sessions that show it', () async {
    final acting = attach('acting');
    final watching = attach('watching');
    service.open('acting', _open('quick-pills'));
    service.open('watching', _open('quick-pills'));

    final after = await service.act(
      'acting',
      const SettingsPageAct(
        pageId: 'quick-pills',
        rowId: 'quick-pill:image',
        value: SettingsValue(flag: true),
      ),
    );
    await pumpEventQueue();
    check(_ids(after)).contains('quick-pills-clear');
    check(acting).isEmpty();
    check(watching).single.equals(after);

    // What comes after from elsewhere reaches the one that acted too.
    await setQuickPills(const []);
    check(acting).single
        .has(_ids, 'rows')
        .deepEquals(['quick-pill:web', 'quick-pill:image']);
  });

  test('a page opened again is drawn for the kinds named last, and so is '
      'the answer to an act still being made', () async {
    final told = attach('phone');
    final plain = service.open(
      'phone',
      _open('quick-pills', kinds: const <SettingsRowKind>[]),
    );
    check(plain.sections.single.rows.first)
      ..has((row) => row.kind, 'kind').equals(SettingsRowKind.info)
      ..has(
        (row) => row.subtitle,
        'subtitle',
      ).equals(CoreStrings.of('en').settingsRowNotAvailable);

    final drawn = service.open('phone', _open('quick-pills'));
    check(drawn.sections.single.rows.first.kind).equals(SettingsRowKind.toggle);

    await setQuickPills(['web']);
    check(told).single
        .has((page) => page.sections.first.rows.first.kind, 'kind')
        .equals(SettingsRowKind.toggle);

    // Asked while the page draws switches, answered after it was opened
    // again drawing none.
    final answer = service.act(
      'phone',
      const SettingsPageAct(
        pageId: 'quick-pills',
        rowId: 'quick-pill:image',
        value: SettingsValue(flag: true),
      ),
    );
    service.open(
      'phone',
      _open('quick-pills', kinds: const <SettingsRowKind>[]),
    );
    check((await answer).sections.first.rows.first.kind)
        .equals(SettingsRowKind.info);
  });

  test('window drafts survive another window opening, not an account change or reopen', () async {
    final host = ProviderContainer(
      overrides: [
        tailscaleControllerProvider.overrideWith(_Node.new),
        apiServiceProvider.overrideWithValue(null),
        appLanguageTagProvider.overrideWithValue(null),
        currentUserProvider2.overrideWith(
          (ref) => User(
            id: ref.watch(_account),
            username: 'sample',
            email: 'sample@example.test',
            role: 'user',
          ),
        ),
      ],
    );
    addTearDown(host.dispose);
    final pages = SettingsPagesService(
      host,
      events: events,
      useWindowLocale: true,
    );
    addTearDown(pages.close);
    final a = attach('a');
    final b = attach('b');
    const id = 'tailscale';
    const row = 'tailscale.hostname';
    String? name(SettingsPage page) => page.sections
        .expand((s) => s.rows)
        .firstWhere((r) => r.id == row)
        .value
        ?.text;
    SettingsPage show(String session) =>
        pages.open(session, _open(id), locale: 'en');
    Future<SettingsPage> type(String session, String value) => pages.act(
      session,
      SettingsPageAct(
        pageId: id,
        rowId: row,
        value: SettingsValue(text: value),
      ),
    );
    final initial = name(show('a'));
    check(name(await type('a', 'maple'))).equals('maple');
    check(name(show('b'))).equals(initial);
    check(name(await type('b', 'cedar'))).equals('cedar');
    await pumpEventQueue();
    check(a).isEmpty();
    check(b).isEmpty();
    host.read(_account.notifier).switchAccount();
    await pumpEventQueue();
    check(name(a.single)).equals(initial);
    check(name(b.single)).equals(initial);
    await type('a', 'pine');
    pages.leave('a', const SettingsPageRef(pageId: id));
    check(name(show('a'))).equals(initial);
  });

  test('a page left, or whose session ended, is told nothing more', () async {
    final left = attach('left');
    final ended = attach('ended');
    service.open('left', _open('quick-pills'));
    service.open('ended', _open('quick-pills'));

    service.leave('left', const SettingsPageRef(pageId: 'quick-pills'));
    service.forgetWindow('ended');
    await setQuickPills(['web']);
    check(left).isEmpty();
    check(ended).isEmpty();

    // And cannot be acted on until it is opened again.
    await check(
      service.act(
        'left',
        const SettingsPageAct(
          pageId: 'quick-pills',
          rowId: 'quick-pills-clear',
        ),
      ),
    ).throws<RpcError>(
      (it) =>
          it.has((e) => e.code, 'code').equals(ConduitErrorCodes.invalidParams),
    );
    check(container.read(appSettingsProvider).quickPills).deepEquals(['web']);
  });

  test('a page the core does not describe is not found, and one it fails '
      'to describe is let go', () async {
    attach('phone');
    // The last names a model by bytes that are not UTF-8.
    for (final id in ['no-such-page', 'model-prompt:%FF']) {
      check(because: id, () => service.open('phone', _open(id)))
          .throws<RpcError>()
          .has((e) => e.code, 'code')
          .equals(ConduitErrorCodes.notFound);
    }

    var described = 0;
    final broken = ProviderContainer(
      // A failure is final at once: no retry waits on a timer.
      retry: (_, _) => null,
      overrides: [
        core.settingsPageProvider.overrideWith((ref, request) {
          described++;
          ref.onDispose(() => described--);
          throw StateError('cannot describe');
        }),
      ],
    );
    addTearDown(broken.dispose);
    final failing = SettingsPagesService(broken, events: events);
    addTearDown(failing.close);
    check(() => failing.open('phone', _open('chats'))).throws<Object>();
    await pumpEventQueue();
    check(described).equals(0);
  });

  test('a language change sends every open page again, in it', () async {
    final told = attach('phone');
    final english = service.open('phone', _open('message-actions'));
    service.open('phone', _open('chats'));

    container.read(_language.notifier).choose('ja');
    await pumpEventQueue();
    final japanese = CoreStrings.of('ja');
    check({for (final page in told) page.id: page.title}).deepEquals({
      'message-actions': japanese.messageActionsTitle,
      'chats': japanese.sidebarChatsTab,
    });
    check(japanese.messageActionsTitle).not((it) => it.equals(english.title));
  });

  test('the protocol names every kind, keyboard, role and platform the core '
      'has', () {
    check(SettingsRowKind.values.map((kind) => kind.name))
        .deepEquals(core.SettingsRowKind.values.map((kind) => kind.name));
    check(SettingsKeyboard.values.map((kind) => kind.name))
        .deepEquals(core.SettingsKeyboard.values.map((kind) => kind.name));
    check(SettingsPasswordRole.values.map((kind) => kind.name))
        .deepEquals(core.SettingsPasswordRole.values.map((kind) => kind.name));
    check(SettingsPlatform.values.map((kind) => kind.name))
        .deepEquals(core.SettingsPlatform.values.map((kind) => kind.name));
  });

  test('a page crosses with everything the core put on it', () {
    const page = core.SettingsPage(
      id: 'sample',
      title: 'Sample',
      confirmId: 'sample-save',
      confirmLabel: 'Done',
      discardPrompt: core.SettingsDiscardPrompt(
        title: 'Discard?',
        message: 'Not saved.',
        discardLabel: 'Discard',
        keepLabel: 'Keep',
      ),
      busy: true,
      edited: true,
      sections: [
        core.SettingsSection(
          title: 'Group',
          footer: 'About the group',
          reorderId: 'sample-reorder',
          rows: [
            core.SettingsRow(
              id: 'sample-row',
              kind: core.SettingsRowKind.searchablePicker,
              title: 'Row',
              subtitle: 'About the row',
              symbol: core.SettingsSymbol.sparkles,
              value: core.SettingsValue.text('one'),
              placeholder: 'Pick',
              options: [
                core.SettingsOption(
                  id: 'one',
                  label: 'One',
                  subtitle: 'The first',
                  symbol: core.SettingsSymbol.circle,
                  enabled: false,
                  destructive: true,
                  filterGroup: 'Numbers',
                  swatches: [1, 2],
                  darkSwatches: [3],
                ),
              ],
              min: 1,
              max: 9,
              divisions: 8,
              keyboard: core.SettingsKeyboard.email,
              passwordRole: core.SettingsPasswordRole.current,
              filterAllLabel: 'All',
              opens: 'sample-child',
              showsDisclosure: true,
              destructive: true,
              accent: true,
              checked: true,
              disabled: true,
              pending: true,
              symbolTint: core.SettingsSymbolTint.positive,
              confirmMessage: 'Sure?',
            ),
            core.SettingsRow(
              id: 'switch',
              title: 'Switch',
              kind: core.SettingsRowKind.toggle,
              value: core.SettingsValue.flag(true),
            ),
            core.SettingsRow(
              id: 'speed',
              title: 'Speed',
              kind: core.SettingsRowKind.slider,
              value: core.SettingsValue.number(1.5),
            ),
          ],
        ),
      ],
    );
    check(settingsPageDto(page).toJson()).deepEquals({
      'id': 'sample',
      'title': 'Sample',
      'sections': [
        {
          'rows': [
            {
              'id': 'sample-row',
              'kind': 'searchablePicker',
              'title': 'Row',
              'subtitle': 'About the row',
              'symbol': 'sparkles',
              'value': {'text': 'one'},
              'placeholder': 'Pick',
              'options': [
                {
                  'id': 'one',
                  'label': 'One',
                  'subtitle': 'The first',
                  'symbol': 'circle',
                  'enabled': false,
                  'destructive': true,
                  'filterGroup': 'Numbers',
                  'swatches': [1, 2],
                  'darkSwatches': [3],
                },
              ],
              'min': 1.0,
              'max': 9.0,
              'divisions': 8,
              'keyboard': 'email',
              'passwordRole': 'current',
              'filterAllLabel': 'All',
              'opens': 'sample-child',
              'showsDisclosure': true,
              'destructive': true,
              'accent': true,
              'checked': true,
              'disabled': true,
              'pending': true,
              'symbolTint': 'positive',
              'confirmMessage': 'Sure?',
            },
            {
              'id': 'switch',
              'kind': 'toggle',
              'title': 'Switch',
              'symbol': 'circle',
              'value': {'flag': true},
              'options': <Object?>[],
              'destructive': false,
              'accent': false,
              'checked': false,
              'disabled': false,
              'pending': false,
            },
            {
              'id': 'speed',
              'kind': 'slider',
              'title': 'Speed',
              'symbol': 'circle',
              'value': {'number': 1.5},
              'options': <Object?>[],
              'destructive': false,
              'accent': false,
              'checked': false,
              'disabled': false,
              'pending': false,
            },
          ],
          'title': 'Group',
          'footer': 'About the group',
          'reorderId': 'sample-reorder',
        },
      ],
      'confirmId': 'sample-save',
      'confirmLabel': 'Done',
      'discardPrompt': {
        'title': 'Discard?',
        'message': 'Not saved.',
        'discardLabel': 'Discard',
        'keepLabel': 'Keep',
      },
      'busy': true,
      'edited': true,
    });
  });
}
