import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/models/chat_title.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/utils/not_reached_message.dart';
import 'package:conduit/shared/widgets/measure_size.dart';
import 'package:conduit/shared/widgets/themed_dialogs.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    as chat;
import 'package:conduit_core/features/chat/providers/conversation_title_generation.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show OpenWebUiAccountChangedException;
import 'package:conduit_core/features/chat/views/chat_page_rules.dart'
    show ChatPageMoreItem;
import 'package:conduit_core/features/chat/services/chat_branch_service.dart'
    show ChatBranchException, ChatBranchFailure;
import 'package:conduit_core/providers/answering_chats.dart'
    show answeringChatIdsProvider;
import 'package:conduit/features/chat/widgets/chat_share_sheet.dart';
import 'package:conduit/features/navigation/widgets/create_folder_dialog.dart';
import 'package:conduit/features/navigation/widgets/folder_tree_guides.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/features/navigation/providers/sidebar_providers.dart';
import 'package:conduit/shared/services/navigation_service.dart';

/// Defines an action for use in Conduit context menus.
class ConduitContextMenuAction {
  final IconData cupertinoIcon;
  final String? sfSymbol;
  final IconData materialIcon;
  final String label;
  final Future<void> Function() onSelected;
  final VoidCallback? onBeforeClose;
  final bool destructive;

  /// Chosen: a check mark, which on iOS its icons draw.
  final bool checked;

  /// Which of a chat's menu items this is, where it is one.
  final ChatPageMoreItem? item;

  const ConduitContextMenuAction({
    required this.cupertinoIcon,
    this.sfSymbol,
    required this.materialIcon,
    required this.label,
    required this.onSelected,
    this.onBeforeClose,
    this.destructive = false,
    this.checked = false,
    this.item,
  });
}

/// A long-press context menu widget with platform-specific presentation.
///
/// The app keeps its own action model so call sites can share haptics and
/// icons while the menu presentation follows the current platform. On iOS we
/// keep the child size stable during preview because stock
/// [CupertinoContextMenu] can assert when the child is laid out by flex-based
/// parents.
class ConduitContextMenu extends StatefulWidget {
  final List<ConduitContextMenuAction> actions;
  final Widget child;
  final WidgetBuilder? topWidgetBuilder;

  /// Custom Flutter preview decoration. These menus retain the Flutter
  /// presentation; native menus lift the existing child without rebuilding it.
  final Widget Function(BuildContext context, Widget child)? previewBuilder;
  final bool stabilizePreviewSize;
  final bool useNativeMenu;

  const ConduitContextMenu({
    super.key,
    required this.actions,
    required this.child,
    this.topWidgetBuilder,
    this.previewBuilder,
    this.stabilizePreviewSize = true,
    this.useNativeMenu = true,
  });

  @override
  State<ConduitContextMenu> createState() => _ConduitContextMenuState();
}

class _ConduitContextMenuState extends State<ConduitContextMenu> {
  Size? _childSize;

  @override
  Widget build(BuildContext context) {
    if (widget.actions.isEmpty) {
      return widget.child;
    }

    final adaptiveActions = [
      for (final action in widget.actions)
        AdaptiveContextMenuAction(
          title: action.label,
          icon: action.materialIcon,
          iosSymbol: action.sfSymbol,
          isDestructive: action.destructive,
          checked: action.checked,
          onPressed: () {
            ConduitHaptics.selectionClick();
            action.onBeforeClose?.call();
            action.onSelected();
          },
        ),
    ];

    if (PlatformInfo.isIOS) {
      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        // Told as a tap of its own, it would make a second, nameless stop.
        excludeFromSemantics: true,
        onSecondaryTapDown: (details) => showAdaptiveContextMenu(
          context: context,
          actions: adaptiveActions,
          globalAnchor: Rect.fromLTWH(
            details.globalPosition.dx,
            details.globalPosition.dy,
            0,
            0,
          ),
        ),
        child:
            widget.useNativeMenu &&
                widget.previewBuilder == null &&
                widget.topWidgetBuilder == null &&
                widget.actions.every((action) => action.sfSymbol != null) &&
                PlatformUiCapabilities.usesNativeIOS26
            ? NativeContextMenu(
                actions: adaptiveActions,
                fallbackBuilder: _buildCupertinoContextMenu,
                child: widget.child,
              )
            : _buildCupertinoContextMenu(context),
      );
    }

