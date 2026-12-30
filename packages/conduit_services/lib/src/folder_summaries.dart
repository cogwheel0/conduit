import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/folder_icons.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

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
  canWrite: folder.canWrite && !folderIsBeingMade(folder),
  // A curated icon, or any shortcode Open WebUI knows (one chosen on the
  // web, such as `fire`).
  icon: folderIconEmoji(folder.meta?['icon']?.toString()),
);

/// [chats] as `chats.folder` lists the folder [folderId]: each in it (the
/// server's shared-chats route does not always name the folder), as
/// [summarize] lists it with the account's other chats.
List<ChatSummary> folderChatSummaries(
  Iterable<Conversation> chats, {
  required String folderId,
  required ChatSummary Function(Conversation chat) summarize,
}) => <ChatSummary>[
  for (final chat in chats)
    summarize(chat.folderId == null ? chat.copyWith(folderId: folderId) : chat),
];
