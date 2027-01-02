import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/settings_pages/chat_model_settings_pages.dart';
import 'package:conduit_core/features/settings_pages/settings_page_parts.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _s = CoreStrings.of('en');

const _models = [
  Model(id: 'sample/writer', name: 'Writer'),
  Model(id: 'reader', name: 'Reader'),
];

const _server = ServerConfig(
  id: 'server-1',
  name: 'Home server',
  url: 'https://owui.example',
);

List<List<String>> _ids(SettingsPage page) => [
  for (final section in page.sections) [for (final row in section.rows) row.id],
];

SettingsRow _only(SettingsPage page) => page.sections.single.rows.single;

final class _Settings extends AppSettingsNotifier {
  _Settings(this._initial);
  final AppSettings _initial;

  @override
  AppSettings build() => _initial;
}

/// The models, as the test lets them arrive: each read takes the next
/// answer, and the last one again after that.
final class _Models extends Models {
  _Models(this._answers, this._refreshed);
  final List<Future<List<Model>>> _answers;
  final void Function() _refreshed;

  @override
  Future<List<Model>> build() =>
      _answers.length > 1 ? _answers.removeAt(0) : _answers.single;

  @override
  Future<void> refresh() async => _refreshed();
}

/// Each account's models, as the test lets them arrive.
final class _AccountModels extends Models {
  _AccountModels(this._answers);
  final Map<String?, Future<List<Model>>> _answers;

  @override
  Future<List<Model>> build() => _answers[ref.watch(_account)]!;
}

/// A server that keeps model records, which the test may hold back.
final class _Api extends ApiService {
  _Api(WorkerManager workerManager, this.records)
    : super(serverConfig: _server, workerManager: workerManager);

  final Map<String, Map<String, dynamic>> records;
  final saved = <(String, String?)>[];
  Completer<void>? reading;
  var reads = 0;

  /// Whether a read fails, as one with a sign-in that has run out does.
  var failing = false;

  /// When set, each read waits on a completer of its own, added here.
  List<Completer<void>>? heldReads;
  Completer<void>? updating;

  /// Whether an update fails.
  var updateFails = false;

  @override
  Future<Map<String, dynamic>?> getModelRecord(String modelId) async {
    reads++;
    // What the server holds when the read reaches it.
    final record = switch (records[modelId]) {
      null => null,
      final record => {...record},
    };
    final failed = failing;
    await reading?.future;
    if (heldReads case final held?) {
      final read = Completer<void>();
      held.add(read);
      await read.future;
    }
    if (failed) throw StateError('unreachable');
    return record;
  }

  @override
  Future<Map<String, dynamic>?> getModelDetails(String modelId) async {
    try {
      return await getModelRecord(modelId);
    } on StateError {
      return null;
    }
  }

  @override
  Future<Map<String, dynamic>?> updateModelSystemPrompt(
    String modelId,
    String? systemPrompt,
  ) async {
    saved.add((modelId, systemPrompt));
    await updating?.future;
    if (updateFails) throw StateError('refused');
    final kept = systemPrompt?.trim() ?? '';
    final record = records[modelId] = {
      ...records[modelId]!,
      'params': {if (kept.isNotEmpty) 'system': kept},
    };
    // Open WebUI answers an update with the model alone, not what the
    // account may do with it.
    return {...record}..remove('write_access');
  }
}

final class _Storage implements OptimizedStorageService {
  var defaultsCleared = 0;

  @override
  Future<void> saveLocalDefaultModel(Model? model) async {
    if (model == null) defaultsCleared++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

final class _NoTools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [];
}

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    mode: HermesBackendMode.desktopGateway,
    baseUrl: 'https://hermes.example.test',
    desktopProfile: 'default',
  );
}

final _api = NotifierProvider<_ApiInUse, ApiService?>(_ApiInUse.new);

final class _ApiInUse extends Notifier<ApiService?> {
  @override
  ApiService? build() => null;
  void becomes(ApiService? api) => state = api;
}

final _account = NotifierProvider<_Account, String?>(_Account.new);

final class _Account extends Notifier<String?> {
  @override
  String? build() => 'user-1';
  void becomes(String? id) => state = id;
}

const _client = SettingsClient(
  platform: SettingsPlatform.ios,
  kinds: {...SettingsRowKind.values},
);

SettingsPageRequest _page(String id) =>
    SettingsPageRequest(pageId: id, client: _client);

/// A ref to act through, as the core's own callers do.
final _ref = Provider<Ref>((ref) => ref);

