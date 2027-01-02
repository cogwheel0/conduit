import '../../chat/services/voice_input_service.dart'
    show accountComposerSpeech;
import '../../chat/providers/composer_draft_provider.dart';

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/l10n/app_localizations.dart';

import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../../../core/utils/model_icon_utils.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/widgets/chrome_gradient_fade.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/measure_size.dart';
import '../../../shared/widgets/model_avatar.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../../shared/widgets/still_list.dart';
import '../../../shared/widgets/user_avatar.dart';
import '../../chat/widgets/modern_chat_input.dart';

import 'package:conduit_core/features/channels/providers/channel_app_replies.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_changes.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_sends.dart';
import 'package:conduit_core/features/channels/utils/channel_refusal.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../utils/mention_utils.dart';
import 'channel_app_content.dart';
import 'channel_composer.dart';
import 'channel_message_content.dart';
import 'channel_message_reactions.dart';
import 'channel_read_state.dart';
import 'channel_sender_line.dart';
import '../../../shared/widgets/unsent_message.dart';
import 'channel_send_state.dart';

/// Side panel (tablet) or bottom sheet (mobile) for
/// viewing and replying to a message thread.
class ThreadPanel extends ConsumerStatefulWidget {
  /// Creates a thread panel for the given channel and
  /// parent message.
  const ThreadPanel({
    super.key,
    required this.channelId,
    required this.parentMessage,
    required this.onClose,
    required this.onReactionTap,
    this.overflowButtonBuilder,
  });

  /// The channel containing the thread.
  final String channelId;

  /// The root message that started this thread.
  final ChannelMessage parentMessage;

  /// Called when the user closes the panel.
  final VoidCallback onClose;

  /// Toggles the signed-in user's [emoji] reaction on a reply.
  final void Function(ChannelMessage reply, String emoji) onReactionTap;

  /// Builder for the overflow (+) attachment button.
  final Widget Function(double size)? overflowButtonBuilder;

  @override
  ConsumerState<ThreadPanel> createState() => _ThreadPanelState();
}

class _ThreadPanelState extends ConsumerState<ThreadPanel> {
  double _composerHeight = 0;
  final _scrollController = StillListScrollController();

  /// The thread whose older replies are on their way.
  String? _loadsOlderOf;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _onScroll() {
    final position = _scrollController.position;
    if (position.pixels >= position.maxScrollExtent - 200) {
      unawaited(_loadOlder());
    }
  }

  Future<void> _loadOlder() async {
    final parentId = widget.parentMessage.id;
    if (_loadsOlderOf == parentId) return;
    final thread = ref.read(
      threadMessagesProvider(widget.channelId, parentId).notifier,
    );
    if (!thread.hasMore()) return;
    setState(() => _loadsOlderOf = parentId);
    try {
      await thread.loadMore();
    } catch (error) {
      // Those shown stay, and scrolling up asks again.
      DebugLogger.error(
        'older-failed',
        scope: 'channels/thread',
        data: {'errorType': error.runtimeType.toString()},
      );
    } finally {
      if (mounted && _loadsOlderOf == parentId) {
        setState(() => _loadsOlderOf = null);
      }
    }
  }

  /// Whether it is on its way: the composer keeps the words otherwise.
  Future<bool> _sendReply(String text) async {
    final content = text.trim();
    if (content.isEmpty || ref.read(apiServiceProvider) == null) return false;
    final sending = ref
        .read(channelSendsProvider.notifier)
        .send(
          widget.channelId,
          content: content,
          parentId: widget.parentMessage.id,
        );
    _follow(sending.sent);
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    return true;
  }

  void _sendAgain(ChannelSend send) =>
      _follow(ref.read(channelSendsProvider.notifier).again(send.id));

