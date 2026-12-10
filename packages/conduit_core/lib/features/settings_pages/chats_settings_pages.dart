/// Settings › Chats and the two pages under it the core describes: Message
/// Actions and Quick Actions. What each row is, and what it does.
library;

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/services/quick_pill_catalog.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';

import 'models/settings_page.dart';

const settingsChatsPageId = 'chats';
const settingsMessageActionsPageId = 'message-actions';
const settingsQuickPillsPageId = 'quick-pills';

/// Pages the Chats page leads to that the core does not describe yet.
const settingsDefaultModelPageId = 'default-model';
const settingsImageGenerationModelPageId = 'default-image-generation-model';
const settingsPromptOverridesPageId = 'advanced-prompt-overrides';

const _messageActionPrefix = 'message-action:';
const _quickPillPrefix = 'quick-pill:';
const _messageActionsReorderId = 'message-actions-reorder';
const _androidAssistantTriggerId = 'android-assistant-trigger';

/// Where what a page waits on from the server stands.
enum SettingsLoad {
  /// Nothing to show yet.
  loading,
  ready,
  failed,
}

/// [value] as a page sees it. A refresh or a retry that still has the last
/// answer shows that answer, and one with none is still loading, as a
/// reader of the provider's `future` waits either out. An answer kept
/// while the provider loads again because what it reads changed (another
/// account, another server) is the last one's, and is not shown. Only a
/// failure that is not being tried again fails the page.
SettingsLoad settingsLoadOf(AsyncValue<Object?> value) {
  if (value.isLoading) {
    return value.hasValue && !value.isReloading
        ? SettingsLoad.ready
        : SettingsLoad.loading;
  }
  return value.hasError ? SettingsLoad.failed : SettingsLoad.ready;
}

SettingsRow _loadingRow(CoreStrings strings, String pageId) => SettingsRow(
  id: '$pageId-loading',
  title: strings.loadingShort,
  symbol: 'ellipsis.circle',
  kind: SettingsRowKind.info,
);

SettingsRow _errorRow(CoreStrings strings, String pageId) => SettingsRow(
  id: '$pageId-error',
  title: strings.unableToLoadOpenWebuiSettings,
  symbol: 'exclamationmark.triangle',
  kind: SettingsRowKind.info,
);

SettingsRow _toggle(
  String id,
  String title,
  bool on, {
  String? subtitle,
  String symbol = 'circle',
}) => SettingsRow(
  id: id,
  title: title,
  subtitle: subtitle,
  symbol: symbol,
  kind: SettingsRowKind.toggle,
  value: SettingsValue.flag(on),
);