    return AdaptiveContextMenu(actions: adaptiveActions, child: widget.child);
  }

  Widget _buildCupertinoContextMenu(BuildContext context) {
    final contextMenu = CupertinoContextMenu.builder(
      actions: [
        for (final action in widget.actions)
          CupertinoContextMenuAction(
            isDestructiveAction: action.destructive,
            trailingIcon: action.cupertinoIcon,
            onPressed: () {
              Navigator.of(context, rootNavigator: true).pop();
              Future.microtask(() {
                ConduitHaptics.selectionClick();
                action.onBeforeClose?.call();
                action.onSelected();
              });
            },
            child: Text(action.label),
          ),
      ],
      builder: (context, animation) {
        final previewChild = IgnorePointer(
          ignoring: animation.value > 0,
          child: widget.child,
        );
        final size = widget.stabilizePreviewSize ? _childSize : null;
        Widget preview = previewChild;
        if (animation.value > 0 && size != null) {
          final mediaQuery = MediaQuery.of(context);
          // Only constrain the open preview, keeping the source layout stable.
          final maxHeight =
              animation.value > CupertinoContextMenu.animationOpensAt
              ? (mediaQuery.size.height - mediaQuery.padding.vertical) / 2
              : size.height;
          preview = SizedBox(
            width: size.width,
            height: size.height.clamp(0.0, maxHeight),
            child: ClipRect(
              child: OverflowBox(
                alignment: Alignment.topCenter,
                minHeight: size.height,
                maxHeight: size.height,
                child: previewChild,
              ),
            ),
          );
        }

        final previewBuilder = widget.previewBuilder;
        if (animation.value > 0 && previewBuilder != null) {
          preview = previewBuilder(context, preview);
        }

        final topWidgetBuilder = widget.topWidgetBuilder;
        if (animation.value > 0 && topWidgetBuilder != null) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              topWidgetBuilder(context),
              const SizedBox(height: Spacing.sm),
              preview,
            ],
          );
        }

        return preview;
      },
    );

    if (!widget.stabilizePreviewSize) {
      return contextMenu;
    }

    return MeasureSize(onChange: _handleChildSizeChanged, child: contextMenu);
  }

  void _handleChildSizeChanged(Size size) {
    if (!size.width.isFinite ||
        !size.height.isFinite ||
        size.width <= 0 ||
        size.height <= 0 ||
        _childSize == size) {
      return;
    }
    _childSize = size;
  }
}

/// Builds a list of actions for conversation context menus.
///
/// Use with [ConduitContextMenu]:
/// ```dart
/// ConduitContextMenu(
///   actions: buildConversationActions(context: context, ref: ref, conversation: conv),
///   child: MyWidget(),
/// )
/// ```
List<ConduitContextMenuAction> buildConversationActions({
  required BuildContext context,
  required WidgetRef ref,
  required dynamic conversation,
}) {
  final foldersEnabled = ref.watch(foldersAvailableProvider);
  final folders = foldersEnabled
      ? ref
            .watch(foldersProvider)
            .maybeWhen(
              data: (folders) => folders,
              orElse: () => const <Folder>[],
            )
      : const <Folder>[];

  return buildConversationActionsWithFolders(
    context: context,
    ref: ref,
    conversation: conversation,
    folders: folders,
  );
}

