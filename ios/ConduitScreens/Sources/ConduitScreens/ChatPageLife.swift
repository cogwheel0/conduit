import Foundation

/// The life of the native chat page as a child of the window's root, from
/// Flutter's request until it has gone. Whatever ends it, it is taken away
/// once, and nothing presented over the window holds a leave back: the
/// page goes from under a sheet at once.
public struct ChatPageLife: Equatable, Sendable {
  /// What the host does next.
  public enum Action: Equatable, Sendable {
    case nothing
    /// Lay the page over Flutter's view.
    case add
    /// Slide it out, then say `slid`.
    case slide
    /// Take it away if it was laid, and tell Flutter it has gone.
    case remove
  }

  private enum Phase: Equatable, Sendable {
    case new
    /// A pushed screen is up: the page is laid once it has gone.
    case waiting
    case shown
    case sliding
    case gone
  }

  private var phase = Phase.new

  public init() {}

  /// From the leave on: Flutter hears it has gone, and asks again only then.
  public var isLeaving: Bool { phase == .sliding || phase == .gone }

  /// Flutter asked for the page.
  public mutating func start(stackUp: Bool) -> Action {
    guard phase == .new else { return .nothing }
    if stackUp {
      phase = .waiting
      return .nothing
    }
    phase = .shown
    return .add
  }

  /// The pushed screen the page waited for has gone.
  public mutating func stackGone() -> Action {
    guard phase == .waiting else { return .nothing }
    phase = .shown
    return .add
  }

  /// Flutter asks the page to go, sliding out for a step aside.
  public mutating func leave(stepAside: Bool) -> Action {
    switch phase {
    case .shown where stepAside:
      phase = .sliding
      return .slide
    case .new, .waiting, .shown, .sliding:
      phase = .gone
      return .remove
    case .gone:
      return .nothing
    }
  }

  /// The step aside's slide ended.
  public mutating func slid() -> Action {
    guard phase == .sliding else { return .nothing }
    phase = .gone
    return .remove
  }

  /// Gone with its window.
  public mutating func ended() -> Action {
    guard phase != .gone else { return .nothing }
    phase = .gone
    return .remove
  }
}

/// The window's root's children as the native screens see them: Flutter's
/// view always, the chat page over it in the same content view, a pushed
/// screen's stack over both, and the drawer on top.
public struct RootSlots: Equatable, Sendable {
  public enum Child: Equatable, Sendable {
    case flutter, page, stack, drawer
  }

  public var page: Bool
  public var stack: Bool
  public var drawer: Bool

  public init(page: Bool = false, stack: Bool = false, drawer: Bool = false) {
    self.page = page
    self.stack = stack
    self.drawer = drawer
  }

  /// The child that answers the status bar, the home indicator and the
  /// edges that defer system gestures. The drawer never does.
  public var onTop: Child { stack ? .stack : page ? .page : .flutter }

  /// Whether what falls out of something the root presents (a key press,
  /// a touch, VoiceOver's escape) goes on to Flutter. A native screen
  /// passes nothing on to Flutter's page under it.
  public var fallOutReachesFlutter: Bool { !page && !stack && !drawer }

  /// The drawer opens over Flutter's page or the chat page, with nothing
  /// presented over the window.
  public func mayOpenDrawer(presented: Bool) -> Bool { !drawer && !stack && !presented }

  /// A screen is pushed over Flutter's page alone, with nothing presented
  /// over the window: anything else would lie over it.
  public func mayPush(presented: Bool) -> Bool { !page && !stack && !drawer && !presented }
}