/// The name [models] gives [modelId]; the id itself for a model no longer
/// listed, and null for none chosen.
String? _modelName(List<Model> models, String? modelId) {
  if (modelId == null || modelId.isEmpty) return null;
  for (final model in models) {
    if (model.id == modelId) return model.name;
  }
  return modelId;
}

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
  List<Model> models = const <Model>[],
  List<Tool> tools = const <Tool>[],
  List<ToggleFilter> filters = const <ToggleFilter>[],
}) {
  final messageActions = SettingsRow(
    id: settingsMessageActionsPageId,
    title: strings.messageActionsTitle,
    symbol: 'ellipsis.circle',
    opens: settingsMessageActionsPageId,
  );
  final behavior = <SettingsSection>[
    SettingsSection(
      rows: [
        _toggle(
          'send-on-enter',
          strings.sendOnEnter,
          settings.sendOnEnter,
          subtitle: strings.sendOnEnterDescription,
          symbol: 'paperplane',
        ),
        _toggle(
          'composer-notes-button',
          strings.showComposerNotesButton,
          settings.showComposerNotesButton,
          subtitle: strings.showComposerNotesButtonDescription,
          symbol: 'note.text.badge.plus',
        ),
        _toggle(
          'composer-model-name',
          strings.showModelNameInComposer,
          settings.showModelNameInComposer,
          subtitle: strings.showModelNameInComposerDescription,
          symbol: 'text.cursor',
        ),
      ],
    ),
    SettingsSection(
      rows: [
        _toggle(
          'computer-enabled',
          strings.computerTitle,
          settings.computerEnabled,
          subtitle: strings.computerEnabledDescription,
          symbol: 'display',
        ),
        _toggle(
          'temporary-chat-default',
          strings.temporaryChatByDefault,
          settings.temporaryChatByDefault,
          subtitle: strings.temporaryChatByDefaultDescription,
          symbol: 'clock.arrow.circlepath',
        ),
        _toggle(
          'citation-show-titles',
          strings.citationShowTitles,
          settings.citationShowTitles,
          subtitle: strings.citationShowTitlesDescription,
          symbol: 'link',
        ),
        _toggle(
          'disable-haptics-streaming',
          strings.disableHapticsWhileStreaming,
          settings.disableHapticsWhileStreaming,
          subtitle: strings.disableHapticsWhileStreamingDescription,
          symbol: 'waveform.path',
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
            symbol: 'sparkles',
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
      _toggle(
        'advanced-features',
        strings.advancedFeatures,
        settings.advancedFeaturesEnabled,
        subtitle: strings.advancedFeaturesDescription,
        symbol: 'gearshape.2',
      ),
    ],
  );

  switch (load) {
    case SettingsLoad.loading:
      return SettingsPage(
        id: settingsChatsPageId,
        title: strings.sidebarChatsTab,
        subtitle: strings.loadingShort,
        sections: [
          SettingsSection(rows: [_loadingRow(strings, settingsChatsPageId)]),
        ],
      );
    case SettingsLoad.failed:
      return SettingsPage(
        id: settingsChatsPageId,
        title: strings.sidebarChatsTab,
        sections: [
          SettingsSection(rows: [messageActions]),
          ...behavior,
          SettingsSection(rows: [_errorRow(strings, settingsChatsPageId)]),
          advanced,
        ],
      );
    case SettingsLoad.ready:
      break;
  }

  final openRouterImages = models.any(
    (model) =>
        model.capabilities?['openrouter'] == true &&
        model.capabilities?['image_generation'] == true,
  );
  final chosenPills = availableQuickPills(
    settings.quickPills,
    quickPillCandidates(tools: tools, filters: filters),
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
            symbol: 'wand.and.stars',
            opens: settingsDefaultModelPageId,
          ),
          if (openRouterImages)
            SettingsRow(
              id: settingsImageGenerationModelPageId,
              title: strings.defaultImageGenerationModel,
              subtitle:
                  settings.openRouterImageGenerationModel ??
                  strings.openRouterDefaultImageGenerationModel,
              symbol: 'photo.on.rectangle',
              opens: settingsImageGenerationModelPageId,
            ),
          // Only an Open WebUI composer draws quick pills.
          if (openWebUiAccount)
            SettingsRow(
              id: settingsQuickPillsPageId,
              title: strings.quickActionsDescription,
              subtitle: strings.quickActionsSelectedCount(chosenPills.length),
              symbol: 'bolt',
              opens: settingsQuickPillsPageId,
            ),
          messageActions,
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
              symbol: 'cube.box',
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
List<({String id, String label, String symbol})> messageActionRows(
  CoreStrings strings,
) => [
  for (final id in messageActionIds)
    switch (id) {
      'copy' => (id: id, label: strings.copy, symbol: 'square.on.square'),
      'tts' => (id: id, label: strings.ttsListen, symbol: 'speaker.wave.2'),
      'regenerate' => (
        id: id,
        label: strings.regenerate,
        symbol: 'arrow.clockwise',
      ),
      'retry-without-effort' => (
        id: id,
        label: strings.retryWithoutReasoningEffort,
        symbol: 'slash.circle',
      ),
      'merge' => (
        id: id,
        label: strings.chatMergeResponsesAction,
        symbol: 'arrow.triangle.merge',
      ),
      'usage' => (id: id, label: strings.usageInfo, symbol: 'info.circle'),
      'fork' => (
        id: id,
        label: strings.chatBranchForkChat,
        symbol: 'arrow.triangle.branch',
      ),
      'share' => (
        id: id,
        label: strings.shareSystemSheet,
        symbol: 'square.and.arrow.up',
      ),
      'delete' => (id: id, label: strings.delete, symbol: 'trash'),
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
  SettingsRow row(({String id, String label, String symbol}) action, bool on) =>
      _toggle(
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
          _toggle(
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
            symbol: 'arrow.counterclockwise',
          ),
        ],
      ),
    ],
  );
}

/// Settings › Chats › Quick Actions: the pills the composer keeps at hand.
/// [load] is where the server's tools stand.
SettingsPage buildQuickPillsPage(
  CoreStrings strings, {
  required AppSettings settings,
  required SettingsLoad load,
  List<Tool> tools = const <Tool>[],
  List<ToggleFilter> filters = const <ToggleFilter>[],
}) {
  final List<SettingsRow> rows;
  switch (load) {
    case SettingsLoad.loading:
      rows = [_loadingRow(strings, settingsQuickPillsPageId)];
    case SettingsLoad.failed:
      rows = [_errorRow(strings, settingsQuickPillsPageId)];
    case SettingsLoad.ready:
      final selected = availableQuickPills(
        settings.quickPills,
        quickPillCandidates(tools: tools, filters: filters),
      ).toSet();
      rows = [
        _toggle(
          '$_quickPillPrefix$quickPillWebId',
          strings.web,
          selected.contains(quickPillWebId),
          symbol: 'magnifyingglass',
        ),
        _toggle(
          '$_quickPillPrefix$quickPillImageId',
          strings.imageGen,
          selected.contains(quickPillImageId),
          symbol: 'photo',
        ),
        // A tool's or a filter's name is the server's, shown as written.
        for (final tool in tools)
          _toggle(
            '$_quickPillPrefix${tool.id}',
            tool.name,
            selected.contains(tool.id),
            symbol: 'puzzlepiece.extension',
          ),
        for (final filter in filters)
          _toggle(
            '$_quickPillPrefix${quickPillFilterId(filter.id)}',
            filter.name,
            selected.contains(quickPillFilterId(filter.id)),
            symbol: 'sparkles',
          ),
        if (selected.isNotEmpty)
          SettingsRow(
            id: 'quick-pills-clear',
            title: strings.clear,
            subtitle: strings.quickActionsDescription,
            symbol: 'xmark.circle',
            destructive: true,
          ),
      ];
  }
  return SettingsPage(
    id: settingsQuickPillsPageId,
    title: strings.quickActionsDescription,
    sections: [SettingsSection(rows: rows)],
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
        models: models.value ?? const <Model>[],
        tools: tools.value ?? const <Tool>[],
        filters: _filtersOf(ref.watch(selectedModelProvider)),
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
        case 'temporary-chat-default':
          await settings.setTemporaryChatByDefault(on);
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
        await settings.setQuickPills(const <String>[]);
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
