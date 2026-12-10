import Foundation

/// How a native screen pushed over the app ended, as Flutter hears it.
public enum PushedScreenExit: Equatable, Sendable {
  /// Back to where it opened, or taken away.
  case closed
  /// Open this chat, an id as the protocol's `chats.list` gives it.
  case openChat(String)
  /// Share this chat.
  case shareChat(String)
}

/// The life of a native screen pushed over the app, in the order UIKit runs
/// it: the stack is added, pushes the screen once it has appeared, and is
/// removed once it is back at its first page. Whatever ends it, it is
/// removed, and Flutter hears how, once.
public struct PushedScreenLife: Equatable, Sendable {
  /// What the stack does next.
  public enum Action: Equatable, Sendable {
    case nothing
    case push
    case popAnimated
    /// Without the slide: Flutter is moving to another page under it.
    case popAtOnce
    /// Take the stack away and tell Flutter.
    case remove(PushedScreenExit)
  }

  private enum Phase: Equatable, Sendable {
    /// Added, not yet in the window.
    case waiting
    case pushing
    case shown
    case leaving
    case gone
  }

  private var phase = Phase.waiting
  private var exit = PushedScreenExit.closed
  private var closeAsked = false

  public init() {}

  public var isGone: Bool { phase == .gone }

  /// The stack appeared in the window for the first time. A push before
  /// that is not animated.
  public mutating func appeared() -> Action {
    guard phase == .waiting else { return .nothing }
    phase = .pushing
    return .push
  }

  /// The screen came to rest on top.
  public mutating func screenShown() -> Action {
    guard phase == .pushing else { return .nothing }
    if closeAsked {
      phase = .leaving
      return .popAtOnce
    }
    phase = .shown
    return .nothing
  }

  /// The screen hands a chat back; it goes to Flutter once the stack has.
  public mutating func handBack(_ exit: PushedScreenExit) -> Action {
    guard phase == .shown, exit != .closed else { return .nothing }
    self.exit = exit
    phase = .leaving
    return .popAnimated
  }

  /// Flutter went somewhere else underneath. A chat already handed back
  /// still goes to it.
  public mutating func close() -> Action {
    switch phase {
    case .waiting: return end()
    case .pushing:
      closeAsked = true
      return .nothing
    case .shown:
      phase = .leaving
      return .popAtOnce
    case .leaving, .gone: return .nothing
    }
  }

  /// The stack shows its first page again: the back button, the back
  /// swipe, or a pop asked for here.
  public mutating func backAtFirstPage() -> Action {
    guard phase == .shown || phase == .leaving else { return .nothing }
    return end()
  }

  /// Gone with its window.
  public mutating func ended() -> Action {
    phase == .gone ? .nothing : end()
  }

  private mutating func end() -> Action {
    phase = .gone
    return .remove(exit)
  }
}
