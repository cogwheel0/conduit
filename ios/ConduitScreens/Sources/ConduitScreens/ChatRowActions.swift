import ConduitProtocol
import Foundation

/// What a chat's row offers, in the order of the sidebar's menu
/// (`buildConversationActionsWithFolders` in
/// lib/shared/utils/conversation_context_menu.dart).
public enum ChatRowAction: Hashable, Sendable {
  case pin, unpin, archive, unarchive, share, rename, generateTitle, markUnread, duplicate, move
  case delete
}

/// A row's two swipes: archive (or unarchive) from the leading edge, delete
/// from the trailing one, each only where the menu offers it.
public struct ChatRowSwipes: Equatable, Sendable {
  public let leading: ChatRowAction?
  public let trailing: ChatRowAction?
}

/// The menu of `chat`'s row. What depends on the backend comes from
/// `ChatSummary.menu`, the core's `chatMenuAvailability`; another user's chat
/// in a shared folder has none, as the server refuses every change to it.
/// Mark as Unread shows on a chat already read that Flutter does not show,
/// and not in search results, as the sidebar offers it.
public func chatRowActions(
  _ chat: ChatSummary,
  shown: Bool = false,
  searching: Bool = false
) -> [ChatRowAction] {
  guard !chat.readOnly else { return [] }
  var actions: [ChatRowAction] = [
    chat.pinned ? .unpin : .pin,
    chat.archived ? .unarchive : .archive,
  ]
  if chat.menu.share { actions.append(.share) }
  actions.append(.rename)
  if chat.menu.generateTitle { actions.append(.generateTitle) }
  if chat.menu.markUnread, !chat.unread, !shown, !searching { actions.append(.markUnread) }
  if chat.menu.duplicate { actions.append(.duplicate) }
  if chat.menu.move { actions.append(.move) }
  actions.append(.delete)
  return actions
}

/// The swipes `actions` allow.
public func chatRowSwipes(_ actions: [ChatRowAction]) -> ChatRowSwipes {
  ChatRowSwipes(
    leading: actions.first { $0 == .archive || $0 == .unarchive },
    trailing: actions.contains(.delete) ? .delete : nil)
}

/// What a folder's row offers, in the order of the sidebar's folder menu
/// (`_buildFolderActions` in lib/features/navigation/widgets/chats_drawer.dart).
public enum FolderRowAction: Hashable, Sendable {
  case newFolder, rename, move, delete
}

/// The menu of `folder`'s row, among the account's `folders`. Rename, Move
/// and Delete are the owner's: the server refuses them on another user's
/// folder, which takes a subfolder only with a write grant
/// (`FolderSummary.canWrite`). Move shows only where there is somewhere to go.
public func folderRowActions(_ folder: FolderSummary, in folders: [FolderSummary]) -> [FolderRowAction] {
  if folder.shared { return folder.canWrite ? [.newFolder] : [] }
  var actions: [FolderRowAction] = [.newFolder, .rename]
  if folderIsNested(folder) || !folderMoveTargets(folder, in: folders).isEmpty { actions.append(.move) }
  actions.append(.delete)
  return actions
}

/// Whether `folder` is inside another: the host names the top level with no
/// parent or an empty one.
public func folderIsNested(_ folder: FolderSummary) -> Bool {
  !(folder.parentId ?? "").isEmpty
}

/// Where `folder` can move, in tree order, A–Z at each level: the account's
/// own folders but the one it is in now, never itself or a folder under it.
/// The top level, where it is not there already, is offered beside these.
public func folderMoveTargets(
  _ folder: FolderSummary, in folders: [FolderSummary]
) -> [ArchivedChatsModel.FolderTarget] {
  let parents = Dictionary(folders.map { ($0.id, $0.parentId) }, uniquingKeysWith: { first, _ in first })
  func isUnder(_ id: String) -> Bool {
    var seen: Set<String> = []
    var cursor = parents[id] ?? nil
    while let at = cursor, seen.insert(at).inserted {
      if at == folder.id { return true }
      cursor = parents[at] ?? nil
    }
    return false
  }
  let eligible = folders.filter { !$0.shared && $0.id != folder.id && !isUnder($0.id) }
  let known = Set(eligible.map(\.id))
  var children: [String?: [FolderSummary]] = [:]
  for candidate in eligible {
    let parent = candidate.parentId.flatMap { known.contains($0) ? $0 : nil }
    children[parent, default: []].append(candidate)
  }
  var targets: [ArchivedChatsModel.FolderTarget] = []
  var seen: Set<String> = []
  func walk(_ parent: String?, _ path: [String]) {
    let sorted = (children[parent] ?? []).sorted {
      $0.name.lowercased() < $1.name.lowercased()
    }
    for candidate in sorted where seen.insert(candidate.id).inserted {
      let here = path + [candidate.name]
      if candidate.id != folder.parentId {
        targets.append(ArchivedChatsModel.FolderTarget(id: candidate.id, path: here))
      }
      walk(candidate.id, here)
    }
  }
  walk(nil, [])
  return targets
}

