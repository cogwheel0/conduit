/// The model pages Settings › Chats leads to: Default Model, Default Image
/// Generation Model, and Prompt Overrides with the page of each model's own
/// prompt. What each row is, and what it does.
library;

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show restoreDefaultModel;
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/model_system_prompt.dart';

import 'models/settings_page.dart';
import 'settings_page_parts.dart';

const settingsDefaultModelPageId = 'default-model';
const settingsImageGenerationModelPageId = 'default-image-generation-model';
const settingsPromptOverridesPageId = 'advanced-prompt-overrides';

/// The option of Default Model that leaves the choice to the server, or to the
/// app where there is none. A model's option is its id behind
/// [_modelOptionPrefix], so no model, by whatever id, is taken for it.
const _serverChoiceId = 'server-choice';
const _modelOptionPrefix = 'model:';
const _modelPromptPagePrefix = 'model-prompt:';
const _modelPromptRowPrefix = 'model-system-prompt:';
const _modelPromptRetryPrefix = 'model-prompt-retry:';

/// The page of [modelId]'s own prompt, which Prompt Overrides leads to.
String settingsModelPromptPageId(String modelId) =>
    '$_modelPromptPagePrefix${Uri.encodeComponent(modelId)}';

/// Whether [pageId] is a model's prompt page, by whatever way a client
/// reached it.
bool isSettingsModelPromptPageId(String pageId) =>
    _modelOfPromptPage(pageId) != null;

/// The model a model-prompt page's id names; null for any other id.
String? _modelOfPromptPage(String pageId) {
  if (!pageId.startsWith(_modelPromptPagePrefix)) return null;
  try {
    final id = Uri.decodeComponent(
      pageId.substring(_modelPromptPagePrefix.length),
    );
    return id.isEmpty ? null : id;
  } on ArgumentError {
    return null;
  } on FormatException {
    // Bytes that are not UTF-8.
    return null;
  }
}

/// Whether the account in use when this is called is still the one in use:
/// the signed-in user and their server, not the client, which a renewed
/// token builds again.
bool Function() _sameAccountAs(Ref ref) {
  final serverId = ref.read(apiServiceProvider)?.serverConfig.id;
  final userId = ref.read(currentUserProvider2)?.id;
  return () =>
      ref.mounted &&
      ref.read(apiServiceProvider)?.serverConfig.id == serverId &&
      ref.read(currentUserProvider2)?.id == userId;
}

SettingsDiscardPrompt _discardPrompt(CoreStrings strings) =>
    SettingsDiscardPrompt(
      title: strings.workspaceEditorDiscardTitle,
      message: strings.workspaceEditorDiscardMessage,
      discardLabel: strings.workspaceEditorDiscardConfirm,
      keepLabel: strings.workspaceEditorKeepEditing,
    );

/// Settings › Chats › Default Model: the model a new chat starts with, or
/// none of one's own. [load] is where the models stand. While the one chosen is
/// [awaited], it is the choice, as [settingsWordToCome].
SettingsPage buildDefaultModelPage(
  CoreStrings strings, {
  required AppSettings settings,
  required SettingsLoad load,
  required bool openWebUiAccount,
  bool awaited = false,
  List<Model> models = const <Model>[],
}) {
  const id = settingsDefaultModelPageId;
  final description = openWebUiAccount ? strings.autoSelectDescription : null;
  final chosen = settings.defaultModel ?? '';
  final isThere = chosen.isEmpty || models.any((model) => model.id == chosen);
  return switch (load) {
    SettingsLoad.loading => settingsListPage(
      id: id,
      title: strings.defaultModel,
      footer: description,
      rows: [settingsLoadingRow(strings, id)],
    ),
    SettingsLoad.failed => settingsListPage(
      id: id,
      title: strings.defaultModel,
      rows: [settingsErrorRow(id, strings.failedToLoadModels)],
    ),
    SettingsLoad.ready => settingsListPage(
      id: id,
      title: strings.defaultModel,
      footer: description,
      rows: [
        SettingsRow(
          id: id,
          title: strings.defaultModel,
          subtitle: description,
          symbol: SettingsSymbol.wandAndStars,
          kind: SettingsRowKind.dropdown,
          value: SettingsValue.text(
            chosen.isEmpty ? _serverChoiceId : '$_modelOptionPrefix$chosen',
          ),
          options: [
            SettingsOption(
              id: _serverChoiceId,
              label: automaticModelLabel(
                strings,
                openWebUiAccount: openWebUiAccount,
              ),
            ),
            // Not there now, it stays the choice: the iPhone shows the first
            // option as chosen where none is.
            if (!isThere)
              SettingsOption(
                id: '$_modelOptionPrefix$chosen',
                label: awaited
                    ? settingsWordToCome
                    : strings.directConnectionUnavailableLabel,
              ),
            // A model's name is its server's or provider's, shown as written.
            for (final model in models)
              SettingsOption(
                id: '$_modelOptionPrefix${model.id}',
                label: model.name,
              ),
          ],
        ),
      ],
    ),
  };
}

