import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/unlisted_chat.dart';

/// What a sub-agent report's Thread opens: the sub-agent's own chat
/// ([isUnlistedChat]), read from Open WebUI as any chat is opened, and
/// never stored.
Conversation subAgentChatToOpen(String chatId, {required String title}) =>
    _openWebUiChat(chatId, title);

/// Where back goes from [active] when it is an unlisted chat: the chat it
/// was started from, as [listed] holds it, or by its id when it is not
/// listed. Null for any other chat, and for one that names no parent.
Conversation? unlistedChatParentToOpen(
  Conversation? active,
  Iterable<Conversation> listed,
) {
  final parentId = unlistedChatParentId(active);
  if (parentId == null) return null;
  for (final conversation in listed) {
    if (conversation.id == parentId) return conversation;
  }
  return _openWebUiChat(parentId, '');
}

Conversation _openWebUiChat(String id, String title) {
  final at = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  return annotateConversationStorage(
    Conversation(id: id, title: title, createdAt: at, updatedAt: at),
    ChatStorageKind.openWebUi,
  );
}
