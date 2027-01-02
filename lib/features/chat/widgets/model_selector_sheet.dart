import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/model_logos.dart'
    show modelLogoCatalogRevisionProvider;

import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/models/model.dart';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';

import '../../../core/utils/model_icon_utils.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/adaptive_selection_sheet.dart';
import '../../../shared/widgets/modal_safe_area.dart';
import '../../../shared/utils/model_picker_subtitles.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/model_list_tile.dart';
import '../../../shared/widgets/sheet_handle.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/themed_sheets.dart';

import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';

import '../../direct_connections/views/ollama_model_actions.dart';
import 'model_control_labels.dart';

import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show libreChatModelSection;

import 'package:conduit_core/features/chat/models/model_selector_layout.dart';
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart'
    show isTerminalAgentModel;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        ChatSendOwner,
        ModelControlState,
        captureOpenWebUiReasoningPickTarget,
        modelControlChoicesProvider,
        selectReasoningEffortForModel,
        selectedModelControlStatesProvider,
        terminalAgentModelsProvider;
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart';
import 'package:conduit_core/utils/model_display_name.dart';
import 'package:conduit_core/utils/read_settled.dart' show forgetFailure;

class ModelSelectorSheet extends ConsumerStatefulWidget {
  const ModelSelectorSheet({
    super.key,
    required this.models,
    this.onPick,
    this.title,
    this.selectedModelId,
    this.joinedByAgents = false,
  });

  final List<Model> models;

  /// When set, tapping a model hands it to the caller instead of making it the
  /// chat's model. The same list and search serve a comparison's slots; the
  /// ordinary picker passes nothing and keeps its one-tap selection.
  final ValueChanged<Model>? onPick;

  /// The sheet's title in place of "Choose model", e.g. the comparison slot
  /// the pick is for.
  final String? title;

  /// The model to mark as chosen when [onPick] is set. A pick is for the
  /// caller's slot, so the chat's own model is not marked; null marks none.
  /// The ordinary picker ignores this and marks the chat's model.
  final String? selectedModelId;

  /// Whether the coding agents of the selected machine join [models] once they
  /// are known: a slow machine doesn't hold up the list.
  final bool joinedByAgents;

  @override
  ConsumerState<ModelSelectorSheet> createState() => ModelSelectorSheetState();
}

class ModelSelectorSheetState extends ConsumerState<ModelSelectorSheet> {
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';
  bool _showMore = false;
  final Set<String> _collapsedSections = <String>{};

  /// The chat and account this sheet opened for: it can stay open while
  /// another chat opens under it, and a pick is only for this one.
  late final ChatSendOwner _pickTarget;