/// Settings › Chats › Default Image Generation Model: the OpenRouter model
/// that draws images, typed as its id; blank leaves it to OpenRouter. It
/// reads only this device's settings.
SettingsPage buildImageGenerationModelPage(
  CoreStrings strings,
  AppSettings settings,
) => settingsListPage(
  id: settingsImageGenerationModelPageId,
  title: strings.defaultImageGenerationModel,
  footer: strings.defaultImageGenerationModelDescription,
  discardPrompt: _discardPrompt(strings),
  rows: [
    SettingsRow(
      id: settingsImageGenerationModelPageId,
      title: strings.defaultImageGenerationModel,
      subtitle: strings.defaultImageGenerationModelDescription,
      symbol: SettingsSymbol.photoOnRectangle,
      kind: SettingsRowKind.textField,
      value: SettingsValue.text(settings.openRouterImageGenerationModel ?? ''),
      // A model id, the same in every language.
      placeholder: 'openai/gpt-5.4-image-2',
    ),
  ],
);

/// Settings › Chats › Prompt Overrides: every listed model, each leading
/// to the page of its own prompt. [load] is where the models stand.
SettingsPage buildPromptOverridesPage(
  CoreStrings strings, {
  required SettingsLoad load,
  List<Model> models = const <Model>[],
}) {
  const id = settingsPromptOverridesPageId;
  return switch (load) {
    SettingsLoad.loading => settingsListPage(
      id: id,
      title: strings.promptOverridesTitle,
      footer: strings.advancedPromptOverridesDescription,
      rows: [settingsLoadingRow(strings, id)],
    ),
    SettingsLoad.failed => settingsListPage(
      id: id,
      title: strings.promptOverridesTitle,
      rows: [settingsErrorRow(id, strings.unableToLoadModels)],
    ),
    SettingsLoad.ready when models.isEmpty => settingsListPage(
      id: id,
      title: strings.promptOverridesTitle,
      footer: strings.noAccessibleModelsFound,
      rows: [
        SettingsRow(
          id: 'advanced-prompt-empty',
          title: strings.noAccessibleModelsFound,
          symbol: SettingsSymbol.exclamationmarkTriangle,
          kind: SettingsRowKind.info,
        ),
      ],
    ),
    SettingsLoad.ready => settingsListPage(
      id: id,
      title: strings.promptOverridesTitle,
      footer: strings.accessibleModelsCount(models.length),
      rows: [
        for (final model in models)
          SettingsRow(
            id: settingsModelPromptPageId(model.id),
            title: model.name,
            symbol: SettingsSymbol.cpu,
            opens: settingsModelPromptPageId(model.id),
          ),
      ],
    ),
  };
}

/// A model's own system prompt, as the account's server keeps it.
///
/// [editable] is whether the server has a record of the model at all: a
/// base model, or one from another backend, has none. [writable] is whether
/// the account may change it.
typedef ModelOwnPrompt = ({bool editable, bool writable, String prompt});

const ModelOwnPrompt _noRecord = (editable: false, writable: false, prompt: '');

/// [modelId]'s own prompt, read from the server of the account in use;
/// null with no server to ask, or a record that could not be read.
///
/// Read again when the account's server or the signed-in user changes, so
/// a record read for one account is never put on a page another opens by
/// the same id; and each time the page is opened. Not when
/// the client is built again for the same account, as a renewed token
/// does, while there is a record: the page would show loading in place of
/// the field, and drop text being typed.
final modelOwnPromptProvider = AsyncNotifierProvider.autoDispose
    .family<ModelOwnPromptNotifier, ModelOwnPrompt?, String>(
      ModelOwnPromptNotifier.new,
    );

