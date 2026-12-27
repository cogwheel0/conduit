import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/features/chat/services/url_context.dart';
import 'package:conduit_core/features/chat/views/chat_page_rules.dart'
    show shouldShowTemporaryChatAction;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/folder_settings_access.dart';
import 'package:conduit_core/models/model.dart';

import 'package:conduit_core/providers/app_providers.dart';

import '../../../core/services/haptic_service.dart';
import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/services/native_sheet_hydration_service.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../shared/services/user_friendly_error_handler.dart';

import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/features/workspace/widgets/resource_sharing_sheet.dart';
import 'package:conduit/features/workspace/widgets/workspace_access_grants.dart'
    show WorkspaceAccessOwner;
import 'package:conduit_core/features/sharing/models/resource_access.dart';

import '../../../l10n/app_localizations.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

import '../../../shared/theme/conduit_input_styles.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/adaptive_glass.dart';
import '../../../shared/utils/platform_scroll_physics.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/utils/not_reached_message.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/utils/uncovered_page.dart';
import '../../../core/services/media_upload_controller.dart';

import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../../../shared/widgets/adaptive_route_shell.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart';
import '../../../shared/widgets/chrome_gradient_fade.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/conduit_loading.dart';
import '../../../shared/widgets/measure_size.dart';
import '../../../shared/widgets/middle_ellipsis_text.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../../shared/widgets/sheet_handle.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/themed_sheets.dart';

import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    as chat;
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';

import '../../chat/services/once_stored.dart';
import '../../chat/services/clipboard_attachment_service.dart';
import '../../chat/services/file_attachment_service.dart';
import '../../chat/widgets/chat_comparison_widgets.dart'
    show comparisonAdmissionMessage;
import '../../chat/widgets/chat_backend_not_ready_notice.dart';
import '../../chat/widgets/hermes_files_refused_notice.dart';
import '../../chat/widgets/temporary_chat_refused_notice.dart';
import '../../chat/widgets/model_selector_sheet.dart';
import '../../chat/widgets/context_attachment_widget.dart';
import '../../chat/widgets/file_attachment_widget.dart';
import '../../chat/widgets/modern_chat_input.dart';
import '../../chat/widgets/server_file_picker_sheet.dart';
import '../../chat/voice_call/presentation/voice_call_launcher.dart';
import '../../chat/voice_mode/voice_mode_error_text.dart';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show isLibreChatModel;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';

import '../providers/conversation_selection_provider.dart';
import '../utils/chat_list_back.dart';
import '../widgets/sidebar_page_leading_button.dart';
import '../widgets/conversation_tile.dart';
import '../widgets/folder_icon.dart';
import '../widgets/folder_project_settings_sheet.dart';

typedef FolderPastedAttachmentUploader = Future<void> Function(
  LocalAttachment attachment,
  int fileSize,
);
typedef FolderPastedAttachmentRollback = Future<void> Function(
  LocalAttachment attachment,
);

@visibleForTesting
Future<void> acceptFolderPastedAttachments({
  required List<LocalAttachment> attachments,
  required void Function(List<LocalAttachment>) addFiles,
  required FolderPastedAttachmentUploader upload,
  required FolderPastedAttachmentRollback rollback,
}) => acceptPastedAttachments(
  attachments: attachments,
  addFiles: addFiles,
  upload: upload,
  rollback: rollback,
  logScope: 'navigation/folder',
);

/// Displays a folder-focused page with its direct child folders and chats.
class FolderPage extends ConsumerStatefulWidget {
  const FolderPage({super.key, required this.folderId});

  final String folderId;

  @override
  ConsumerState<FolderPage> createState() => _FolderPageState();
}

class _FolderPageState extends ConsumerState<FolderPage> with UncoveredPage {
  bool _isSendingComposerMessage = false;
  double _inputHeight = 0;
  int _composerResetNonce = 0;

  @override
  void initState() {
    super.initState();
    _scheduleFolderDraftPriming(widget.folderId);
  }

