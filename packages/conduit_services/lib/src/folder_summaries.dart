import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/folder_icons.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

import 'chats_service.dart' show chatSummaryOf;

/// [folder] as the sidebar shows it, with whose it is when it is another
/// user's folder shared with this account (issue #710), and whether chats
/// may be put in it ([Folder.canWrite]).
FolderSummary folderSummaryOf(Folder folder) => FolderSummary(
  id: folder.id,
  name: folder.name,
  parentId: folder.parentId,
  expanded: folder.isExpanded,
  shared: folder.shared,
  ownerName: folder.shared ? folder.ownerName : null,
  canWrite: folder.canWrite,
  // A curated icon, or any shortcode Open WebUI knows (one chosen on the
  // web, such as `fire`).
  icon: folderIconEmoji(folder.meta?['icon']?.toString()),
);

/// [chats] as `chats.folder` lists the folder [folderId]: each in it (the
/// server's shared-chats route does not always name the folder) and, when
/// it is another user's, read-only.
List<ChatSummary> folderChatSummaries(
  Iterable<Conversation> chats, {
  required String folderId,
  required String? currentUserId,
  ChatMenuAbilities Function(Conversation chat)? menu,
}) => <ChatSummary>[
  for (final chat in chats)
    chatSummaryOf(
      chat.folderId == null ? chat.copyWith(folderId: folderId) : chat,
      currentUserId: currentUserId,
      menu: menu?.call(chat) ?? const ChatMenuAbilities(),
    ),
];
