/// Settings › Chats, and Message Actions and Quick Actions under it. What
/// each row is, and what it does. The model pages it leads to are in
/// `chat_model_settings_pages.dart`.
library;

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/services/quick_pill_catalog.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/utils/folder_tree_guides.dart';

import 'chat_model_settings_pages.dart';
import 'models/settings_page.dart';
import 'settings_page_parts.dart';
import 'temporary_chat_setting.dart';
import 'tool_sign_ins_settings_page.dart' show settingsToolSignInsPageId;

export 'settings_page_parts.dart' show SettingsLoad, settingsLoadOf;

const settingsChatsPageId = 'chats';
const settingsMessageActionsPageId = 'message-actions';
const settingsQuickPillsPageId = 'quick-pills';

const _messageActionPrefix = 'message-action:';
const _quickPillPrefix = 'quick-pill:';
const _messageActionsReorderId = 'message-actions-reorder';
const _androidAssistantTriggerId = 'android-assistant-trigger';
const _newChatFolderId = 'new-chat-folder';

/// The option of [_newChatFolderId] for none.
const _noFolderId = '';

/// The name [models] gives [modelId]; the id itself for a model no longer
/// listed, and null for none chosen.
String? _modelName(List<Model> models, String? modelId) {
  if (modelId == null || modelId.isEmpty) return null;
  for (final model in models) {
    if (model.id == modelId) return model.name;
  }
  return modelId;
}

bool showImageGenerationModel(Iterable<Model> models) => models.any(
  (model) =>
      model.capabilities?['openrouter'] == true &&
      model.capabilities?['image_generation'] == true,
);