final class ModelOwnPromptNotifier extends AsyncNotifier<ModelOwnPrompt?> {
  ModelOwnPromptNotifier(this.modelId);

  final String modelId;

  /// The record last read or saved, and the account (user, server) it is
  /// the record of. A read that fails for that account keeps it.
  ({(String?, String?) owner, ModelOwnPrompt prompt})? _known;

  /// Counts the builds and the saves held, so only the newest writes
  /// [_known]. The notifier outlives its builds, and an older read can
  /// answer after a newer read or a save.
  var _generation = 0;

  /// The generation that last wrote [_known]. A read that fails keeps
  /// [_known] and writes nothing, so it does not count.
  var _knownAt = 0;

  @override
  Future<ModelOwnPrompt?> build() async {
    final generation = ++_generation;
    ref.watch(_modelPromptOpens(modelId));
    final serverId = ref.watch(
      apiServiceProvider.select((api) => api?.serverConfig.id),
    );
    final userId = ref.watch(currentUserProvider2.select((user) => user?.id));
    final api = ref.read(apiServiceProvider);
    if (api == null) return null;
    final owner = (userId, serverId);
    try {
      final record = await api.getModelRecord(modelId);
      final ModelOwnPrompt prompt = record == null
          ? _noRecord
          : (
              editable: true,
              writable: modelRecordWritable(record),
              prompt: modelSystemPromptOf(record) ?? '',
            );
      if (generation == _generation) {
        _known = (owner: owner, prompt: prompt);
        _knownAt = generation;
      } else if (_known case (owner: final known, prompt: final kept)
          when known == owner) {
        // A newer read or a save has answered since this read was asked
        // for: what it left stands.
        return kept;
      }
      return prompt;
    } catch (error) {
      DebugLogger.warning(
        'model-record-unread',
        scope: 'settings/pages',
        data: {'error': error.runtimeType.toString()},
      );
      // Only a record: knowing there was none is nothing to show in place
      // of a read that failed.
      if (_known case (:final owner, :final prompt)
          when owner == (userId, serverId) && prompt.editable) {
        return prompt;
      }
      // A sign-in that has run out fails the same way: there is no field
      // to keep, so a client built again asks again.
      if (ref.mounted) {
        if (!identical(ref.read(apiServiceProvider), api)) {
          ref.invalidateSelf();
        } else {
          ref.listen(apiServiceProvider, (_, _) => ref.invalidateSelf());
        }
      }
      return null;
    }
  }

  /// Holds [prompt] as what the server keeps, for [owner], without reading.
  /// Returns the generation the record is held as.
  int _hold((String?, String?) owner, ModelOwnPrompt prompt) {
    _knownAt = ++_generation;
    _known = (owner: owner, prompt: prompt);
    state = AsyncData(prompt);
    return _generation;
  }

  /// Puts back [prompt] in place of what [generation] held, unless a read
  /// that answered or another save has held something newer since.
  void _restore(
    int generation,
    (String?, String?) owner,
    ModelOwnPrompt prompt,
  ) {
    if (generation != _knownAt) return;
    if (generation == _generation) {
      _hold(owner, prompt);
      return;
    }
    // A read asked for since is still on its way. It stays the newest, so
    // its answer is shown when it comes; until then, and if it fails, the
    // old prompt is.
    _known = (owner: owner, prompt: prompt);
    state = AsyncData(prompt);
  }
}

/// Whose prompt: the user, the server and the model.
typedef ModelPromptOf = (String?, String?, String);

/// The prompt asked for a model last, until the server has it: on its way, or
/// [refused].
typedef UnsavedModelPrompt = ({int number, String text, bool refused});

/// A prompt as it was asked for ([UnsavedModelPrompts.ask]).
typedef AskedModelPrompt = ({ModelPromptOf of, int number, String text});

/// What was typed for each model and is not saved. It outlives the page: a refusal
/// can come once that was left.
final unsavedModelPromptsProvider =
    NotifierProvider<
      UnsavedModelPrompts,
      Map<ModelPromptOf, UnsavedModelPrompt>
    >(UnsavedModelPrompts.new);

