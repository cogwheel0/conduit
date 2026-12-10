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
import 'package:conduit_core/utils/model_system_prompt.dart';

import 'models/settings_page.dart';
import 'settings_page_parts.dart';

const settingsDefaultModelPageId = 'default-model';
const settingsImageGenerationModelPageId = 'default-image-generation-model';
const settingsPromptOverridesPageId = 'advanced-prompt-overrides';

/// The option of Default Model that leaves the choice to the server.
const _serverProvidedId = 'auto-select';
const _modelPromptPagePrefix = 'model-prompt:';
const _modelPromptRowPrefix = 'model-system-prompt:';

/// The page of [modelId]'s own prompt, which Prompt Overrides leads to.
String settingsModelPromptPageId(String modelId) =>
    '$_modelPromptPagePrefix${Uri.encodeComponent(modelId)}';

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
  }
}

SettingsDiscardPrompt _discardPrompt(CoreStrings strings) =>
    SettingsDiscardPrompt(
      title: strings.workspaceEditorDiscardTitle,
      message: strings.workspaceEditorDiscardMessage,
      discardLabel: strings.workspaceEditorDiscardConfirm,
      keepLabel: strings.workspaceEditorKeepEditing,
    );

/// Settings › Chats › Default Model: the model a new chat starts with, or
/// the server's own choice. [load] is where the models stand.
SettingsPage buildDefaultModelPage(
  CoreStrings strings, {
  required AppSettings settings,
  required SettingsLoad load,
  List<Model> models = const <Model>[],
}) {
  const id = settingsDefaultModelPageId;
  return switch (load) {
    SettingsLoad.loading => settingsListPage(
      id: id,
      title: strings.defaultModel,
      footer: strings.autoSelectDescription,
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
      footer: strings.autoSelectDescription,
      rows: [
        SettingsRow(
          id: id,
          title: strings.defaultModel,
          subtitle: strings.autoSelectDescription,
          symbol: 'wand.and.stars',
          kind: SettingsRowKind.dropdown,
          value: SettingsValue.text(settings.defaultModel ?? _serverProvidedId),
          options: [
            SettingsOption(id: _serverProvidedId, label: strings.autoSelect),
            // A model's name is its server's or provider's, shown as written.
            for (final model in models)
              SettingsOption(id: model.id, label: model.name),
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
      symbol: 'photo.on.rectangle',
      kind: SettingsRowKind.textField,
      value: SettingsValue.text(settings.openRouterImageGenerationModel ?? ''),
      // A model id, the same in every language.
      placeholder: 'openai/gpt-5-image',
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
          symbol: 'exclamationmark.triangle',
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
            symbol: 'cpu',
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

/// [modelId]'s own prompt, read from the server of the account in use;
/// null with no server to ask.
///
/// Read again when the account's server or the signed-in user changes, so
/// a record read for one account is never put on a page another opens by
/// the same id. Not when the client is built again for the same account,
/// as a renewed token does, while there is a record: the page would show
/// loading in place of the field, and drop text being typed.
final modelOwnPromptProvider = FutureProvider.autoDispose
    .family<ModelOwnPrompt?, String>((ref, modelId) async {
      ref.watch(apiServiceProvider.select((api) => api?.serverConfig.id));
      ref.watch(currentUserProvider2.select((user) => user?.id));
      final api = ref.read(apiServiceProvider);
      if (api == null) return null;
      final record = await api.getModelDetails(modelId);
      if (record == null) {
        // No record, or one that could not be read: a sign-in that has run
        // out answers the same. There is no field to keep, so a client
        // built again asks again.
        if (!identical(ref.read(apiServiceProvider), api)) {
          ref.invalidateSelf();
        } else {
          ref.listen(apiServiceProvider, (_, _) => ref.invalidateSelf());
        }
        return (editable: false, writable: false, prompt: '');
      }
      return (
        editable: true,
        writable: modelRecordWritable(record),
        prompt: modelSystemPromptOf(record) ?? '',
      );
    });

/// The page of one model's own prompt: a field when the account may change
/// it, the prompt to read when it may not, and a line when there is nothing
/// to edit. [load] is where the model's record stands, and [prompt] what it
/// holds; null is no server to ask.
SettingsPage buildModelPromptPage(
  CoreStrings strings, {
  required String modelId,
  required String modelName,
  required SettingsLoad load,
  ModelOwnPrompt? prompt,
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
    symbol: 'exclamationmark.triangle',
    kind: SettingsRowKind.info,
  );

  if (load == SettingsLoad.loading) {
    return page(
      SettingsRow(
        id: 'model-prompt-loading:$encoded',
        title: strings.loadingShort,
        symbol: 'ellipsis.circle',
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
  return page(
    footer: strings.modelSystemPromptEditorDescription,
    prompt.writable
        ? SettingsRow(
            id: '$_modelPromptRowPrefix$encoded',
            title: strings.enterSystemPrompt,
            symbol: 'text.bubble',
            kind: SettingsRowKind.multilineTextField,
            value: SettingsValue.text(prompt.prompt),
            placeholder: strings.enterSystemPrompt,
          )
        : SettingsRow(
            id: 'model-prompt-readonly:$encoded',
            title: strings.modelNoWriteAccessDescription,
            subtitle: prompt.prompt.isEmpty ? '—' : prompt.prompt,
            symbol: 'lock',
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
        settings: ref.watch(appSettingsProvider),
        load: settingsLoadOf(models),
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
  // The name the list gives it, while the list is this account's and has
  // one; its id otherwise, as for a model no longer listed.
  final name = ref.watch(
    modelsProvider.select(
      (models) => settingsLoadOf(models) == SettingsLoad.ready
          ? models.value
                ?.where((model) => model.id == modelId)
                .firstOrNull
                ?.name
          : null,
    ),
  );
  return buildModelPromptPage(
    strings,
    modelId: modelId,
    modelName: name ?? modelId,
    load: settingsLoadOf(prompt),
    prompt: prompt.value,
  );
}

/// Does what [rowId] of a model page does with [value]. Returns whether
/// [pageId] is one of those pages; a row it lacks, or a value that is not
/// text, changes nothing.
Future<bool> actOnChatModelSettingsPage(
  Ref ref,
  String pageId,
  String rowId,
  SettingsValue? value,
) async {
  final text = value is SettingsText ? value.text : null;
  switch (pageId) {
    case settingsDefaultModelPageId:
      if (rowId != pageId || text == null) return true;
      await ref
          .read(appSettingsProvider.notifier)
          .setDefaultModel(text == _serverProvidedId ? null : text);
      // The model in use becomes the new default at once, over one picked
      // by hand.
      await restoreDefaultModel(ref);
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
  if (text != null &&
      rowId == '$_modelPromptRowPrefix${Uri.encodeComponent(modelId)}') {
    await _saveModelPrompt(ref, modelId, text);
  }
  return true;
}

/// Saves [prompt] as [modelId]'s own, for the account that asked: another
/// one taking over while the record is read, or as it is written, gets
/// nothing of it.
Future<void> _saveModelPrompt(Ref ref, String modelId, String prompt) async {
  final serverId = ref.read(apiServiceProvider)?.serverConfig.id;
  final userId = ref.read(currentUserProvider2)?.id;
  if (serverId == null) return;
  // The account, not its client: a renewed token builds the client again.
  bool sameAccount() =>
      ref.mounted &&
      ref.read(apiServiceProvider)?.serverConfig.id == serverId &&
      ref.read(currentUserProvider2)?.id == userId;

  // Only a record the page offers a field for.
  final record = await ref.read(modelOwnPromptProvider(modelId).future);
  if (!sameAccount()) return;
  if (record == null || !record.editable || !record.writable) return;

  await ref.read(apiServiceProvider)!.updateModelSystemPrompt(modelId, prompt);
  if (!sameAccount()) return;
  // The page holds what the server kept, and the model list carries the
  // prompt too.
  ref.invalidate(modelOwnPromptProvider(modelId));
  await ref.read(modelOwnPromptProvider(modelId).future);
  if (!sameAccount()) return;
  await ref.read(modelsProvider.notifier).refresh();
}
