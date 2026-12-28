import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';

import '../../channels/providers/channel_providers.dart';
import '../../hermes/providers/hermes_providers.dart';
import '../../hermes/providers/hermes_sessions_on_screen.dart';
import '../../librechat/providers/librechat_providers.dart';
import '../models/app_notification.dart';
import '../models/notification_scope.dart';

part 'active_view_tracker.g.dart';

/// The chat / channel the user is currently looking at, and the account and
/// Hermes connection it belongs to.
///
/// The selected conversation and channel ([activeConversationProvider],
/// [activeChannelProvider]), each only while a page shows it on screen, as
/// pages report it ([shownChatsProvider], [hermesSessionsOnScreen],
/// [shownChannelsProvider], [shownTemporaryChatsProvider]): visible, with the
/// app in front and nothing over it. A selection left under another page
/// (Settings, a pushed route) is off screen, and its alerts show (#1814). A
/// sheet or dialog over the page leaves it shown. This is the source of truth
/// for notification foreground-suppression; the same reports decide which
/// chats' notifications are cleared.
class ActiveView {
  const ActiveView({
    this.chatId,
    this.channelId,
    this.openWebUiAccountId,
    this.hermesConnectionId,
    this.hermesSessionId,
    this.libreChatAccountId,
  });

  /// The open conversation's id.
  final String? chatId;

  /// The open channel's id.
  final String? channelId;

  /// The active Open WebUI account, whose chats and channels are the ones on
  /// screen.
  final String? openWebUiAccountId;

  /// The Hermes connection in use.
  final String? hermesConnectionId;

  /// The Hermes session read in the open conversation: its own, or the one a
  /// temporary chat asks in.
  final String? hermesSessionId;

  /// The LibreChat account in use, when the open conversation is its chat
  /// and shows on screen.
  final String? libreChatAccountId;

  bool isViewingChat(String id) => chatId != null && chatId == id;

  bool isViewingChannel(String id) => channelId != null && channelId == id;

  /// Whether [notification] points at what is on screen right now: the same
  /// chat, channel or Hermes session, in the same account or connection. A
  /// reply in another account's chat with the same id is not.
  bool isViewing(AppNotification notification) {
    final kind = notification.kind;
    // A chat waiting for an answer is on screen as its replies are.
    final isReply =
        kind == NotificationKind.chatCompletion ||
        kind == NotificationKind.replyFailed ||
        kind == NotificationKind.chatWaiting;
    switch (NotificationScope.tryParse(notification.scope)) {
      case OpenWebUiNotificationScope(:final accountId):
        if (openWebUiAccountId != accountId) return false;
        if (isReply) return isViewingChat(notification.sourceId);
        if (kind == NotificationKind.channelMessage) {
          return isViewingChannel(notification.sourceId);
        }
        return false;
      case HermesNotificationScope(:final connectionId):
        if (hermesConnectionId != connectionId || !isReply) return false;
        return hermesSessionId != null &&
            hermesSessionId == notification.sourceId;
      case DirectNotificationScope():
        return isReply && isViewingChat(notification.sourceId);
      case LibreChatNotificationScope(:final accountId):
        return libreChatAccountId == accountId &&
            isReply &&
            isViewingChat(notification.sourceId);
      case null:
        return false;
    }
  }
}

@Riverpod(keepAlive: true)
ActiveView activeView(Ref ref) {
  final conversation = ref.watch(activeConversationProvider);
  final channel = ref.watch(activeChannelProvider);
  final shownChat = conversation != null && _chatShown(ref, conversation);
  final session =
      _hermesSessionId(conversation) ??
      ref.watch(openTemporaryChatHermesSessionProvider)?.sessionId;
  return ActiveView(
    chatId: shownChat ? conversation.id : null,
    channelId:
        channel != null &&
            ref.watch(shownChannelsProvider).containsValue(channel.id)
        ? channel.id
        : null,
    openWebUiAccountId: ref.watch(settledActiveAccountIdProvider),
    hermesConnectionId: ref.watch(hermesActiveConnectionIdProvider),
    hermesSessionId:
        session != null &&
            hermesSessionsOnScreen(ref.watch).contains(session)
        ? session
        : null,
    libreChatAccountId: shownChat && isLibreChatConversation(conversation)
        ? ref.watch(activeLibreChatAccountProvider)?.id
        : null,
  );
}

/// Whether a page shows [conversation] on screen now.
bool _chatShown(Ref ref, Conversation conversation) =>
    isTemporaryChat(conversation.id)
    ? ref.watch(shownTemporaryChatsProvider).containsValue(conversation.id)
    : ref
          .watch(shownChatsProvider)
          .containsValue(conversationScopedId(conversation));

String? _hermesSessionId(Conversation? conversation) {
  final metadata = conversation?.metadata;
  if (metadata == null || metadata['backend'] != 'hermes') return null;
  final sessionId = metadata['hermesSessionId'];
  return sessionId is String && sessionId.isNotEmpty ? sessionId : null;
}