final class UnsavedModelPrompts
    extends Notifier<Map<ModelPromptOf, UnsavedModelPrompt>> {
  int _asked = 0;

  @override
  Map<ModelPromptOf, UnsavedModelPrompt> build() => const {};

  AskedModelPrompt ask(ModelPromptOf of, String text) {
    final number = ++_asked;
    state = {...state, of: (number: number, text: text, refused: false)};
    return (of: of, number: number, text: text);
  }

  /// [asked] was answered. Where something newer was asked since, that one says how
  /// it ended.
  void answered(AskedModelPrompt asked, {required bool kept}) {
    final unsaved = state[asked.of];
    if (unsaved == null || unsaved.number != asked.number) return;
    state = {
      for (final MapEntry(:key, :value) in state.entries)
        if (key != asked.of) key: value,
      if (!kept)
        asked.of: (number: asked.number, text: asked.text, refused: true),
    };
  }

  void _drop(ModelPromptOf of) => state = {
    for (final MapEntry(:key, :value) in state.entries)
      if (key != of) key: value,
  };
}

ModelPromptOf _promptOf(Ref ref, String modelId) => (
  ref.read(currentUserProvider2)?.id,
  ref.read(apiServiceProvider)?.serverConfig.id,
  modelId,
);

/// What the row [rowId] of the page [pageId] asks to be saved as a model's prompt:
/// the text committed, or again the one that was refused. Shown from now on, before
/// its turn comes. Null for any other row.
AskedModelPrompt? askedModelPrompt(
  Ref ref,
  String pageId,
  String rowId,
  SettingsValue? value,
) {
  final modelId = _modelOfPromptPage(pageId);
  if (modelId == null) return null;
  final of = _promptOf(ref, modelId);
  final encoded = Uri.encodeComponent(modelId);
  final text = switch (value) {
    SettingsText(:final text) when rowId == '$_modelPromptRowPrefix$encoded' =>
      text,
    _ when rowId == '$_modelPromptRetryPrefix$encoded' =>
      ref.read(unsavedModelPromptsProvider)[of]?.text,
    _ => null,
  };
  return text == null || of.$2 == null
      ? null
      : ref.read(unsavedModelPromptsProvider.notifier).ask(of, text);
}

/// The name [models] give the model [modelId], while they are the account's and have
/// it.
String? _nameOf(AsyncValue<List<Model>> models, String modelId) =>
    settingsLoadOf(models) == SettingsLoad.ready
    ? models.value?.where((model) => model.id == modelId).firstOrNull?.name
    : null;

/// The model whose page [pageId] is, by its name, where the account in use has words
/// for it that its server refused.
String? refusedModelPrompt(Ref ref, String pageId) {
  final modelId = _modelOfPromptPage(pageId);
  if (modelId == null || !_modelPromptRefused(ref, pageId)) return null;
  return _nameOf(ref.read(modelsProvider), modelId) ?? modelId;
}

bool _modelPromptRefused(Ref ref, String pageId) => switch (_modelOfPromptPage(
  pageId,
)) {
  final modelId? =>
    ref.read(unsavedModelPromptsProvider)[_promptOf(ref, modelId)]?.refused ??
        false,
  null => false,
};

/// The model page [pageId] is left. It asked before it let go of words it said were
/// refused; a refusal still to come keeps them for its next visit.
void leftModelPromptPage(Ref ref, String pageId) {
  final modelId = _modelOfPromptPage(pageId);
  if (modelId == null || !_modelPromptRefused(ref, pageId)) return;
  ref.read(unsavedModelPromptsProvider.notifier)._drop(_promptOf(ref, modelId));
}