/// Settings › Chats.
///
/// [load] is where the models stand and, with an Open WebUI account, its
/// tools: the model rows wait for both. The switches read only this
/// device's settings, so they stay beside a failure rather than behind it.
SettingsPage buildChatsPage(
  CoreStrings strings, {
  required SettingsPlatform platform,
  required AppSettings settings,
  required SettingsLoad load,
  required bool openWebUiAccount,
  TemporaryChatDefault temporaryDefault = TemporaryChatDefault.free,
  List<Model> models = const <Model>[],
  List<Tool> tools = const <Tool>[],
  List<ToggleFilter> filters = const <ToggleFilter>[],
  bool imageGeneration = true,
  List<Folder> folders = const <Folder>[],
  String? newChatFolder,
}) {
  final messageActions = SettingsRow(
    id: settingsMessageActionsPageId,
    title: strings.messageActionsTitle,
    symbol: SettingsSymbol.ellipsisCircle,
    opens: settingsMessageActionsPageId,
  );
  final toolSignIns = tools.any((tool) => tool.signedIn)
      ? SettingsRow(
          id: settingsToolSignInsPageId,
          title: strings.toolSignInsTitle,
          subtitle: strings.toolSignInsDescription,
          symbol: SettingsSymbol.key,
          opens: settingsToolSignInsPageId,
        )
      : null;
  final behavior = <SettingsSection>[
    // Only an Open WebUI account keeps folders.
    if (folders.isNotEmpty)
      SettingsSection(
        footer: strings.newChatFolderDescription,
        rows: [
          SettingsRow(
            id: _newChatFolderId,
            title: strings.newChatFolder,
            symbol: SettingsSymbol.folder,
            kind: SettingsRowKind.searchablePicker,
            value: SettingsValue.text(newChatFolder ?? _noFolderId),
            options: [
              SettingsOption(id: _noFolderId, label: strings.noFolder),
              for (final (:folder, :path) in foldersForNewChats(folders))
                SettingsOption(id: folder.id, label: path),
            ],
          ),
        ],
      ),
    SettingsSection(
      rows: [
        settingsToggle(
          'send-on-enter',
          strings.sendOnEnter,
          settings.sendOnEnter,
          subtitle: strings.sendOnEnterDescription,
          symbol: SettingsSymbol.paperplane,
        ),
        settingsToggle(
          'composer-notes-button',
          strings.showComposerNotesButton,
          settings.showComposerNotesButton,
          subtitle: strings.showComposerNotesButtonDescription,
          symbol: SettingsSymbol.noteTextBadgePlus,
        ),
        settingsToggle(
          'composer-model-name',
          strings.showModelNameInComposer,
          settings.showModelNameInComposer,
          subtitle: strings.showModelNameInComposerDescription,
          symbol: SettingsSymbol.textCursor,
        ),
      ],
    ),
    SettingsSection(
      rows: [
        settingsToggle(
          'computer-enabled',
          strings.computerTitle,
          settings.computerEnabled,
          subtitle: strings.computerEnabledDescription,
          symbol: SettingsSymbol.display,
        ),
        temporaryChatDefaultRow(strings, settings, temporaryDefault),
        settingsToggle(
          'citation-show-titles',
          strings.citationShowTitles,
          settings.citationShowTitles,
          subtitle: strings.citationShowTitlesDescription,
          symbol: SettingsSymbol.link,
        ),
        settingsToggle(
          'disable-haptics-streaming',
          strings.disableHapticsWhileStreaming,
          settings.disableHapticsWhileStreaming,
          subtitle: strings.disableHapticsWhileStreamingDescription,
          symbol: SettingsSymbol.waveformPath,
        ),
      ],
    ),
    // Only Android lets Conduit be the default assistant.
    if (platform == SettingsPlatform.android)
      SettingsSection(
        footer: strings.androidAssistantDescription,
        rows: [
          SettingsRow(
            id: _androidAssistantTriggerId,
            title: strings.androidAssistantTitle,
            symbol: SettingsSymbol.sparkles,
            kind: SettingsRowKind.segment,
            value: SettingsValue.text(settings.androidAssistantTrigger.name),
            options: [
              SettingsOption(
                id: AndroidAssistantTrigger.overlay.name,
                label: strings.androidAssistantOverlayOption,
              ),
              SettingsOption(
                id: AndroidAssistantTrigger.newChat.name,
                label: strings.androidAssistantNewChatOption,
              ),
              SettingsOption(
                id: AndroidAssistantTrigger.voiceCall.name,
                label: strings.androidAssistantVoiceCallOption,
              ),
            ],
          ),
        ],
      ),
  ];
  // Last and on its own: it changes what the rest of the app shows, not
  // how chats behave.
  final advanced = SettingsSection(
    footer: strings.advancedFeaturesFooter,
    rows: [
      settingsToggle(
        'advanced-features',
        strings.advancedFeatures,
        settings.advancedFeaturesEnabled,
        subtitle: strings.advancedFeaturesDescription,
        symbol: SettingsSymbol.gearshape2,
      ),
    ],
  );

  switch (load) {
    case SettingsLoad.loading:
      return settingsListPage(
        id: settingsChatsPageId,
        title: strings.sidebarChatsTab,
        footer: strings.loadingShort,
        rows: [settingsLoadingRow(strings, settingsChatsPageId)],
      );
    case SettingsLoad.failed:
      return SettingsPage(
        id: settingsChatsPageId,
        title: strings.sidebarChatsTab,
        sections: [
          SettingsSection(rows: [messageActions, ?toolSignIns]),
          ...behavior,
          SettingsSection(
            rows: [
              settingsErrorRow(
                settingsChatsPageId,
                strings.unableToLoadOpenWebuiSettings,
              ),
            ],
          ),
          advanced,
        ],
      );
    case SettingsLoad.ready:
      break;
  }

  final chosenPills = availableQuickPills(
    settings.quickPills,
    quickPillCandidates(
      tools: tools,
      filters: filters,
      imageGeneration: imageGeneration,
    ),
  );
  return SettingsPage(
    id: settingsChatsPageId,
    title: strings.sidebarChatsTab,
    sections: [
      SettingsSection(
        rows: [
          SettingsRow(
            id: settingsDefaultModelPageId,
            title: strings.defaultModel,
            subtitle:
                _modelName(models, settings.defaultModel) ?? strings.autoSelect,
            symbol: SettingsSymbol.wandAndStars,
            opens: settingsDefaultModelPageId,
          ),
          if (showImageGenerationModel(models))
            SettingsRow(
              id: settingsImageGenerationModelPageId,
              title: strings.defaultImageGenerationModel,
              subtitle:
                  settings.openRouterImageGenerationModel ??
                  strings.openRouterDefaultImageGenerationModel,
              symbol: SettingsSymbol.photoOnRectangle,
              opens: settingsImageGenerationModelPageId,
            ),
          // Only an Open WebUI composer draws quick pills.
          if (openWebUiAccount)
            SettingsRow(
              id: settingsQuickPillsPageId,
              title: strings.quickActionsDescription,
              subtitle: strings.quickActionsSelectedCount(chosenPills.length),
              symbol: SettingsSymbol.bolt,
              opens: settingsQuickPillsPageId,
            ),
          messageActions,
          ?toolSignIns,
        ],
      ),
      ...behavior,
      if (openWebUiAccount)
        SettingsSection(
          rows: [
            SettingsRow(
              id: settingsPromptOverridesPageId,
              title: strings.promptOverridesTitle,
              subtitle: strings.advancedPromptOverridesDescription,
              symbol: SettingsSymbol.cubeBox,
              opens: settingsPromptOverridesPageId,
            ),
          ],
        ),
      advanced,
    ],
  );
}