  void _follow(Future<void> sent) {
    final parentId = widget.parentMessage.id;
    unawaited(
      followChannelSend(
        ref,
        sent,
        shown: () => mounted && widget.parentMessage.id == parentId,
        say: (error) {
          final l10n = AppLocalizations.of(context)!;
          final why = channelFailureText(
            ref,
            l10n,
            error,
            l10n.channelSendError,
          );
          // No more than the reply says itself.
          if (why == l10n.channelSendError) return;
          AdaptiveSnackBar.show(
            context,
            message: why,
            type: AdaptiveSnackBarType.error,
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final api = ref.read(apiServiceProvider);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final repliesBottomPadding = _composerHeight + bottomInset;
    final thread = threadMessagesProvider(
      widget.channelId,
      widget.parentMessage.id,
    );
    final threadAsync = ref.watch(thread);
    final refused = ref.watch(channelRefusedProvider(widget.channelId));
    final parentId = widget.parentMessage.id;
    final own = !refused && ref.read(thread.notifier).holdsOwnMessages;
    final changes = ref.watch(channelChangesProvider);
    final sends = {
      for (final send in ref.watch(channelSendsProvider))
        if (send.channelId == widget.channelId && send.parentId == parentId)
          send.id: send,
    };
    final me = ref.watch(currentUserProvider2);
    final page = channelMessagesProvider(widget.channelId);
    final onPage = ref.watch(page).value;
    // As it is now: it was opened with what it was then. Until the server took
    // its deletion, the thread still hangs off it.
    final parent =
        [
          if (ref.read(page.notifier).holdsOwnMessages) ...?onPage,
          if (own) ...?threadAsync.value,
        ].where((m) => m.id == parentId).firstOrNull ??
        widget.parentMessage;
    ref.listen(isOnlineProvider, (_, online) {
      if (online && !(threadAsync.isRead && own)) ref.invalidate(thread);
    });
    final accepts = channelAcceptsPostsHere(ref.watch, widget.channelId);
    // Private app replies in this thread, as Open WebUI's thread view keeps
    // them apart from the channel's.
    final appRepliesProvider = channelAppRepliesProvider(
      widget.channelId,
      widget.parentMessage.id,
    );
    final appReplies = ref.watch(appRepliesProvider);
    final appReplyActions = _AppReplyActions(
      channelId: widget.channelId,
      parentId: widget.parentMessage.id,
      replies: appReplies.values.toList(),
      onReply: ref.read(appRepliesProvider.notifier).add,
      onDismiss: ref.read(appRepliesProvider.notifier).dismiss,
    );

    // Newest first.
    List<ChannelMessage> shown(List<ChannelMessage> messages) =>
        withChannelSends(
          shownChannelMessages(
            messages,
            changes,
            me,
          ).where((m) => m.id != parentId).toList(),
          sends.values,
        );
    _ThreadReplies replies(List<ChannelMessage> messages) => _ThreadReplies(
      messages: messages,
      sends: sends,
      onRetry: _sendAgain,
      onDrop: (send) => ref
          .read(channelSendsProvider.notifier)
          .drop(send.id),
      api: api,
      theme: theme,
      currentUserId: ref.watch(currentUserProvider).value?.id,
      onReactionTap: widget.onReactionTap,
      appReplies: appReplyActions,
      bottomPadding: repliesBottomPadding,
    );

    final read = own && threadAsync.hasValue
        ? shown(threadAsync.requireValue)
        : const <ChannelMessage>[];
    final indexById = {
      for (final (index, message) in read.indexed) message.id: index,
    };
    _scrollController.indexOf = (id) => indexById[id];
    final above = [
      if (!refused)
        SliverToBoxAdapter(
          child: _ParentMessageTile(
            message: changes[parentId]?.over(parent, me) ?? parent,
            api: api,
            theme: theme,
            appReplies: appReplyActions,
          ),
        ),
      const SliverToBoxAdapter(child: Divider(height: 1)),
    ];
    // Where no reply was read: why, or that there is none.
    final state = ChannelReadState(
      read: threadAsync,
      own: own,
      refused: refused,
      empty: true,
      onRetry: () => ref.invalidate(thread),
      loading: _ThreadStatus(
        bottomPadding: repliesBottomPadding,
        child: const AdaptiveProgressIndicator(),
      ),
      failed: (reason) => refused || sends.isEmpty
          ? SliverPadding(
              padding: EdgeInsets.only(bottom: repliesBottomPadding),
              sliver: SliverToBoxAdapter(child: reason),
            )
          : SliverMainAxisGroup(
              slivers: [
                SliverToBoxAdapter(child: reason),
                replies(shown(const []).reversed.toList()),
              ],
            ),
      data: (_) => replies(const []),
    );

    // The phone sheet can be a native one with no Material behind it, and the
    // reaction chips need one.
    return Material(
      type: MaterialType.transparency,
      child: Container(
        decoration: BoxDecoration(
          color: theme.surfaceBackground,
          // Between it and the channel beside it.
          border: usesPersistentTabletSidebar(context)
              ? Border(left: BorderSide(color: theme.dividerColor))
              : null,
        ),
        // On its own in a phone's sheet, too.
        child: SafeArea(
          top: false,
          bottom: false,
          child: Column(
            children: [
              _ThreadHeader(theme: theme, onClose: widget.onClose),
              const Divider(height: 1),
              Expanded(
                child: Stack(
                  children: [
                    // The parent scrolls with the replies: a long one held in
                    // place above them pushed them off the screen.
                    Positioned.fill(
                      child: read.isEmpty
                          ? CustomScrollView(
                              // Another thread opened here starts at its top.
                              key: ValueKey<String>('no-reply:$parentId'),
                              slivers: [...above, state],
                            )
                          // The oldest reply first, and the page at the newest
                          // one. A short thread stands at the top all the same.
                          : Align(
                              alignment: Alignment.topCenter,
                              child: CustomScrollView(
                                key: ValueKey<String>(parentId),
                                controller: _scrollController,
                                reverse: true,
                                shrinkWrap: true,
                                slivers: [
                                  replies(read),
                                  if (_loadsOlderOf == parentId)
                                    const SliverToBoxAdapter(
                                      child: Padding(
                                        padding: EdgeInsets.all(Spacing.md),
                                        child: Center(
                                          child: AdaptiveProgressIndicator(),
                                        ),
                                      ),
                                    ),
                                  ...above.reversed,
                                ],
                              ),
                            ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: bottomInset,
                      child: ConduitChromeGradientFade.bottom(
                        contentHeight: (_composerHeight - Spacing.xl).clamp(
                          0.0,
                          double.infinity,
                        ),
                        fadeHeight: Spacing.md,
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: bottomInset,
                      child: RepaintBoundary(
                        child: MeasureSize(
                          onChange: (size) {
                            if (!mounted) return;
                            setState(() => _composerHeight = size.height);
                          },
                          child: SafeArea(
                            top: false,
                            left: false,
                            right: false,
                            minimum: const EdgeInsets.only(bottom: Spacing.sm),
                            child: ChannelReadOnlyGate(
                              accepts: accepts,
                              input: (onHasWords) => ProviderScope(
                                overrides: [
                                  ...accountComposerSpeech(ref),
                                  composerDraftContextProvider
                                      .overrideWithValue(
                                        channelDraftContext(
                                          ref.watch,
                                          channelId: widget.channelId,
                                          threadId: widget.parentMessage.id,
                                        ),
                                      ),
                                ],
                                child: ModernChatInput(
                                  onSendMessage: _sendReply,
                                  onPostDraft: _sendReply,
                                  onHasWords: onHasWords,
                                  placeholder: l10n.replyInputPlaceholder,
                                  overflowButtonBuilder: accepts == false
                                      ? noComposerOverflowButton
                                      : widget.overflowButtonBuilder,
                                  bottomPadding: 0,
                                  canSend: accepts != false,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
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

/// The private app replies of a thread and how to add or dismiss one.
class _AppReplyActions {
  const _AppReplyActions({
    required this.channelId,
    required this.parentId,
    required this.replies,
    required this.onReply,
    required this.onDismiss,
  });

  final String channelId;
  final String parentId;
  final List<AppChannelReplyEvent> replies;
  final ValueChanged<AppChannelReplyEvent> onReply;
  final ValueChanged<String> onDismiss;

  /// The app cards of [message], when an app posted it.
  Widget cardsOf(ChannelMessage message) => message.isAppMessage
      ? ChannelAppMessageCards(
          // Rows are reused by position; a button's state stays with its
          // message.
          key: ValueKey(message.id),
          message: message,
          channelId: channelId,
          parentId: parentId,
          onReply: onReply,
        )
      : const SizedBox.shrink();

  /// The private replies shown under [message].
  List<Widget> repliesTo(ChannelMessage message, {double avatarSize = 28}) => [
    for (final reply in replies)
      if (reply.messageId == message.id)
        ChannelPrivateAppReply(
          key: ValueKey<String>('thread-app-reply-${reply.key}'),
          event: reply,
          avatarSize: avatarSize,
          onDismiss: () => onDismiss(reply.key),
        ),
  ];
}

/// The avatar of a thread message's sender: a model, an app or a user.
Widget _senderAvatar(ApiService? api, ChannelMessage message, double size) {
  if (isModelMessage(message)) {
    return ModelAvatar(
      size: size,
      imageUrl: buildModelAvatarUrl(api, message.meta?['model_id'] as String?),
      label: messageDisplayName(message),
    );
  }
  final imageUrl = channelSenderPictureUrl(api, message);
  if (message.isAppMessage) {
    return ChannelAppAvatar(size: size, imageUrl: imageUrl);
  }
  return UserAvatar(
    size: size,
    imageUrl: imageUrl,
    fallbackText: message.userName,
  );
}

/// Header row with "Thread" title and a close button.
class _ThreadHeader extends StatelessWidget {
  const _ThreadHeader({required this.theme, required this.onClose});

  final ConduitThemeExtension theme;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(Spacing.md),
      child: Row(
        children: [
          Text(
            AppLocalizations.of(context)!.thread,
            style: AppTypography.titleMediumStyle.copyWith(
              color: theme.textPrimary,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          ConduitIconButton(
            icon: Icons.close,
            iconColor: theme.textSecondary,
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: onClose,
            isCompact: true,
          ),
        ],
      ),
    );
  }
}

/// Displays the parent (root) message at the top of the
/// thread panel.
class _ParentMessageTile extends StatelessWidget {
  const _ParentMessageTile({
    required this.message,
    this.api,
    required this.theme,
    required this.appReplies,
  });

  final ChannelMessage message;
  final ApiService? api;
  final ConduitThemeExtension theme;
  final _AppReplyActions appReplies;

  @override
  Widget build(BuildContext context) {
    final tile = Padding(
      padding: const EdgeInsets.all(Spacing.md),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _senderAvatar(api, message, 28),
          const SizedBox(width: Spacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ChannelSenderLine(message),
                const SizedBox(height: Spacing.xxs),
                ChannelMessageContent(
                  content: message.content,
                  stateScopeId: 'channel-thread-parent:${message.id}',
                ),
                ChannelMessageAttachments(files: message.data?['files']),
                appReplies.cardsOf(message),
              ],
            ),
          ),
        ],
      ),
    );
    final replies = appReplies.repliesTo(message);
    if (replies.isEmpty) return tile;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [tile, ...replies],
    );
  }
}

/// A thread's loading, error or empty state, below its parent.
class _ThreadStatus extends StatelessWidget {
  const _ThreadStatus({required this.child, this.bottomPadding = 0});

  final Widget child;
  final double bottomPadding;

  @override
  Widget build(BuildContext context) {
    return SliverFillRemaining(
      hasScrollBody: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(Spacing.lg, 0, Spacing.lg, bottomPadding),
        child: Center(child: child),
      ),
    );
  }
}

/// The thread's replies, as a sliver below its parent.
class _ThreadReplies extends StatelessWidget {
  const _ThreadReplies({
    required this.messages,
    required this.sends,
    required this.onRetry,
    required this.onDrop,
    this.api,
    required this.theme,
    required this.currentUserId,
    required this.onReactionTap,
    required this.appReplies,
    this.bottomPadding = 0,
  });

  final List<ChannelMessage> messages;

  /// Those of [messages] the server doesn't have, by id.
  final Map<String, ChannelSend> sends;
  final ValueChanged<ChannelSend> onRetry;
  final ValueChanged<ChannelSend> onDrop;
  final ApiService? api;
  final ConduitThemeExtension theme;
  final String? currentUserId;
  final void Function(ChannelMessage reply, String emoji) onReactionTap;
  final _AppReplyActions appReplies;
  final double bottomPadding;

  @override
  Widget build(BuildContext context) {
    if (messages.isEmpty) {
      return _ThreadStatus(
        bottomPadding: bottomPadding,
        child: Text(
          AppLocalizations.of(context)!.channelNoReplies,
          textAlign: TextAlign.center,
          style: AppTypography.bodyMediumStyle.copyWith(
            color: theme.textSecondary,
          ),
        ),
      );
    }
    // Rows are keyed by message, so what a row holds moves with it.
    final indexById = {
      for (final (index, message) in messages.indexed) message.id: index,
    };
    return SliverPadding(
      padding: EdgeInsets.fromLTRB(
        0,
        Spacing.sm,
        0,
        Spacing.sm + bottomPadding,
      ),
      sliver: SliverList.builder(
        itemCount: messages.length,
        findChildIndexCallback: (key) =>
            key is ValueKey<String> ? indexById[key.value] : null,
        itemBuilder: (context, index) {
          final message = messages[index];
          final send = sends[message.id];
          final content = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ChannelMessageContent(
                content: message.content,
                stateScopeId: 'channel-thread:${message.id}',
              ),
              ChannelMessageAttachments(files: message.data?['files']),
              appReplies.cardsOf(message),
            ],
          );
          final row = Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.md,
              vertical: Spacing.xs,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _senderAvatar(api, message, 24),
                const SizedBox(width: Spacing.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ChannelSenderLine(message),
                      const SizedBox(height: 2),
                      if (send != null)
                        UnsentMessage(
                          failed: send.failed,
                          onRetry: () => onRetry(send),
                          child: content,
                        )
                      else
                        content,
                      if (message.reactions.isNotEmpty)
                        ChannelMessageReactions(
                          reactions: message.reactions,
                          currentUserId: currentUserId,
                          onReactionTap: (emoji) =>
                              onReactionTap(message, emoji),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          );
          final replies = appReplies.repliesTo(message, avatarSize: 24);
          return KeyedSubtree(
            key: ValueKey<String>(message.id),
            child: StillListRow(
              id: message.id,
              child: send != null
                  ? ConduitContextMenu(
                      actions: unsentMessageActions(
                        AppLocalizations.of(context)!,
                        failed: send.failed,
                        text: stripMentions(send.message.content),
                        onRetry: () => onRetry(send),
                        onDrop: () => onDrop(send),
                      ),
                      child: row,
                    )
                  : replies.isEmpty
                  ? row
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [row, ...replies],
                    ),
            ),
          );
        },
      ),
    );
  }
}