/// The page of one model's own prompt: a field when the account may change
/// it, the prompt to read when it may not, and a line when there is nothing
/// to edit. [load] is where the model's record stands, and [prompt] what it
/// holds; null is no server to ask. The field has what is [unsaved] instead, and
/// says where that was refused.
SettingsPage buildModelPromptPage(
  CoreStrings strings, {
  required String modelId,
  required String modelName,
  required SettingsLoad load,
  ModelOwnPrompt? prompt,
  UnsavedModelPrompt? unsaved,
}) {
  final encoded = Uri.encodeComponent(modelId);
  SettingsPage page(SettingsRow row, {String? footer}) => settingsListPage(
    id: settingsModelPromptPageId(modelId),
    title: strings.modelSystemPromptTitle(modelName),
    footer: footer,
    discardPrompt: _discardPrompt(strings),
    rows: [row],
  );
  SettingsRow problem(String title) => SettingsRow(
    id: 'model-prompt-error:$encoded',
    title: title,
    symbol: SettingsSymbol.exclamationmarkTriangle,
    kind: SettingsRowKind.info,
  );

  if (load == SettingsLoad.loading) {
    return page(
      SettingsRow(
        id: 'model-prompt-loading:$encoded',
        title: strings.loadingShort,
        symbol: SettingsSymbol.ellipsisCircle,
        kind: SettingsRowKind.info,
      ),
    );
  }
  if (load == SettingsLoad.failed || prompt == null) {
    return page(problem(strings.unableToLoadModels));
  }
  if (!prompt.editable) {
    return page(problem(strings.modelNoEditableServerRecord));
  }
  if (prompt.writable) {
    final field = page(
      footer: strings.modelSystemPromptEditorDescription,
      SettingsRow(
        id: '$_modelPromptRowPrefix$encoded',
        title: strings.enterSystemPrompt,
        symbol: SettingsSymbol.textBubble,
        kind: SettingsRowKind.multilineTextField,
        value: SettingsValue.text(unsaved?.text.trim() ?? prompt.prompt),
        placeholder: strings.enterSystemPrompt,
      ),
    );
    if (unsaved == null || !unsaved.refused) return field;
    final section = field.sections.single;
    return field.copyWith(
      edited: true,
      sections: [
        section.copyWith(
          rows: [
            SettingsRow(
              id: 'model-prompt-notice:$encoded',
              title: strings.errorMessage,
              symbol: SettingsSymbol.exclamationmarkTriangle,
              kind: SettingsRowKind.info,
            ),
            SettingsRow(
              id: '$_modelPromptRetryPrefix$encoded',
              title: strings.retry,
              symbol: SettingsSymbol.arrowClockwise,
              accent: true,
            ),
            ...section.rows,
          ],
        ),
      ],
    );
  }
  return page(
    footer: strings.modelSystemPromptEditorDescription,
    SettingsRow(
      id: 'model-prompt-readonly:$encoded',
      title: strings.modelNoWriteAccessDescription,
      subtitle: prompt.prompt.isEmpty ? '—' : prompt.prompt,
      symbol: SettingsSymbol.lock,
      kind: SettingsRowKind.info,
    ),
  );
}

/// The model page of [pageId], read from the providers; null for a page
/// that is not one of them.
SettingsPage? chatModelSettingsPage(
  Ref ref,
  String pageId,
  CoreStrings strings,
) {
  switch (pageId) {
    case settingsDefaultModelPageId:
      final models = ref.watch(modelsProvider);
      return buildDefaultModelPage(
        strings,
        settings: settingsWithListedDefault(
          ref,
          models.value ?? const <Model>[],
        ),
        load: settingsLoadOf(models),
        openWebUiAccount: ref.watch(openWebUiAccountAvailableProvider),
        awaited: ref.watch(defaultModelAwaitedProvider),
        models: models.value ?? const <Model>[],
      );
    case settingsImageGenerationModelPageId:
      return buildImageGenerationModelPage(
        strings,
        ref.watch(appSettingsProvider),
      );
    case settingsPromptOverridesPageId:
      final models = ref.watch(modelsProvider);
      return buildPromptOverridesPage(
        strings,
        load: settingsLoadOf(models),
        models: models.value ?? const <Model>[],
      );
  }
  final modelId = _modelOfPromptPage(pageId);
  if (modelId == null) return null;
  final prompt = ref.watch(modelOwnPromptProvider(modelId));
  final of = (
    ref.watch(currentUserProvider2.select((user) => user?.id)),
    ref.watch(apiServiceProvider.select((api) => api?.serverConfig.id)),
    modelId,
  );
  // The name the list gives it, while the list is this account's and has
  // one; its id otherwise, as for a model no longer listed.
  final name = ref.watch(
    modelsProvider.select((models) => _nameOf(models, modelId)),
  );
  return buildModelPromptPage(
    strings,
    modelId: modelId,
    modelName: name ?? modelId,
    load: settingsLoadOf(prompt),
    prompt: prompt.value,
    unsaved: ref.watch(
      unsavedModelPromptsProvider.select((unsaved) => unsaved[of]),
    ),
  );
}

