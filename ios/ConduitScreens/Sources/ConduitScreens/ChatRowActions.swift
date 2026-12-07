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

/// An action on a chat that did not happen, to say so.
public enum ChatActionFailure: Equatable, Sendable {
  case archive, unarchive, pin, delete, rename, markUnread, duplicate, move, createFolder
  case generateTitle
  /// A pull to refresh failed with the list already shown.
  case refresh
  /// The model wrote no title.
  case generateTitleNone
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
/// UTF-16 offsets for an attributed string. Nil when there is none to show,
/// or it only repeats the title.
public struct SearchSnippet: Equatable, Sendable {
  public let text: String
  public let matches: [NSRange]

  public init?(_ snippet: String?, title: String) {
    guard let snippet else { return nil }
    var text = ""
    var matches: [NSRange] = []
    var start: Int?
    for scalar in snippet.unicodeScalars {
      switch scalar {
      case "\u{2068}":
        start = text.utf16.count
      case "\u{2069}":
        if let from = start, from < text.utf16.count {
          matches.append(NSRange(location: from, length: text.utf16.count - from))
        }
        start = nil
      default:
        text.unicodeScalars.append(scalar)
      }
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != title.trimmingCharacters(in: .whitespacesAndNewlines)
    else { return nil }
    self.text = text
    self.matches = matches
  }
}