/// An action on a chat that did not happen, to say so.
public enum ChatActionFailure: Equatable, Sendable {
  case archive, unarchive, pin, delete, rename, markUnread, duplicate, move, createFolder
  case renameFolder, moveFolder, deleteFolder
  case generateTitle
  /// Duplicate refused while the chat answers.
  case duplicateWhileAnswering
  /// Duplicate refused while a message of the chat waits to be sent.
  case duplicateWhileWaiting
  /// A pull to refresh failed with the list already shown.
  case refresh
  /// The model wrote no title.
  case generateTitleNone
  /// The server was not reached.
  case unreachable
  /// The server is set to Always use Tailscale, which isn't on.
  case refused(AlwaysRefusal)
}

extension ChatActionFailure {
  /// How a Duplicate that did not happen failed: refused while the chat
  /// answers (the core's `responseRunning`) or a message of it waits to be
  /// sent (`responseWaiting`), or not made.
  public static func duplicate(_ error: Error) -> ChatActionFailure {
    if let refusal = AlwaysRefusal(error) { return .refused(refusal) }
    guard let refusal = error as? RpcError, refusal.code == .conflict else { return failed(.duplicate, error) }
    switch refusal.args["reason"] {
    case "responseRunning": return .duplicateWhileAnswering
    case "responseWaiting": return .duplicateWhileWaiting
    default: return .duplicate
    }
  }

  /// `base`, unless `error` is an Always refusal or a server not reached,
  /// which say so instead.
  public static func failed(_ base: ChatActionFailure, _ error: Error) -> ChatActionFailure {
    if let refusal = AlwaysRefusal(error) { return .refused(refusal) }
    return (error as? RpcError)?.code == .connectionFailed ? .unreachable : base
  }
}

/// What a row's menu, swipes and VoiceOver actions call, on the chat list
/// and on the archived chats alike.
@MainActor
public protocol ChatRowActing: AnyObject {
  /// The folders a chat can move into, as the list last gave them.
  var folders: [FolderSummary] { get }
  func setPinned(_ id: String, _ pinned: Bool) async
  func setArchived(_ id: String, _ archived: Bool) async
  func delete(_ id: String) async
  func rename(_ id: String, to title: String) async
  func markUnread(_ id: String) async
  func duplicate(_ id: String) async
  func move(_ id: String, to folderId: String?) async
  func moveToNewFolder(_ id: String, named name: String) async
  func generateTitle(_ id: String) async
  func share(_ id: String) async
}

/// A search hit's matching text as the index wrote it, with the matches it
/// marks (between U+2068 and U+2069, as the Mac's sidebar reads them), in
/// UTF-16 offsets for an attributed string. Each run of spaces and line
/// breaks is one space and the ends are trimmed: blank lines would push the
/// match out of a row's two lines, and VoiceOver would read them. Nil when
/// there is none to show, or it only repeats the title.
public struct SearchSnippet: Equatable, Sendable {
  public let text: String
  public let matches: [NSRange]

  public init?(_ snippet: String?, title: String) {
    guard let snippet else { return nil }
    var text = ""
    var matches: [NSRange] = []
    var start: Int?
    var spaced = false
    /// One space for the run just passed, unless at the start or after one.
    func space() {
      if spaced, !text.isEmpty, text.last != " " { text.append(" ") }
      spaced = false
    }
    for scalar in snippet.unicodeScalars {
      switch scalar {
      case "\u{2068}":
        space()
        start = text.utf16.count
      case "\u{2069}":
        space()
        if let from = start, from < text.utf16.count {
          matches.append(NSRange(location: from, length: text.utf16.count - from))
        }
        start = nil
      case _ where CharacterSet.whitespacesAndNewlines.contains(scalar):
        spaced = true
      default:
        space()
        text.unicodeScalars.append(scalar)
      }
    }
    if text.last == " " {
      text.removeLast()
      let end = text.utf16.count
      matches = matches.compactMap { match in
        let length = min(match.location + match.length, end) - match.location
        return length > 0 ? NSRange(location: match.location, length: length) : nil
      }
    }
    guard !text.isEmpty, text != title.trimmingCharacters(in: .whitespacesAndNewlines)
    else { return nil }
    self.text = text
    self.matches = matches
  }
}
