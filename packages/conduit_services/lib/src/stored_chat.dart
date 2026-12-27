import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageIdentity, ChatStorageKind;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show accountStoreForRead;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show loadConversationOnce, loadConversationProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:riverpod/riverpod.dart';

import 'settled.dart';

/// Chat [chatId] as the core loads it, once the account's store is open to
/// the sign-in that just ended ([accountStoreForRead]). One that isn't kept
/// there doesn't wait for it: a chat of this device's, or any while LibreChat
/// has the chats. [once], a failure is answered at once, not tried again.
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
  return once
      ? loadConversationOnce(container, chatId)
      : readSettled(container, loadConversationProvider(chatId).future);
}