  @override
  void didUpdateWidget(covariant FolderPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.folderId != widget.folderId) {
      _scheduleFolderDraftPriming(widget.folderId);
    }
  }

  void _scheduleFolderDraftPriming(String folderId) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.folderId != folderId) {
        return;
      }
      _primeFolderDraftState(resetComposer: true);
    });
  }

  void _primeFolderDraftState({bool resetComposer = false}) {
    chat.clearSelectedFiltersForConversationBoundary(ref);
    ref.read(pendingFolderIdProvider.notifier).set(widget.folderId);
    ref.read(chat.chatMessagesProvider.notifier).clearMessages();
    ref.read(activeConversationProvider.notifier).clear();
    ref.read(contextAttachmentsProvider.notifier).clear();
    _clearAttachmentsForConversationBoundary();
    try {
      ref.read(chat.prefilledInputTextProvider.notifier).clear();
    } catch (_) {}

    ref.read(temporaryChatEnabledProvider.notifier).startNewChat();

    if (resetComposer && mounted) {
      setState(() => _composerResetNonce++);
    }

    // The draft's one model resolution: the folder's saved default when the
    // server still offers one, otherwise the user's own default.
    ref.read(folderDraftModelNoticeProvider.notifier).clear();
    ref.read(folderDraftComparisonNoticeProvider.notifier).clear();
    ref.read(folderDraftComparisonProvider.notifier).clear();
    unawaited(chat.restoreFolderDraftModel(ref, widget.folderId));
  }

  String _formatModelDisplayName(String name) => name.trim();

  AdaptiveAppBar _buildAdaptiveAppBar(
    BuildContext context,
    AppLocalizations l10n,
    Folder? folder,
  ) {
    final tintColor = context.conduitTheme.textPrimary;
    final menuItems = folder == null
        ? const <AdaptivePopupMenuEntry>[]
        : _buildFolderToolbarMenuItems(folder, l10n);
    final hasOverflowMenu = menuItems.isNotEmpty;
    final maxModelWidth = resolveConduitAdaptiveLeadingPillWidth(
      context,
      trailingActionCount: hasOverflowMenu ? 3 : 2,
      maxWidth: kConduitAdaptiveToolbarMaxModelSelectorWidth,
    );
    final title = _buildFolderToolbarTitle(
      context: context,
      l10n: l10n,
      maxModelWidth: maxModelWidth,
    );
    final isTemporary = ref.watch(temporaryChatEnabledProvider);
    final model = ref.watch(selectedModelProvider);
    final showTemporaryToggle = shouldShowTemporaryChatAction(
      isHermes: model != null && isHermesModel(model),
      activeConversation: null,
      temporaryChatEnforced: ref.watch(temporaryChatEnforcedProvider),
      temporaryChatAllowed: mayStartTemporaryChat(ref.watch, model),
      isLibreChat: model != null && isLibreChatModel(model),
      isTemporary: isTemporary,
    );
    void onMenuSelected(String action) {
      if (folder != null) {
        _handleFolderToolbarSelection(folder, action);
      }
    }

    final actions = _buildFolderToolbarActionWidgets(
      context,
      folder: folder,
      isTemporary: isTemporary,
      showTemporaryToggle: showTemporaryToggle,
      menuItems: menuItems,
      onMenuSelected: onMenuSelected,
    );
    // The menu holds only what this account may do: Edit Folder for the
    // owner, Share folder for anyone who may edit access, and Project
    // settings for anyone who can write (an owner or a write grant). System
    // Prompt is offered on its own only when Project settings can't edit it.
    final nativeMenuAction = folder == null || menuItems.isEmpty
        ? null
        : buildConduitNativeToolbarMenuAction<String>(
            iosSymbol: 'ellipsis',
            accessibilityLabel: l10n.more,
            tintColor: tintColor,
            items: menuItems,
            onSelected: onMenuSelected,
          );
    final nativeActions = <ConduitNativeToolbarAction>[
      if (showTemporaryToggle)
        ConduitNativeToolbarAction(
          iosSymbol: isTemporary ? 'eye.slash' : 'eye',
          accessibilityLabel: UiUtils.temporaryChatLabel(l10n, on: isTemporary),
          tintColor: isTemporary ? context.conduitTheme.info : tintColor,
          onPressed: _toggleTemporaryChat,
        ),
      // A read-grant shared folder cannot receive new chats.
      if (folder == null || folder.canWrite)
        ConduitNativeToolbarAction(
          iosSymbol: 'square.and.pencil',
          accessibilityLabel: l10n.newChat,
          tintColor: tintColor,
          onPressed: _handleNewChat,
        ),
      ?nativeMenuAction,
    ];
    final useNativeActionGroup =
        Platform.isIOS &&
        conduitSupportsNativeGlass() &&
        (folder == null || nativeMenuAction != null);
    return buildConduitCenteredAdaptiveAppBar(
      context: context,
      tintColor: tintColor,
      leading: SidebarPageLeadingButton(
        fallback: Routes.chat,
        onMenu: _toggleDrawer,
        menuButtonKey: const ValueKey<String>('folder-page-drawer-button'),
        iconColor: tintColor,
      ),
      title: title,
      actions: actions,
      cupertinoTrailing: useNativeActionGroup
          ? ConduitNativeToolbarActionGroup(actions: nativeActions)
          : Row(mainAxisSize: MainAxisSize.min, children: actions),
      centerTitle: false,
    );
  }

  Widget _buildFolderToolbarTitle({
    required BuildContext context,
    required AppLocalizations l10n,
    required double maxModelWidth,
  }) {
    // A draft that starts comparing its project's two saved models names both.
    final comparing = ref.watch(chat.folderDraftComparisonModelsProvider);
    final label = comparing != null
        ? comparing
              .map((model) => _formatModelDisplayName(model.name))
              .join(' + ')
        : _formatModelDisplayName(
            ref.watch(selectedModelProvider)?.name ?? l10n.chooseModel,
          );

    return ConduitAdaptiveAppBarModelSelector(
      key: const ValueKey<String>('folder-page-model-selector'),
      label: label,
      maxWidth: maxModelWidth,
      onPressed: () => covering(_showModelSelector()),
    );
  }

  List<Widget> _buildFolderToolbarActionWidgets(
    BuildContext context, {
    required Folder? folder,
    required bool isTemporary,
    required bool showTemporaryToggle,
    required List<AdaptivePopupMenuEntry> menuItems,
    required ValueChanged<String> onMenuSelected,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final actions = buildConduitAdaptiveToolbarActionWidgets([
      if (showTemporaryToggle)
        ConduitAdaptiveAppBarIconButton(
          key: const ValueKey<String>('folder-page-temp-button'),
          icon: isTemporary
              ? (Platform.isIOS
                    ? CupertinoIcons.eye_slash
                    : Icons.visibility_off)
              : (Platform.isIOS
                    ? CupertinoIcons.eye
                    : Icons.visibility_outlined),
          iconColor: isTemporary
              ? context.conduitTheme.info
              : context.conduitTheme.textPrimary,
          semanticLabel: UiUtils.temporaryChatLabel(l10n, on: isTemporary),
          onPressed: _toggleTemporaryChat,
        ),
      // A read-grant shared folder cannot receive new chats.
      if (folder == null || folder.canWrite)
        ConduitAdaptiveAppBarIconButton(
          key: const ValueKey<String>('folder-page-new-chat-button'),
          icon: Platform.isIOS ? CupertinoIcons.create : Icons.add_comment,
          iconColor: context.conduitTheme.textPrimary,
          semanticLabel: l10n.newChat,
          onPressed: _handleNewChat,
        ),
      if (folder != null && menuItems.isNotEmpty)
        _FolderToolbarPopupButton(
          tintColor: context.conduitTheme.textPrimary,
          items: menuItems,
          onSelected: onMenuSelected,
        ),
    ]);

    return actions;
  }

  void _toggleTemporaryChat() {
    ConduitHaptics.selectionClick();
    final current = ref.read(temporaryChatEnabledProvider);
    ref.read(temporaryChatEnabledProvider.notifier).set(!current);
  }

  bool _canShareFolder(Folder folder) {
    if (!folder.canManageFolderAccess(ref.watch(currentUserProvider2)?.role)) {
      return false;
    }
    return ref
            .watch(workspaceCapabilitiesProvider)
            .value
            ?.folders
            .section
            .share ==
        true;
  }

  /// Project settings edits the system prompt too when the account may change
  /// it there, so the separate System Prompt item is then left out.
  bool _projectSettingsCoverSystemPrompt(Folder folder) =>
      folder.canEditProjectPrompt(
        ref
                .watch(chat.openWebUiChatSettingsAccessProvider)
                .asData
                ?.value
                .canEditSystemPrompt ??
            false,
      );

  List<AdaptivePopupMenuEntry> _buildFolderToolbarMenuItems(
    Folder folder,
    AppLocalizations l10n,
  ) => [
    // Edit Folder / System Prompt are owner operations.
    if (folder.canRenameFolder) ...[
      AdaptivePopupMenuItem<String>(
        value: 'edit-folder',
        label: l10n.editFolder,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'pencil',
          materialIcon: Icons.edit_outlined,
        ),
      ),
      if (!_projectSettingsCoverSystemPrompt(folder))
        AdaptivePopupMenuItem<String>(
          value: 'system-prompt',
          label: l10n.systemPrompt,
          icon: conduitAdaptivePopupMenuIcon(
            iosSymbol: 'text.bubble',
            materialIcon: Icons.notes_outlined,
          ),
        ),
    ],
    if (_canShareFolder(folder))
      AdaptivePopupMenuItem<String>(
        value: 'share-folder',
        label: l10n.folderShareSettings,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'person.badge.plus',
          materialIcon: Icons.person_add_alt_1_outlined,
        ),
      ),
    if (folder.canWrite)
      AdaptivePopupMenuItem<String>(
        value: 'project-settings',
        label: l10n.folderProjectSettings,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'slider.horizontal.3',
          materialIcon: Icons.tune,
        ),
      ),
  ];

  void _handleFolderToolbarSelection(Folder folder, String action) {
    ConduitHaptics.selectionClick();
    _dismissComposerFocus();

    switch (action) {
      case 'edit-folder':
        unawaited(covering(_showEditFolderSheet(folder)));
        return;
      case 'system-prompt':
        unawaited(covering(_showSystemPromptSheet(folder)));
        return;
      case 'share-folder':
        // The sheet captures the session and this folder's id now.
        unawaited(
          ResourceSharingSheet.show(
            context,
            ref,
            kind: ResourceKind.folder,
            resourceId: folder.id,
            resourceName: folder.name,
            owner: folder.shared
                ? WorkspaceAccessOwner(name: folder.ownerName)
                : const WorkspaceAccessOwner(isYou: true),
          ),
        );
        return;
      case 'project-settings':
        unawaited(showFolderProjectSettings(context, ref, folder));
        return;
    }
  }

  /// A model chosen in the picker is one model: it ends a comparison the draft
  /// started with, even when it is the first of the two.
  void _pickSingleModel(Model model, chat.ChatSendOwner target) {
    if (!applyChatModelPick(ref, model, target: target)) return;
    ref.read(folderDraftComparisonProvider.notifier).clear();
  }

  Future<void> _showModelSelector() async {
    final target = captureChatModelPickTarget(ref);
    final hadFocus = ref.read(chat.composerHasFocusProvider);
    _dismissComposerFocus();

    try {
      final nativeSheets = ref.read(nativeSheetHydrationServiceProvider);
      final models = await nativeSheets.loadModels();

      if (!mounted) {
        return;
      }

      if (Platform.isIOS) {
        try {
          final selectedId = await nativeSheets.presentModelSelector(
            context,
            title: AppLocalizations.of(context)!.chooseModel,
            selectedModelId: ref.read(selectedModelProvider)?.id,
            models: models,
            allowsPinning: true,
            rethrowErrors: true,
          );
          if (!mounted) {
            return;
          }
          final selected = models
              .where((model) => model.id == selectedId)
              .firstOrNull;
          if (selected != null) _pickSingleModel(selected, target);
          return;
        } catch (_) {
          if (!mounted) {
            return;
          }
        }
      }

      await ThemedSheets.showCustom<void>(
        context: context,
        isScrollControlled: true,
        builder: (sheetContext) => ModelSelectorSheet(
          models: models,
          selectedModelId: ref.read(selectedModelProvider)?.id,
          onPick: (model) => _pickSingleModel(model, target),
        ),
      );
    } catch (_) {
      return;
    } finally {
      if (mounted && hadFocus) {
        try {
          ref.read(chat.composerAutofocusEnabledProvider.notifier).set(true);
        } catch (_) {}
        final current = ref.read(chat.inputFocusTriggerProvider);
        ref.read(chat.inputFocusTriggerProvider.notifier).set(current + 1);
      }
    }
  }

  void _clearAttachmentsForConversationBoundary() {
    _cleanUp(
      ref.read(mediaUploadControllerProvider).clearAttachments(),
      'attachment-boundary-cleanup-failed',
    );
  }

  void _toggleDrawer() {
    final layout = SidebarDrawerControllerScope.maybeOf(context);
    if (layout == null) {
      return;
    }

    if (!layout.isOpen) {
      _dismissComposerFocus();
    }
    layout.toggle();
  }

  void _handleNewChat() {
    ConduitHaptics.selectionClick();
    _dismissComposerFocus();
    _clearAttachmentsForConversationBoundary();
    try {
      ref.read(chat.prefilledInputTextProvider.notifier).clear();
    } catch (_) {}

    chat.startNewChat(ref);

    ref.read(temporaryChatEnabledProvider.notifier).startNewChat();

    unawaited(NavigationService.navigateToChat());
  }

  String? _normalizeParentId(String? parentId) {
    if (parentId == null || parentId.isEmpty) {
      return null;
    }
    return parentId;
  }

  Folder? _folderById(List<Folder> folders, String folderId) {
    for (final folder in folders) {
      if (folder.id == folderId) {
        return folder;
      }
    }
    return null;
  }

  Map<String?, List<Folder>> _childFoldersByParentId(List<Folder> folders) {
    final foldersById = <String, Folder>{
      for (final folder in folders) folder.id: folder,
    };
    final childFoldersByParentId = <String?, List<Folder>>{};

    for (final folder in folders) {
      final parentId = _normalizeParentId(folder.parentId);
      final resolvedParentId =
          parentId != null && foldersById.containsKey(parentId)
          ? parentId
          : null;
      childFoldersByParentId
          .putIfAbsent(resolvedParentId, () => <Folder>[])
          .add(folder);
    }

    for (final childFolders in childFoldersByParentId.values) {
      childFolders.sort(
        (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
      );
    }

    return childFoldersByParentId;
  }

  Future<void> _refreshFolderContents() async {
    ConduitHaptics.lightImpact();
    refreshConversationsCache(ref, includeFolders: true);
    try {
      await ref.read(foldersProvider.future);
    } catch (_) {}
    try {
      await ref.read(
        folderConversationSummariesProvider(widget.folderId).future,
      );
    } catch (_) {}
  }

  Future<bool> _hasModelFor(
    chat.ChatSendOwner owner,
    ProviderContainer container,
    bool Function() stillSends,
  ) async {
    if (container.read(selectedModelProvider) == null) {
      // A send that outruns the draft's own model resolution takes the same
      // answer: the folder's saved model first, then the user's default.
      await chat.restoreFolderDraftModel(
        container,
        widget.folderId,
        awaitDefault: false,
      );
    }
    final model = await takeModelForSend(
      container,
      owner,
      stillSends: stillSends,
    );
    // The page over this one may have been the picker.
    if ((model == ModelForSend.none || model == ModelForSend.unread) &&
        await _isBack() &&
        mounted &&
        chat.chatSendOwnerIsCurrent(container, owner) &&
        container.read(selectedModelProvider) == null) {
      showNoModelToSendWith(context, unread: model == ModelForSend.unread);
    }
    return model == ModelForSend.taken;
  }

  Future<chat.ChatSendPlaceholderHandle?> _handleDraftSend(
    String text,
    MediaAttachmentOwnershipSnapshot files,
    void Function(chat.ChatSendPlaceholderHandle) onPrepared,
  ) => onceStored(
    (onStored) => _handleComposerSend(
      text,
      onPrepared: onPrepared,
      sentFiles: files,
      onDraftCommitted: onStored,
    ),
  );

  List<String> _uploadedFileIds(MediaAttachmentOwnershipSnapshot files) => [
    for (final file in files.attachments)
      if (file.status == FileUploadStatus.completed) ?file.fileId,
  ];

  /// Whether this folder is what the user sees. The shell keeps this page
  /// mounted in a branch no longer shown, and a page pushed over it keeps it
  /// mounted behind.
  bool get _isShowing =>
      mounted &&
      NavigationService.isShowingNamed(
        context,
        RouteNames.folder,
        pathParameters: {'id': widget.folderId},
      );

  /// Waits out a page over this one: whether the user is on this one then.
  Future<bool> _isBack() => untilUncovered().then((_) => _isShowing);

  Future<void> _goToChat() async {
    if (!await _isBack()) return;
    ConduitHaptics.selectionClick();
    NavigationService.router.go(Routes.chat);
  }

  void _retireSentFiles(
    MediaUploadController media,
    MediaAttachmentOwnershipSnapshot files,
  ) => _cleanUp(
    media.retireAttachmentOwnership(files),
    'sent-attachment-cleanup-failed',
  );

  void _cleanUp(Future<void> cleanup, String failure) => unawaited(
    cleanup.catchError((Object error, StackTrace stackTrace) {
      DebugLogger.error(
        failure,
        scope: 'navigation/folder',
        error: error,
        stackTrace: stackTrace,
      );
    }),
  );

  /// Sends [text] as a new chat in this folder, with [sentFiles], the
  /// composer's files taken for it, or else the tray's uploaded files now.
  Future<chat.ChatSendPlaceholderHandle?> _handleComposerSend(
    String text, {
    void Function(chat.ChatSendPlaceholderHandle)? onPrepared,
    MediaAttachmentOwnershipSnapshot? sentFiles,
    void Function(chat.ChatSendPlaceholderHandle)? onDraftCommitted,
    // Its model and its backend are waited for before the core's send counts it.
  }) => onItsWay(ref, () async {
    final media = ref.read(mediaUploadControllerProvider);
    final files = sentFiles ?? media.captureSentAttachments();
    if (_isSendingComposerMessage ||
        ref.read(conversationSelectionProvider).isLoading) {
      unawaited(media.releaseSentAttachments(files));
      return null;
    }

    setState(() => _isSendingComposerMessage = true);
    final container = ProviderScope.containerOf(context, listen: false);
    final owner = chat.captureChatSendOwner(container);
    final draft = _composerResetNonce;
    final selection = container.read(conversationSelectionProvider).generation;
    chat.ChatSendPlaceholderHandle? pendingSend;
    // The user may go elsewhere, begin opening a chat or start the draft again
    // while this waits. The message then stays in the field, unsent.
    bool stillSends() =>
        mounted &&
        draft == _composerResetNonce &&
        selection == container.read(conversationSelectionProvider).generation &&
        chat.chatSendOwnerIsCurrent(container, owner) &&
        chat.chatSendTrayIsCurrent(container, owner);

    try {
      if (!await _hasModelFor(owner, container, stillSends)) return null;
      // Asked here, before the folder's draft gives way to a new chat: a
      // refusal leaves the user on this page with the draft.
      await requireChatBackendReady(
        container,
        container.read(selectedModelProvider),
        temporary: owner.temporary,
      );
      if (!mounted || !chat.chatSendOwnerIsCurrent(container, owner)) {
        return null;
      }
      var retiredSentFiles = false;
      void retireSentFilesOnce() {
        if (retiredSentFiles) return;
        retiredSentFiles = true;
        _retireSentFiles(media, files);
      }

      final uploadedFileIds = _uploadedFileIds(files);
      final hermesTurn = await chat.prepareHermesTurn(
        container,
        text: text,
        attachmentIds: uploadedFileIds,
        attachmentStates: files.attachments,
      );
      await untilUncovered();
      if (!_isShowing || !stillSends()) return null;
      final toolIds = container.read(selectedToolIdsProvider);
      final sendingModel = container.read(selectedModelProvider);
      ensureHermesFilesStayInHermesChats(
        toHermes: sendingModel != null && isHermesModel(sendingModel),
        chatId: null,
        attachmentIds: uploadedFileIds,
        states: files.attachments,
      );
      chat.refuseContextNotTaken(container, chat: null);
      container.read(pendingFolderIdProvider.notifier).set(widget.folderId);
      container.read(activeConversationProvider.notifier).clear();
      container.read(chat.chatMessagesProvider.notifier).clearMessages();
      final routeFacts = chat.chatSendRouteFactsFor(
        container,
        chat: null,
        temporary: owner.temporary,
      );
      final signalsTurnStart = chatSendSignalsTurnStart(routeFacts);
      final usesOutbox = chatSendRoute(routeFacts) == ChatSendRoute.outbox;
      var admissionConfirmed = false;

      // The page and its draft give way once the chat shows the message: a
      // send refused before that leaves the words in the field they are in.
      await chat.durableSend(
        container,
        text,
        uploadedFileIds.isNotEmpty ? uploadedFileIds : null,
        toolIds: toolIds.isNotEmpty ? toolIds : null,
        attachmentStates: files.attachments,
        askedBy: owner,
        preparedHermesTurn: hermesTurn,
        pendingFolderIdOverride: widget.folderId,
        onAssistantPlaceholderCreated: (handle) {
          pendingSend = handle;
          onPrepared?.call(handle);
          unawaited(_goToChat());
        },
        onAdmissionCommitted: usesOutbox && onDraftCommitted != null
            ? (_) {
                admissionConfirmed = true;
                retireSentFilesOnce();
                onDraftCommitted(pendingSend!);
              }
            : null,
        onTurnStarted: () {
          if (admissionConfirmed || pendingSend == null) return;
          admissionConfirmed = true;
          retireSentFilesOnce();
          onDraftCommitted?.call(pendingSend!);
        },
      );

      if (!admissionConfirmed && pendingSend != null && !signalsTurnStart) {
        onDraftCommitted?.call(pendingSend!);
      }
      if (!signalsTurnStart || admissionConfirmed) {
        retireSentFilesOnce();
      }
      return pendingSend;
    } on ChatBackendNotReadyException catch (error) {
      if (await _isBack() && mounted) {
        showChatBackendNotReady(context, error.reason);
      }
      return null;
    } on HermesFilesRefusedException catch (error) {
      // Refused before anything was written: files taken for Hermes go to
      // Hermes or nowhere.
      if (await _isBack() && mounted) {
        showHermesFilesRefused(context, error.reason);
      }
      return null;
    } on ChatContextNotTakenException {
      if (await _isBack() && mounted) showChatContextNotTaken(context);
      return null;
    } on chat.TemporaryChatRefused catch (error) {
      if (await _isBack() && mounted) showTemporaryChatRefused(context, error);
      return null;
    } catch (e, stackTrace) {
      final refusal = pendingSend == null ? fileRefusalOf(e) : null;
      if (refusal != null) {
        if (await _isBack() && mounted) showSendFileRefused(context, refusal);
        return null;
      }
      // Finishes the optimistic placeholder so it does not stay streaming.
      DebugLogger.error(
        'durable-send-failed',
        scope: 'navigation/folder',
        error: e,
        stackTrace: stackTrace,
      );
      chat.recoverFailedChatSend(container, e, pendingSend);
      return null;
    } finally {
      unawaited(media.releaseSentAttachments(files));
      if (mounted) {
        setState(() => _isSendingComposerMessage = false);
      }
    }
  });

  /// Sends the composer's message to [models] as one comparison turn that
  /// starts a chat in this folder. The result names the committed turn, or is
  /// null when it was refused or not written, so the composer keeps the draft.
  Future<chat.ChatSendPlaceholderHandle?> _handleCompareSend(
    String text,
    List<Model> models,
    MediaAttachmentOwnershipSnapshot files,
    void Function(chat.ChatSendPlaceholderHandle) onPrepared,
  ) => onceStored((onStored) async {
    final media = ref.read(mediaUploadControllerProvider);
    if (_isSendingComposerMessage ||
        ref.read(conversationSelectionProvider).isLoading) {
      unawaited(media.releaseSentAttachments(files));
      return;
    }

    setState(() => _isSendingComposerMessage = true);
    final container = ProviderScope.containerOf(context, listen: false);

    try {
      final uploadedFileIds = _uploadedFileIds(files);
      final toolIds = container.read(selectedToolIdsProvider);

      container.read(pendingFolderIdProvider.notifier).set(widget.folderId);
      container.read(activeConversationProvider.notifier).clear();
      container.read(chat.chatMessagesProvider.notifier).clearMessages();

      // A comparison refused for its models or settings throws before anything
      // is written, so the page stays and the draft is kept. Once the turn is
      // committed the chat takes over, as it does for an ordinary send. The
      // send can outlast this page, and a page kept behind another route is
      // still mounted, so only the route on top takes the user to the chat.
      late final chat.ChatSendPlaceholderHandle sent;
      final handles = await chat.durableCompareSend(
        container,
        text,
        uploadedFileIds.isNotEmpty ? uploadedFileIds : null,
        models: models,
        onAssistantPlaceholderCreated: (handle) => onPrepared(sent = handle),
        toolIds: toolIds.isNotEmpty ? toolIds : null,
        attachmentStates: files.attachments,
        onCommitted: () {
          // First, as the chat's own composer reads the same draft.
          onStored(sent);
          unawaited(_goToChat());
        },
      );

      _retireSentFiles(media, files);
      onStored(handles.first);
    } on chat.ComparisonAdmissionException catch (error) {
      if (mounted) {
        UiUtils.showMessage(
          context,
          comparisonAdmissionMessage(
            AppLocalizations.of(context)!,
            error,
            models: ref.read(modelsProvider).asData?.value,
          ),
        );
      }
      return;
    } catch (e, stackTrace) {
      // Refused before anything was written: files of another model.
      if (mounted && showFilesRefused(context, e)) return;
      DebugLogger.error(
        'durable-compare-send-failed',
        scope: 'navigation/folder',
        error: e,
        stackTrace: stackTrace,
      );
      return;
    } finally {
      unawaited(media.releaseSentAttachments(files));
      if (mounted) {
        setState(() => _isSendingComposerMessage = false);
      }
    }
  });

  Future<void> _handleFileAttachment() async {
    final fileUploadCapableModels = ref.read(
      chat.fileUploadCapableModelsProvider,
    );
    if (fileUploadCapableModels.isEmpty) {
      return;
    }

    final fileService = ref.read(fileAttachmentServiceProvider);
    if (fileService == null) {
      return;
    }

    try {
      final attachments = await fileService.pickFiles(
        allowedExtensions: localFilePickerExtensionsForModel(
          ref.read(selectedModelProvider),
          desktopHermes:
              ref.read(hermesConfigProvider).mode ==
              HermesBackendMode.desktopGateway,
          hermesResponsesFiles:
              ref.read(hermesCapabilitiesProvider).asData?.value.inputFiles ==
              true,
        ),
      );
      if (attachments.isEmpty) {
        return;
      }

      for (final attachment in attachments) {
        final fileSize = await attachment.file.length();
        if (attachment.isImage && !chat.validateFileSize(fileSize, 20)) {
          return;
        }
      }

      ref.read(attachedFilesProvider.notifier).addFiles(attachments);
      // Fire uploads concurrently without awaiting so one failure neither
      // aborts the remaining attachments nor serializes them (mirrors
      // chat_page.dart).
      for (final attachment in attachments) {
        unawaited(
          ref
              .read(mediaUploadControllerProvider)
              .upload(
                filePath: attachment.file.path,
                fileName: attachment.displayName,
                fileSize: await attachment.file.length(),
              )
              .catchError((Object e) {
                DebugLogger.log(
                  'Upload failed: $e',
                  scope: 'navigation/folder',
                );
              }),
        );
      }
    } catch (_) {}
  }

  void _handleServerFileAttachment() {
    final fileUploadCapableModels = ref.read(
      chat.fileUploadCapableModelsProvider,
    );
    if (fileUploadCapableModels.isEmpty || !mounted) {
      return;
    }

    if (Platform.isIOS) {
      unawaited(() async {
        final files = await ref.read(userFilesProvider.future);
        if (!mounted || files.isEmpty) {
          return;
        }
        try {
          final selectedId = await NativeSheetBridge.instance
              .presentOptionsSelector(
                title: AppLocalizations.of(context)!.files,
                options: [
                  for (final file in files)
                    NativeSheetOptionConfig(
                      id: file.id,
                      label: file.displayName,
                      subtitle: file.filename,
                      sfSymbol: 'doc',
                    ),
                ],
                rethrowErrors: true,
              );
          if (selectedId == null || !mounted) {
            return;
          }
          for (final file in files) {
            if (file.id == selectedId) {
              ref.read(attachedFilesProvider.notifier).addRemoteFile(file);
              break;
            }
          }
          return;
        } catch (_) {
          if (!mounted) {
            return;
          }
        }
        ThemedSheets.showCustom<void>(
          context: context,
          isScrollControlled: true,
          builder: (_) => ServerFilePickerSheet(
            onSelected: (file) {
              ref.read(attachedFilesProvider.notifier).addRemoteFile(file);
            },
          ),
        );
      }());
      return;
    }

    ThemedSheets.showCustom<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => ServerFilePickerSheet(
        onSelected: (file) {
          ref.read(attachedFilesProvider.notifier).addRemoteFile(file);
        },
      ),
    );
  }

  Future<void> _handleImageAttachment({bool fromCamera = false}) async {
    final visionCapableModels = ref.read(chat.visionCapableModelsProvider);
    if (visionCapableModels.isEmpty) {
      return;
    }

    final fileService = ref.read(fileAttachmentServiceProvider);
    if (fileService == null) {
      return;
    }

    try {
      final List<LocalAttachment> attachments;
      if (fromCamera) {
        final attachment = await fileService.takePhoto() as LocalAttachment?;
        if (attachment == null) {
          return;
        }
        attachments = [attachment];
      } else {
        attachments = List<LocalAttachment>.from(
          await fileService.pickImages(),
        );
      }

      if (attachments.isEmpty) {
        return;
      }

      final imageSizes = <LocalAttachment, int>{};
      for (final attachment in attachments) {
        final imageSize = await attachment.file.length();
        imageSizes[attachment] = imageSize;
        if (!chat.validateFileSize(imageSize, 20)) {
          return;
        }
      }

      ref.read(attachedFilesProvider.notifier).addFiles(attachments);
      // Fire uploads concurrently without awaiting so one failure neither
      // aborts the remaining attachments nor serializes them (mirrors
      // chat_page.dart).
      for (final attachment in attachments) {
        unawaited(
          ref
              .read(mediaUploadControllerProvider)
              .upload(
                filePath: attachment.file.path,
                fileName: attachment.displayName,
                fileSize:
                    imageSizes[attachment] ?? await attachment.file.length(),
              )
              .catchError((Object e) {
                DebugLogger.log(
                  'Upload failed: $e',
                  scope: 'navigation/folder',
                );
              }),
        );
      }
    } catch (_) {}
  }

  Future<void> _handlePastedAttachments(List<LocalAttachment> attachments) {
    // Adding the files transfers composer ownership before native paste is
    // acknowledged. Start every upload concurrently and let the shared
    // controller retain terminal cleanup responsibility.
    final mediaUpload = ref.read(mediaUploadControllerProvider);
    // Deliberately return the helper Future without an `async` boundary so a
    // synchronous composer-ownership failure reaches the native paste lease.
    return acceptFolderPastedAttachments(
      attachments: attachments,
      addFiles: ref.read(attachedFilesProvider.notifier).addFiles,
      upload: (attachment, fileSize) => mediaUpload.enqueueUpload(
        filePath: attachment.file.path,
        fileName: attachment.displayName,
        fileSize: fileSize,
      ),
      rollback: (attachment) async {
        await mediaUpload.removeAttachment(attachment.file.path);
      },
    );
  }

  Future<void> _handleVoiceCall() async {
    try {
      await ref
          .read(voiceCallLauncherProvider)
          .launch(startNewConversation: false);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'launch-failed',
        scope: 'navigation/folder/voice_call',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted) return;
      final l10n = AppLocalizations.of(context)!;
      final message = error is VoiceCallStartException
          ? voiceCallStartErrorText(l10n, error)
          : error is StateError
          ? error.message.toString()
          : l10n.errorMessage;
      AdaptiveSnackBar.show(context, message: message);
    }
  }

  void _dismissComposerFocus() {
    try {
      ref.read(chat.composerAutofocusEnabledProvider.notifier).set(false);
    } catch (_) {}
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      SystemChannels.textInput.invokeMethod('TextInput.hide');
    } catch (_) {}
  }

  Future<void> _promptAttachWebpage() async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    String url = '';
    bool submitting = false;
    await ThemedDialogs.showCustom<void>(
      context: context,
      builder: (dialogContext) {
        String? errorText;
        return StatefulBuilder(
          builder: (innerContext, setState) {
            void setError(String? message) {
              setState(() {
                errorText = message;
              });
            }

            return ThemedDialogs.buildBase(
              context: innerContext,
              title: l10n.webPage,
              content: SizedBox(
                width: 400,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.attachWebpageDescription,
                      style: Theme.of(innerContext).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 12),
                    AdaptiveTextField(
                      placeholder: 'https://example.com/article',
                      decoration: innerContext.conduitInputStyles
                          .standard(
                            hint: 'https://example.com/article',
                            error: errorText,
                          )
                          .copyWith(labelText: l10n.webpageUrlLabel),
                      onChanged: (value) {
                        url = value;
                        if (errorText != null) {
                          setError(null);
                        }
                      },
                      autofocus: true,
                      keyboardType: TextInputType.url,
                    ),
                  ],
                ),
              ),
              actions: [
                AdaptiveButton(
                  onPressed: submitting
                      ? null
                      : () {
                          Navigator.of(dialogContext).pop();
                        },
                  label: l10n.cancel,
                  style: AdaptiveButtonStyle.plain,
                ),
                AdaptiveButton.child(
                  style: AdaptiveButtonStyle.filled,
                  onPressed: submitting
                      ? null
                      : () async {
                          final parsed = Uri.tryParse(url.trim());
                          if (parsed == null ||
                              !(parsed.isScheme('http') ||
                                  parsed.isScheme('https'))) {
                            setError(l10n.invalidHttpUrl);
                            return;
                          }
                          setState(() {
                            submitting = true;
                            errorText = null;
                          });
                          try {
                            final trimmedUrl = url.trim();
                            final page = await readUrlContext(api, trimmedUrl);
                            if (page.content.isEmpty) {
                              setError(
                                page.youtube
                                    ? l10n.youtubeTranscriptFetchFailed
                                    : l10n.webpageNoReadableContent,
                              );
                              return;
                            }
                            ref
                                .read(contextAttachmentsProvider.notifier)
                                .addUrlContext(page);

                            if (!mounted || !dialogContext.mounted) {
                              return;
                            }
                            Navigator.of(dialogContext).pop();
                          } catch (_) {
                            setError(l10n.failedToAttachContent);
                          } finally {
                            if (mounted) {
                              setState(() => submitting = false);
                            }
                          }
                        },
                  child: submitting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: AdaptiveProgressIndicator(strokeWidth: 2),
                        )
                      : Text(l10n.attach),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _showEditFolderSheet(Folder folder) async {
    if (Platform.isIOS) {
      final l10n = AppLocalizations.of(context)!;
      final api = ref.read(apiServiceProvider);
      var latestFolder = folder;
      if (api != null) {
        try {
          final detail = await api.getFolderById(folder.id);
          if (detail != null) {
            latestFolder = Folder.fromJson(detail);
          }
        } catch (_) {}
      }

      final currentIconAlias = normalizeFolderIconAlias(
        latestFolder.meta?['icon']?.toString(),
      );
      try {
        final result = await NativeSheetBridge.instance.presentSheet(
          root: NativeSheetDetailConfig(
            id: 'folder-edit-sheet',
            title: l10n.editFolder,
            subtitle: l10n.editFolderDescription,
            confirmActionId: 'save-folder',
            items: [
              NativeSheetItemConfig(
                id: 'folder-name',
                title: l10n.folderName,
                sfSymbol: 'folder',
                kind: NativeSheetItemKind.textField,
                value: latestFolder.name,
                placeholder: l10n.folderName,
              ),
              NativeSheetItemConfig(
                id: 'folder-icon',
                title: l10n.icon,
                subtitle: l10n.folderIconDescription,
                sfSymbol: 'folder.badge.gearshape',
                kind: NativeSheetItemKind.searchablePicker,
                value: currentIconAlias ?? '__default__',
                options: [
                  NativeSheetOptionConfig(
                    id: '__default__',
                    label: l10n.defaultLabel,
                    sfSymbol: 'folder',
                  ),
                  // An icon chosen on the web stays the folder's choice.
                  if (customFolderIconAlias(currentIconAlias)
                      case final custom?)
                    NativeSheetOptionConfig(
                      id: custom,
                      label: customFolderIconLabel(custom),
                    ),
                  for (final option in folderIconOptions)
                    NativeSheetOptionConfig(
                      id: option.alias,
                      label: localizedFolderIconLabel(l10n, option),
                      sfSymbol: option.sfSymbol,
                    ),
                ],
              ),
            ],
          ),
          rethrowErrors: true,
        );
        if (result?.actionId != 'save-folder') {
          return;
        }
        if (!mounted) {
          return;
        }
        if (api == null) {
          UiUtils.showMessage(context, l10n.unableToConnectServer);
          return;
        }
        final trimmedName = (result?.values['folder-name'] as String? ?? '')
            .trim();
        if (trimmedName.isEmpty) {
          UiUtils.showMessage(context, l10n.validationMissingRequired);
          return;
        }
        final selectedIconId = result?.values['folder-icon'] as String?;
        final nextMeta = Map<String, dynamic>.from(
          latestFolder.meta ?? const {},
        );
        nextMeta['icon'] =
            selectedIconId == null || selectedIconId == '__default__'
            ? ''
            : selectedIconId;
        try {
          await api.updateFolder(
            latestFolder.id,
            name: trimmedName,
            meta: nextMeta,
          );
          final detail = await api.getFolderById(latestFolder.id);
          final updatedFolder = detail == null
              ? latestFolder.copyWith(
                  name: trimmedName,
                  meta: nextMeta,
                  updatedAt: DateTime.now(),
                )
              : Folder.fromJson(detail);
          ref
              .read(foldersProvider.notifier)
              .upsertFolderFromRemote(updatedFolder);
          if (!mounted) return;
          UiUtils.showMessage(context, l10n.saved);
        } catch (error) {
          if (!mounted) return;
          UiUtils.showMessage(
            context,
            failedOrNotReached(l10n, error, l10n.errorMessage),
          );
        }
        return;
      } catch (_) {
        if (!mounted) {
          return;
        }
      }
    }

    if (!mounted) {
      return;
    }

    final updatedFolder = await ThemedSheets.showCustom<Folder>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => _FolderEditSheet(folder: folder),
    );

    if (updatedFolder == null) {
      return;
    }

    ref.read(foldersProvider.notifier).upsertFolderFromRemote(updatedFolder);
  }

  Future<void> _showSystemPromptSheet(Folder folder) async {
    if (Platform.isIOS) {
      final l10n = AppLocalizations.of(context)!;
      final api = ref.read(apiServiceProvider);
      var latestFolder = folder;
      if (api != null) {
        try {
          final detail = await api.getFolderById(folder.id);
          if (detail != null) {
            latestFolder = Folder.fromJson(detail);
          }
        } catch (_) {}
      }

      try {
        final result = await NativeSheetBridge.instance.presentSheet(
          root: NativeSheetDetailConfig(
            id: 'folder-system-prompt-sheet',
            title: l10n.folderSystemPromptTitle(latestFolder.name),
            subtitle: l10n.folderSystemPromptEditorDescription,
            confirmActionId: 'save-folder-system-prompt',
            items: [
              NativeSheetItemConfig(
                id: 'folder-system-prompt-value',
                title: l10n.systemPrompt,
                subtitle: l10n.enterSystemPrompt,
                sfSymbol: 'text.bubble',
                kind: NativeSheetItemKind.multilineTextField,
                value: _extractFolderSystemPrompt(latestFolder),
                placeholder: l10n.enterSystemPrompt,
              ),
            ],
          ),
          rethrowErrors: true,
        );
        if (result?.actionId != 'save-folder-system-prompt') {
          return;
        }
        if (!mounted) {
          return;
        }
        if (api == null) {
          UiUtils.showMessage(context, l10n.unableToConnectServer);
          return;
        }
        final nextData = Map<String, dynamic>.from(
          latestFolder.data ?? const {},
        );
        nextData['system_prompt'] =
            (result?.values['folder-system-prompt-value'] as String? ?? '')
                .trim();
        try {
          await api.updateFolder(latestFolder.id, data: nextData);
          final detail = await api.getFolderById(latestFolder.id);
          final updatedFolder = detail == null
              ? latestFolder.copyWith(data: nextData, updatedAt: DateTime.now())
              : Folder.fromJson(detail);
          ref
              .read(foldersProvider.notifier)
              .upsertFolderFromRemote(updatedFolder);
          if (!mounted) return;
          UiUtils.showMessage(context, l10n.saved);
        } catch (error) {
          if (!mounted) return;
          UiUtils.showMessage(
            context,
            failedOrNotReached(l10n, error, l10n.errorMessage),
          );
        }
        return;
      } catch (_) {
        if (!mounted) {
          return;
        }
      }
    }

    if (!mounted) {
      return;
    }

    final updatedFolder = await ThemedSheets.showCustom<Folder>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => _FolderSystemPromptSheet(folder: folder),
    );

    if (updatedFolder == null) {
      return;
    }

    ref.read(foldersProvider.notifier).upsertFolderFromRemote(updatedFolder);
  }

  void _openFolder(String folderId) {
    if (folderId == widget.folderId) {
      return;
    }

    ConduitHaptics.selectionClick();
    ref.read(pendingFolderIdProvider.notifier).clear();
    context.goNamed(RouteNames.folder, pathParameters: {'id': folderId});
  }

  Future<void> _selectConversation(Conversation conversation) async {
    final originRoute = NavigationService.currentRoute;
    final originRouteRevision = NavigationService.currentRouteRevision;
    final result = await ref
        .read(conversationSelectionProvider.notifier)
        .select(conversation);
    switch (result.disposition) {
      case ConversationSelectionDisposition.committed:
        if (!mounted ||
            (NavigationService.currentRoute != originRoute ||
                NavigationService.currentRouteRevision !=
                    originRouteRevision)) {
          return;
        }
        NavigationService.router.go(Routes.chat);
        return;
      case ConversationSelectionDisposition.canceled:
        return;
      case ConversationSelectionDisposition.failed:
        if (!mounted ||
            result.error == null ||
            (NavigationService.currentRoute != originRoute ||
                NavigationService.currentRouteRevision !=
                    originRouteRevision)) {
          return;
        }
        UserFriendlyErrorHandler().showErrorSnackbar(
          context,
          result.error,
          onRetry: () {
            if (mounted) unawaited(_selectConversation(conversation));
          },
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final foldersAsync = ref.watch(foldersProvider);
    final folder = foldersAsync.maybeWhen(
      data: (folders) => _folderById(folders, widget.folderId),
      orElse: () => null,
    );
    // A draft that could not use the folder's saved model says so once.
    ref.listen<String?>(folderDraftModelNoticeProvider, (previous, next) {
      if (next != widget.folderId) return;
      ref.read(folderDraftModelNoticeProvider.notifier).clear();
      UiUtils.showMessage(context, l10n.folderProjectModelFallbackNotice);
    });
    ref.listen<String?>(folderDraftComparisonNoticeProvider, (previous, next) {
      if (next != widget.folderId) return;
      ref.read(folderDraftComparisonNoticeProvider.notifier).clear();
      UiUtils.showMessage(context, l10n.folderProjectComparisonFallbackNotice);
    });

    return ChatListBackScope(
      fallback: Routes.chat,
      child: AdaptiveRouteShell(
        backgroundColor: context.conduitTheme.surfaceBackground,
        extendBodyBehindAppBar: true,
        appBar: _buildAdaptiveAppBar(context, l10n, folder),
        body: _buildBody(context, foldersAsync),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    AsyncValue<List<Folder>> foldersAsync,
  ) {
    return foldersAsync.when(
      data: (folders) => _buildFolderContents(context, folders),
      loading: () => Center(
        child: ConduitLoading.primary(
          message: AppLocalizations.of(context)!.folders,
        ),
      ),
      error: (_, _) => _buildMessageState(
        context,
        AppLocalizations.of(context)!.unableToLoadFolder,
      ),
    );
  }

  Widget _buildComposerOverlay(BuildContext context, Folder folder) {
    final folderName = folder.name.trim();
    final placeholder = folderName.isEmpty
        ? null
        : AppLocalizations.of(context)!.messageHintTextForFolder(folderName);

    return RepaintBoundary(
      child: MeasureSize(
        onChange: (size) {
          if (!mounted) {
            return;
          }
          setState(() {
            _inputHeight = size.height;
          });
        },
        child: SafeArea(
          top: false,
          left: false,
          right: false,
          minimum: const EdgeInsets.only(bottom: Spacing.sm),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: Spacing.xl),
              const FileAttachmentWidget(),
              const ContextAttachmentWidget(),
              RepaintBoundary(
                child: ModernChatInput(
                  key: ValueKey<String>(
                    'folder-page-composer-${widget.folderId}-$_composerResetNonce',
                  ),
                  onSendMessage: _handleComposerSend,
                  onSendDraft: _handleDraftSend,
                  onCompareSend: _handleCompareSend,
                  enabled:
                      !ref.watch(conversationSelectionProvider).isLoading &&
                      !_isSendingComposerMessage,
                  bottomPadding: 0,
                  onVoiceCall: _handleVoiceCall,
                  onFileAttachment: _handleFileAttachment,
                  onServerFileAttachment: _handleServerFileAttachment,
                  onImageAttachment: _handleImageAttachment,
                  onCameraCapture: () =>
                      _handleImageAttachment(fromCamera: true),
                  onWebAttachment: _promptAttachWebpage,
                  onPastedAttachments: _handlePastedAttachments,
                  placeholder: placeholder,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFolderContents(BuildContext context, List<Folder> folders) {
    final l10n = AppLocalizations.of(context)!;
    final folder = _folderById(folders, widget.folderId);

    if (folder == null) {
      return _buildMessageState(context, l10n.unableToLoadFolder);
    }

    final childFoldersByParentId = _childFoldersByParentId(folders);
    final childFolders =
        childFoldersByParentId[folder.id]?.toList(growable: false) ??
        const <Folder>[];

    final cachedConversations = ref
        .watch(conversationsProvider)
        .maybeWhen(
          data: (conversations) => conversations
              .where((conversation) => conversation.folderId == folder.id)
              .toList(growable: false),
          orElse: () => const <Conversation>[],
        );

    final folderConversationsAsync = ref.watch(
      folderConversationSummariesProvider(folder.id),
    );
    final folderConversations = folderConversationsAsync.maybeWhen(
      data: (conversations) => conversations,
      orElse: () => cachedConversations,
    );
    final sortedConversations = [...folderConversations]
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final isLoadingConversations =
        folderConversationsAsync.isLoading && sortedConversations.isEmpty;

    final topPadding =
        MediaQuery.of(context).padding.top +
        conduitAdaptiveToolbarHeightOf(context) +
        Spacing.md;
    final slivers = <Widget>[
      SliverToBoxAdapter(child: SizedBox(height: topPadding)),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
        sliver: SliverToBoxAdapter(child: _FolderPageHeader(folder: folder)),
      ),
      const SliverToBoxAdapter(child: SizedBox(height: Spacing.lg)),
      if (childFolders.isNotEmpty) ...[
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
          sliver: SliverToBoxAdapter(
            child: _SectionHeader(label: l10n.folders),
          ),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: Spacing.xs)),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
          sliver: SliverList(
            delegate: SliverChildBuilderDelegate((context, index) {
              final childFolder = childFolders[index];

              return _FolderListTile(
                key: ValueKey<String>('folder-page-row-${childFolder.id}'),
                name: childFolder.name,
                iconAlias: childFolder.meta?['icon']?.toString(),
                onTap: () => _openFolder(childFolder.id),
              );
            }, childCount: childFolders.length),
          ),
        ),
      ],
      if (childFolders.isNotEmpty &&
          (sortedConversations.isNotEmpty || isLoadingConversations))
        const SliverToBoxAdapter(child: SizedBox(height: Spacing.md)),
      if (isLoadingConversations)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: Spacing.xl),
            child: Center(child: ConduitLoading.inline(context: context)),
          ),
        )
      else if (sortedConversations.isNotEmpty) ...[
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
          sliver: SliverToBoxAdapter(
            child: _SectionHeader(
              label: l10n.recent,
              count: sortedConversations.length,
            ),
          ),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: Spacing.xs)),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
          sliver: SliverList(
            delegate: SliverChildBuilderDelegate((context, index) {
              final conversation = sortedConversations[index];
              final scopedId = conversationScopedId(conversation);
              final isLoadingSelected = ref.watch(
                conversationSelectionProvider.select(
                  (selection) =>
                      selection.isLoading &&
                      selection.pendingConversationId == scopedId,
                ),
              );

              // Pin/rename/move/delete all fail server-side on another
              // user's chat (shared folder).
              final isReadOnly = isReadOnlySharedConversation(
                conversation,
                ref.watch(currentUserProvider2.select((user) => user?.id)),
              );
              return ConduitContextMenu(
                actions: isReadOnly
                    ? const <ConduitContextMenuAction>[]
                    : buildConversationActionsWithFolders(
                        context: context,
                        ref: ref,
                        conversation: conversation,
                        folders: folders,
                      ),
                previewBuilder: buildConversationTileContextPreview,
                child: ConversationTile(
                  key: ValueKey<String>('folder-chat-${conversation.id}'),
                  title: conversation.title.isEmpty
                      ? 'Chat'
                      : conversation.title,
                  pinned: conversation.pinned,
                  selected: false,
                  isLoading: isLoadingSelected,
                  onTap: () => _selectConversation(conversation),
                  timestamp: conversation.updatedAt,
                ),
              );
            }, childCount: sortedConversations.length),
          ),
        ),
      ] else
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.lg,
              vertical: Spacing.xl,
            ),
            child: Center(
              child: Text(
                l10n.noConversationsYet,
                textAlign: TextAlign.center,
                style: AppTypography.bodyMediumStyle.copyWith(
                  color: context.conduitTheme.textSecondary,
                ),
              ),
            ),
          ),
        ),
      SliverToBoxAdapter(
        child: SizedBox(
          height: _inputHeight > 0 ? _inputHeight : (Spacing.xxxl * 2),
        ),
      ),
    ];

    final scrollView = ConduitRefreshIndicator(
      edgeOffset:
          MediaQuery.of(context).padding.top +
          conduitAdaptiveToolbarHeightOf(context),
      onRefresh: _refreshFolderContents,
      child: CustomScrollView(
        key: ValueKey<String>('folder-page-${widget.folderId}'),
        physics: platformAlwaysScrollablePhysics(context),
        slivers: slivers,
      ),
    );

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: _dismissComposerFocus,
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _dismissComposerFocus,
              child: scrollView,
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            child: ConduitChromeGradientFade.top(
              contentHeight:
                  MediaQuery.viewPaddingOf(context).top +
                  conduitAdaptiveToolbarHeightOf(context),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: ConduitChromeGradientFade.bottom(
              contentHeight: math.max(
                0,
                math.max(
                  _inputHeight - Spacing.xl,
                  MediaQuery.viewPaddingOf(context).bottom + Spacing.xxl,
                ),
              ),
              fadeHeight: Spacing.md,
            ),
          ),
          // A read-grant shared folder cannot receive new chats.
          if (folder.canWrite)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: _buildComposerOverlay(context, folder),
            ),
        ],
      ),
    );
  }

  Widget _buildMessageState(BuildContext context, String message) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.lg),
        child: Text(
          message,
          textAlign: TextAlign.center,
          style: AppTypography.bodyMediumStyle.copyWith(
            color: context.conduitTheme.textSecondary,
          ),
        ),
      ),
    );
  }
}