  @override
  void initState() {
    super.initState();
    _pickTarget = captureChatModelPickTarget(ref);
    // The pins and the default. Nothing changes while the sheet is built.
    scheduleMicrotask(() {
      if (mounted) {
        forgetFailure(ref.container, personalizationSettingsProvider);
      }
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  /// Refused, the pins are as they were by now.
  Future<void> _togglePinnedModel(String modelId) async {
    try {
      await ref
          .read(personalizationSettingsProvider.notifier)
          .togglePinnedModel(modelId);
    } catch (_) {
      if (!mounted) return;
      UiUtils.showMessage(
        context,
        AppLocalizations.of(context)!.failedToUpdatePin,
        isError: true,
      );
    }
  }

  /// Offers [state]'s options and saves the pick to the account's settings,
  /// where the web client reads it too.
  Future<void> _showModelControlSelector(ModelControlState state) async {
    final l10n = AppLocalizations.of(context)!;
    final model = ref.read(selectedModelProvider);
    if (model == null) return;
    final control = state.control;
    final selected = await showAdaptiveSelectionSheet<String>(
      context: context,
      builder: (sheetContext) => AdaptiveSelectionSheet(
        title: modelControlTitle(l10n, control),
        initialChildSize: 0.5,
        itemCount: control.options.length,
        itemBuilder: (_, index) {
          final option = control.options[index];
          return AdaptiveSelectionTile(
            title: modelControlOptionLabel(l10n, control, option.value),
            selected: option.value == state.value,
            onTap: () => Navigator.of(sheetContext).pop(option.value),
          );
        },
      ),
    );
    if (!mounted || selected == null || selected == state.value) return;
    try {
      await ref
          .read(modelControlChoicesProvider.notifier)
          .choose(model, control.key, selected);
    } catch (_) {
      if (!mounted) return;
      AdaptiveSnackBar.show(
        context,
        message: l10n.namedActionFailed(modelControlTitle(l10n, control)),
        type: AdaptiveSnackBarType.error,
      );
    }
  }

  Future<void> _showEffortSelector() async {
    final l10n = AppLocalizations.of(context)!;
    final current = ref.read(reasoningEffortProvider);
    final policy = ref.read(reasoningEffortPolicyProvider);
    if (!policy.visible) return;
    // The chat and account this pick is for, fixed now: the sheet and the
    // preference write both outlive a chat or account switch.
    final pickTarget = captureOpenWebUiReasoningPickTarget(ref);
    final allowsCustom = policy.allowsCustom;
    final options = policy.options;
    final customMarker = '__custom__';
    final selectedValue = options.contains(current) ? current : customMarker;
    final selectionItems = <({String value, String label})>[
      for (final option in options)
        (value: option, label: _effortLabel(l10n, option)),
      if (allowsCustom)
        (value: customMarker, label: l10n.customReasoningEffort),
    ];
    final selected = await showAdaptiveSelectionSheet<String>(
      context: context,
      builder: (sheetContext) => AdaptiveSelectionSheet(
        title: l10n.reasoningEffort,
        initialChildSize: 0.68,
        itemCount: selectionItems.length,
        itemBuilder: (_, index) {
          final item = selectionItems[index];
          return AdaptiveSelectionTile(
            title: item.label,
            selected: item.value == selectedValue,
            onTap: () => Navigator.of(sheetContext).pop(item.value),
          );
        },
      ),
    );
    if (!mounted || selected == null) return;
    var effort = selected;
    if (selected == customMarker) {
      final custom = await ThemedDialogs.promptTextInput(
        context,
        title: l10n.customReasoningEffort,
        hintText: l10n.customReasoningEffortHint,
        initialValue: options.contains(current) ? null : current,
        maxLength: 64,
        textCapitalization: TextCapitalization.none,
      );
      if (!mounted || custom == null) return;
      final trimmed = custom.trim();
      if (trimmed.isEmpty) return;
      effort = trimmed;
    }
    try {
      final model = ref.read(selectedModelProvider);
      if (model == null) return;
      await selectReasoningEffortForModel(
        ref,
        model,
        normalizeReasoningEffort(effort),
        target: pickTarget,
      );
    } on FormatException catch (error) {
      if (!mounted) return;
      AdaptiveSnackBar.show(
        context,
        message: error.message,
        type: AdaptiveSnackBarType.error,
      );
    } catch (_) {
      if (!mounted) return;
      AdaptiveSnackBar.show(
        context,
        message: l10n.namedActionFailed(l10n.reasoningEffort),
        type: AdaptiveSnackBarType.error,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(modelLogoCatalogRevisionProvider);
    final agents = widget.joinedByAgents
        ? ref.watch(terminalAgentModelsProvider)
        : null;
    final models = [
      ...widget.models,
      if (agents != null && !agents.isLoading)
        for (final agent in agents.value ?? const <Model>[])
          if (!widget.models.any((model) => model.id == agent.id)) agent,
    ];
    final pinnedModelIds = ref.watch(effectivePinnedModelIdsProvider);
    final chatModelId = ref.watch(selectedModelProvider)?.id;
    final markedModelId = widget.onPick != null
        ? widget.selectedModelId
        : chatModelId;
    final l10n = AppLocalizations.of(context)!;
    final codingAgents = l10n.modelPickerCodingAgents;
    // A terminal's coding agents come last, under their own heading.
    ModelSelectorSectionKey? sectionOf(Model model) =>
        libreChatModelSection(model) ??
        (isTerminalAgentModel(model)
            ? (label: codingAgents, order: 1 << 20)
            : null);
    final layout = buildModelSelectorLayout(
      models: models,
      pinnedModelIds: pinnedModelIds,
      defaultModelId: newChatsDefault(ref.watch, models)?.id,
      selectedModelId: markedModelId,
      sectionOf: sectionOf,
      // An agent leads the list only when pinned or selected, so a short
      // account list does not lift the agents out from under their heading.
      fillsFallback: (model) => !isTerminalAgentModel(model),
    );
    final normalizedQuery = _searchQuery.trim();
    final searched = modelSelectorSearchLayout(
      layout: layout,
      models: models,
      query: _searchQuery,
      sectionOf: sectionOf,
    );
    final moreModels = searched.more
        .where(
          (model) => modelSelectorQueryMatches(l10n, model, normalizedQuery),
        )
        .toList(growable: false);
    final moreSections = [
      for (final section in searched.sections)
        ?modelSelectorSectionForQuery(l10n, section, normalizedQuery),
    ];
    final effortPolicy = ref.watch(reasoningEffortPolicyProvider);
    final modelControls = ref.watch(selectedModelControlStatesProvider);
    final selectedModel = ref.watch(selectedModelProvider);
    final supportsHermesFast =
        selectedModel != null &&
        isHermesModel(selectedModel) &&
        selectedModel.metadata?['hermesFast'] == true;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: sheetOpenSize(context, 0.72, full: 0.94),
      maxChildSize: 0.94,
      minChildSize: sheetLeastSize(context, 0.46),
      builder: (context, scrollController) => Container(
        decoration: BoxDecoration(
          color: context.conduitTheme.surfaceBackground,
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(AppBorderRadius.bottomSheet),
          ),
          boxShadow: ConduitShadows.modal(context),
        ),
        child: ModalSheetSafeArea(
          padding: const EdgeInsets.fromLTRB(
            Spacing.modalPadding,
            Spacing.sm,
            Spacing.modalPadding,
            Spacing.modalPadding,
          ),
          child: Column(
            children: [
              const SheetHandle(),
              _SelectorHeader(
                title: _showMore
                    ? l10n.moreModels
                    : widget.title ?? l10n.chooseModel,
                isBack: _showMore,
                onPressed: () {
                  if (_showMore) {
                    setState(() {
                      _showMore = false;
                      _searchQuery = '';
                      _searchController.clear();
                    });
                  } else {
                    Navigator.of(context).pop();
                  }
                },
              ),
              const SizedBox(height: Spacing.md),
              if (_showMore) ...[
                ConduitGlassSearchField(
                  controller: _searchController,
                  hintText: l10n.searchModels,
                  query: _searchQuery,
                  onChanged: (value) => setState(() => _searchQuery = value),
                  onClear: () => setState(() {
                    _searchQuery = '';
                    _searchController.clear();
                  }),
                ),
                const SizedBox(height: Spacing.md),
              ],
              Expanded(
                child: _showMore && searched.sections.isNotEmpty
                    ? ListView(
                        controller: scrollController,
                        children: [
                          if (moreModels.isNotEmpty || moreSections.isEmpty)
                            _ModelGroup(
                              models: moreModels,
                              onTogglePinnedModel: _togglePinnedModel,
                              selectedModelId: markedModelId,
                              onPick: widget.onPick,
                              pickTarget: _pickTarget,
                            ),
                          for (final section in moreSections) ...[
                            const SizedBox(height: Spacing.md),
                            _SectionToggle(
                              label: section.label,
                              // A search shows every section it matched.
                              collapsed:
                                  normalizedQuery.isEmpty &&
                                  _collapsedSections.contains(section.label),
                              onTap: normalizedQuery.isEmpty
                                  ? () => setState(() {
                                      if (!_collapsedSections.remove(
                                        section.label,
                                      )) {
                                        _collapsedSections.add(section.label);
                                      }
                                    })
                                  : null,
                            ),
                            if (normalizedQuery.isNotEmpty ||
                                !_collapsedSections.contains(section.label))
                              _ModelGroup(
                                models: section.models,
                                onTogglePinnedModel: _togglePinnedModel,
                                selectedModelId: markedModelId,
                                onPick: widget.onPick,
                                pickTarget: _pickTarget,
                              ),
                          ],
                        ],
                      )
                    : _showMore
                    ? _ModelGroup(
                        models: moreModels,
                        onTogglePinnedModel: _togglePinnedModel,
                        scrollController: scrollController,
                        selectedModelId: markedModelId,
                        onPick: widget.onPick,
                        pickTarget: _pickTarget,
                      )
                    : ListView(
                        controller: scrollController,
                        children: [
                          _ModelGroup(
                            models: layout.featured,
                            onTogglePinnedModel: _togglePinnedModel,
                            selectedModelId: markedModelId,
                            onPick: widget.onPick,
                            pickTarget: _pickTarget,
                          ),
                          const SizedBox(height: Spacing.md),
                          if (widget.onPick == null &&
                              effortPolicy.visible) ...[
                            _ActionCard(
                              icon: Platform.isIOS
                                  ? CupertinoIcons.timer
                                  : Icons.schedule_rounded,
                              title: l10n.reasoningEffort,
                              subtitle: _effortLabel(
                                l10n,
                                ref.watch(reasoningEffortProvider),
                              ),
                              onTap: _showEffortSelector,
                            ),
                          ],
                          if (widget.onPick == null && supportsHermesFast) ...[
                            const SizedBox(height: Spacing.md),
                            _ActionCard(
                              icon: Platform.isIOS
                                  ? CupertinoIcons.bolt
                                  : Icons.bolt_rounded,
                              title: l10n.hermesFastTier,
                              subtitle:
                                  ref.watch(hermesFastTierSelectionProvider)
                                  ? l10n.hermesFastTierOn
                                  : l10n.hermesFastTierOff,
                              toggled: ref.watch(
                                hermesFastTierSelectionProvider,
                              ),
                              onTap: () {
                                final enabled = ref.read(
                                  hermesFastTierSelectionProvider,
                                );
                                ref
                                    .read(
                                      hermesFastTierSelectionProvider.notifier,
                                    )
                                    .set(!enabled);
                              },
                            ),
                          ],
                          if (widget.onPick == null)
                            for (final control in modelControls) ...[
                              const SizedBox(height: Spacing.md),
                              _ActionCard(
                                icon: Platform.isIOS
                                    ? CupertinoIcons.slider_horizontal_3
                                    : Icons.tune_rounded,
                                title: modelControlTitle(l10n, control.control),
                                subtitle: modelControlOptionLabel(
                                  l10n,
                                  control.control,
                                  control.value,
                                ),
                                onTap: () => _showModelControlSelector(control),
                              ),
                            ],
                          if (layout.more.isNotEmpty ||
                              layout.sections.isNotEmpty) ...[
                            const SizedBox(height: Spacing.md),
                            _ActionCard(
                              icon: Platform.isIOS
                                  ? CupertinoIcons.ellipsis
                                  : Icons.more_horiz_rounded,
                              title: l10n.moreModels,
                              onTap: () => setState(() => _showMore = true),
                            ),
                          ],
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _effortLabel(AppLocalizations l10n, String effort) =>
    reasoningEffortDisplayLabel(l10n, effort);

@visibleForTesting
String reasoningEffortLabelForTest(AppLocalizations l10n, String effort) =>
    _effortLabel(l10n, effort);

/// Whether [query] is in what [model]'s row shows, or in its name or id as
/// they are.
@visibleForTesting
bool modelSelectorQueryMatches(
  AppLocalizations l10n,
  Model model,
  String query,
) {
  if (query.trim().isEmpty) return true;
  return modelSearchMatches(query, [
    model.name,
    model.id,
    displayNameForModel(model),
    ?modelPickerSubtitleText(l10n, model),
    ?directModelSourceLabel(model),
    ...model.modelTags,
  ]);
}

/// [section] as a search for [query] shows it: whole when its label
/// matches, else only the models that match; null when nothing does.
@visibleForTesting
ModelSelectorSection? modelSelectorSectionForQuery(
  AppLocalizations l10n,
  ModelSelectorSection section,
  String query,
) {
  if (modelSearchMatches(query, [section.label])) return section;
  final models = section.models
      .where((model) => modelSelectorQueryMatches(l10n, model, query))
      .toList(growable: false);
  return models.isEmpty
      ? null
      : ModelSelectorSection(label: section.label, models: models);
}

/// A section's title in the more-models list, which folds the section away.
class _SectionToggle extends StatefulWidget {
  const _SectionToggle({
    required this.label,
    required this.collapsed,
    required this.onTap,
  });

  final String label;
  final bool collapsed;
  final VoidCallback? onTap;

  @override
  State<_SectionToggle> createState() => _SectionToggleState();
}

class _SectionToggleState extends State<_SectionToggle> {
  bool _showFocus = false;

  @override
  Widget build(BuildContext context) {
    final onTap = widget.onTap;
    final label = widget.label;
    final collapsed = widget.collapsed;
    // One node that screen readers announce and can activate, and a focus
    // stop so a keyboard or switch can open and close the section too.
    return Semantics(
      container: true,
      child: FocusableActionDetector(
        enabled: onTap != null,
        // A keyboard user sees which heading Enter or Space will fold.
        onShowFocusHighlight: (show) => setState(() => _showFocus = show),
        mouseCursor: onTap != null
            ? SystemMouseCursors.click
            : MouseCursor.defer,
        actions: <Type, Action<Intent>>{
          if (onTap != null)
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                onTap();
                return null;
              },
            ),
        },
        child: Semantics(
          button: onTap != null,
          expanded: onTap == null ? null : !collapsed,
          label: label,
          onTap: onTap,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppBorderRadius.sm),
                border: Border.all(
                  color: _showFocus
                      ? context.conduitTheme.accentGraphic
                      : const Color(0x00000000),
                  width: 2,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Spacing.sm,
                  vertical: Spacing.xs,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        label,
                        style: AppTypography.labelMediumStyle.copyWith(
                          fontWeight: FontWeight.w600,
                          color: context.conduitTheme.textSecondary,
                        ),
                      ),
                    ),
                    if (onTap != null)
                      Icon(
                        collapsed
                            ? (Platform.isIOS
                                  ? CupertinoIcons.chevron_right
                                  : Icons.chevron_right)
                            : (Platform.isIOS
                                  ? CupertinoIcons.chevron_down
                                  : Icons.expand_more),
                        size: 18,
                        color: context.conduitTheme.iconSecondary,
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SelectorHeader extends StatelessWidget {
  const _SelectorHeader({
    required this.title,
    required this.isBack,
    required this.onPressed,
  });

  final String title;
  final bool isBack;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 44,
    child: Stack(
      alignment: Alignment.center,
      children: [
        Semantics(
          header: true,
          child: Text(
            title,
            style: AppTypography.titleLargeStyle.copyWith(
              fontSize: 18,
              height: 1.22,
              fontWeight: FontWeight.w600,
              color: context.conduitTheme.textPrimary,
            ),
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: isBack
              ? ConduitIconButton(
                  onPressed: onPressed,
                  tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                  icon: Platform.isIOS
                      ? CupertinoIcons.back
                      : Icons.arrow_back_rounded,
                )
              : SheetCloseButton(
                  onPressed: onPressed,
                  tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                ),
        ),
      ],
    ),
  );
}

class _ModelGroup extends ConsumerWidget {
  const _ModelGroup({
    required this.models,
    required this.onTogglePinnedModel,
    required this.selectedModelId,
    required this.pickTarget,
    this.scrollController,
    this.onPick,
  });

  final List<Model> models;
  final Future<void> Function(String modelId) onTogglePinnedModel;
  final String? selectedModelId;
  final ChatSendOwner pickTarget;
  final ScrollController? scrollController;
  final ValueChanged<Model>? onPick;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(modelLogoCatalogRevisionProvider);
    if (models.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: Spacing.xxl),
        child: Center(
          child: Semantics(
            liveRegion: true,
            child: Text(
              AppLocalizations.of(context)!.noResults,
              textAlign: TextAlign.center,
              style: context.conduitTheme.bodyMedium?.copyWith(
                color: context.conduitTheme.textSecondary,
              ),
            ),
          ),
        ),
      );
    }
    final pinnedModelIds = ref.watch(effectivePinnedModelIdsProvider);
    final canToggle = ref.watch(canTogglePinnedModelsProvider);
    final api = ref.watch(apiServiceProvider);
    final directRegistry = ref.watch(directModelRegistryProvider);
    final profiles =
        ref.watch(directConnectionProfilesProvider).value ??
        const <DirectConnectionProfile>[];
    final l10n = AppLocalizations.of(context)!;

    Widget buildRow(int index) => _buildModelRow(
      context: context,
      ref: ref,
      model: models[index],
      isLast: index == models.length - 1,
      selectedModelId: selectedModelId,
      pinnedModelIds: pinnedModelIds,
      canToggle: canToggle,
      onPick: onPick,
      api: api,
      directRegistry: directRegistry,
      profiles: profiles,
      l10n: l10n,
    );

    return ConduitCard(
      padding: const EdgeInsets.all(Spacing.xs),
      child: scrollController == null
          ? Column(
              children: [
                for (var index = 0; index < models.length; index++)
                  buildRow(index),
              ],
            )
          : ListView.builder(
              controller: scrollController,
              itemCount: models.length,
              itemBuilder: (context, index) => buildRow(index),
            ),
    );
  }

  Widget _buildModelRow({
    required BuildContext context,
    required WidgetRef ref,
    required Model model,
    required bool isLast,
    required String? selectedModelId,
    required List<String> pinnedModelIds,
    required bool canToggle,
    required ValueChanged<Model>? onPick,
    required ApiService? api,
    required DirectModelRegistry directRegistry,
    required List<DirectConnectionProfile> profiles,
    required AppLocalizations l10n,
  }) {
    final binding = directRegistry.resolve(model);
    final profile = binding == null
        ? null
        : profiles.where((item) => item.id == binding.profileId).firstOrNull;
    final lifecycleEnabled =
        binding?.adapterKey == kOllamaAdapterKey &&
        binding?.source == DirectModelSource.device &&
        profile?.supportsOllamaModelLifecycle == true;
    final lifecycle = lifecycleEnabled
        ? ref.watch(ollamaModelLifecycleProvider(binding!.profileId))
        : null;
    final remoteModelId = binding?.remoteModelId ?? '';
    final isLoaded = lifecycle?.value?.isLoaded(remoteModelId) ?? false;
    final isBusy =
        lifecycle?.isLoading == true ||
        (lifecycle?.value?.isBusy(remoteModelId) ?? false);
    final isPinned = pinnedModelIds.contains(model.id);
    final pinLabel = isPinned ? l10n.unpin : l10n.pin;

    return Column(
      children: [
        ConduitContextMenu(
          actions: canToggle
              ? [
                  ConduitContextMenuAction(
                    cupertinoIcon: isPinned
                        ? CupertinoIcons.pin_slash
                        : CupertinoIcons.pin,
                    sfSymbol: isPinned ? 'pin.slash' : 'pin',
                    materialIcon: isPinned
                        ? Icons.push_pin_outlined
                        : Icons.push_pin_rounded,
                    label: pinLabel,
                    onSelected: () => onTogglePinnedModel(model.id),
                  ),
                ]
              : const [],
          child: Semantics(
            // The menu takes a long press, which not every screen reader offers.
            customSemanticsActions: canToggle
                ? {
                    CustomSemanticsAction(label: pinLabel): () =>
                        unawaited(onTogglePinnedModel(model.id)),
                  }
                : null,
            child: ModelListTile(
              model: model,
              isSelected: selectedModelId == model.id,
              isPinned: isPinned,
              isLoaded: isLoaded,
              iconUrl: resolveModelIconUrlForModel(api, model),
              trailing: lifecycleEnabled && profile != null
                  ? OllamaModelActionsButton(
                      profileId: binding!.profileId,
                      remoteModelId: remoteModelId,
                      modelName: model.name,
                      isLoaded: isLoaded,
                      isStatusKnown: lifecycle?.hasValue ?? false,
                      isBusy: isBusy,
                      currentKeepAlive: profile.ollamaKeepAliveFor(remoteModelId),
                      supportsLifecycle: lifecycleEnabled,
                      isCloud: false,
                      currentThinking: profile.ollamaThinkingFor(remoteModelId),
                    )
                  : null,
              onTap: () {
                if (onPick != null) {
                  onPick(model);
                } else {
                  applyChatModelPick(ref, model, target: pickTarget);
                }
                Navigator.of(context).pop();
              },
            ),
          ),
        ),
        if (!isLast)
          Divider(
            height: 1,
            indent: 52,
            color: context.conduitTheme.dividerColor,
          ),
      ],
    );
  }
}

class _ActionCard extends StatelessWidget {
  const _ActionCard({
    required this.icon,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.toggled,
  });

  final IconData icon;
  final String title;
  final String? subtitle;

  /// Whether what the card turns on and off is on: a screen reader hears it
  /// in place of [subtitle].
  final bool? toggled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    child: ConduitCard(
      onTap: onTap,
      padding: const EdgeInsets.all(Spacing.md),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: context.conduitTheme.surfaceContainerHighest,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Icon(icon, color: context.conduitTheme.textPrimary),
          ),
          const SizedBox(width: Spacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: AppTypography.bodyLargeStyle.copyWith(
                    fontSize: 16,
                    height: 1.35,
                    fontWeight: FontWeight.w500,
                    color: context.conduitTheme.textPrimary,
                  ),
                ),
                if (subtitle != null)
                  Semantics(
                    toggled: toggled,
                    excludeSemantics: toggled != null,
                    child: Text(
                      subtitle!,
                      style: AppTypography.bodyMediumStyle.copyWith(
                        fontSize: 14,
                        height: 1.35,
                        color: context.conduitTheme.accentText,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Icon(
            Platform.isIOS ? CupertinoIcons.chevron_right : Icons.chevron_right,
            color: context.conduitTheme.iconSecondary,
          ),
        ],
      ),
    ),
  );
}
