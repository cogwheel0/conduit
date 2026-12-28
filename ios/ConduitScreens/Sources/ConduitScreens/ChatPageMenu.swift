import ConduitProtocol
import Foundation

/// What the native chat page's More menu is built from, as the core gave it
/// with the chat (`chats.get`): the chat as the list has it, what it offers,
/// and whether it is temporary or a Hermes session's.
public struct ChatMenuFacts: Equatable, Sendable {
  public var summary: ChatSummary
  public var abilities: ChatAbilities
  public var temporary: Bool
  public var hermes: Bool
  public var readOnly: Bool
  /// A Hermes chat's session.
  public var hermesSessionId: String?
  /// That session as Hermes lists it (`hermes.sessions`), read as the menu
  /// opens: its pin, archive and read mark. Nil until read, and where no
  /// list holds it (a hidden session) or the list could not be read.
  public var session: HermesSessionDto?

  public init(_ detail: ChatDetail) {
    summary = detail.summary
    abilities = detail.abilities
    temporary = detail.temporary
    hermes = detail.hermes != nil
    readOnly = detail.readOnly || detail.summary.readOnly || detail.hermes?.readOnly == true
    hermesSessionId = detail.hermes?.sessionId
  }
}

/// An item of the chat page's More menu (the core's `ChatPageMoreItem`).
public enum ChatPageMoreItem: String, CaseIterable, Sendable {
  case pin, unpin, archive, unarchive, share, rename, generateTitle, duplicate, move
  /// A Hermes session's read mark.
  case markRead, markUnread
  /// Chat Settings: the editor.
  case chatSettings
  /// Chat Settings Applied: what applies, read only.
  case chatSettingsApplied
  case hermesContext
  case export
  case delete

  /// The sidebar's action for one of the chat's own items.
  var rowAction: ChatRowAction? {
    switch self {
    case .pin: .pin
    case .unpin: .unpin
    case .archive: .archive
    case .unarchive: .unarchive
    case .share: .share
    case .rename: .rename
    case .generateTitle: .generateTitle
    case .duplicate: .duplicate
    case .move: .move
    case .delete: .delete
    case .chatSettings, .chatSettingsApplied, .hermesContext, .export, .markRead, .markUnread: nil
    }
  }

  /// A Hermes session's row action for one of its own items; the read
  /// marks are the page's own.
  var hermesAction: HermesRowAction? {
    switch self {
    case .pin: .pin
    case .unpin: .unpin
    case .archive: .archive
    case .unarchive: .unarchive
    case .rename: .rename
    case .delete: .delete
    default: nil
    }
  }
}

/// The chat page's More menu, in order (the core's `chatPageMoreItems`,
/// held to `packages/conduit_core/test/fixtures/chat_page/more_items.json`):
/// the chat's own actions, its settings, its context, Export, and Delete
/// last. A temporary chat, or another user's Open WebUI chat, has none of
/// its own; a Hermes chat's own are its session's (Pin, not while archived,
/// Archive, its read mark from `unread`, Rename).
public func chatPageMoreItems(
  chat: Bool, temporary: Bool = false, hermes: Bool = false, readOnly: Bool = false,
  pinned: Bool = false, archived: Bool = false, share: Bool = false,
  generateTitle: Bool = false, duplicate: Bool = false, move: Bool = false,
  export: Bool = false, chatSettings: ChatSettingsEntry = .none, hermesContext: Bool = false,
  unread: Bool? = nil, delete: Bool = true
) -> [ChatPageMoreItem] {
  // `readOnly` means something else for each: another user's Open WebUI chat
  // takes no changes, while a Hermes session another Hermes app owns keeps
  // every session command.
  let own = chat && !temporary && (hermes || !readOnly)
  var items: [ChatPageMoreItem] = []
  if own {
    if !(hermes && archived) { items.append(pinned ? .unpin : .pin) }
    items.append(archived ? .unarchive : .archive)
    if hermes, let unread { items.append(unread ? .markRead : .markUnread) }
    if share { items.append(.share) }
    items.append(.rename)
    if generateTitle { items.append(.generateTitle) }
    if duplicate { items.append(.duplicate) }
    if move { items.append(.move) }
  }
  switch chatSettings {
  case .editor: items.append(.chatSettings)
  case .applied: items.append(.chatSettingsApplied)
  case .none, .unknown: break
  }
  if hermesContext { items.append(.hermesContext) }
  if chat, export { items.append(.export) }
  if own, delete { items.append(.delete) }
  return items
}

