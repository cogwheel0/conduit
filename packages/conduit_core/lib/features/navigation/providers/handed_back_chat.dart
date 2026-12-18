import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/chat/utils/unlisted_chat_navigation.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/features/navigation/providers/sidebar_availability_provider.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// The chat a native screen hands back as [chatId], an id as `chats.list`
/// gives it, to open as the sidebar's Chats list opens one, or to share
/// when [sharing]; null when it cannot open here.
///
/// One in the list loaded so far answers at once ([handedBackChat]). Any
/// other (past the loaded page, in a folder, another user's in a shared
/// folder) answers as the sidebar would hold it: from the row stored here,
/// else as its account's chat, with nothing read in full. An open reads it
/// in full once ([loadConversationProvider]: the copy here, else the
/// account's server), and fails, saying so, for a chat deleted since or
/// another account's. Sharing reads nothing after, so a chat not stored here
/// is read in full first, and null if it cannot be. An on-device chat has no
/// server: not stored here, it does not open.
FutureOr<Conversation?> resolveHandedBackChat(
  dynamic ref,
  String chatId, {
  bool sharing = false,
}) {
  final availability =
      ref.read(sidebarTabAvailabilityProvider) as SidebarTabAvailability;
  if (!isSidebarTabVisible(SidebarTabId.chats, availability)) return null;
  final loaded =
      ref.read(conversationsProvider) as AsyncValue<List<Conversation>>;
  return handedBackChat(
        chatId,
        listed: loaded.value ?? const <Conversation>[],
        availability: availability,
      ) ??
      _unlistedChat(ref, chatId, availability, sharing: sharing);
}

/// A chat a native page hands back to open by its id: one the chat on
/// screen names (a report's Thread, or the chat it was started from) opens
/// in that chat's store and account ([chatNamedBy]), never in the one the
/// sidebar's lookup would choose; any other as [resolveHandedBackChat] finds
/// it.
FutureOr<Conversation?> resolveNativeHandedChat(dynamic ref, String chatId) =>
    chatNamedBy(
      ref.read(activeConversationProvider) as Conversation?,
      chatId,
      (ref.read(
            conversationsProvider,
          ) as AsyncValue<List<Conversation>>).value ??
          const <Conversation>[],
    ) ??
    resolveHandedBackChat(ref, chatId);

Future<Conversation?> _unlistedChat(
  dynamic ref,
  String chatId,
  SidebarTabAvailability availability, {
  required bool sharing,
}) async {
  try {
    final repository =
        ref.read(chatDatabaseRepositoryProvider) as ChatDatabaseRepository;
    final location = await repository.resolveChat(chatId);
    final entry = await location?.database.chatsDao.getChatMeta(chatId);
    // Deleted here, even while this looked: its server copy, still there
    // until the delete is sent, is not to be opened again. For a chat still
    // stored, only the store it was found in counts; with no stored row
    // left, every store does.
    if (await repository.isDeletedHere(
      chatId,
      within: entry == null ? null : location,
    )) {
      return null;
    }
    if (location != null && entry != null) {
      // As the list maps its rows.
      return withChatStorageProvenance(
        conversationFromListEntry(entry),
        location.storage,
      );
    }
    final ChatStorageKind? server = chatId.startsWith('direct-local:')
        ? null
        : ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
        ? ChatStorageKind.libreChat
        : availability.hasOpenWebUi
        ? ChatStorageKind.openWebUi
        : null;
    if (server == null) return null;
    final now = DateTime.now();
    final chat = withChatStorageProvenance(
      Conversation(id: chatId, title: '', createdAt: now, updatedAt: now),
      server,
    );
    if (!sharing) return chat;
    return await (ref.read(
      loadConversationProvider(conversationScopedId(chat)).future,
    ) as Future<Conversation>);
  } on Object catch (error, stackTrace) {
    // Stored twice over, deleted since, another account's, or out of reach.
    DebugLogger.error(
      'lookup-failed',
      scope: 'navigation/handed-back-chat',
      error: error,
      stackTrace: stackTrace,
    );
    return null;
  }
}
