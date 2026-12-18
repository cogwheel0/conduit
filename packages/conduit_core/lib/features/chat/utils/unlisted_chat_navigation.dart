import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/utils/server_written_messages.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/unlisted_chat.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show chatStorageKindOf;

/// What a sub-agent report's Thread opens: the sub-agent's own chat
/// ([isUnlistedChat]), read from Open WebUI as any chat is opened, and
/// never stored.
Conversation subAgentChatToOpen(String chatId, {required String title}) =>
    _openWebUiChat(chatId, title);

/// The chat a report's Thread in [shown] opens, when a page hands back
/// [chatId] alone: the Open WebUI chat the report names, in the store and
/// account of the chat it sits in, as the Flutter page's Thread opens it.
/// Null when no report in [shown] names it.
Conversation? threadChatNamedIn(Conversation? shown, String chatId) {
  for (final message in shown?.messages ?? const []) {
    for (final row
        in serverWrittenRows(message) ?? const <ServerWrittenRow>[]) {
      if (row.chatId == chatId) {
        return subAgentChatToOpen(chatId, title: row.title);
      }
    }
  }
  return null;
}

/// Where back goes from [active] when it is an unlisted chat: the Open WebUI
/// chat it was started from, as [listed] holds it, or by its id when it is
/// not listed. Another store's chat under the same raw id is not it. Null
/// for any other chat, and for one that names no parent.
Conversation? unlistedChatParentToOpen(
  Conversation? active,
  Iterable<Conversation> listed,
) {
  final parentId = unlistedChatParentId(active);
  if (parentId == null) return null;
  for (final conversation in listed) {
    // No store mark: an Open WebUI row from before the marks.
    final storage = chatStorageKindOf(conversation);
    if (conversation.id == parentId &&
        (storage == null || storage == ChatStorageKind.openWebUi)) {
      return conversation;
    }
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