void main() {
  group('Default Model', () {
    test('waits for the models, and says when they cannot be read', () {
      final loading = buildDefaultModelPage(
        _s,
        settings: const AppSettings(),
        load: SettingsLoad.loading,
        openWebUiAccount: true,
      );
      check(_ids(loading)).deepEquals([
        ['default-model-loading'],
      ]);
      check(loading.sections.single.footer).equals(_s.autoSelectDescription);

      final failed = buildDefaultModelPage(
        _s,
        settings: const AppSettings(),
        load: SettingsLoad.failed,
        openWebUiAccount: true,
      );
      check(_only(failed))
        ..has((row) => row.id, 'id').equals('default-model-error')
        ..has((row) => row.title, 'title').equals(_s.failedToLoadModels);
      check(failed.sections.single.footer).isNull();
    });

    test('offers the server\'s choice, then every model, and shows which is '
        'chosen', () {
      SettingsRow row(String? chosen) => _only(
        buildDefaultModelPage(
          _s,
          settings: AppSettings(defaultModel: chosen),
          load: SettingsLoad.ready,
          openWebUiAccount: true,
          models: _models,
        ),
      );
      check(row(null))
        ..has((row) => row.id, 'id').equals('default-model')
        ..has((row) => row.kind, 'kind').equals(SettingsRowKind.dropdown)
        ..has(
          (row) => row.value,
          'value',
        ).equals(const SettingsValue.text('server-choice'));
      check([for (final option in row(null).options) (option.id, option.label)])
          .deepEquals([
            ('server-choice', _s.autoSelect),
            ('model:sample/writer', 'Writer'),
            ('model:reader', 'Reader'),
          ]);
      check(row('reader').value)
          .equals(const SettingsValue.text('model:reader'));
      // A model that isn't there now stays the saved choice, under no id.
      check(row('retired').value)
          .equals(const SettingsValue.text('model:retired'));
      check(
        row('retired').options
            .singleWhere((o) => o.id == 'model:retired')
            .label,
      ).equals(_s.directConnectionUnavailableLabel);
      check(row('reader').options).length.equals(3);
      // Not even a model named as the server's choice is taken for it.
      check(row('server-choice').value)
          .equals(const SettingsValue.text('model:server-choice'));
    });

    test('speaks of no server without an Open WebUI account', () {
      for (final load in [SettingsLoad.loading, SettingsLoad.ready]) {
        final page = buildDefaultModelPage(
          _s,
          settings: const AppSettings(),
          load: load,
          openWebUiAccount: false,
          models: _models,
        );
        check(page.sections.single.footer).isNull();
        check(_only(page).subtitle)
            .not((it) => it.equals(_s.autoSelectDescription));
        if (load == SettingsLoad.ready) {
          check(_only(page).options.first.label)
              .equals(_s.ollamaThinkingAutomatic);
        }
      }
    });
  });

  test('Default Image Generation Model is a field for the id, with the '
      'question asked before typed text is dropped', () {
    SettingsPage page(String? saved) => buildImageGenerationModelPage(
      _s,
      AppSettings(openRouterImageGenerationModel: saved),
    );
    check(_only(page(null)))
      ..has((row) => row.id, 'id').equals('default-image-generation-model')
      ..has((row) => row.kind, 'kind').equals(SettingsRowKind.textField)
      ..has((row) => row.value, 'value').equals(const SettingsValue.text(''))
      ..has(
        (row) => row.placeholder,
        'placeholder',
      ).equals('openai/gpt-5.4-image-2');
    check(_only(page('studio/canvas')).value)
        .equals(const SettingsValue.text('studio/canvas'));
    check(page(null).sections.single.footer)
        .equals(_s.defaultImageGenerationModelDescription);
    check(page(null).discardPrompt).isNotNull()
      ..has((it) => it.title, 'title').equals(_s.workspaceEditorDiscardTitle)
      ..has(
        (it) => it.keepLabel,
        'keepLabel',
      ).equals(_s.workspaceEditorKeepEditing);
  });

  test('Prompt Overrides lists every model, each leading to its own page', () {
    SettingsPage page(SettingsLoad load, [List<Model> models = const []]) =>
        buildPromptOverridesPage(_s, load: load, models: models);

    final cases = <(SettingsPage, List<String>, String?)>[
      (
        page(SettingsLoad.loading),
        ['advanced-prompt-overrides-loading'],
        _s.advancedPromptOverridesDescription,
      ),
      (page(SettingsLoad.failed), ['advanced-prompt-overrides-error'], null),
      (
        page(SettingsLoad.ready),
        ['advanced-prompt-empty'],
        _s.noAccessibleModelsFound,
      ),
      (
        page(SettingsLoad.ready, _models),
        // The id is encoded, so one with a slash is still one page.
        ['model-prompt:sample%2Fwriter', 'model-prompt:reader'],
        _s.accessibleModelsCount(2),
      ),
    ];
    for (final (page, rows, footer) in cases) {
      check(_ids(page)).deepEquals([rows]);
      check(page.sections.single.footer).equals(footer);
    }
    check(_only(page(SettingsLoad.failed)).title).equals(_s.unableToLoadModels);
    final listed = page(SettingsLoad.ready, _models).sections.single.rows;
    check([for (final row in listed) row.title])
        .deepEquals(['Writer', 'Reader']);
    check([for (final row in listed) row.opens])
        .deepEquals(['model-prompt:sample%2Fwriter', 'model-prompt:reader']);
  });

  test('a model\'s page is a field, the prompt to read, or why there is '
      'neither', () {
    SettingsPage page(SettingsLoad load, [ModelOwnPrompt? prompt]) =>
        buildModelPromptPage(
          _s,
          modelId: 'sample/writer',
          modelName: 'Writer',
          load: load,
          prompt: prompt,
        );
    const none = (editable: false, writable: false, prompt: '');
    ModelOwnPrompt held(String prompt, {required bool writable}) =>
        (editable: true, writable: writable, prompt: prompt);

    // The row, its title, what it shows, and the group's footer.
    final cases =
        <(SettingsPage, String, SettingsRowKind, String, String?, String?)>[
          (
            page(SettingsLoad.loading),
            'model-prompt-loading:sample%2Fwriter',
            SettingsRowKind.info,
            _s.loadingShort,
            null,
            null,
          ),
          // No server to ask, or one that failed.
          (
            page(SettingsLoad.ready),
            'model-prompt-error:sample%2Fwriter',
            SettingsRowKind.info,
            _s.unableToLoadModels,
            null,
            null,
          ),
          (
            page(SettingsLoad.failed, held('x', writable: true)),
            'model-prompt-error:sample%2Fwriter',
            SettingsRowKind.info,
            _s.unableToLoadModels,
            null,
            null,
          ),
          (
            page(SettingsLoad.ready, none),
            'model-prompt-error:sample%2Fwriter',
            SettingsRowKind.info,
            _s.modelNoEditableServerRecord,
            null,
            null,
          ),
          (
            page(SettingsLoad.ready, held('Be brief.', writable: true)),
            'model-system-prompt:sample%2Fwriter',
            SettingsRowKind.multilineTextField,
            _s.enterSystemPrompt,
            'Be brief.',
            _s.modelSystemPromptEditorDescription,
          ),
          (
            page(SettingsLoad.ready, held('Be brief.', writable: false)),
            'model-prompt-readonly:sample%2Fwriter',
            SettingsRowKind.info,
            _s.modelNoWriteAccessDescription,
            'Be brief.',
            _s.modelSystemPromptEditorDescription,
          ),
          (
            page(SettingsLoad.ready, held('', writable: false)),
            'model-prompt-readonly:sample%2Fwriter',
            SettingsRowKind.info,
            _s.modelNoWriteAccessDescription,
            '—',
            _s.modelSystemPromptEditorDescription,
          ),
        ];
    for (final (page, id, kind, title, shown, footer) in cases) {
      final row = _only(page);
      check(because: id, row)
        ..has((row) => row.id, 'id').equals(id)
        ..has((row) => row.kind, 'kind').equals(kind)
        ..has((row) => row.title, 'title').equals(title);
      // A field holds the prompt as its value; a row that only reads shows
      // it under its title.
      check(because: id, switch (row.value) {
        SettingsText(:final text) => text,
        _ => row.subtitle,
      }).equals(shown);
      check(because: id, page.sections.single.footer).equals(footer);
      check(page.id).equals('model-prompt:sample%2Fwriter');
      check(page.title).equals(_s.modelSystemPromptTitle('Writer'));
      check(page.discardPrompt).isNotNull();
    }
  });

  group('over the providers', () {
    late WorkerManager workerManager;
    late _Storage storage;
    var defaultResolved = 0;
    var modelsRefreshed = 0;

    setUp(() {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      workerManager = WorkerManager();
      addTearDown(workerManager.dispose);
      storage = _Storage();
      defaultResolved = 0;
      modelsRefreshed = 0;
    });

    _Api server(Map<String, Map<String, dynamic>> records) {
      final api = _Api(workerManager, records);
      addTearDown(api.dispose);
      return api;
    }

    ProviderContainer containerWith({
      AppSettings settings = const AppSettings(),
      List<Future<List<Model>>>? models,
      Models Function()? accountModels,
      ApiService? api,
      List<Override> more = const [],
    }) {
      final answers = models ?? [Future.value(_models)];
      final container = ProviderContainer(
        // A failure is final at once: no retry waits on a timer.
        retry: (_, _) => null,
        overrides: [
          appSettingsProvider.overrideWith(() => _Settings(settings)),
          modelsProvider.overrideWith(
            accountModels ?? () => _Models(answers, () => modelsRefreshed++),
          ),
          apiServiceProvider.overrideWith((ref) => ref.watch(_api)),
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
          optimizedStorageServiceProvider.overrideWithValue(storage),
          reviewerModeProvider.overrideWithValue(false),
          defaultModelProvider.overrideWith((ref) async {
            defaultResolved++;
            return null;
          }),
          appLanguageTagProvider.overrideWithValue('en'),
          systemLanguageTagsProvider.overrideWithValue(const ['en-US']),
          ...more,
        ],
      );
      addTearDown(container.dispose);
      container.read(_api.notifier).becomes(api);
      return container;
    }

    List<SettingsPage?> follow(ProviderContainer container, String pageId) {
      final seen = <SettingsPage?>[];
      container.listen(
        settingsPageProvider(_page(pageId)),
        (_, next) => seen.add(next),
        fireImmediately: true,
      );
      return seen;
    }

    Future<void> act(
      ProviderContainer container,
      String pageId,
      String rowId,
      SettingsValue? value,
    ) => container.read(settingsPagesProvider).act(pageId, rowId, value);

    for (final account in [false, true]) {
      test('a default whose connection is on is not said to be gone before its '
          'list is read, ${account ? 'with' : 'without'} an account', () async {
        final listed = Completer<List<Model>>();
        final chosen = hermesDesktopModel(
          modelId: 'harbour-large',
          name: 'Harbour Large',
          provider: 'harbour',
        ).id;
        final container = containerWith(
          settings: AppSettings(defaultModel: chosen),
          api: account ? server({}) : null,
          more: [
            isAuthenticatedProvider2.overrideWithValue(account),
            isAuthLoadingProvider2.overrideWithValue(false),
            toolsListProvider.overrideWith(_NoTools.new),
            hermesConfigProvider.overrideWith(_Hermes.new),
            hermesDesktopModelsProvider.overrideWith((ref) => listed.future),
            foldersAvailableProvider.overrideWithValue(false),
          ],
        );
        final page = follow(container, settingsDefaultModelPageId);
        final chats = follow(container, settingsChatsPageId);
        await pumpEventQueue();
        String? row() =>
            [for (final section in chats.last!.sections) ...section.rows]
                .singleWhere((row) => row.id == settingsDefaultModelPageId)
                .subtitle;
        List<String> labels() => [
          for (final option in _only(page.last!).options) option.label,
        ];

        check(row()).equals(settingsWordToCome);
        check(_only(page.last!))
          ..has(
            (it) => it.value,
            'value',
          ).equals(SettingsValue.text('model:$chosen'))
          ..has((it) => it.options.map((option) => option.id), 'options')
              .contains('model:$chosen');
        check(labels()).deepEquals([
          automaticModelLabel(_s, openWebUiAccount: account),
          settingsWordToCome,
          'Writer',
          'Reader',
        ]);

        listed.complete(const []);
        await pumpEventQueue();
        check(row()).equals(_s.directConnectionUnavailableLabel);
        check(labels()).contains(_s.directConnectionUnavailableLabel);
      });
    }

    test('the pages that list models wait for them, and say when they '
        'cannot be read', () async {
      final first = Completer<List<Model>>();
      final second = Completer<List<Model>>();
      final container = containerWith(models: [first.future, second.future]);
      final picker = follow(container, settingsDefaultModelPageId);
      final prompts = follow(container, settingsPromptOverridesPageId);
      check(_ids(picker.single!)).deepEquals([
        ['default-model-loading'],
      ]);
      check(_ids(prompts.single!)).deepEquals([
        ['advanced-prompt-overrides-loading'],
      ]);

      first.complete(_models);
      await pumpEventQueue();
      check(_only(picker.last!).options).length.equals(3);
      check(prompts.last!.sections.single.rows).length.equals(2);

      container.invalidate(modelsProvider);
      await pumpEventQueue();
      second.completeError(StateError('unreachable'));
      await pumpEventQueue();
      check(_only(picker.last!).id).equals('default-model-error');
      check(_only(prompts.last!).id).equals('advanced-prompt-overrides-error');
    });

    test('a page whose id names no model is not described', () async {
      // One that does is a model's prompt page, by whatever id.
      for (final model in ['m1', 'org/model:7b', 'auto-select']) {
        check(
          because: model,
          isSettingsModelPromptPageId(settingsModelPromptPageId(model)),
        ).isTrue();
      }
      check(isSettingsModelPromptPageId(settingsChatsPageId)).isFalse();
      final container = containerWith();
      final ref = container.read(_ref);
      for (final id in [
        'model-prompt:',
        'model-prompt:%E0%A4%A',
        // Bytes that are not UTF-8.
        'model-prompt:%FF',
        'model-prompt',
      ]) {
        check(because: id, isSettingsModelPromptPageId(id)).isFalse();
        check(
          because: id,
          container.read(settingsPageProvider(_page(id))),
        ).isNull();
        check(
          because: id,
          await actOnChatModelSettingsPage(
            ref,
            id,
            'model-system-prompt:x',
            const SettingsValue.text('x'),
          ),
        ).isFalse();
      }
    });

    test('choosing a default saves it and makes it the model in use', () async {
      final container = containerWith();
      container.read(isManualModelSelectionProvider.notifier).set(true);

      await act(
        container,
        settingsDefaultModelPageId,
        'default-model',
        const SettingsValue.text('model:reader'),
      );
      check(container.read(appSettingsProvider).defaultModel).equals('reader');
      // Not held back by a model picked by hand, and resolved again.
      check(container.read(isManualModelSelectionProvider)).isFalse();
      check(defaultResolved).equals(1);
      check(storage.defaultsCleared).equals(0);

      // Ask again without deleting the offline fallback.
      await act(
        container,
        settingsDefaultModelPageId,
        'default-model',
        const SettingsValue.text('server-choice'),
      );
      check(container.read(appSettingsProvider).defaultModel).isNull();
      check(storage.defaultsCleared).equals(0);
      check(defaultResolved).equals(2);

      // A model is saved by its id, whatever the id is.
      await act(
        container,
        settingsDefaultModelPageId,
        'default-model',
        const SettingsValue.text('model:auto-select'),
      );
      check(container.read(appSettingsProvider).defaultModel)
          .equals('auto-select');
      check(defaultResolved).equals(3);
      await act(
        container,
        settingsDefaultModelPageId,
        'default-model',
        const SettingsValue.text('server-choice'),
      );
      check(defaultResolved).equals(4);

      // Anything that is not a choice changes nothing.
      await act(
        container,
        settingsDefaultModelPageId,
        'default-model',
        const SettingsValue.flag(true),
      );
      await act(
        container,
        settingsDefaultModelPageId,
        'another-row',
        const SettingsValue.text('model:reader'),
      );
      check(container.read(appSettingsProvider).defaultModel).isNull();
      check(defaultResolved).equals(4);

      // Another account taking over while the choice is written keeps its
      // own model, picked by hand or not.
      container.read(isManualModelSelectionProvider.notifier).set(true);
      final choice = act(
        container,
        settingsDefaultModelPageId,
        'default-model',
        const SettingsValue.text('model:reader'),
      );
      // Right behind the change's turn in the queue: the write has begun.
      scheduleMicrotask(
        () => container.read(_account.notifier).becomes('user-2'),
      );
      await choice;
      check(container.read(isManualModelSelectionProvider)).isTrue();
      check(defaultResolved).equals(4);
    });

    test('the image model is saved as typed, and blank is none', () async {
      final container = containerWith();
      final seen = follow(container, settingsImageGenerationModelPageId);
      Future<void> type(String text) async {
        await act(
          container,
          settingsImageGenerationModelPageId,
          'default-image-generation-model',
          SettingsValue.text(text),
        );
        await pumpEventQueue();
      }

      await type('  studio/canvas ');
      check(container.read(appSettingsProvider).openRouterImageGenerationModel)
          .equals('studio/canvas');
      check(_only(seen.last!).value)
          .equals(const SettingsValue.text('studio/canvas'));

      await type('   ');
      check(container.read(appSettingsProvider).openRouterImageGenerationModel)
          .isNull();
      check(_only(seen.last!).value).equals(const SettingsValue.text(''));
    });

    test('a model\'s page waits for its record, then holds what the server '
        'kept after a save', () async {
      final api = server({
        'sample/writer': {
          'id': 'sample/writer',
          'write_access': true,
          'params': {'system': 'Be brief.'},
        },
      })..reading = Completer<void>();
      final container = containerWith(api: api);
      final pageId = settingsModelPromptPageId('sample/writer');
      final seen = follow(container, pageId);
      check(_only(seen.single!).id)
          .equals('model-prompt-loading:sample%2Fwriter');
      await pumpEventQueue();
      // The name the list gives the model, once the list has it.
      check(seen.last!.title).equals(_s.modelSystemPromptTitle('Writer'));

      api.reading!.complete();
      await pumpEventQueue();
      check(_only(seen.last!))
        ..has(
          (row) => row.kind,
          'kind',
        ).equals(SettingsRowKind.multilineTextField)
        ..has(
          (row) => row.value,
          'value',
        ).equals(const SettingsValue.text('Be brief.'));

      // One that fails keeps what was typed in the field, and says so. Retry saves it.
      api.updateFails = true;
      await act(
        container,
        pageId,
        'model-system-prompt:sample%2Fwriter',
        const SettingsValue.text('Be curt.'),
      );
      await pumpEventQueue();
      List<(String, SettingsValue?)> rows() => [
        for (final row in seen.last!.sections.single.rows)
          (row.title, row.value),
      ];
      check(rows()).deepEquals([
        (_s.errorMessage, null),
        (_s.retry, null),
        (_s.enterSystemPrompt, const SettingsValue.text('Be curt.')),
      ]);
      check(seen.last!.edited).isTrue();
      check(
        container.read(modelOwnPromptProvider('sample/writer')).value?.prompt,
      ).equals('Be brief.');
      api
        ..updateFails = false
        ..saved.clear();
      await act(container, pageId, 'model-prompt-retry:sample%2Fwriter', null);
      await pumpEventQueue();
      check(api.saved).deepEquals([('sample/writer', 'Be curt.')]);
      check(_only(seen.last!).value)
          .equals(const SettingsValue.text('Be curt.'));
      api.saved.clear();
      modelsRefreshed = 0;

      // From the moment the save starts, the page holds the text as it will
      // be kept, so what is typed after it is not taken for a change.
      api.updating = Completer<void>();
      final saving = container
          .read(settingsPagesProvider)
          .act(
            pageId,
            'model-system-prompt:sample%2Fwriter',
            const SettingsValue.text('  Be thorough.\n'),
          );
      await pumpEventQueue();
      check(_only(seen.last!).value)
          .equals(const SettingsValue.text('Be thorough.'));
      api.updating!.complete();
      await saving;
      await pumpEventQueue();
      check(api.saved).deepEquals([('sample/writer', '  Be thorough.\n')]);
      // What the update answered, not read again: the field stays though
      // the answer does not say the account may write.
      check(api.reads).equals(1);
      check(_only(seen.last!))
        ..has(
          (row) => row.kind,
          'kind',
        ).equals(SettingsRowKind.multilineTextField)
        ..has(
          (row) => row.value,
          'value',
        ).equals(const SettingsValue.text('Be thorough.'));
      // The model list carries the prompt too.
      check(modelsRefreshed).equals(1);

      // Changed elsewhere, then opened again while this page is still held:
      // read again, with no field to type into until it is.
      api.records['sample/writer']!['params'] = {'system': 'Changed.'};
      seen.clear();
      container.read(settingsPagesProvider).opened(pageId);
      final again = follow(container, pageId);
      check(_only(again.single!).id)
          .equals('model-prompt-loading:sample%2Fwriter');
      await pumpEventQueue();
      check(api.reads).equals(2);
      for (final page in [seen.last!, again.last!]) {
        check(_only(page).value).equals(const SettingsValue.text('Changed.'));
      }

      // A read that fails keeps the record already known.
      api.failing = true;
      container.read(settingsPagesProvider).opened(pageId);
      await pumpEventQueue();
      check(api.reads).equals(3);
      check(_only(again.last!))
        ..has(
          (row) => row.id,
          'id',
        ).equals('model-system-prompt:sample%2Fwriter')
        ..has(
          (row) => row.value,
          'value',
        ).equals(const SettingsValue.text('Changed.'));

      Future<void> openAgain() async {
        container.read(settingsPagesProvider).opened(pageId);
        await pumpEventQueue();
      }

      Future<void> heldAfterAFailedRead(String prompt) async {
        check(_only(again.last!).value).equals(SettingsValue.text(prompt));
        api
          ..heldReads = null
          ..failing = true;
        await openAgain();
        check(_only(again.last!).value).equals(SettingsValue.text(prompt));
      }

      // Two reads that answer out of order: the one asked for last is the
      // page's, and the record kept when a later read fails.
      api
        ..failing = false
        ..heldReads = [];
      api.records['sample/writer']!['params'] = {'system': 'Older.'};
      await openAgain();
      api.records['sample/writer']!['params'] = {'system': 'Newer.'};
      await openAgain();
      final [older, newer] = api.heldReads!;
      newer.complete();
      await pumpEventQueue();
      older.complete();
      await pumpEventQueue();
      await heldAfterAFailedRead('Newer.');

      // Opened again while a save waits for the server: the save is newer
      // than the read, which answers with the prompt from before it.
      api
        ..failing = false
        ..heldReads = []
        ..updating = Completer<void>();
      final save = act(
        container,
        pageId,
        'model-system-prompt:sample%2Fwriter',
        const SettingsValue.text('Saved.'),
      );
      await pumpEventQueue();
      await openAgain();
      api.updating!.complete();
      await save;
      api.heldReads!.single.complete();
      await pumpEventQueue();
      await heldAfterAFailedRead('Saved.');
    });

    test(
      'nothing is saved for a record the page offers no field for',
      () async {
        final api = server({
          'reader': {'id': 'reader', 'write_access': false},
        });
        final container = containerWith(api: api);
        // Read only, no record on the server, a row of another model, and a
        // value that is not text.
        for (final (model, row, value) in <(String, String, SettingsValue)>[
          (
            'reader',
            'model-system-prompt:reader',
            const SettingsValue.text('x'),
          ),
          (
            'sample/writer',
            'model-system-prompt:sample%2Fwriter',
            const SettingsValue.text('x'),
          ),
          (
            'reader',
            'model-system-prompt:other',
            const SettingsValue.text('x'),
          ),
          (
            'reader',
            'model-system-prompt:reader',
            const SettingsValue.flag(true),
          ),
        ]) {
          await act(container, settingsModelPromptPageId(model), row, value);
        }
        check(api.saved).isEmpty();
        check(modelsRefreshed).equals(0);

        // And with no server to ask, the page says so.
        container.read(_api.notifier).becomes(null);
        final seen = follow(container, settingsModelPromptPageId('reader'));
        await pumpEventQueue();
        check(_only(seen.last!).title).equals(_s.unableToLoadModels);
      },
    );

    test('a save that fails leaves a newer read of the prompt alone', () async {
      final api = server({
        'sample/writer': {
          'id': 'sample/writer',
          'write_access': true,
          'params': {'system': 'Be brief.'},
        },
      });
      final container = containerWith(api: api);
      final pageId = settingsModelPromptPageId('sample/writer');
      follow(container, pageId);
      await pumpEventQueue();

      api
        ..updating = Completer<void>()
        ..updateFails = true;
      final saving = container
          .read(settingsPagesProvider)
          .act(
            pageId,
            'model-system-prompt:sample%2Fwriter',
            const SettingsValue.text('Be curt.'),
          );
      await pumpEventQueue();
      // Changed elsewhere meanwhile, and read again as the page reopens.
      api.records['sample/writer']!['params'] = {'system': 'Changed.'};
      container.read(settingsPagesProvider).opened(pageId);
      await pumpEventQueue();
      check(
        container.read(modelOwnPromptProvider('sample/writer')).value?.prompt,
      ).equals('Changed.');

      api.updating!.complete();
      await saving;
      await pumpEventQueue();
      check(
        container.read(modelOwnPromptProvider('sample/writer')).value?.prompt,
      ).equals('Changed.');
    });

    test('a save that fails puts back the prompt when a read meanwhile '
        'failed too', () async {
      final api = server({
        'sample/writer': {
          'id': 'sample/writer',
          'write_access': true,
          'params': {'system': 'Be brief.'},
        },
      });
      final container = containerWith(api: api);
      final pageId = settingsModelPromptPageId('sample/writer');
      follow(container, pageId);
      await pumpEventQueue();

      api
        ..updating = Completer<void>()
        ..updateFails = true;
      final saving = container
          .read(settingsPagesProvider)
          .act(
            pageId,
            'model-system-prompt:sample%2Fwriter',
            const SettingsValue.text('Be curt.'),
          );
      await pumpEventQueue();
      // The page reopens while the server cannot be reached: the read keeps
      // what is held, which is the text still being saved.
      api.failing = true;
      container.read(settingsPagesProvider).opened(pageId);
      await pumpEventQueue();

      api.updating!.complete();
      await saving;
      await pumpEventQueue();
      check(
        container.read(modelOwnPromptProvider('sample/writer')).value?.prompt,
      ).equals('Be brief.');
    });

    test('a read still on its way when a save fails is shown when it '
        'answers', () async {
      final api = server({
        'sample/writer': {
          'id': 'sample/writer',
          'write_access': true,
          'params': {'system': 'Be brief.'},
        },
      });
      final container = containerWith(api: api);
      final pageId = settingsModelPromptPageId('sample/writer');
      follow(container, pageId);
      await pumpEventQueue();

      api
        ..updating = Completer<void>()
        ..updateFails = true;
      final saving = container
          .read(settingsPagesProvider)
          .act(
            pageId,
            'model-system-prompt:sample%2Fwriter',
            const SettingsValue.text('Be curt.'),
          );
      await pumpEventQueue();
      // Changed elsewhere, and the page reopens: its read is still waiting
      // when the save fails.
      api.records['sample/writer']!['params'] = {'system': 'Changed.'};
      final reads = api.heldReads = [];
      container.read(settingsPagesProvider).opened(pageId);
      await pumpEventQueue();

      api.updating!.complete();
      await saving;
      await pumpEventQueue();

      for (final read in reads) {
        read.complete();
      }
      await pumpEventQueue();
      check(
        container.read(modelOwnPromptProvider('sample/writer')).value?.prompt,
      ).equals('Changed.');
    });

    test('of two prompts asked for one after the other, the page has the '
        'last, whatever becomes of the first', () async {
      final api = server({
        'sample/writer': {
          'id': 'sample/writer',
          'write_access': true,
          'params': {'system': 'Be brief.'},
        },
      });
      final container = containerWith(api: api);
      final pageId = settingsModelPromptPageId('sample/writer');
      final seen = follow(container, pageId);
      await pumpEventQueue();
      api
        ..updating = Completer<void>()
        ..updateFails = true;
      Future<void> ask(String text) => act(
        container,
        pageId,
        'model-system-prompt:sample%2Fwriter',
        SettingsValue.text(text),
      );
      final first = ask('Be curt.');
      await pumpEventQueue();
      final second = ask('Be kind.');
      await pumpEventQueue();
      check(_only(seen.last!).value)
          .equals(const SettingsValue.text('Be kind.'));
      seen.clear();
      api.updating!.complete();
      await first;
      api
        ..updating = null
        ..updateFails = false;
      await second;
      await pumpEventQueue();
      for (final page in seen) {
        check(_only(page!).value).equals(const SettingsValue.text('Be kind.'));
      }
      check(api.saved.last).equals(('sample/writer', 'Be kind.'));
    });

    test('a renewed sign-in keeps the field on the page, and the save '
        'goes through it', () async {
      Map<String, Map<String, dynamic>> records() => {
        'reader': {
          'id': 'reader',
          'write_access': true,
          'params': {'system': 'Kept.'},
        },
      };
      final before = server(records());
      // The same account on the same server, with a client built again
      // around its new token.
      final renewed = server(records());
      final container = containerWith(api: before);
      final pageId = settingsModelPromptPageId('reader');
      final seen = follow(container, pageId);
      await container.read(modelOwnPromptProvider('reader').future);
      await pumpEventQueue();
      seen.clear();

      container.read(_api.notifier).becomes(renewed);
      await pumpEventQueue();

      // Text being typed lives in the field: a page that swapped it for a
      // loading row, even for a moment, would drop it.
      check(seen).isEmpty();
      check(renewed.reads).equals(0);

      await act(
        container,
        pageId,
        'model-system-prompt:reader',
        const SettingsValue.text('Typed across the renewal.'),
      );
      check(before.saved).isEmpty();
      check(renewed.saved)
          .deepEquals([('reader', 'Typed across the renewal.')]);
    });

    test('a record that could not be read is asked for again when the '
        'sign-in is renewed', () async {
      final expired = server({});
      final renewed = server({
        'reader': {
          'id': 'reader',
          'write_access': true,
          'params': {'system': 'Kept.'},
        },
      });
      final container = containerWith(api: expired);
      final pageId = settingsModelPromptPageId('reader');
      final seen = follow(container, pageId);
      await container.read(modelOwnPromptProvider('reader').future);
      await pumpEventQueue();
      check(_only(seen.last!).title).equals(_s.modelNoEditableServerRecord);

      // Knowing there was no record is no record to keep: a read that
      // fails after it is a read that failed.
      expired.failing = true;
      container.read(settingsPagesProvider).opened(pageId);
      await pumpEventQueue();
      // Said as a record that could not be read, not as no record.
      check(_only(seen.last!))
        ..has((row) => row.id, 'id').equals('model-prompt-error:reader')
        ..has((row) => row.title, 'title').equals(_s.unableToLoadModels);
      seen.clear();

      container.read(_api.notifier).becomes(renewed);
      await pumpEventQueue();

      check(_only(seen.last!))
        ..has((row) => row.id, 'id').equals('model-system-prompt:reader')
        ..has(
          (row) => row.value,
          'value',
        ).equals(const SettingsValue.text('Kept.'));
      // What it showed stays until the new answer: no loading in between.
      check([for (final page in seen) _only(page!).id])
          .not((it) => it.contains('model-prompt-loading:reader'));
    });

    test('a save that has taken its turn is not made for an account that '
        'takes over before it starts', () async {
      Map<String, Map<String, dynamic>> records(String prompt) => {
        'reader': {
          'id': 'reader',
          'write_access': true,
          'params': {'system': prompt},
        },
      };
      final theirs = server(records('Theirs.'));
      final mine = server(records('Mine.'));
      final container = containerWith(api: theirs);
      final pageId = settingsModelPromptPageId('reader');
      follow(container, pageId);
      await container.read(modelOwnPromptProvider('reader').future);

      final save = act(
        container,
        pageId,
        'model-system-prompt:reader',
        const SettingsValue.text('Sent by the first account.'),
      );
      // Right behind the change's turn in the queue, before anything it
      // waits on can answer.
      scheduleMicrotask(() {
        container.read(_account.notifier).becomes('user-2');
        container.read(_api.notifier).becomes(mine);
      });
      await save;
      await pumpEventQueue();

      check(mine.saved).isEmpty();
      check(theirs.saved).isEmpty();
    });

    test('a prompt that was written is not refused, though another account took '
        'over before the answer', () async {
      Map<String, Map<String, dynamic>> records(String prompt) => {
        'reader': {
          'id': 'reader',
          'write_access': true,
          'params': {'system': prompt},
        },
      };
      final mine = server(records('Before.'));
      final container = containerWith(api: mine);
      final pageId = settingsModelPromptPageId('reader');
      final seen = follow(container, pageId);
      await container.read(modelOwnPromptProvider('reader').future);

      mine.updating = Completer<void>();
      final save = act(
        container,
        pageId,
        'model-system-prompt:reader',
        const SettingsValue.text('Be curt.'),
      );
      await pumpEventQueue();
      container.read(_account.notifier).becomes('user-2');
      container.read(_api.notifier).becomes(server(records('Theirs.')));
      mine.updating!.complete();
      await save;
      check(mine.saved).deepEquals([('reader', 'Be curt.')]);

      container.read(_account.notifier).becomes('user-1');
      container.read(_api.notifier).becomes(mine);
      await pumpEventQueue();
      check([for (final row in seen.last!.sections.single.rows) row.title])
          .deepEquals([_s.enterSystemPrompt]);
    });

    test('a model\'s page is not titled from the last account\'s list while '
        'the next one\'s loads', () async {
      final next = Completer<List<Model>>();
      final container = containerWith(
        api: server({
          'reader': {'id': 'reader', 'write_access': true},
        }),
        accountModels: () => _AccountModels({
          'user-1': Future.value(_models),
          'user-2': next.future,
        }),
      );
      final page = container.listen(
        settingsPageProvider(_page(settingsModelPromptPageId('reader'))),
        (_, _) {},
      );
      await container.read(modelsProvider.future);
      check(page.read()!.title).contains('Reader');

      container.read(_account.notifier).becomes('user-2');
      check(page.read()!.title)
        ..contains('reader')
        ..not((it) => it.contains('Reader'));

      next.complete(const [Model(id: 'reader', name: 'Their Reader')]);
      await container.read(modelsProvider.future);
      check(page.read()!.title).contains('Their Reader');
    });

    test('a record read for one account is not shown to the next, and a '
        'save waiting on it is not made', () async {
      final theirs = server({
        'reader': {
          'id': 'reader',
          'write_access': true,
          'params': {'system': 'Theirs.'},
        },
      })..reading = Completer<void>();
      final mine = server({
        'reader': {
          'id': 'reader',
          'write_access': true,
          'params': {'system': 'Mine.'},
        },
      });
      final container = containerWith(api: theirs);
      final pageId = settingsModelPromptPageId('reader');
      final seen = follow(container, pageId);
      // Asked while the first account's record is still on its way.
      final save = act(
        container,
        pageId,
        'model-system-prompt:reader',
        const SettingsValue.text('Sent by the first account.'),
      );
      await pumpEventQueue();
      check(theirs.reads).isGreaterThan(0);

      container.read(_account.notifier).becomes('user-2');
      container.read(_api.notifier).becomes(mine);
      theirs.reading!.complete();
      await save;
      await pumpEventQueue();

      check(theirs.saved).isEmpty();
      check(mine.saved).isEmpty();
      // Both accounts may write the record, so only whose it is stops the
      // save.
      check(_only(seen.last!))
        ..has((row) => row.id, 'id').equals('model-system-prompt:reader')
        ..has(
          (row) => row.value,
          'value',
        ).equals(const SettingsValue.text('Mine.'));
      check([
        for (final page in seen)
          for (final section in page!.sections)
            for (final row in section.rows) ?row.value,
      ]).not((it) => it.contains(const SettingsValue.text('Theirs.')));
    });
  });
}
