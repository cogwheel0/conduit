import 'package:collection/collection.dart' show mergeSort;
import 'package:meta/meta.dart';

import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/utils/recency_sections.dart';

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
/// A pinned chat goes to Pinned whatever else it is, archived included,
/// and is also listed in its folder when it is filed in one of [folders]
/// and not archived, as Open WebUI's sidebar lists it from 0.14.1.
/// Otherwise an archived chat goes to Archived, a chat filed in one of
/// [folders] goes to that folder, and the rest go to Recent: a chat whose
/// folder is not in [folders] falls back there rather than disappear.
///
/// Folders nest by `parentId`; one whose parent is empty or not in [folders]
/// is top level, and so is one whose parents lead into a loop, so no chat is
/// out of reach. A folder id listed twice is its first copy. Siblings sort A
/// to Z ignoring case, keeping the list's order on a tie.
///
/// With [foldersEnabled] off there is no tree, and a chat filed in one of
/// [folders] goes to Recent like any other.
SidebarChatSections sidebarChatSections({
  required List<Conversation> chats,
  required List<Folder> folders,
  required bool foldersEnabled,
}) {
  final foldersById = <String, Folder>{};
  for (final folder in folders) {
    foldersById.putIfAbsent(folder.id, () => folder);
  }

  final pinned = <Conversation>[];
  final recent = <Conversation>[];
  final archived = <Conversation>[];
  final chatsByFolderId = <String, List<Conversation>>{};
  for (final chat in chats) {
    final folderId = chat.folderId;
    final filed =
        foldersEnabled &&
        !chat.archived &&
        folderId != null &&
        folderId.isNotEmpty &&
        foldersById.containsKey(folderId);
    if (filed) {
      chatsByFolderId.putIfAbsent(folderId, () => <Conversation>[]).add(chat);
    }
    if (chat.pinned) {
      pinned.add(chat);
    } else if (chat.archived) {
      archived.add(chat);
    } else if (!filed) {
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

/// An open folder's rows in the sidebar. A chat has its Pinned row when
/// pinned and one row in the folder the list files it in, so a chat the
/// list holds ([listed], every listed chat by id) is drawn here only when
/// the list files it here, and never when archived.
///
/// [answered] is the folder's own read (null until it comes): its chats in
/// its order, as the list has them, then the chats the list files here
/// ([filed], from [sidebarChatSections]) that it lacks. Until it answers,
/// or when it answers none, [filed], then a stand-in ([standIn]) for each
/// id of the folder's own list ([folderChatIds]; none in a search, which
/// lists matches only) that the list holds nowhere.
List<Conversation> sidebarFolderRows({
  required String folderId,
  required List<Conversation> filed,
  required List<Conversation>? answered,
  required Map<String, Conversation> listed,
  List<String> folderChatIds = const [],
  required Conversation Function(String id) standIn,
}) {
  final seen = <String>{};
  if (answered != null && answered.isNotEmpty) {
    return [
      for (final chat in answered)
        if (listed[chat.id] ?? chat case final shown
            when !shown.archived &&
                (!listed.containsKey(chat.id) || shown.folderId == folderId) &&
                seen.add(chat.id))
          shown,
      for (final chat in filed)
        if (seen.add(chat.id)) chat,
    ];
  }
  return [
    for (final chat in filed)
      if (seen.add(chat.id)) chat,
    for (final id in folderChatIds)
      if (!listed.containsKey(id) && seen.add(id)) standIn(id),
  ];
}

/// [recent] ([SidebarChatSections.recent]) split into date sections, as Open
/// WebUI's sidebar dates its chats: Today, Yesterday, Previous 7 Days,
/// Previous 30 Days, then each earlier calendar month, newest first, leaving
/// out sections without chats ([groupByRecency]).
///
/// A chat is dated by its [Conversation.updatedAt], the time the list is
/// sorted by, so on a sorted list each section is one unbroken run of it. A
/// list out of that order still shows each section once, its chats in the
/// list's order.
List<RecencyGroup<Conversation>> sidebarDateSections(
  List<Conversation> recent, {
  required DateTime now,
}) => groupByRecency(recent, timestampOf: (chat) => chat.updatedAt, now: now);

List<SidebarFolderNode> _folderTree(
  List<Folder> folders,
  Map<String, Folder> foldersById,
  Map<String, List<Conversation>> chatsByFolderId,
) {
  // Whether following [parentId]'s parents from [id] comes back around.
  bool loops(String id, String parentId) {
    final seen = <String>{id};
    String? cursor = parentId;
    while (cursor != null) {
      if (!seen.add(cursor)) return true;
      final next = foldersById[cursor]?.parentId;
      cursor = next != null && foldersById.containsKey(next) ? next : null;
    }
    return false;
  }

  final childrenByParentId = <String?, List<Folder>>{};
  // An id is placed once, as its first copy, however it was listed again
  // (another object of that id, or the same object twice).
  final placed = <String>{};
  for (final listed in folders) {
    if (!placed.add(listed.id)) continue;
    final folder = foldersById[listed.id]!;
    final parentId = folder.parentId;
    final knownParentId =
        parentId != null &&
            parentId.isNotEmpty &&
            foldersById.containsKey(parentId) &&
            !loops(folder.id, parentId)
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

  List<SidebarFolderNode> branch(String? parentId) => [
    for (final folder in childrenByParentId[parentId] ?? const <Folder>[])
      SidebarFolderNode(
        folder: folder,
        children: branch(folder.id),
        chats: chatsByFolderId[folder.id] ?? const <Conversation>[],
      ),
  ];
  return branch(null);
}