/// [canMarkUnread] offers "Mark as unread" for an Open WebUI chat. Callers
/// pass it only where an unread dot shows and the chat is read and not open;
/// the server version still gates it.
List<ConduitContextMenuAction> buildConversationActionsWithFolders({
  required BuildContext context,
  required WidgetRef ref,
  required dynamic conversation,
  required List<Folder> folders,
  bool canMarkUnread = false,
}) {
  // Nothing stores the demo's chats: no change of one would go through.
  if (conversation == null || demoIsOn(ref.watch)) {
    return [];
  }

  final l10n = AppLocalizations.of(context)!;
  final bool isPinned = conversation.pinned == true;
  final bool isArchived = conversation.archived == true;
  final bool isOnDevice = isDirectLocalConversation(conversation);
  final bool isLibreChat = isLibreChatConversation(conversation);
  // The core's rule for every chat menu, the desktop's included. Move is
  // offered even with no folder to move to: its sheet starts with New
  // Folder, which is also how the first folder gets made once the sidebar
  // hides an empty Folders group.
  final offered = chat.chatMenuAvailability(
    _WatchedMenuReads(ref),
    conversation as Conversation,
  );
  final selectionId = conversationScopedId(conversation);
  final currentFolderId = _conversationFolderId(conversation);

  Future<void> togglePin() async {
    final errorMessage = l10n.failedToUpdatePin;
    try {
      // The page can close while the pin waits for the chat.
      await chat.pinConversation(
        ProviderScope.containerOf(context, listen: false),
        selectionId,
        !isPinned,
      );
    } catch (error) {
      if (!context.mounted) return;
      await _showConversationError(context, errorMessage, error);
    }
  }

  Future<void> toggleArchive() async {
    final errorMessage = l10n.failedToUpdateArchive;
    try {
      // As for the pin, the page can close meanwhile.
      await chat.archiveConversation(
        ProviderScope.containerOf(context, listen: false),
        selectionId,
        !isArchived,
      );
    } catch (error) {
      if (!context.mounted) return;
      await _showConversationError(context, errorMessage, error);
    }
  }

  Future<void> markUnread() async {
    final errorMessage = l10n.failedToMarkChatUnread;
    try {
      // As for the pin, the page can close meanwhile.
      await chat.markConversationUnread(
        ProviderScope.containerOf(context, listen: false),
        selectionId,
      );
    } catch (error) {
      if (!context.mounted) return;
      await _showConversationError(context, errorMessage, error);
    }
  }

  Future<void> generateTitle() async {
    await _generateConversationTitle(context, ref, selectionId);
  }

  Future<void> rename() async {
    await _renameConversation(
      context,
      ref,
      selectionId,
      // Without a name, an empty field: the stored text is not what the
      // list shows.
      chatNameOf(conversation.title),
      isOnDevice: isOnDevice,
      isLibreChat: isLibreChat,
    );
  }

  Future<void> deleteConversation() async {
    await _confirmAndDeleteConversation(
      context,
      ref,
      conversation,
      isLibreChat: isLibreChat,
    );
  }

  Future<void> shareConversation() async {
    if (!context.mounted) return;
    await showChatShareSheet(context: context, conversation: conversation);
  }

  Future<void> duplicateConversation() async {
    final failed = l10n.libreChatCopyFailed;
    // The copy opens unless the user has moved on (another chat, another
    // account, or a chat still opening) while it was made: it is then only
    // listed.
    final startedSelection = ref.read(conversationSelectionProvider).generation;
    final startedFor = ref.read(primaryAccountProvider);
    // The chats reported as answering, and the open chat while its answer
    // is still arriving here: one streamed over HTTP may never be reported.
    bool answering() {
      if (!context.mounted) return false;
      if (conversationIsAmong(
        conversation,
        ref.read(answeringChatIdsProvider),
      )) {
        return true;
      }
      final open = ref.read(activeConversationProvider);
      return open != null &&
          conversationScopedId(open) == selectionId &&
          ref.read(chat.isChatStreamingProvider);
    }

    try {
      final Conversation copy;
      if (isLibreChat) {
        // Refused while it answers, as the desktop's Duplicate refuses it.
        if (answering()) {
          throw const ChatBranchException(ChatBranchFailure.responseRunning);
        }
        copy = await chat.copyLibreChatConversation(ref, selectionId);
      } else {
        // Open WebUI's Clone, as the desktop's Duplicate makes it: the
        // server's "Clone of …", stored here.
        final copyId = await chat.cloneChatOnServer(
          ref,
          conversation: conversation,
          answering: answering,
        );
        refreshConversationsCache(ref);
        final now = DateTime.now();
        copy = withChatStorageProvenance(
          Conversation(id: copyId, title: '', createdAt: now, updatedAt: now),
          ChatStorageKind.openWebUi,
        );
      }
      if (!context.mounted) return;
      if (!chat.chatCopyMayOpen(
        sameAccount: ref.read(primaryAccountProvider) == startedFor,
        startedSelection: startedSelection,
        currentSelection: ref.read(conversationSelectionProvider).generation,
      )) {
        return;
      }
      // Read now: the row the menu was on may be gone once the copy is open.
      final sidebar = ref.read(sidebarOverlayDismissRequestProvider.notifier);
      final result = await ref
          .read(conversationSelectionProvider.notifier)
          .select(copy);
      switch (result.disposition) {
        case ConversationSelectionDisposition.committed:
          NavigationService.router.go(Routes.chat);
          sidebar.request();
        case ConversationSelectionDisposition.failed:
          // The copy was made but could not be opened.
          if (!context.mounted) return;
          await _showConversationError(context, failed);
        case ConversationSelectionDisposition.canceled:
          // Another chat was chosen meanwhile: nothing to report.
          break;
      }
    } on ChatBranchException catch (error) {
      if (!context.mounted) return;
      await _showConversationError(
        context,
        switch (error.reason) {
          ChatBranchFailure.responseRunning => l10n.chatBranchWaitForResponse,
          ChatBranchFailure.responseWaiting => l10n.chatBranchWaitForSend,
          ChatBranchFailure.forkForbidden => l10n.chatForkForbidden,
          _ => failed,
        },
        error,
      );
    } catch (error) {
      if (!context.mounted) return;
      await _showConversationError(context, failed, error);
    }
  }

  Future<void> moveConversation() async {
    await _moveConversation(
      context,
      ref,
      selectionId,
      currentFolderId: currentFolderId,
      folders: folders,
    );
  }

  return [
    ConduitContextMenuAction(
      cupertinoIcon: isPinned
          ? CupertinoIcons.pin_slash
          : CupertinoIcons.pin_fill,
      sfSymbol: isPinned ? 'pin.slash' : 'pin.fill',
      materialIcon: isPinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
      label: isPinned ? l10n.unpin : l10n.pin,
      item: isPinned ? ChatPageMoreItem.unpin : ChatPageMoreItem.pin,
      onBeforeClose: () => ConduitHaptics.lightImpact(),
      onSelected: togglePin,
    ),
    ConduitContextMenuAction(
      cupertinoIcon: isArchived
          ? CupertinoIcons.archivebox_fill
          : CupertinoIcons.archivebox,
      sfSymbol: isArchived ? 'archivebox.fill' : 'archivebox',
      materialIcon: isArchived
          ? Icons.unarchive_rounded
          : Icons.archive_rounded,
      label: isArchived ? l10n.unarchive : l10n.archive,
      item: isArchived ? ChatPageMoreItem.unarchive : ChatPageMoreItem.archive,
      onBeforeClose: () => ConduitHaptics.lightImpact(),
      onSelected: toggleArchive,
    ),
    if (offered.share)
      ConduitContextMenuAction(
        cupertinoIcon: CupertinoIcons.share,
        sfSymbol: 'square.and.arrow.up',
        materialIcon: Icons.ios_share_rounded,
        label: l10n.shareChat,
        item: ChatPageMoreItem.share,
        onBeforeClose: () => ConduitHaptics.selectionClick(),
        onSelected: shareConversation,
      ),
    ConduitContextMenuAction(
      cupertinoIcon: CupertinoIcons.pencil,
      sfSymbol: 'pencil',
      materialIcon: Icons.edit_rounded,
      label: l10n.rename,
      item: ChatPageMoreItem.rename,
      onBeforeClose: () => ConduitHaptics.selectionClick(),
      onSelected: rename,
    ),
    if (offered.generateTitle)
      ConduitContextMenuAction(
        cupertinoIcon: CupertinoIcons.sparkles,
        sfSymbol: 'sparkles',
        materialIcon: Icons.auto_awesome_rounded,
        label: l10n.generateTitle,
        item: ChatPageMoreItem.generateTitle,
        onBeforeClose: () => ConduitHaptics.selectionClick(),
        onSelected: generateTitle,
      ),
    if (canMarkUnread && offered.markUnread)
      ConduitContextMenuAction(
        cupertinoIcon: CupertinoIcons.envelope_badge,
        sfSymbol: 'message.badge',
        materialIcon: Icons.mark_chat_unread_rounded,
        label: l10n.markAsUnread,
        onBeforeClose: () => ConduitHaptics.selectionClick(),
        onSelected: markUnread,
      ),
    if (offered.duplicate)
      ConduitContextMenuAction(
        cupertinoIcon: CupertinoIcons.plus_square_on_square,
        sfSymbol: 'plus.square.on.square',
        materialIcon: Icons.copy_all_rounded,
        label: l10n.libreChatDuplicateChat,
        item: ChatPageMoreItem.duplicate,
        onBeforeClose: () => ConduitHaptics.selectionClick(),
        onSelected: duplicateConversation,
      ),
    if (offered.move)
      ConduitContextMenuAction(
        cupertinoIcon: CupertinoIcons.folder,
        sfSymbol: 'folder',
        materialIcon: Icons.drive_file_move_outline,
        label: l10n.move,
        item: ChatPageMoreItem.move,
        onBeforeClose: () => ConduitHaptics.selectionClick(),
        onSelected: moveConversation,
      ),
    if (offered.delete)
      ConduitContextMenuAction(
        cupertinoIcon: CupertinoIcons.delete,
        sfSymbol: 'trash',
        materialIcon: Icons.delete_rounded,
        label: l10n.delete,
        item: ChatPageMoreItem.delete,
        destructive: true,
        onBeforeClose: () => ConduitHaptics.mediumImpact(),
        onSelected: deleteConversation,
      ),
  ];
}