/// Each message action's label and symbol, in the order Settings lists
/// them ([messageActionIds]).
List<({String id, String label, SettingsSymbol symbol})> messageActionRows(
  CoreStrings strings,
) => [
  for (final id in messageActionIds)
    switch (id) {
      'copy' => (
        id: id,
        label: strings.copy,
        symbol: SettingsSymbol.squareOnSquare,
      ),
      'tts' => (
        id: id,
        label: strings.ttsListen,
        symbol: SettingsSymbol.speakerWave2,
      ),
      'regenerate' => (
        id: id,
        label: strings.regenerate,
        symbol: SettingsSymbol.arrowClockwise,
      ),
      'retry-without-effort' => (
        id: id,
        label: strings.retryWithoutReasoningEffort,
        symbol: SettingsSymbol.slashCircle,
      ),
      'merge' => (
        id: id,
        label: strings.chatMergeResponsesAction,
        symbol: SettingsSymbol.arrowTriangleMerge,
      ),
      'usage' => (
        id: id,
        label: strings.usageInfo,
        symbol: SettingsSymbol.infoCircle,
      ),
      'fork' => (
        id: id,
        label: strings.chatBranchForkChat,
        symbol: SettingsSymbol.arrowTriangleBranch,
      ),
      'share' => (
        id: id,
        label: strings.shareSystemSheet,
        symbol: SettingsSymbol.squareAndArrowUp,
      ),
      'delete' => (id: id, label: strings.delete, symbol: SettingsSymbol.trash),
      _ => throw StateError('no label for message action $id'),
    },
];

/// Settings › Chats › Message Actions: which actions show under a response
/// and in what order, or Automatic, which leaves that to the app.
SettingsPage buildMessageActionsPage(
  CoreStrings strings,
  AppSettings settings,
) {
  final saved = settings.inlineMessageActions;
  final selected = saved ?? const <String>[];
  final actions = messageActionRows(strings);
  SettingsRow row(
    ({String id, String label, SettingsSymbol symbol}) action,
    bool on,
  ) => settingsToggle(
    '$_messageActionPrefix${action.id}',
    action.label,
    on,
    symbol: action.symbol,
  );
  final inline = [
    for (final id in selected)
      for (final action in actions)
        if (action.id == id) row(action, true),
  ];
  final overflow = [
    if (saved != null)
      for (final action in actions)
        if (!selected.contains(action.id)) row(action, false),
  ];
  return SettingsPage(
    id: settingsMessageActionsPageId,
    title: strings.messageActionsTitle,
    sections: [
      SettingsSection(
        footer: saved == null ? strings.messageActionsDescription : null,
        rows: [
          settingsToggle(
            'message-actions-automatic',
            strings.messageActionsAutomatic,
            saved == null,
          ),
        ],
      ),
      if (inline.isNotEmpty)
        SettingsSection(
          title: strings.messageActionsInline,
          footer: strings.messageActionsDescription,
          reorderId: _messageActionsReorderId,
          rows: inline,
        ),
      if (overflow.isNotEmpty)
        SettingsSection(
          title: strings.more,
          footer: inline.isEmpty ? strings.messageActionsDescription : null,
          rows: overflow,
        ),
      SettingsSection(
        rows: [
          SettingsRow(
            id: 'message-actions-reset',
            title: strings.messageActionsReset,
            symbol: SettingsSymbol.arrowCounterclockwise,
          ),
        ],
      ),
    ],
  );
}

