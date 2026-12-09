import Combine
import Foundation

/// Which history the native drawer shows, the chats or the Hermes
/// sessions, as the sliding Flutter sidebar's bottom-left switcher picks
/// it (`sidebarHistoryTabProvider`). The choice is Flutter's, so the
/// sidebar shows the same history with the native list turned off, and the
/// drawer opens on the one last chosen: Flutter reports it (`shown`), and a
/// choice made here is told to Flutter (`onChoose`).
@MainActor
public final class SidebarHistory: ObservableObject {
  public enum Kind: String, Sendable {
    case chats, hermes
  }

  /// Whether the switcher shows: there are both histories, an account's
  /// chats and Hermes.
  @Published public private(set) var offered = false
  @Published public private(set) var selected = Kind.chats

  /// Tells Flutter a choice made here. Set by the screen.
  public var onChoose: ((Kind) -> Void)?

  /// Chosen here and not yet reported back by Flutter: a report sent before
  /// Flutter took the choice would otherwise flip it back for a moment.
  private var chosenHere: Kind?
  private var reported = Kind.chats

  /// The sidebar's tabs in the core's order (`sidebarTabOrder`), as
  /// Command-1 on counts them: the chats where they exist, then the
  /// destinations Flutter reports.
  public private(set) var tabs = [Kind.chats.rawValue]

  /// The one history there is, when there is only one.
  private var only: Kind? = .chats

  public init(shown: DrawerShown) {
    show(shown)
  }

  /// The histories `shown` says there are, by the core's tab rule; a
  /// Flutter that does not say has the chats, and Hermes among the
  /// destinations.
  public static func histories(of shown: DrawerShown) -> [Kind] {
    guard !shown.histories.isEmpty else {
      return shown.destinations.contains(Kind.hermes.rawValue) ? [.chats, .hermes] : [.chats]
    }
    return shown.histories.compactMap(Kind.init(rawValue:))
  }

  /// Whether `shown` has the chats history: without it there is no chats
  /// list to ask for (Hermes is the only backend).
  public static func hasChats(_ shown: DrawerShown) -> Bool {
    histories(of: shown).contains(.chats)
  }

  /// What Flutter reports it shows.
  public func show(_ shown: DrawerShown) {
    let histories = Self.histories(of: shown)
    let hasChats = histories.contains(.chats)
    tabs = (hasChats ? [Kind.chats.rawValue] : []) + shown.destinations
    reported = Kind(rawValue: shown.history) ?? .chats
    if chosenHere == reported { chosenHere = nil }
    let offered = histories.count > 1
    only = offered ? nil : histories.first ?? .chats
    if !offered { chosenHere = nil }
    if offered != self.offered { self.offered = offered }
    settle()
  }

  /// The switcher picked `kind`.
  public func choose(_ kind: Kind) {
    guard offered, kind != selected else { return }
    chosenHere = kind
    settle()
    onChoose?(kind)
  }

  /// With one history that one shows, as Flutter's selected history falls
  /// back.
  private func settle() {
    let next = only ?? chosenHere ?? reported
    if next != selected { selected = next }
  }

  /// What `key` does in the drawer, as Flutter's `AppKeyboardShortcuts`
  /// does over its sidebar; nil for a number past the last tab. The numbers
  /// count the sidebar's tabs in the core's order, the chats first: the two
  /// histories show in the panel, where the sliding sidebar opens each
  /// tab's page, and the other tabs open their pages as their rows do.
  public func shortcut(_ key: DrawerShortcut, searchOpen: Bool, archivedShown: Bool)
    -> DrawerShortcutAction?
  {
    switch key {
    case .newChat: return .newChat(selected)
    case .search: return .search
    case .settings: return .settings
    case .escape:
      if archivedShown { return .leaveArchived }
      return searchOpen ? .closeSearch : .closeDrawer
    case .tab(let index):
      guard tabs.indices.contains(index) else { return nil }
      return Kind(rawValue: tabs[index]).map { .history($0) } ?? .destination(tabs[index])
    }
  }

  /// The lists the panel shows.
  public enum ShownList: Sendable { case chats, hermes, archived }

  /// The one list a tap on the status bar scrolls to the top: UIKit scrolls
  /// none while more than one on screen allows it. The Archived panel lies
  /// over the chats, which stay on screen under it.
  public static func statusBarList(showing: Kind, archivedShown: Bool) -> ShownList {
    if archivedShown { return .archived }
    return showing == .hermes ? .hermes : .chats
  }
}

/// A hardware-keyboard shortcut in the native drawer.
public enum DrawerShortcut: Equatable, Sendable {
  /// Command-N, Command-K, Command-comma and Escape.
  case newChat, search, settings, escape
  /// Command-1 to Command-5: the sidebar's tab at this place.
  case tab(Int)
}

public enum DrawerShortcutAction: Equatable, Sendable {
  /// New Chat for this history, as its New Chat button.
  case newChat(SidebarHistory.Kind)
  /// Opens the search field, or puts the caret back in it.
  case search
  /// Settings, as the profile button opens it.
  case settings
  /// Escape on the top layer: the Archived panel goes back, the search
  /// closes, or the drawer does.
  case leaveArchived, closeSearch, closeDrawer
  /// This history shows in the panel.
  case history(SidebarHistory.Kind)
  /// A destination's page, as its row opens it.
  case destination(String)
}
