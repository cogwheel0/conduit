import ConduitProtocol
import Foundation

// The core's sidebar section rule
// (packages/conduit_core/lib/features/navigation/models/sidebar_sections.dart),
// redrawn over the protocol's types. Both run the shared cases in
// packages/conduit_core/test/fixtures/sidebar_sections.json: change the
// three together.

/// A folder in the sidebar's tree, with its subfolders and the listed chats
/// filed in it.
public struct SidebarFolderNode: Equatable, Sendable {
  public let folder: FolderSummary
  public let children: [SidebarFolderNode]
  public let chats: [ChatSummary]
}

/// The listed chats sorted into the sidebar's sections.
public struct SidebarChatSections: Equatable, Sendable {
  public let pinned: [ChatSummary]
  /// The top-level folders.
  public let folders: [SidebarFolderNode]
  public let recent: [ChatSummary]
  public let archived: [ChatSummary]
}

/// Sorts `chats`, in their listed order, into the sidebar's sections, as
/// the core's `sidebarChatSections` does: a pinned chat goes to Pinned
/// whatever else it is, and also to its folder when it is filed in a listed
/// one and not archived (Open WebUI 0.14.1); otherwise an archived one to
/// Archived, one filed in a listed folder to that folder while folders are
/// on, and the rest (a folder not listed, or folders off, included) to
/// Recent. Folders nest by
/// `parentId` and sort A to Z ignoring case, keeping the list's order on a
/// tie; a folder whose parents lead into a loop is top level, so no chat is
/// out of reach, and a folder id listed twice is its first copy.
public func sidebarChatSections(
  chats: [ChatSummary],
  folders: [FolderSummary],
  foldersEnabled: Bool
) -> SidebarChatSections {
  var known: Set<String> = []
  for folder in folders { known.insert(folder.id) }

  var pinned: [ChatSummary] = []
  var recent: [ChatSummary] = []
  var archived: [ChatSummary] = []
  var filed: [String: [ChatSummary]] = [:]
  for chat in chats {
    let folderId = chat.folderId.flatMap {
      foldersEnabled && !chat.archived && !$0.isEmpty && known.contains($0) ? $0 : nil
    }
    if let folderId { filed[folderId, default: []].append(chat) }
    if chat.pinned {
      pinned.append(chat)
    } else if chat.archived {
      archived.append(chat)
    } else if folderId == nil {
      recent.append(chat)
    }
  }
  return SidebarChatSections(
    pinned: pinned,
    folders: foldersEnabled ? folderTree(folders, known: known, filed: filed) : [],
    recent: recent,
    archived: archived
  )
}

private func folderTree(
  _ folders: [FolderSummary],
  known: Set<String>,
  filed: [String: [ChatSummary]]
) -> [SidebarFolderNode] {
  var byID: [String: FolderSummary] = [:]
  var firsts: [FolderSummary] = []
  for folder in folders where byID[folder.id] == nil {
    byID[folder.id] = folder
    firsts.append(folder)
  }
  // Whether following `parent`'s parents from `id` comes back around.
  func loops(_ id: String, _ parent: String) -> Bool {
    var seen: Set<String> = [id]
    var cursor: String? = parent
    while let current = cursor {
      if !seen.insert(current).inserted { return true }
      cursor = byID[current]?.parentId.flatMap { byID[$0] == nil ? nil : $0 }
    }
    return false
  }
  var children: [String?: [(offset: Int, folder: FolderSummary)]] = [:]
  for (offset, folder) in firsts.enumerated() {
    let parent = folder.parentId.flatMap {
      !$0.isEmpty && known.contains($0) && !loops(folder.id, $0) ? $0 : nil
    }
    children[parent, default: []].append((offset, folder))
  }
  // As Dart's `toLowerCase().compareTo`: by UTF-16 code unit, then the
  // list's order.
  for (parent, siblings) in children {
    children[parent] = siblings.sorted { a, b in
      let left = a.folder.name.lowercased().utf16
      let right = b.folder.name.lowercased().utf16
      if left.elementsEqual(right) { return a.offset < b.offset }
      return left.lexicographicallyPrecedes(right)
    }
  }
  func branch(_ parent: String?) -> [SidebarFolderNode] {
    (children[parent] ?? []).map { entry in
      SidebarFolderNode(
        folder: entry.folder,
        children: branch(entry.folder.id),
        chats: filed[entry.folder.id] ?? []
      )
    }
  }
  return branch(nil)
}
