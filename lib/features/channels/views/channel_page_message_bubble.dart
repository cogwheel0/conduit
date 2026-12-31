part of 'channel_page.dart';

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
    required this.isEditing,
    this.editController,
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

  /// Whether to show the avatar and sender name.
  /// False for consecutive messages from the same
  /// sender.
  final bool showProfile;
  final String? currentUserId;
  final bool isEditing;
  final TextEditingController? editController;
  final VoidCallback? onSubmitEdit;
  final VoidCallback? onCancelEdit;
  final List<ConduitContextMenuAction> contextMenuActions;
  final ValueChanged<String> onReactionTap;
  final VoidCallback? onThreadTap;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final created = message.createdDateTime;
    final timestamp = created == null
        ? ''
        : LocaleDisplayFormatters.compactRelativeTime(context, created);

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
                    _buildHeader(theme, timestamp),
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
                  if (isEditing)
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: editController,
                            autofocus: true,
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

  Widget _buildHeader(ConduitThemeExtension theme, String timestamp) {
    return Row(
      children: [
        Flexible(
          child: Text(
            messageDisplayName(message),
            style: AppTypography.bodySmallStyle.copyWith(
              color: theme.textSecondary,
              fontWeight: FontWeight.w500,
              letterSpacing: 0.1,
            ),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (message.isAppMessage) ...[
          const SizedBox(width: Spacing.xs),
          const ChannelAppBadge(),
        ],
        const SizedBox(width: Spacing.sm),
        Text(
          timestamp,
          style: AppTypography.labelSmallStyle.copyWith(
            color: theme.textSecondary,
          ),
        ),
      ],
    );
  }
}
