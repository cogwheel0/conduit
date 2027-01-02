part of 'channel_page.dart';

/// An editor of a message, for as long as it is open.
final class _OpenEditor {
  _OpenEditor(this._known, {required this.onTyped})
    : controller = TextEditingController.fromValue(
        TextEditingValue(
          text: _known,
          selection: TextSelection.collapsed(offset: _known.length),
        ),
      ) {
    controller.addListener(() {
      if (controller.text == _known) return;
      _known = controller.text;
      onTyped(_known);
    });
  }

  final TextEditingController controller;
  final focus = FocusNode();
  final ValueChanged<String> onTyped;
  String _known;

  /// Once its field is off the screen.
  void closeSoon() => WidgetsBinding.instance.addPostFrameCallback((_) {
    controller.dispose();
    focus.dispose();
  });
}

extension _ChannelMessageActions on _ChannelPageState {
  List<ConduitContextMenuAction> _buildMessageActions(ChannelMessage message) {
    final l10n = AppLocalizations.of(context)!;
    final me = ref.read(currentUserProvider).value;
    final channel = ref.read(activeChannelProvider);
    final may = channelMessageActions(
      message,
      channel: channel?.id == widget.channelId ? channel : null,
      userId: me?.id,
      admin: me?.role == 'admin',
    );

    return [
      ConduitContextMenuAction(
        cupertinoIcon: CupertinoIcons.smiley,
        sfSymbol: 'face.smiling',
        materialIcon: Icons.emoji_emotions_outlined,
        label: l10n.channelMessageReact,
        onSelected: () async => _showEmojiPicker(message),
      ),
      // As the composer decides: only while posting is allowed.
      if (channelAcceptsPostsHere(ref.read, widget.channelId) ??
          _details.hasError)
        ConduitContextMenuAction(
          cupertinoIcon: CupertinoIcons.reply,
          sfSymbol: 'arrowshape.turn.up.left',
          materialIcon: Icons.reply_outlined,
          label: l10n.channelMessageReply,
          takeKeyboard: () => _writeReplyTo(message),
          onSelected: () async {
            if (mounted) _chooseReply(message);
          },
        ),
      if (message.parentId == null)
        ConduitContextMenuAction(
          cupertinoIcon: CupertinoIcons.bubble_left_bubble_right,
          sfSymbol: 'bubble.left.and.bubble.right',
          materialIcon: Icons.forum_outlined,
          label: message.replyCount > 0
              ? l10n.threadWithCount(message.replyCount)
              : l10n.thread,
          onSelected: () async => _openThread(message),
        ),
      ConduitContextMenuAction(
        cupertinoIcon: message.isPinned
            ? CupertinoIcons.pin_slash
            : CupertinoIcons.pin,
        sfSymbol: message.isPinned ? 'pin.slash' : 'pin',
        materialIcon: Icons.push_pin_outlined,
        label: message.isPinned ? l10n.unpin : l10n.pin,
        onSelected: () async => _togglePin(message),
      ),
      if (may.edit)
        ConduitContextMenuAction(
          cupertinoIcon: CupertinoIcons.pencil,
          sfSymbol: 'pencil',
          materialIcon: Icons.edit_outlined,
          label: l10n.channelMessageEdit,
          takeKeyboard: () => _focusEditor(message.id),
          inPlace: true,
          onSelected: () async => _startEditingMessage(message),
        ),
      if (may.delete)
        ConduitContextMenuAction(
          cupertinoIcon: CupertinoIcons.delete,
          sfSymbol: 'trash',
          materialIcon: Icons.delete_outline,
          label: l10n.channelMessageDelete,
          destructive: true,
          onSelected: () async => _deleteMessage(message),
        ),
    ];
  }

  /// Asks before [message] goes, for everybody and for good. A yes counts only for the
  /// channel and the session it was asked in.
  Future<bool> _confirmsDelete(ChannelMessage message) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) return false;
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    final (channelId, operation) = (widget.channelId, _operationGeneration);
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await ThemedDialogs.confirm(
      context,
      title: l10n.channelMessageDeleteTitle,
      message: message.replyCount > 0
          ? l10n.channelMessageDeleteConfirmThread
          : l10n.channelMessageDeleteConfirm,
      confirmText: l10n.channelMessageDelete,
      isDestructive: true,
    );
    return confirmed &&
        _ownsChannelOperation(api, session, channelId, operation);
  }
}

// ---------------------------------------------------------------------------
// Message bubble
// ---------------------------------------------------------------------------