/// The page's menu for the chat the transcript read (nil: a new chat, or
/// one not read yet), with the Chat Settings entry the core gives.
public func chatPageMoreItems(_ facts: ChatMenuFacts?, chatSettings: ChatSettingsEntry)
  -> [ChatPageMoreItem]
{
  guard let facts else { return chatPageMoreItems(chat: false, chatSettings: chatSettings) }
  let menu = facts.summary.menu
  // A Hermes chat's own state is its session's, as Hermes lists it.
  let session = facts.hermes ? facts.session : nil
  let items = chatPageMoreItems(
    chat: true, temporary: facts.temporary, hermes: facts.hermes, readOnly: facts.readOnly,
    pinned: session?.pinned ?? facts.summary.pinned,
    archived: session?.archived ?? facts.summary.archived, share: menu.share,
    generateTitle: menu.generateTitle, duplicate: menu.duplicate, move: menu.move,
    export: facts.abilities.export, chatSettings: chatSettings,
    hermesContext: facts.abilities.hermesContext, unread: session?.unread)
  // A session no list holds has none of its own here: its state is unknown
  // (and with no `unread`, no read mark came).
  guard facts.hermes, session == nil else { return items }
  return items.filter { $0.hermesAction == nil }
}

/// A row of a chat's share sheet (the core's `ChatShareSheetRow`).
public enum ChatShareSheetRow: String, CaseIterable, Sendable {
  /// Makes a link and copies it.
  case copyLink
  /// Updates the link to the chat as it is now, and copies it.
  case updateAndCopyLink
  /// Copies the link there is as it is (this account may not update it).
  case copyLinkAsIs
  /// Makes or updates the link, then the system share sheet.
  case shareLink
  /// The system share sheet with the link there is, as it is.
  case shareLinkAsIs
  /// Who may open the link.
  case audience
  case deleteLink
}

/// The share sheet's rows (the core's `chatShareSheetRows`, held to
/// `packages/conduit_core/test/fixtures/chat_page/share_sheet_rows.json`).
public func chatShareSheetRows(
  unavailable: Bool, linked: Bool, canPublish: Bool, audienceOffered: Bool
) -> [ChatShareSheetRow] {
  guard !unavailable else { return [] }
  var rows: [ChatShareSheetRow] = []
  if canPublish {
    rows += [linked ? .updateAndCopyLink : .copyLink, .shareLink]
  } else if linked {
    rows += [.copyLinkAsIs, .shareLinkAsIs]
  }
  if linked, audienceOffered { rows.append(.audience) }
  if linked { rows.append(.deleteLink) }
  return rows
}

/// The rows for what `chats.share` answered.
public func chatShareSheetRows(_ share: ChatShare) -> [ChatShareSheetRow] {
  chatShareSheetRows(
    unavailable: share.unavailable != nil, linked: !(share.shareId ?? "").isEmpty,
    canPublish: share.canPublish, audienceOffered: share.audienceOffered)
}

/// Whether the top bar folds Computer and the temporary switch (or Save
/// Chat) into More, as Flutter's bar folds its actions when the title runs
/// out of room: the title would get less than two controls' width, or the
/// text is at an accessibility size. `buttons` counts every bar button,
/// the sidebar's included.
public enum ChatBarLayout {
  static let control = 44.0
  static let margins = 32.0

  public static func collapses(barWidth: Double, buttons: Int, accessibilityText: Bool) -> Bool {
    if accessibilityText { return true }
    let titleRoom = barWidth - margins - Double(buttons) * control
    return titleRoom < 2 * control
  }
}

/// A file name the page writes an export under: the last part of the name
/// the core gave (from the chat's title, which a server writes), with no
/// way out of the folder it is written in. Nil when nothing usable is left.
public enum ExportFileName {
  public static func safe(_ name: String) -> String? {
    let last = name.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
    let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.hasPrefix(".") else { return nil }
    return trimmed
  }
}
