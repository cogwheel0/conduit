import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/features/navigation/providers/sidebar_availability_provider.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// The chat a native screen hands back as [chatId], an id as `chats.list`
/// gives it, to open as the sidebar's Chats list opens one; null when it
/// cannot open here.
///
/// One in the list loaded so far answers at once ([handedBackChat]). Any
/// other (past the loaded page, in a folder, another user's in a shared
/// folder) is read as an open reads it ([loadConversationProvider]): this
/// device's copy first, else from its account's server. An on-device chat
/// has no server, and one stored under another account is not this
/// account's to read, so neither opens unless stored here.
FutureOr<Conversation?> resolveHandedBackChat(dynamic ref, String chatId) {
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
      _loadHandedBackChat(ref, chatId);
}

Future<Conversation?> _loadHandedBackChat(dynamic ref, String chatId) async {
  try {
    return await (ref.read(loadConversationProvider(chatId).future)
        as Future<Conversation>);
  } on Object catch (error, stackTrace) {
    // Deleted since it was listed, another account's, or out of reach.
    DebugLogger.error(
      'load-failed',
      scope: 'navigation/handed-back-chat',
      error: error,
      stackTrace: stackTrace,
    );
    return null;
  }
}