class _FolderPageHeader extends StatelessWidget {
  const _FolderPageHeader({required this.folder});

  final Folder folder;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;

    return Container(
      key: const ValueKey<String>('folder-page-header'),
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.md,
      ),
      decoration: BoxDecoration(
        color: theme.surfaceContainer,
        borderRadius: BorderRadius.circular(AppBorderRadius.card),
        border: Border.all(color: theme.cardBorder, width: BorderWidth.thin),
      ),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: theme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(AppBorderRadius.medium),
            ),
            child: FolderIconGlyph(
              iconAlias: folder.meta?['icon']?.toString(),
              size: 22,
              color: theme.textPrimary,
            ),
          ),
          const SizedBox(width: Spacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                MiddleEllipsisText(
                  folder.name,
                  style: AppTypography.headlineSmallStyle.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w700,
                  ),
                  semanticsLabel: folder.name,
                ),
                if (folder.shared)
                  Text(
                    [
                      if (folder.ownerName case final owner?)
                        AppLocalizations.of(context)!.sharedFolderOwner(owner),
                      if (!folder.canWrite)
                        AppLocalizations.of(context)!.readOnly,
                    ].join(' · '),
                    key: const ValueKey<String>('folder-page-shared-label'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.captionStyle.copyWith(
                      color: theme.textSecondary,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String _extractFolderSystemPrompt(Folder folder) {
  final value = folder.data?['system_prompt'];
  return value is String ? value : '';
}

InputDecoration _buildFolderFieldDecoration({
  required BuildContext context,
  required String label,
  String? hint,
}) {
  final theme = context.conduitTheme;
  return InputDecoration(
    labelText: label,
    hintText: hint,
    filled: true,
    fillColor: theme.cardBackground.withValues(alpha: 0.72),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(AppBorderRadius.medium),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(AppBorderRadius.medium),
      borderSide: BorderSide(
        color: theme.cardBorder.withValues(alpha: 0.6),
        width: BorderWidth.thin,
      ),
    ),
  );
}

class _FolderSheetFrame extends StatelessWidget {
  const _FolderSheetFrame({
    required this.title,
    required this.description,
    required this.isBusy,
    required this.onClose,
    required this.child,
  });

  final String title;
  final String description;
  final bool isBusy;
  final VoidCallback onClose;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final titleStyle = AppTypography.headlineSmallStyle.copyWith(
      color: theme.sidebarForeground,
      fontWeight: FontWeight.w700,
    );
    final subtitleStyle = AppTypography.bodySmallStyle.copyWith(
      color: theme.sidebarForeground.withValues(alpha: 0.72),
    );

    return AnimatedPadding(
      duration: AnimationDuration.microInteraction,
      curve: AnimationCurves.microInteraction,
      padding: EdgeInsets.only(bottom: bottomInset),
      child: Container(
        decoration: BoxDecoration(
          color: theme.sidebarBackground,
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(AppBorderRadius.modal),
          ),
          boxShadow: ConduitShadows.modal(context),
        ),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(
              Spacing.lg,
              Spacing.xs,
              Spacing.lg,
              Spacing.lg,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Center(child: SheetHandle()),
                const SizedBox(height: Spacing.sm),
                Row(
                  children: [
                    Expanded(child: Text(title, style: titleStyle)),
                    SheetCloseButton(
                      onPressed: isBusy ? null : onClose,
                      color: theme.iconPrimary,
                    ),
                  ],
                ),
                Text(description, style: subtitleStyle),
                const SizedBox(height: Spacing.lg),
                child,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FolderEditSheet extends ConsumerStatefulWidget {
  const _FolderEditSheet({required this.folder});

  final Folder folder;

  @override
  ConsumerState<_FolderEditSheet> createState() => _FolderEditSheetState();
}

class _FolderEditSheetState extends ConsumerState<_FolderEditSheet> {
  late final TextEditingController _nameController;
  late Folder _folder;
  String? _selectedIconAlias;
  bool _isLoadingDetails = false;
  bool _isSaving = false;

  @override
  void initState() {
    super.initState();
    _folder = widget.folder;
    _nameController = TextEditingController(text: _folder.name);
    _selectedIconAlias = normalizeFolderIconAlias(
      _folder.meta?['icon']?.toString(),
    );
    _loadLatestFolder();
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _loadLatestFolder() async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      return;
    }

    setState(() => _isLoadingDetails = true);
    try {
      final detail = await api.getFolderById(widget.folder.id);
      if (!mounted || detail == null) {
        return;
      }

      final latestFolder = Folder.fromJson(detail);
      _folder = latestFolder;
      _nameController.text = latestFolder.name;
      _nameController.selection = TextSelection.collapsed(
        offset: _nameController.text.length,
      );
      _selectedIconAlias = normalizeFolderIconAlias(
        latestFolder.meta?['icon']?.toString(),
      );
    } catch (_) {
      if (!mounted) {
        return;
      }
      _showSnackBar(AppLocalizations.of(context)!.unableToLoadFolder);
    } finally {
      if (mounted) {
        setState(() => _isLoadingDetails = false);
      }
    }
  }

  Future<void> _save() async {
    if (_isSaving) {
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      _showSnackBar(l10n.unableToConnectServer);
      return;
    }

    final trimmedName = _nameController.text.trim();
    if (trimmedName.isEmpty) {
      _showSnackBar(l10n.validationMissingRequired);
      return;
    }

    setState(() => _isSaving = true);
    final overlay = Overlay.maybeOf(context, rootOverlay: true);

    final nextMeta = Map<String, dynamic>.from(_folder.meta ?? const {});
    nextMeta['icon'] = _selectedIconAlias ?? '';

    try {
      await api.updateFolder(_folder.id, name: trimmedName, meta: nextMeta);

      final detail = await api.getFolderById(_folder.id);
      final updatedFolder = detail == null
          ? _folder.copyWith(
              name: trimmedName,
              meta: nextMeta,
              updatedAt: DateTime.now(),
            )
          : Folder.fromJson(detail);

      if (!mounted) {
        return;
      }

      Navigator.of(context).pop(updatedFolder);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (overlay?.mounted ?? false) {
          AdaptiveSnackBar.show(overlay!.context, message: l10n.saved);
        }
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _isSaving = false);
      _showSnackBar(failedOrNotReached(l10n, error, l10n.errorMessage));
    }
  }

  void _showSnackBar(String message) {
    AdaptiveSnackBar.show(context, message: message);
  }

  void _selectIcon(String? alias) {
    if (_selectedIconAlias == alias) return;
    ConduitHaptics.selectionClick();
    setState(() => _selectedIconAlias = alias);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final titleStyle = AppTypography.headlineSmallStyle.copyWith(
      color: theme.sidebarForeground,
      fontWeight: FontWeight.w700,
    );
    return _FolderSheetFrame(
      title: l10n.editFolder,
      description: l10n.editFolderDescription,
      isBusy: _isSaving,
      onClose: () => Navigator.of(context).pop(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 56,
                height: 56,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: theme.surfaceContainer,
                  borderRadius: BorderRadius.circular(AppBorderRadius.medium),
                  border: Border.all(
                    color: theme.cardBorder.withValues(alpha: 0.5),
                    width: BorderWidth.thin,
                  ),
                ),
                child: FolderIconGlyph(
                  iconAlias: _selectedIconAlias,
                  size: 28,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(width: Spacing.md),
              Expanded(
                child: TextField(
                  magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                  key: const ValueKey<String>('folder-edit-name-field'),
                  controller: _nameController,
                  enabled: !_isSaving,
                  textInputAction: TextInputAction.next,
                  decoration: _buildFolderFieldDecoration(
                    context: context,
                    label: l10n.folderName,
                    hint: l10n.folderName,
                  ),
                ),
              ),
            ],
          ),
          if (_isLoadingDetails) ...[
            const SizedBox(height: Spacing.sm),
            Align(
              alignment: Alignment.centerLeft,
              child: ConduitLoading.inline(context: context),
            ),
          ],
          const SizedBox(height: Spacing.lg),
          Text(l10n.icon, style: titleStyle.copyWith(fontSize: 16)),
          const SizedBox(height: Spacing.sm),
          Wrap(
            spacing: Spacing.xs,
            runSpacing: Spacing.xs,
            children: [
              AdaptiveChip.choice(
                label: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FolderIconGlyph(
                      iconAlias: null,
                      size: 18,
                      color: theme.textPrimary,
                    ),
                    const SizedBox(width: Spacing.xs),
                    Text(l10n.defaultLabel),
                  ],
                ),
                selected: _selectedIconAlias == null,
                onSelected: _isSaving ? null : (_) => _selectIcon(null),
              ),
              // An icon chosen on the web stays the folder's choice.
              if (customFolderIconAlias(_folder.meta?['icon']?.toString())
                  case final custom?)
                AdaptiveChip.choice(
                  label: Text(customFolderIconLabel(custom)),
                  selected: _selectedIconAlias == custom,
                  onSelected: _isSaving ? null : (_) => _selectIcon(custom),
                ),
              for (final option in folderIconOptions)
                AdaptiveChip.choice(
                  label: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FolderIconGlyph(
                        iconAlias: option.alias,
                        size: 18,
                        color: theme.textPrimary,
                      ),
                      const SizedBox(width: Spacing.xs),
                      Text(localizedFolderIconLabel(l10n, option)),
                    ],
                  ),
                  selected: _selectedIconAlias == option.alias,
                  onSelected: _isSaving
                      ? null
                      : (_) => _selectIcon(option.alias),
                ),
            ],
          ),
          const SizedBox(height: Spacing.lg),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              ConduitTextButton(
                onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
                text: l10n.cancel,
              ),
              const SizedBox(width: Spacing.sm),
              ConduitButton(
                onPressed: _isSaving ? null : _save,
                text: l10n.save,
                isCompact: true,
                isLoading: _isSaving,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _FolderSystemPromptSheet extends ConsumerStatefulWidget {
  const _FolderSystemPromptSheet({required this.folder});

  final Folder folder;

  @override
  ConsumerState<_FolderSystemPromptSheet> createState() =>
      _FolderSystemPromptSheetState();
}

class _FolderSystemPromptSheetState
    extends ConsumerState<_FolderSystemPromptSheet> {
  late final TextEditingController _systemPromptController;
  late Folder _folder;
  bool _isLoadingDetails = false;
  bool _isSaving = false;

  @override
  void initState() {
    super.initState();
    _folder = widget.folder;
    _systemPromptController = TextEditingController(
      text: _extractFolderSystemPrompt(_folder),
    );
    _loadLatestFolder();
  }

  @override
  void dispose() {
    _systemPromptController.dispose();
    super.dispose();
  }

  Future<void> _loadLatestFolder() async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      return;
    }

    setState(() => _isLoadingDetails = true);
    try {
      final detail = await api.getFolderById(widget.folder.id);
      if (!mounted || detail == null) {
        return;
      }

      final latestFolder = Folder.fromJson(detail);
      _folder = latestFolder;
      _systemPromptController.text = _extractFolderSystemPrompt(latestFolder);
      _systemPromptController.selection = TextSelection.collapsed(
        offset: _systemPromptController.text.length,
      );
    } catch (_) {
      if (!mounted) {
        return;
      }
      AdaptiveSnackBar.show(
        context,
        message: AppLocalizations.of(context)!.unableToLoadFolder,
      );
    } finally {
      if (mounted) {
        setState(() => _isLoadingDetails = false);
      }
    }
  }

  Future<void> _save() async {
    if (_isSaving) {
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      AdaptiveSnackBar.show(context, message: l10n.unableToConnectServer);
      return;
    }

    setState(() => _isSaving = true);
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final nextData = Map<String, dynamic>.from(_folder.data ?? const {});
    nextData['system_prompt'] = _systemPromptController.text.trim();

    try {
      await api.updateFolder(_folder.id, data: nextData);

      final detail = await api.getFolderById(_folder.id);
      final updatedFolder = detail == null
          ? _folder.copyWith(data: nextData, updatedAt: DateTime.now())
          : Folder.fromJson(detail);

      if (!mounted) {
        return;
      }

      Navigator.of(context).pop(updatedFolder);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (overlay?.mounted ?? false) {
          AdaptiveSnackBar.show(overlay!.context, message: l10n.saved);
        }
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _isSaving = false);
      AdaptiveSnackBar.show(
        context,
        message: failedOrNotReached(l10n, error, l10n.errorMessage),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return _FolderSheetFrame(
      title: l10n.folderSystemPromptTitle(_folder.name),
      description: l10n.folderSystemPromptEditorDescription,
      isBusy: _isSaving,
      onClose: () => Navigator.of(context).pop(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_isLoadingDetails) ...[
            Align(
              alignment: Alignment.centerLeft,
              child: ConduitLoading.inline(context: context),
            ),
            const SizedBox(height: Spacing.md),
          ],
          TextField(
            magnifierConfiguration: nativeIosTextMagnifierConfiguration,
            key: const ValueKey<String>('folder-system-prompt-field'),
            controller: _systemPromptController,
            readOnly: _isSaving,
            minLines: 6,
            maxLines: 10,
            textInputAction: TextInputAction.newline,
            decoration: _buildFolderFieldDecoration(
              context: context,
              label: l10n.systemPrompt,
              hint: l10n.enterSystemPrompt,
            ),
          ),
          const SizedBox(height: Spacing.lg),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              ConduitTextButton(
                onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
                text: l10n.cancel,
              ),
              const SizedBox(width: Spacing.sm),
              ConduitButton(
                onPressed: _isSaving ? null : _save,
                text: l10n.save,
                isCompact: true,
                isLoading: _isSaving,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.label, this.count});

  final String label;
  final int? count;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;

    return Row(
      children: [
        Text(
          label,
          style: AppTypography.labelStyle.copyWith(color: theme.textSecondary),
        ),
        if (count != null) ...[
          const SizedBox(width: Spacing.xs),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: context.sidebarTheme.tint.withValues(
                alpha: SidebarThemeExtension.tintMaxOpacity,
              ),
              borderRadius: BorderRadius.circular(AppBorderRadius.xs),
              border: Border.all(
                color: context.sidebarTheme.border.withValues(alpha: 0.35),
                width: BorderWidth.micro,
              ),
            ),
            child: Text(
              '$count',
              style: AppTypography.sidebarBadgeStyle.copyWith(
                color: context.sidebarTheme.foreground,
                decoration: TextDecoration.none,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _FolderToolbarPopupButton extends StatelessWidget {
  const _FolderToolbarPopupButton({
    required this.tintColor,
    required this.items,
    required this.onSelected,
  });

  final Color tintColor;
  final List<AdaptivePopupMenuEntry> items;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    return KeyedSubtree(
      key: const ValueKey<String>('folder-page-overflow-button'),
      child: ConduitAdaptiveToolbarOverflowButton<String>(
        tintColor: tintColor,
        items: items,
        onSelected: onSelected,
      ),
    );
  }
}

class _FolderListTile extends StatelessWidget {
  const _FolderListTile({
    super.key,
    required this.name,
    required this.iconAlias,
    required this.onTap,
  });

  final String name;
  final String? iconAlias;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final borderRadius = BorderRadius.circular(AppBorderRadius.card);

    return Container(
      margin: const EdgeInsets.symmetric(vertical: Spacing.xxs),
      decoration: BoxDecoration(
        color: theme.surfaceContainer,
        borderRadius: borderRadius,
      ),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: TouchTarget.listItem),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.md,
              vertical: Spacing.sm,
            ),
            child: Row(
              children: [
                FolderIconGlyph(
                  iconAlias: iconAlias,
                  size: IconSize.listItem,
                  color: theme.iconPrimary,
                ),
                const SizedBox(width: Spacing.sm),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.sidebarTitleStyle.copyWith(
                      color: theme.textPrimary,
                    ),
                    semanticsLabel: name,
                  ),
                ),
                Icon(
                  Platform.isIOS
                      ? CupertinoIcons.chevron_right
                      : Icons.chevron_right_rounded,
                  color: theme.iconSecondary,
                  size: IconSize.listItem,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