/// What [chat.chatMenuAvailability] reads, watched: the actions are built
/// with the menu, and a permission that loads (or a connection that comes
/// back) afterwards must show in it.
final class _WatchedMenuReads {
  const _WatchedMenuReads(this.ref);

  final WidgetRef ref;

  Object? read(ProviderListenable<Object?> provider) => ref.watch(provider);
}

String? _conversationFolderId(dynamic conversation) {
  try {
    final value = conversation.folderId;
    if (value is String && value.isNotEmpty) {
      return value;
    }
  } catch (_) {}
  return null;
}

class _ConversationMoveTarget {
  const _ConversationMoveTarget({required this.folderId})
    : createsFolder = false;

  /// Into a folder the user names next.
  const _ConversationMoveTarget.newFolder()
    : folderId = null,
      createsFolder = true;

  final String? folderId;
  final bool createsFolder;
}

Future<void> _moveConversation(
  BuildContext context,
  WidgetRef ref,
  String conversationId, {
  required String? currentFolderId,
  required List<Folder> folders,
}) async {
  final target = await _showConversationMoveSheet(
    context,
    folders: folders,
    currentFolderId: currentFolderId,
  );
  if (!context.mounted || target == null) return;
  var folderId = target.folderId;
  if (target.createsFolder) {
    final created = await CreateFolderDialog.show(
      context,
      ref,
      onError: (message) => _showConversationError(context, message),
    );
    if (!context.mounted || created == null) return;
    folderId = created.id;
  }
  if (folderId == currentFolderId) return;
  final destination = folderId;

  final l10n = AppLocalizations.of(context)!;
  try {
    // The page can close while the move waits for the chat.
    await chat.moveOpenWebUiConversation(
      ProviderScope.containerOf(context, listen: false),
      conversationId,
      destination,
    );
    if (!context.mounted) return;
    ConduitHaptics.selectionClick();
  } catch (error) {
    if (!context.mounted) return;
    await _showConversationError(context, l10n.failedToMoveChat, error);
  }
}

