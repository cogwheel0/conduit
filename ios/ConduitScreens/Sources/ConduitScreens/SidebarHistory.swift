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
  /// chats and Hermes (the sidebar offers Hermes beside its chats).
  @Published public private(set) var offered = false
  @Published public private(set) var selected = Kind.chats

  /// Tells Flutter a choice made here. Set by the screen.
  public var onChoose: ((Kind) -> Void)?

  /// Chosen here and not yet reported back by Flutter: a report sent before
  /// Flutter took the choice would otherwise flip it back for a moment.
  private var chosenHere: Kind?
  private var reported = Kind.chats

  public init(shown: DrawerShown) {
    show(shown)
  }

  /// What Flutter reports it shows.
  public func show(_ shown: DrawerShown) {
    reported = Kind(rawValue: shown.history) ?? .chats
    if chosenHere == reported { chosenHere = nil }
    let offered = shown.destinations.contains(Kind.hermes.rawValue)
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

  /// Without Hermes the chats show, as Flutter's selected history falls back.
  private func settle() {
    let next = offered ? chosenHere ?? reported : .chats
    if next != selected { selected = next }
  }
}
