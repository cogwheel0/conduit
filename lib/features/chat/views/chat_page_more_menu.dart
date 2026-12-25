part of 'chat_page.dart';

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
    final hermesChat = isNativeHermesConversation(activeConversation);
    // A Hermes chat's own state is its session's, as the lists have it.
    final hermesSession = hermesSessionId == null
        ? null
        : hermesOpenSession(
            hermesSessionId,
            hermes,
            sessions: ref.watch(hermesSessionsProvider),
            archived: ref.watch(hermesArchivedSessionsProvider),
          );
    // The core's order: the chat's own actions, its settings, its context,
    // Export, and Delete last.
    final menu = chatPageMoreItems(
      chat: activeConversation != null,
      // A Hermes session's chat id (`local:hermes_<id>`) reads as temporary
      // to `isUnstoredChat`; it is not.
      temporary: !hermesChat && isUnstoredChat(activeConversation),
      hermes: hermesChat,
      hermesSessionListed: hermesSession != null,
      readOnly: isReadOnlySharedConversation(
        activeConversation,
        ref.read(currentUserProvider2)?.id,
      ),
      pinned: hermesSession?.pinned ?? activeConversation?.pinned == true,
      archived: hermesSession?.archived ?? activeConversation?.archived == true,
      share: byItem.containsKey(ChatPageMoreItem.share),
      generateTitle: byItem.containsKey(ChatPageMoreItem.generateTitle),
      duplicate: byItem.containsKey(ChatPageMoreItem.duplicate),
      move: byItem.containsKey(ChatPageMoreItem.move),
      export: ref.watch(chatExportAvailableProvider) || hermesExport,
      chatSettings: settingsEntry,
      hermesContext: hermesContext,
      unread: hermesSession?.unread,
    );
    for (final item in menu) {
      // A Hermes chat's own items are its session's commands, run on the
      // session as its drawer row runs them (none until the session is
      // listed).
      if (hermesChat) {
        final command = hermesSession == null
            ? null
            : hermesSessionCommandAction(context, ref, hermesSession, item);
        if (command != null) {
          addConversationAction(command);
          continue;
        }
      }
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

  /// Takes what a picker picked, as every way into the composer's tray
  /// from a picker does ([acceptPickedAttachments]), while [owner] still
  /// shows.
  Future<bool> _acceptPicked(
    List<LocalAttachment> picked, {
    required bool convertImages,
    required _AttachOwner owner,
    Future<void> Function(String path)? discardStaged,
  }) async {
    final upload = ref.read(mediaUploadControllerProvider);
    final accepted = await acceptPickedAttachments(
      picked,
      convertImages: convertImages,
      owns: () => _attachOwnerIsCurrent(owner),
      addFiles: ref.read(attachedFilesProvider.notifier).addFiles,
      upload: (attachment, size) => upload.upload(
        filePath: attachment.file.path,
        fileName: attachment.displayName,
        fileSize: size,
      ),
      discardStaged: discardStaged,
      onNotReady: _sayNotReady,
    );
    if (!accepted && !_attachOwnerIsCurrent(owner)) _sayAttachOwnerChanged();
    return accepted;
  }

  /// Says why a file waits in the tray unsent.
  void _sayNotReady(ChatBackendNotReady reason) {
    if (!mounted) return;
    final message = chatBackendNotReadyMessage(
      AppLocalizations.of(context)!,
      reason,
    );
    // Under the native chat page a snack bar would be drawn under it.
    if (_nativePage?.composerNotice(message) ?? false) return;
    showChatBackendNotReady(context, reason);
  }
}

/// The SF Symbol for the Temporary Chat toggle in the chat header.
@visibleForTesting
String temporaryChatToolbarSymbol({required bool isTemporary}) =>
    isTemporary ? 'circle.dashed.inset.filled' : 'circle.dashed';
