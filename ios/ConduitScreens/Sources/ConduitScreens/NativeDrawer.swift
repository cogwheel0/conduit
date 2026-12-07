import Foundation

/// The native drawer's movement as numbers: where it is (0 closed, 1 open),
/// where a drag puts it, and where a release settles it. It moves as the
/// Flutter drawer does (`responsive_drawer_layout.dart`), which it replaces.
public struct DrawerMotion: Equatable, Sendable {
  /// Faster than this, in points a second, a release goes the way it moves.
  public static let flingVelocity = 300.0

  /// Slower, a release settles open from this far out on.
  public static let openFraction = 0.06

  /// The panel's width.
  public var width: Double
  /// The drawer comes from the trailing edge, the right.
  public var rightToLeft: Bool

  public init(width: Double, rightToLeft: Bool) {
    self.width = width
    self.rightToLeft = rightToLeft
  }

  /// The panel's width in a window `windowWidth` wide: as the sliding
  /// Flutter drawer's, 84 % of it, leaving a strip of the page beside it.
  public static func panelWidth(windowWidth: Double) -> Double {
    let maximum = min(max(windowWidth - 48, 0), 520)
    return min(max(windowWidth * 0.84, min(280, maximum)), maximum)
  }

  /// The panel's horizontal offset from where it rests open, at `progress`.
  public func offset(at progress: Double) -> Double {
    (1 - progress) * width * (rightToLeft ? 1 : -1)
  }

  /// Where the drawer is when its panel shows `offset` from where it rests
  /// open: where an animation caught by a finger stands.
  public func progress(atOffset offset: Double) -> Double {
    guard width > 0 else { return 0 }
    return Self.clamped(1 - offset / width * (rightToLeft ? 1 : -1))
  }

  /// A sideways movement on screen, in points toward open.
  public func towardOpen(_ dx: Double) -> Double {
    rightToLeft ? -dx : dx
  }

  /// Where a drag that began at `start` puts the drawer once it has moved
  /// `translation` points toward open.
  public func progress(from start: Double, translation: Double) -> Double {
    guard width > 0 else { return start }
    return Self.clamped(start + translation / width)
  }

  /// Where a release at `progress`, moving at `velocity` points a second
  /// toward open, settles, and the spring's starting speed: in distances to
  /// go a second, as `UISpringTimingParameters` takes it.
  public func settle(from progress: Double, velocity: Double) -> DrawerSettle {
    let open =
      abs(velocity) > Self.flingVelocity ? velocity > 0 : progress >= Self.openFraction
    let distance = abs((open ? 1 : 0) - progress) * width
    guard distance > 0.5 else { return DrawerSettle(open: open, springVelocity: 0) }
    return DrawerSettle(open: open, springVelocity: (open ? velocity : -velocity) / distance)
  }

  private static func clamped(_ progress: Double) -> Double {
    min(max(progress, 0), 1)
  }
}

public struct DrawerSettle: Equatable, Sendable {
  public var open: Bool
  public var springVelocity: Double

  public init(open: Bool, springVelocity: Double) {
    self.open = open
    self.springVelocity = springVelocity
  }
}

/// The drawer's presentation as UIKit runs it, in the order things happen:
/// Flutter may close the drawer before UIKit has finished presenting it, and
/// a drawer is dismissed only once it has been presented.
public struct DrawerPresentation: Equatable, Sendable {
  /// What to do once UIKit has presented the drawer.
  public enum Step: Equatable, Sendable {
    /// Slide in, for the button.
    case open
    /// Nothing: a drag moves it, or a close asked for is under way.
    case stay
    /// It came to rest closed before it was presented: dismiss it now.
    case dismiss
  }

  private var presented = false
  private var closeAsked = false
  private var closedEarly = false

  public init() {}

  /// A close was asked for: the drawer does not open after it.
  public mutating func askClose() { closeAsked = true }

  public var mayOpen: Bool { !closeAsked }

  /// Where a released finger lets the drawer settle. A close asked for (a
  /// route change, a hand-off done, Close) stands: a finger that caught the
  /// drawer on its way out may slow it or follow it, but it comes to rest
  /// closed.
  public func release(_ settle: DrawerSettle) -> DrawerSettle {
    closeAsked && settle.open ? DrawerSettle(open: false, springVelocity: 0) : settle
  }

  /// UIKit presented it; `opening` when the button asked for it.
  public mutating func didPresent(opening: Bool) -> Step {
    presented = true
    if closedEarly { return .dismiss }
    return opening && !closeAsked ? .open : .stay
  }

  /// It came to rest closed. Whether to dismiss it now; if not, `didPresent`
  /// says so once it has been presented.
  public mutating func didClose() -> Bool {
    if presented { return true }
    closedEarly = true
    return false
  }
}

/// What Flutter shows under the drawer, as it tells it when the drawer
/// opens and again whenever that changes while it is up.
public struct DrawerShown: Equatable, Sendable {
  /// The chat Flutter has open, as `chats.list` names it.
  public var chatId: String?
  /// The folder whose page Flutter shows.
  public var folderId: String?
  /// The destination page Flutter shows, one of `destinations`.
  public var destination: String?
  /// The destinations the sidebar offers besides its chats, in its order:
  /// `hermes`, `notes`, `terminal`, `channels`, by the core's tab rule.
  public var destinations: [String]

  public init(
    chatId: String? = nil,
    folderId: String? = nil,
    destination: String? = nil,
    destinations: [String] = []
  ) {
    self.chatId = chatId
    self.folderId = folderId
    self.destination = destination
    self.destinations = destinations
  }
}

/// What the drawer asks the app to do.
public enum DrawerHandOff: Equatable, Sendable {
  /// The chat with this id, as the protocol's `chats.list` gives it.
  case openChat(String)
  case newChat
  case openSettings
  case openFolder(String)
  /// `hermes`, `notes`, `terminal` or `channels`.
  case openDestination(String)
}

/// How the app took a hand-off.
public enum DrawerHandOffOutcome: Equatable, Sendable {
  case committed
  /// Dropped, as when something newer took over.
  case cancelled
  /// The app says so, under the drawer.
  case failed
  /// This build does not do it yet.
  case unsupported

  /// Done, or failed with a message the app draws under the drawer: the
  /// drawer goes. Otherwise it stays.
  public var closesDrawer: Bool { self == .committed || self == .failed }
}
