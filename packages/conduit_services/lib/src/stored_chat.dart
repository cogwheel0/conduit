import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageIdentity, ChatStorageKind;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show accountStoreForRead;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show loadConversationProvider;
import 'package:riverpod/riverpod.dart';

import 'settled.dart';

/// Chat [chatId] as the core loads it, once the account's store is open to
/// the sign-in that just ended ([accountStoreForRead]).
Future<Conversation> readStoredChat(
  ProviderContainer container,
  String chatId,
) async {
  if (ChatStorageIdentity.parse(chatId).storage !=
      ChatStorageKind.directLocal) {
    await accountStoreForRead(container);
  }
  return readSettled(container, loadConversationProvider(chatId).future);
}