/// Renders a single channel message with avatar, metadata,
/// content, and reaction chips.
class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.channelId,
    required this.onAppReply,
    required this.message,
    this.send,
    this.onRetry,
    this.avatarUrl,
    this.showProfile = true,
    required this.currentUserId,
    this.edit,
    this.onSubmitEdit,
    this.onCancelEdit,
    required this.contextMenuActions,
    required this.onReactionTap,
    this.onThreadTap,
  });

  final String channelId;

  /// Shows the private answer to a button on an app card.
  final ValueChanged<AppChannelReplyEvent> onAppReply;
  final ChannelMessage message;

  /// While the server doesn't have [message].
  final ChannelSend? send;
  final VoidCallback? onRetry;
  final String? avatarUrl;

  /// Whether to show the avatar, the sender's name and the time
  /// ([channelPostHasHeading]).
  final bool showProfile;
  final String? currentUserId;

  /// The message's editor, while it is open.
  final _OpenEditor? edit;
  final VoidCallback? onSubmitEdit;
  final VoidCallback? onCancelEdit;
  final List<ConduitContextMenuAction> contextMenuActions;
  final ValueChanged<String> onReactionTap;
  final VoidCallback? onThreadTap;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;

    return ConduitContextMenu(
      actions: contextMenuActions,
      child: Padding(
        padding: EdgeInsets.only(
          left: Spacing.md,
          right: Spacing.md,
          top: showProfile ? Spacing.sm : 1,
          bottom: 1,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (showProfile)
              _buildAvatar(theme)
            else
              SizedBox(width: _avatarSize),
            const SizedBox(width: Spacing.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (showProfile) ...[
                    ChannelSenderLine(message),
                    const SizedBox(height: Spacing.xxs),
                  ],
                  if (message.replyToMessage != null)
                    Container(
                      margin: const EdgeInsets.only(bottom: Spacing.xxs),
                      padding: const EdgeInsets.only(left: Spacing.sm),
                      decoration: BoxDecoration(
                        border: Border(
                          left: BorderSide(
                            color: context.conduitTheme.accentGraphic,
                            width: 2,
                          ),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            message.replyToMessage!.userName,
                            style: AppTypography.labelMediumStyle.copyWith(
                              color: context.conduitTheme.accentText,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            // A card-only app message has text only in its
                            // cards.
                            stripMentions(message.replyToMessage!.previewText),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.bodySmallStyle.copyWith(
                              color: theme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    )
                  else if (message.replyToId != null)
                    Container(
                      margin: const EdgeInsets.only(bottom: Spacing.xxs),
                      padding: const EdgeInsets.only(left: Spacing.sm),
                      decoration: BoxDecoration(
                        border: Border(
                          left: BorderSide(
                            color: context.conduitTheme.accentGraphic,
                            width: 2,
                          ),
                        ),
                      ),
                      child: Text(
                        AppLocalizations.of(context)!.channelMessageReply,
                        style: AppTypography.bodySmallStyle.copyWith(
                          color: theme.textSecondary,
                          fontStyle: FontStyle.italic,
                        ),
                      ),
                    ),
                  if (message.isPinned)
                    Padding(
                      padding: const EdgeInsets.only(bottom: Spacing.xxs),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.push_pin_outlined,
                            size: 14,
                            color: theme.textPrimary.withValues(alpha: 0.6),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            AppLocalizations.of(context)!.pinned,
                            style: AppTypography.bodySmallStyle.copyWith(
                              color: theme.textPrimary.withValues(alpha: 0.6),
                              height: 1.3,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (edit case final edit?)
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: edit.controller,
                            focusNode: edit.focus,
                            style: AppTypography.chatMessageStyle.copyWith(
                              color: theme.textPrimary,
                            ),
                            decoration: InputDecoration(
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: Spacing.sm,
                                vertical: Spacing.xs,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                            onSubmitted: (_) => onSubmitEdit?.call(),
                            magnifierConfiguration:
                                nativeIosTextMagnifierConfiguration,
                          ),
                        ),
                        ConduitIconButton(
                          icon: Icons.check,
                          tooltip: AppLocalizations.of(context)!.save,
                          onPressed: onSubmitEdit,
                          isCompact: true,
                        ),
                        ConduitIconButton(
                          icon: Icons.close,
                          tooltip: AppLocalizations.of(context)!.cancel,
                          onPressed: onCancelEdit,
                          isCompact: true,
                        ),
                      ],
                    )
                  else
                    _sendState(
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ChannelMessageContent(
                            content: message.content,
                            stateScopeId: 'channel:${message.id}',
                          ),
                          ChannelMessageAttachments(
                            files: message.data?['files'],
                          ),
                          if (message.isAppMessage)
                            ChannelAppMessageCards(
                              // Rows are reused by position; a button's state
                              // stays with its message.
                              key: ValueKey(message.id),
                              message: message,
                              channelId: channelId,
                              onReply: onAppReply,
                            ),
                        ],
                      ),
                    ),
                  if (message.replyCount > 0 && onThreadTap != null)
                    Padding(
                      padding: const EdgeInsets.only(top: Spacing.xxs),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onThreadTap,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              AppLocalizations.of(context)!
                                  .channelReplies(message.replyCount),
                              style: AppTypography.bodySmallStyle.copyWith(
                                color: theme.textPrimary.withValues(alpha: 0.6),
                                height: 1.3,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 16,
                              color: theme.textPrimary.withValues(alpha: 0.6),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (message.reactions.isNotEmpty)
                    ChannelMessageReactions(
                      reactions: message.reactions,
                      currentUserId: currentUserId,
                      onReactionTap: onReactionTap,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sendState(Widget content) => switch (send) {
    final send? => UnsentMessage(
      failed: send.failed,
      onRetry: onRetry!,
      child: content,
    ),
    null => content,
  };

  static const double _avatarSize = 28;

  Widget _buildAvatar(ConduitThemeExtension theme) {
    if (isModelMessage(message)) {
      return ModelAvatar(
        size: _avatarSize,
        imageUrl: avatarUrl,
        label: messageDisplayName(message),
      );
    }
    if (message.isAppMessage) {
      return ChannelAppAvatar(size: _avatarSize, imageUrl: avatarUrl);
    }
    return UserAvatar(
      size: _avatarSize,
      imageUrl: avatarUrl,
      fallbackText: message.userName,
    );
  }
}