Future<_ConversationMoveTarget?> _showConversationMoveSheet(
  BuildContext context, {
  required List<Folder> folders,
  required String? currentFolderId,
}) async {
  final l10n = AppLocalizations.of(context)!;
  // A shared folder is a valid destination only with a write grant.
  final treeEntries = folderTreeEntriesForTargets(
    folders: folders.where((folder) => folder.canWrite).toList(),
    omitFolderId: currentFolderId,
  );

  if (Theme.of(context).platform == TargetPlatform.iOS) {
    const noFolderId = '__no_folder__';
    const newFolderId = '__new_folder__';
    try {
      final selectedId = await NativeSheetBridge.instance
          .presentOptionsSelector(
            title: l10n.moveToFolder,
            options: [
              NativeSheetOptionConfig(
                id: newFolderId,
                label: l10n.newFolder,
                sfSymbol: 'folder.badge.plus',
              ),
              if (currentFolderId != null)
                NativeSheetOptionConfig(
                  id: noFolderId,
                  label: l10n.noFolder,
                  sfSymbol: 'folder.badge.minus',
                ),
              for (final entry in treeEntries)
                NativeSheetOptionConfig(
                  id: entry.folder.id,
                  label: entry.folder.name,
                  sfSymbol: 'folder',
                  ancestorHasMoreSiblings: entry.ancestorHasMoreSiblings,
                  showBranch: true,
                  hasMoreSiblings: entry.hasMoreSiblings,
                ),
            ],
            rethrowErrors: true,
          );
      if (selectedId == null) {
        return null;
      }
      if (selectedId == noFolderId) {
        return const _ConversationMoveTarget(folderId: null);
      }
      if (selectedId == newFolderId) {
        // The name editor can be asked for at once: the native side waits
        // for this sheet to finish closing before presenting it.
        return const _ConversationMoveTarget.newFolder();
      }
      return _ConversationMoveTarget(folderId: selectedId);
    } catch (_) {
      if (!context.mounted) {
        return null;
      }
    }
  }

  if (!context.mounted) {
    return null;
  }

  return ThemedSheets.showSurface<_ConversationMoveTarget>(
    context: context,
    routeSettings: const ClosesForChat(),
    isScrollControlled: true,
    builder: (sheetContext) {
      final theme = sheetContext.conduitTheme;
      final maxListHeight = MediaQuery.sizeOf(sheetContext).height * 0.62;

      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.moveToFolder,
            style: AppTypography.headlineSmallStyle.copyWith(
              color: theme.textPrimary,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: Spacing.md),
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxListHeight),
            child: ListView(
              shrinkWrap: true,
              physics: const ClampingScrollPhysics(),
              padding: EdgeInsets.zero,
              children: [
                _MoveTargetTile(
                  icon: PlatformInfo.isIOS
                      ? CupertinoIcons.folder_badge_plus
                      : Icons.create_new_folder_outlined,
                  label: l10n.newFolder,
                  onTap: () =>
                      Navigator.of(sheetContext)
                          .pop(const _ConversationMoveTarget.newFolder()),
                ),
                if (currentFolderId != null)
                  _MoveTargetTile(
                    icon: PlatformInfo.isIOS
                        ? CupertinoIcons.folder_badge_minus
                        : Icons.folder_off_outlined,
                    label: l10n.noFolder,
                    onTap: () =>
                        Navigator.of(sheetContext)
                            .pop(const _ConversationMoveTarget(folderId: null)),
                  ),
                for (final entry in treeEntries)
                  FolderTreeHierarchyNode(
                    key: ValueKey<String>('move-chat-tree-${entry.folder.id}'),
                    ancestorHasMoreSiblings: entry.ancestorHasMoreSiblings,
                    showBranch: true,
                    hasMoreSiblings: entry.hasMoreSiblings,
                    child: _MoveTargetTile(
                      icon: PlatformInfo.isIOS
                          ? CupertinoIcons.folder
                          : Icons.folder_outlined,
                      label: entry.folder.name,
                      onTap: () => Navigator.of(
                        sheetContext,
                      ).pop(_ConversationMoveTarget(folderId: entry.folder.id)),
                    ),
                  ),
              ],
            ),
          ),
        ],
      );
    },
  );
}

