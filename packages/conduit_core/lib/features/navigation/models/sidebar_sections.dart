import 'package:collection/collection.dart' show mergeSort;
import 'package:meta/meta.dart';

import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';

/// A folder in the sidebar's tree, with its subfolders and the listed chats
/// filed in it.
@immutable
final class SidebarFolderNode {
  const SidebarFolderNode({
    required this.folder,
    required this.children,
    required this.chats,
  });

  final Folder folder;
  final List<SidebarFolderNode> children;
  final List<Conversation> chats;
}

/// The listed chats sorted into the sidebar's sections.
@immutable
final class SidebarChatSections {
  const SidebarChatSections({
    required this.pinned,
    required this.folders,
    required this.recent,
    required this.archived,
  });

  final List<Conversation> pinned;

  /// The top-level folders.
  final List<SidebarFolderNode> folders;
  final List<Conversation> recent;
  final List<Conversation> archived;
}

/// Sorts [chats], in their listed order, into the sidebar's sections.
///
/// A pinned chat goes to Pinned whatever else it is, archived included.
/// Otherwise an archived chat goes to Archived, a chat filed in one of
/// [folders] goes to that folder, and the rest go to Recent: a chat whose
/// folder is not in [folders] falls back there rather than disappear.
///
/// Folders nest by `parentId`; one whose parent is empty or not in [folders]
/// is top level. Siblings sort A to Z ignoring case, keeping the list's order
/// on a tie. Folders whose parents loop back on themselves are never reached
/// from the top level, so they and their chats are left out.
///
/// With [foldersEnabled] off there is no tree, but a chat filed in one of
/// [folders] still stays out of Recent; the caller passes no folders when
/// there are none to show.
SidebarChatSections sidebarChatSections({
  required List<Conversation> chats,
  required List<Folder> folders,
  required bool foldersEnabled,
}) {
  final foldersById = <String, Folder>{
    for (final folder in folders) folder.id: folder,
  };

  final pinned = <Conversation>[];
  final recent = <Conversation>[];
  final archived = <Conversation>[];
  final chatsByFolderId = <String, List<Conversation>>{};
  for (final chat in chats) {
    final folderId = chat.folderId;
    if (chat.pinned) {
      pinned.add(chat);
    } else if (chat.archived) {
      archived.add(chat);
    } else if (folderId != null &&
        folderId.isNotEmpty &&
        foldersById.containsKey(folderId)) {
      chatsByFolderId.putIfAbsent(folderId, () => <Conversation>[]).add(chat);
    } else {
      recent.add(chat);
    }
  }

  return SidebarChatSections(
    pinned: pinned,
    folders: foldersEnabled
        ? _folderTree(folders, foldersById, chatsByFolderId)
        : const <SidebarFolderNode>[],
    recent: recent,
    archived: archived,
  );
}

List<SidebarFolderNode> _folderTree(
  List<Folder> folders,
  Map<String, Folder> foldersById,
  Map<String, List<Conversation>> chatsByFolderId,
) {
  final childrenByParentId = <String?, List<Folder>>{};
  for (final folder in folders) {
    final parentId = folder.parentId;
    final knownParentId =
        parentId != null &&
            parentId.isNotEmpty &&
            foldersById.containsKey(parentId)
        ? parentId
        : null;
    childrenByParentId.putIfAbsent(knownParentId, () => <Folder>[]).add(folder);
  }
  for (final siblings in childrenByParentId.values) {
    mergeSort(
      siblings,
      compare: (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    );
  }

  // Only a folder id listed twice can lead back into its own branch.
  List<SidebarFolderNode> branch(String? parentId, Set<String> visited) => [
    for (final folder in childrenByParentId[parentId] ?? const <Folder>[])
      if (!visited.contains(folder.id))
        SidebarFolderNode(
          folder: folder,
          children: branch(folder.id, {...visited, folder.id}),
          chats: chatsByFolderId[folder.id] ?? const <Conversation>[],
        ),
  ];
  return branch(null, const <String>{});
}
