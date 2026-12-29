import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageIdentity, ChatStorageKind;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show SharedChatRefusal, sharedChatRefusal, takesRepliesOf;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show accountStoreForRead;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        apiServiceProvider,
        loadConversationOnce,
        loadConversationProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/services/conversation_parsing.dart'
    show parseFullConversationModel;
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';
import 'settled.dart';

/// The share addresses of the chats read that took the account's replies.
final _tookReplies =
    Expando<Map<String, ({AccountScope account, String shareId})>>();

/// The share address of chat [chatId], if it is another person's that took the
/// replies of the account in charge as it was read last.
String? _shareIdOfReplied(ProviderContainer container, String chatId) {
  final was = _tookReplies[container]?[chatId];
  return was != null && was.account.isCurrent ? was.shareId : null;
}

/// Whether [error] is the server's word that chat [chatId], which took the
/// account's replies as it was read last, isn't there for it any more.
bool repliesEnded(ProviderContainer container, String chatId, Object error) =>
    error is DioException &&
    sharedChatRefusal(error) == SharedChatRefusal.unavailable &&
    _shareIdOfReplied(container, chatId) != null;

/// Chat [chatId] as the core loads it, once the account's store is open to
/// the sign-in that just ended ([accountStoreForRead]). One that isn't kept
/// there doesn't wait for it: a chat of this device's, or any while LibreChat
/// has the chats. [once], a failure is answered at once, not tried again.
///
/// Open WebUI has no chat under its id for who isn't its owner once it takes no
/// replies any more, but still shows it at its share address, to be read: then it
/// is that one.
Future<Conversation> readStoredChat(
  ProviderContainer container,
  String chatId, {
  bool once = false,
}) async {
  final ChatStorageIdentity(:rawId, :storage) = ChatStorageIdentity.parse(
    chatId,
  );
  // A window names a chat by its bare id, which has no storage.
  if (storage != ChatStorageKind.directLocal &&
      !rawId.startsWith('direct-local:') &&
      container.read(primaryAccountKindProvider) ==
          PrimaryAccountKind.openWebUi) {
    await accountStoreForRead(container);
  }
  final account = AccountScope.capture(container);
  try {
    final chat = await (once
        ? loadConversationOnce(container, chatId)
        : readSettled(container, loadConversationProvider(chatId).future));
    final shareId = chat.shareId;
    if (shareId != null &&
        shareId.isNotEmpty &&
        account.isCurrent &&
        takesRepliesOf(chat, container.read(currentUserProvider2)?.id)) {
      (_tookReplies[container] ??= {})[chatId] = (
        account: account,
        shareId: shareId,
      );
    }
    return chat;
  } on DioException catch (error) {
    final api = container.read(apiServiceProvider);
    if (api == null || !repliesEnded(container, chatId, error)) rethrow;
    final shared = await api.getSharedChatRaw(
      _shareIdOfReplied(container, chatId)!,
    );
    return parseFullConversationModel(shared).copyWith(id: chatId);
  }
}