/// Does what [rowId] of a model page does with [value]. Returns whether
/// [pageId] is one of those pages; a row it lacks, or a value that is not
/// text, changes nothing.
Future<bool> actOnChatModelSettingsPage(
  Ref ref,
  String pageId,
  String rowId,
  SettingsValue? value, [
  AskedModelPrompt? asked,
]) async {
  final text = value is SettingsText ? value.text : null;
  switch (pageId) {
    case settingsDefaultModelPageId:
      if (rowId != pageId || text == null) return true;
      final String? model;
      if (text == _serverChoiceId) {
        model = null;
      } else if (text.startsWith(_modelOptionPrefix) &&
          text.length > _modelOptionPrefix.length) {
        model = text.substring(_modelOptionPrefix.length);
      } else {
        return true;
      }
      final sameAccount = _sameAccountAs(ref);
      await ref.read(appSettingsProvider.notifier).setDefaultModel(model);
      // The model in use becomes the new default at once, over one picked
      // by hand: for the account that chose it, not one that took over.
      if (!sameAccount()) return true;
      await restoreDefaultModel(ref, isCurrent: sameAccount);
      return true;
    case settingsImageGenerationModelPageId:
      if (rowId != pageId || text == null) return true;
      await ref
          .read(appSettingsProvider.notifier)
          .setOpenRouterImageGenerationModel(text);
      return true;
    case settingsPromptOverridesPageId:
      return true;
  }
  final modelId = _modelOfPromptPage(pageId);
  if (modelId == null) return false;
  if (asked != null) await _saveModelPrompt(ref, modelId, asked);
  return true;
}

/// Saves what was [asked] as [modelId]'s own prompt, for the account that asked:
/// another one taking over while the record is read, or as it is written, gets
/// nothing of it.
Future<void> _saveModelPrompt(
  Ref ref,
  String modelId,
  AskedModelPrompt asked,
) async {
  final prompt = asked.text;
  final owner = (
    ref.read(currentUserProvider2)?.id,
    ref.read(apiServiceProvider)?.serverConfig.id,
  );
  if (owner.$2 == null) return;
  final sameAccount = _sameAccountAs(ref);
  final held = modelOwnPromptProvider(modelId);
  // Kept while the save runs, so the answer has a record to land in.
  final holding = ref.listen(held, (_, _) {});
  try {
    // Only a record the page offers a field for.
    final record = await ref.read(held.future);
    if (!sameAccount()) return;
    if (record == null || !record.editable || !record.writable) return;

    // Shown as it will be kept from the moment the save starts, so the
    // server's answer is no change, and what is typed after it stays.
    final optimistic = ref.read(held.notifier)._hold(owner, (
      editable: true,
      writable: true,
      prompt: prompt.trim(),
    ));
    final Map<String, dynamic>? kept;
    try {
      kept = await ref
          .read(apiServiceProvider)!
          .updateModelSystemPrompt(modelId, prompt);
    } catch (_) {
      // Not saved: the page shows what the server still has.
      if (sameAccount()) {
        ref.read(held.notifier)._restore(optimistic, owner, record);
      }
      rethrow;
    }
    // Written: whoever has the account now, these words are not refused.
    if (!ref.mounted) return;
    ref.read(unsavedModelPromptsProvider.notifier).answered(asked, kept: true);
    if (!sameAccount()) return;
    // The page holds what the server answered, not a read after it, which
    // could fail. The answer does not say what the account may do, which
    // the save has just shown.
    ref.read(held.notifier)._hold(owner, (
      editable: true,
      writable: true,
      prompt: kept == null ? prompt.trim() : modelSystemPromptOf(kept) ?? '',
    ));
  } finally {
    holding.close();
  }
  // The model list carries the prompt too.
  await ref.read(modelsProvider.notifier).refresh();
}

/// How often each model's prompt page has been opened; its record is read
/// again on each.
final _modelPromptOpens = NotifierProvider.autoDispose
    .family<_ModelPromptOpens, int, String>(_ModelPromptOpens.new);

final class _ModelPromptOpens extends Notifier<int> {
  _ModelPromptOpens(String _);

  @override
  int build() => 0;

  void opened() => state++;
}

/// Tells the model pages [pageId] has come on screen: a model's prompt page
/// reads its record again, rather than show one read for an earlier visit
/// or another screen.
void openedChatModelSettingsPage(Ref ref, String pageId) {
  final modelId = _modelOfPromptPage(pageId);
  if (modelId == null) return;
  ref.read(_modelPromptOpens(modelId).notifier).opened();
}
