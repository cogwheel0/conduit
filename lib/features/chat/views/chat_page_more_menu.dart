part of 'chat_page.dart';

/// A Hermes chat's own items in `chatPageMoreItems`: its session's commands.
const _hermesSessionItems = {
  ChatPageMoreItem.pin,
  ChatPageMoreItem.unpin,
  ChatPageMoreItem.archive,
  ChatPageMoreItem.unarchive,
  ChatPageMoreItem.markRead,
  ChatPageMoreItem.markUnread,
  ChatPageMoreItem.rename,
  ChatPageMoreItem.delete,
};

/// The chat page's More menu, past what the bar folds into it.
extension _ChatPageMoreMenu on _ChatPageState {
  /// Adds the chat's items in the core's order (`chatPageMoreItems`): its
  /// own actions ([conversationActions], added through
  /// [addConversationAction]), its settings, its context, Export, and
  /// Delete last.
  void _addChatMoreItems(
    BuildContext context, {
    required Conversation? activeConversation,
    required List<ConduitContextMenuAction> conversationActions,
    required void Function({
      required String label,
      required Object icon,
      String? iosSymbol,
      required Future<void> Function() onSelected,
    })
    addItem,
    required void Function(ConduitContextMenuAction action)
    addConversationAction,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final byItem = <ChatPageMoreItem, ConduitContextMenuAction>{
      for (final action in conversationActions) ?action.item: action,
    };
    // A Hermes chat's context window, token totals and plan usage, with
    // Compact now.
    final hermesSessionId = isNativeHermesConversation(activeConversation)
        ? activeConversation?.metadata['hermesSessionId']?.toString()
        : null;
    final hermes = ref.watch(hermesApiServiceProvider);
    final hermesContext =
        hermesSessionId != null && hermesSessionId.isNotEmpty && hermes != null;
    // Export is an everyday action on the chat being read, so it does not
    // wait for Advanced; the account's own `chat.export` permission decides.
    // A Hermes chat exports its JSON where a Desktop Gateway keeps every
    // message of the session, as Hermes Desktop exports it.
    final hermesExport =
        hermesSessionId != null &&
        hermesSessionId.isNotEmpty &&
        hermes is HermesDesktopApiService;
    final settingsEntry = ref.watch(openWebUiChatSettingsMenuEntryProvider);
    // The core's order: the chat's own actions, its settings, its context,
    // Export, and Delete last.
    final menu = chatPageMoreItems(
      chat: activeConversation != null,
      temporary:
          activeConversation != null && isTemporaryChat(activeConversation.id),
      hermes: isNativeHermesConversation(activeConversation),
      readOnly: isReadOnlySharedConversation(
        activeConversation,
        ref.read(currentUserProvider2)?.id,
      ),
      pinned: activeConversation?.pinned == true,
      archived: activeConversation?.archived == true,
      share: byItem.containsKey(ChatPageMoreItem.share),
      generateTitle: byItem.containsKey(ChatPageMoreItem.generateTitle),
      duplicate: byItem.containsKey(ChatPageMoreItem.duplicate),
      move: byItem.containsKey(ChatPageMoreItem.move),
      export: ref.watch(chatExportAvailableProvider) || hermesExport,
      chatSettings: settingsEntry,
      hermesContext: hermesContext,
    );
    final hermesChat = isNativeHermesConversation(activeConversation);
    for (final item in menu) {
      // A Hermes session's own commands are not bound on this page yet (its
      // drawer row runs them): none shows here rather than one that acts on
      // the Open WebUI chat path.
      if (hermesChat && _hermesSessionItems.contains(item)) continue;
      switch (item) {
        case ChatPageMoreItem.chatSettings ||
            ChatPageMoreItem.chatSettingsApplied:
          // Per-chat Open WebUI settings: the editor behind Advanced, or a
          // read-only note when saved settings apply but cannot be edited
          // from here.
          addItem(
            label: item == ChatPageMoreItem.chatSettings
                ? l10n.chatSettingsTitle
                : l10n.chatSettingsApplied,
            icon: conduitAdaptivePopupMenuIcon(
              iosSymbol: 'slider.horizontal.3',
              materialIcon: Icons.tune,
            ),
            iosSymbol: 'slider.horizontal.3',
            onSelected: () async {
              if (!mounted) return;
              await showOpenWebUiChatSettings(context, ref);
            },
          );
        case ChatPageMoreItem.hermesContext:
          addItem(
            label: l10n.hermesContextUsage,
            icon: conduitAdaptivePopupMenuIcon(
              iosSymbol: 'gauge.with.dots.needle.33percent',
              materialIcon: Icons.data_usage_rounded,
            ),
            iosSymbol: 'gauge.with.dots.needle.33percent',
            onSelected: () async {
              if (!mounted || hermesSessionId == null) return;
              await showHermesContextUsageSheet(
                context,
                sessionId: hermesSessionId,
              );
            },
          );
        case ChatPageMoreItem.export:
          final exportConversation = activeConversation!;
          addItem(
            label: l10n.chatExportAction,
            icon: conduitAdaptivePopupMenuIcon(
              iosSymbol: 'arrow.down.doc',
              materialIcon: Icons.file_download_outlined,
            ),
            iosSymbol: 'arrow.down.doc',
            onSelected: () async {
              if (!mounted) return;
              if (hermesExport) {
                await exportHermesChat(
                  context,
                  ref,
                  exportConversation,
                  sessionId: hermesSessionId,
                );
              } else {
                await showChatExportSheet(context, ref, exportConversation);
              }
            },
          );
        case _:
          if (byItem[item] case final action?) addConversationAction(action);
      }
    }
  }
}
