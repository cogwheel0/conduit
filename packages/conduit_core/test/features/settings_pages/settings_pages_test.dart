import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart';
import 'package:conduit_core/features/settings_pages/settings_row_fallback.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/settings_service.dart';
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

  ProviderContainer containerWith({
    AppSettings settings = const AppSettings(),
    List<Future<List<Model>>>? models,
    ToolsList Function()? tools,
    bool openWebUi = true,
  }) {
    final answers = models ?? [Future.value(const <Model>[])];
    final container = ProviderContainer(
      // A failure is final at once: no retry waits on a timer.
      retry: (_, _) => null,
      overrides: [
        appSettingsProvider.overrideWith(() => _Settings(settings)),
        modelsProvider.overrideWith(() => _Models(answers)),
        toolsListProvider.overrideWith(
          tools ?? () => _Tools(() => toolReads++),
        ),
        selectedModelProvider.overrideWith(_Selected.new),
        openWebUiAccountAvailableProvider.overrideWithValue(openWebUi),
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

    container.read(_account.notifier).becomes('user-2');
    check(titles()).not((it) => it.contains('Weather'));

    next.complete(const [Tool(id: 'tides', name: 'Tides')]);
    await container.read(toolsListProvider.future);
    check(titles())
      ..contains('Tides')
      ..not((it) => it.contains('Weather'));
  });

  test('a page the core does not describe is null', () {
    final container = containerWith();
    for (final id in ['default-model', 'advanced-prompt-overrides', 'nope']) {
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
          symbol: 'star',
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
        final movesWords =
            kind != expected &&
            (kind == SettingsRowKind.diffLine ||
                expected == SettingsRowKind.info);
        if (expected != null && movesWords) {
          // Where its words go is the next test's.
          check(because: because, result.kind).equals(expected);
        } else if (expected != null) {
          check(
            because: because,
            result,
          ).equals(row(kind).copyWith(kind: expected));
        } else {
          check(because: because, result).equals(
            SettingsRow(
              id: 'sample',
              title: 'Sample',
              subtitle: strings.settingsRowNotAvailable,
              symbol: 'star',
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
        }).kind,
      ).equals(SettingsRowKind.info);
    });

    test('text that only reads keeps its words under a simpler kind', () {
      // A row that only reads holds its words as its value, and the
      // floor's row shows a title and a subtitle.
      for (final from in [SettingsRowKind.readOnlyText, SettingsRowKind.code]) {
        check(drawn(row(from, disabled: true), {}))
          ..has((row) => row.kind, 'kind').equals(SettingsRowKind.info)
          ..has((row) => row.subtitle, 'subtitle').equals('held')
          ..has((row) => row.value, 'value').isNull();
      }
      // A comparison's line is its title, and its value says which side
      // it is on: a kind that shows a value would show that word.
      check(
          drawn(row(SettingsRowKind.diffLine), {SettingsRowKind.readOnlyText}),
        )
        ..has((row) => row.kind, 'kind').equals(SettingsRowKind.readOnlyText)
        ..has((row) => row.subtitle, 'subtitle').equals('What it is for')
        ..has((row) => row.value, 'value').isNull();
      check(drawn(row(SettingsRowKind.diffLine), {}))
        ..has((row) => row.kind, 'kind').equals(SettingsRowKind.info)
        ..has((row) => row.subtitle, 'subtitle').equals('What it is for');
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