/// Settings › Chats › Quick Actions: the pills the composer keeps at hand.
/// [load] is where the server's tools stand; without [imageGeneration] the
/// server has it switched off, and its row is left out (a choice made before
/// stays stored).
SettingsPage buildQuickPillsPage(
  CoreStrings strings, {
  required AppSettings settings,
  required SettingsLoad load,
  List<Tool> tools = const <Tool>[],
  List<ToggleFilter> filters = const <ToggleFilter>[],
  bool imageGeneration = true,
}) {
  final List<SettingsRow> rows;
  switch (load) {
    case SettingsLoad.loading:
      rows = [settingsLoadingRow(strings, settingsQuickPillsPageId)];
    case SettingsLoad.failed:
      rows = [
        settingsErrorRow(
          settingsQuickPillsPageId,
          strings.unableToLoadOpenWebuiSettings,
        ),
      ];
    case SettingsLoad.ready:
      final selected = availableQuickPills(
        settings.quickPills,
        quickPillCandidates(
          tools: tools,
          filters: filters,
          imageGeneration: imageGeneration,
        ),
      ).toSet();
      rows = [
        settingsToggle(
          '$_quickPillPrefix$quickPillWebId',
          strings.web,
          selected.contains(quickPillWebId),
          symbol: SettingsSymbol.magnifyingglass,
        ),
        if (imageGeneration)
          settingsToggle(
            '$_quickPillPrefix$quickPillImageId',
            strings.imageGen,
            selected.contains(quickPillImageId),
            symbol: SettingsSymbol.photo,
          ),
        // A tool's or a filter's name is the server's, shown as written.
        for (final tool in tools)
          settingsToggle(
            '$_quickPillPrefix${tool.id}',
            tool.name,
            selected.contains(tool.id),
            symbol: SettingsSymbol.puzzlepieceExtension,
          ),
        for (final filter in filters)
          settingsToggle(
            '$_quickPillPrefix${quickPillFilterId(filter.id)}',
            filter.name,
            selected.contains(quickPillFilterId(filter.id)),
            symbol: SettingsSymbol.sparkles,
          ),
        if (selected.isNotEmpty)
          SettingsRow(
            id: 'quick-pills-clear',
            title: strings.clear,
            subtitle: strings.quickActionsDescription,
            symbol: SettingsSymbol.xmarkCircle,
            destructive: true,
          ),
      ];
  }
  return settingsListPage(
    id: settingsQuickPillsPageId,
    title: strings.quickActionsDescription,
    rows: rows,
  );
}

/// The Chats page of [pageId], read from the providers; null for a page
/// that is not one of them.
SettingsPage? chatsSettingsPage(
  Ref ref,
  String pageId,
  SettingsClient client,
  CoreStrings strings,
) {
  switch (pageId) {
    case settingsChatsPageId:
      final openWebUiAccount = ref.watch(openWebUiAccountAvailableProvider);
      final models = ref.watch(modelsProvider);
      // Asked for only with an Open WebUI account, the one backend whose
      // composer has quick pills.
      final tools = openWebUiAccount
          ? ref.watch(toolsListProvider)
          : const AsyncData<List<Tool>>(<Tool>[]);
      final modelsLoad = settingsLoadOf(models);
      return buildChatsPage(
        strings,
        platform: client.platform,
        settings: ref.watch(appSettingsProvider),
        // The models first, then the tools, as they are waited for.
        load: modelsLoad == SettingsLoad.ready
            ? settingsLoadOf(tools)
            : modelsLoad,
        openWebUiAccount: openWebUiAccount,
        temporaryDefault: temporaryChatDefaultOf(ref.watch),
        folders: ref.watch(foldersAvailableProvider)
            ? ref.watch(foldersProvider).value ?? const <Folder>[]
            : const <Folder>[],
        newChatFolder: ref.watch(newChatFolderProvider),
        models: models.value ?? const <Model>[],
        tools: tools.value ?? const <Tool>[],
        filters: _filtersOf(ref.watch(selectedModelProvider)),
        imageGeneration: ref.watch(openWebUiImageGenerationSwitchedOnProvider),
      );
    case settingsMessageActionsPageId:
      return buildMessageActionsPage(strings, ref.watch(appSettingsProvider));
    case settingsQuickPillsPageId:
      final tools = ref.watch(toolsListProvider);
      return buildQuickPillsPage(
        strings,
        settings: ref.watch(appSettingsProvider),
        load: settingsLoadOf(tools),
        tools: tools.value ?? const <Tool>[],
        filters: _filtersOf(ref.watch(selectedModelProvider)),
        imageGeneration: ref.watch(openWebUiImageGenerationSwitchedOnProvider),
      );
  }
  return null;
}

/// The toggle filters of the model in use, which the composer offers as
/// pills beside the server's tools.
List<ToggleFilter> _filtersOf(Model? selected) =>
    selected?.filters ?? const <ToggleFilter>[];

/// Does what [rowId] of a Chats page does with [value]. Returns whether
/// [pageId] is one of those pages; a row it lacks, or a value of the wrong
/// kind for the row, changes nothing.
/// Whether [pageId] is one of the pages [actOnChatsSettingsPage] acts on.
bool isChatsSettingsPage(String pageId) =>
    pageId == settingsChatsPageId ||
    pageId == settingsMessageActionsPageId ||
    pageId == settingsQuickPillsPageId;