class _MoveTargetTile extends StatelessWidget {
  const _MoveTargetTile({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: TouchTarget.listItem),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.sm,
          ),
          child: Row(
            children: [
              Icon(icon, color: theme.iconPrimary, size: IconSize.listItem),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.sidebarTitleStyle.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w400,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> _renameConversation(
  BuildContext context,
  WidgetRef ref,
  String conversationId,
  String currentTitle, {
  required bool isOnDevice,
  bool isLibreChat = false,
}) async {
  final l10n = AppLocalizations.of(context)!;
  // The answer is for the LibreChat account the dialog opened under; another
  // one can hold a chat with the same id.
  final openedFor = ref.read(activeLibreChatAccountProvider)?.id;
  final newName = await ThemedDialogs.promptTextInput(
    context,
    title: l10n.renameChat,
    hintText: l10n.enterChatName,
    initialValue: currentTitle,
    confirmText: l10n.save,
    cancelText: l10n.cancel,
    // The name an Open WebUI chat has, confirmed, is a choice: its server
    // makes up no other.
    takesUnchanged: !isOnDevice && !isLibreChat,
  );

  if (!context.mounted) return;
  if (newName == null) return;
  // The page can close while the rename waits for the chat: the app's
  // container and root navigator outlive it.
  final container = ProviderScope.containerOf(context, listen: false);
  final errorContext = Navigator.of(context, rootNavigator: true).context;
  if (isLibreChat &&
      chat.libreChatActionAccountChanged(
        openedFor: openedFor,
        active: container.read(activeLibreChatAccountProvider)?.id,
      )) {
    return;
  }

  final renameError = l10n.failedToRenameChat;
  try {
    if (isOnDevice) {
      await chat.renameDirectLocalConversation(
        container,
        conversationId,
        newName,
      );
      ConduitHaptics.selectionClick();
      return;
    }
    if (isLibreChat) {
      await chat.renameLibreChatConversation(
        container,
        conversationId,
        newName,
      );
      ConduitHaptics.selectionClick();
      return;
    }
    await _saveConversationTitle(container, conversationId, newName);
    ConduitHaptics.selectionClick();
  } catch (error) {
    if (!errorContext.mounted) return;
    await _showConversationError(errorContext, renameError, error);
  }
}

/// Saves [title] as the Open WebUI chat [conversationId]'s title, and shows
/// it in the chat list and the open chat.
Future<void> _saveConversationTitle(
  ProviderContainer container,
  String conversationId,
  String title,
) async {
  final current = await chat.renameOpenWebUiConversation(
    container,
    conversationId,
    title,
  );
  if (current) _showConversationTitle(container, conversationId, title);
}

/// Shows [title] for the chat [conversationId] in the chat list and the
/// open chat, once the server holds it.
void _showConversationTitle(
  ProviderContainer container,
  String conversationId,
  String title,
) {
  container
      .read(conversationsProvider.notifier)
      .updateConversationFromRemote(
        conversationId,
        (conversation) => conversation.copyWith(title: title),
      );
  refreshConversationsCache(container);
  final active = container.read(activeConversationProvider);
  if (active != null && conversationMatchesScopedId(active, conversationId)) {
    container
        .read(activeConversationProvider.notifier)
        .set(active.copyWith(title: title));
  }
}

/// Chats whose title is being generated: a second tap waits for the first.
final Set<String> _titlesBeingGenerated = <String>{};

/// Asks the server for a title made from the Open WebUI chat
/// [conversationId] and saves it straight away, as the Generate button of
/// Open WebUI 0.13's chat title does.
///
/// Every request goes out as the account that asked, and the title is saved
/// only while the chat still has the title it had then: a rename made while
/// the model wrote one is kept.
Future<void> _generateConversationTitle(
  BuildContext context,
  WidgetRef ref,
  String conversationId,
) async {
  if (!_titlesBeingGenerated.add(conversationId)) return;
  try {
    await _generateConversationTitleOnce(context, ref, conversationId);
  } finally {
    _titlesBeingGenerated.remove(conversationId);
  }
}

Future<void> _generateConversationTitleOnce(
  BuildContext context,
  WidgetRef ref,
  String conversationId,
) async {
  final l10n = AppLocalizations.of(context)!;
  // The menu can close while the title is written; the app's container
  // outlives it.
  final container = ProviderScope.containerOf(context, listen: false);
  final messageContext = Navigator.of(context, rootNavigator: true).context;
  String? message;
  Object? failure;
  try {
    final generated = await generateConversationTitle(
      container,
      conversationId,
    );
    switch (generated.outcome) {
      case ConversationTitleOutcome.none:
        message = l10n.generateTitleNone;
      case ConversationTitleOutcome.saved:
        if (generated.current) ConduitHaptics.success();
      case ConversationTitleOutcome.unchanged:
        ConduitHaptics.success();
      case ConversationTitleOutcome.kept:
        break;
    }
  } on OpenWebUiAccountChangedException {
    // Not the account in charge now, which has nothing to hear of it.
  } catch (error) {
    message = l10n.generateTitleFailed;
    failure = error;
  }
  if (message == null || !messageContext.mounted) return;
  await _showConversationError(messageContext, message, failure);
}

Future<void> _confirmAndDeleteConversation(
  BuildContext context,
  WidgetRef ref,
  Conversation conversation, {
  bool isLibreChat = false,
}) async {
  final conversationId = conversationScopedId(conversation);
  final l10n = AppLocalizations.of(context)!;
  // The answer is for the LibreChat account the dialog opened under; another
  // one can hold a chat with the same id.
  final openedFor = ref.read(activeLibreChatAccountProvider)?.id;
  final confirmed = await ThemedDialogs.confirm(
    context,
    title: l10n.deleteChatTitle,
    message: l10n.deleteChatMessage,
    confirmText: l10n.delete,
    isDestructive: true,
  );

  if (!context.mounted) return;
  if (!confirmed) return;
  if (isLibreChat &&
      chat.libreChatActionAccountChanged(
        openedFor: openedFor,
        active: ref.read(activeLibreChatAccountProvider)?.id,
      )) {
    return;
  }

  final deleteError = l10n.failedToDeleteChat;
  // The page can close while the delete waits for the chat.
  final container = ProviderScope.containerOf(context, listen: false);
  try {
    await chat.deleteConversation(
      container,
      conversationId,
      conversation: conversation,
    );
    // The account may have changed while the delete ran: another account's
    // chat with the same id is not the one deleted.
    if (isLibreChat &&
        chat.libreChatActionAccountChanged(
          openedFor: openedFor,
          active: container.read(activeLibreChatAccountProvider)?.id,
        )) {
      return;
    }
    ConduitHaptics.mediumImpact();
    refreshConversationsCache(container);
  } catch (error) {
    if (!context.mounted) return;
    await _showConversationError(context, deleteError, error);
  }
}

/// Says [message], or that the server was not reached when [error] is that.
Future<void> _showConversationError(
  BuildContext context,
  String message, [
  Object? error,
]) async {
  if (!context.mounted) return;
  final l10n = AppLocalizations.of(context)!;
  final theme = context.conduitTheme;
  await ThemedDialogs.show<void>(
    context,
    title: l10n.errorMessage,
    content: Text(
      failedOrNotReached(l10n, error, message),
      style: AppTypography.bodyMediumStyle.copyWith(color: theme.textSecondary),
    ),
    actions: [
      AdaptiveButton(
        // The dialog is on the root navigator; the chat list can sit in a
        // nested one, whose page this would close instead.
        onPressed: () => Navigator.of(context, rootNavigator: true).pop(),
        label: l10n.ok,
        style: AdaptiveButtonStyle.plain,
      ),
    ],
  );
}