Future<bool> actOnChatsSettingsPage(
  Ref ref,
  String pageId,
  String rowId,
  SettingsValue? value,
) async {
  final settings = ref.read(appSettingsProvider.notifier);
  final on = value is SettingsFlag ? value.on : null;
  switch (pageId) {
    case settingsChatsPageId:
      if (rowId == _androidAssistantTriggerId) {
        final trigger = value is SettingsText
            ? AndroidAssistantTrigger.values.asNameMap()[value.text]
            : null;
        if (trigger != null) await settings.setAndroidAssistantTrigger(trigger);
        return true;
      }
      if (rowId == _newChatFolderId) {
        if (value is! SettingsText) return true;
        // Only a folder still on offer.
        final folders = ref.read(foldersProvider).value ?? const <Folder>[];
        if (value.text == _noFolderId ||
            folders.any((f) => f.id == value.text && f.canWrite)) {
          await ref
              .read(newChatFolderChoiceProvider.notifier)
              .choose(value.text == _noFolderId ? null : value.text);
        }
        return true;
      }
      if (on == null) return true;
      switch (rowId) {
        case 'send-on-enter':
          await settings.setSendOnEnter(on);
        case 'composer-notes-button':
          await settings.setShowComposerNotesButton(on);
        case 'composer-model-name':
          await settings.setShowModelNameInComposer(on);
        case 'computer-enabled':
          await settings.setComputerEnabled(on);
        case settingsTemporaryChatRowId:
          if (temporaryChatDefaultOf(ref.read) == TemporaryChatDefault.free) {
            await settings.setTemporaryChatByDefault(on);
          }
        case 'citation-show-titles':
          await settings.setCitationShowTitles(on);
        case 'disable-haptics-streaming':
          await settings.setDisableHapticsWhileStreaming(on);
        case 'advanced-features':
          await settings.setAdvancedFeaturesEnabled(on);
      }
      return true;
    case settingsMessageActionsPageId:
      await _actOnMessageActions(ref, rowId, value);
      return true;
    case settingsQuickPillsPageId:
      if (rowId == 'quick-pills-clear') {
        // A chosen Image Generation the server hides now is not cleared unseen.
        final keepsImage =
            !ref.read(openWebUiImageGenerationSwitchedOnProvider) &&
            ref.read(appSettingsProvider).quickPills.contains(quickPillImageId);
        await settings.setQuickPills([if (keepsImage) quickPillImageId]);
      } else if (rowId.startsWith(_quickPillPrefix) && on != null) {
        final pillId = rowId.substring(_quickPillPrefix.length);
        // Only a pill still on offer: a tool gone from the server since the
        // page was drawn is not chosen.
        final offered = quickPillCandidates(
          tools: ref
              .read(toolsListProvider)
              .maybeWhen(data: (tools) => tools, orElse: () => const <Tool>[]),
          filters: _filtersOf(ref.read(selectedModelProvider)),
        );
        if (!offered.any((pill) => pill.id == pillId)) return true;
        final chosen = List<String>.of(
          ref.read(appSettingsProvider).quickPills,
        );
        if (on) {
          if (!chosen.contains(pillId)) chosen.add(pillId);
        } else {
          chosen.remove(pillId);
        }
        await settings.setQuickPills(chosen);
      }
      return true;
  }
  return false;
}

Future<void> _actOnMessageActions(
  Ref ref,
  String rowId,
  SettingsValue? value,
) async {
  final settings = ref.read(appSettingsProvider.notifier);
  if (rowId == _messageActionsReorderId) {
    if (value is! SettingsOrder) return;
    final selected = ref.read(appSettingsProvider).inlineMessageActions;
    if (selected == null) return;
    final ordered = [
      for (final id in value.ids) id.replaceFirst(_messageActionPrefix, ''),
    ];
    // The actions the page shows in another order, or nothing changes. A
    // saved action the app no longer has is on no page, and keeps its
    // place after them.
    final shown = selected.where(messageActionIds.contains).toList();
    if (ordered.length != shown.length ||
        ordered.toSet().length != shown.length ||
        !ordered.every(shown.contains)) {
      return;
    }
    await settings.setInlineMessageActions([
      ...ordered,
      ...selected.where((id) => !messageActionIds.contains(id)),
    ]);
    return;
  }
  if (rowId == 'message-actions-reset') {
    await settings.setInlineMessageActions(null);
    return;
  }
  if (value is! SettingsFlag) return;
  if (rowId == 'message-actions-automatic') {
    await settings.setInlineMessageActions(
      value.on ? null : defaultInlineMessageActions,
    );
    return;
  }
  if (rowId.startsWith(_messageActionPrefix)) {
    final id = rowId.substring(_messageActionPrefix.length);
    if (!messageActionIds.contains(id)) return;
    await settings.setMessageActionVisible(id, value.on);
  }
}
