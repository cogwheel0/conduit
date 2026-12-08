import Foundation

/// The native drawer's movement as numbers: where it is (0 closed, 1 open),
/// where a drag puts it, and where a release settles it. It moves as the
/// sliding Flutter sidebar does (`responsive_drawer_layout.dart` with
/// `roundPushedContent`), whichever layout Flutter's sidebar is set to: the
/// page is pushed aside with the panel, its corners round, a veil and an
/// edge come up on it, and nothing dims it.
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

  /// How far the page beside the panel is pushed toward the trailing edge
  /// (the leading one right to left) at `progress`: by the panel's width.
  public func pageOffset(at progress: Double) -> Double {
    progress * width * (rightToLeft ? -1 : 1)
  }

  /// How far the veil over the pushed page comes up, and the grey it is:
  /// this far from the page's colour toward its text's
  /// (`_kPushedContentVeilOpacity`, `_kPushedContentVeilTone`).
  public static let pageVeilOpacity = 0.5
  public static let pageVeilTone = 0.16
  /// The hairline round the pushed page, in its text's colour
  /// (`_kPushedContentEdgeOpacity`, `_kPushedContentEdgeWidth`).
  public static let pageEdgeOpacity = 0.12
  public static let pageEdgeWidth = 1.0

  /// The pushed page's frame at `progress`, its corners reaching
  /// `cornerRadius` (the screen's, as Flutter reports it) when open.
  public static func pageFrame(at progress: Double, cornerRadius: Double) -> DrawerPageFrame {
    let progress = clamped(progress)
    return DrawerPageFrame(
      cornerRadius: cornerRadius * progress,
      veilAlpha: pageVeilOpacity * progress,
      edgeAlpha: pageEdgeOpacity * progress)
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

/// How the page beside the open drawer looks at one point of the movement.
public struct DrawerPageFrame: Equatable, Sendable {
  public var cornerRadius: Double
  public var veilAlpha: Double
  public var edgeAlpha: Double

  public init(cornerRadius: Double, veilAlpha: Double, edgeAlpha: Double) {
    self.cornerRadius = cornerRadius
    self.veilAlpha = veilAlpha
    self.edgeAlpha = edgeAlpha
  }
}

/// When the drawer plays its light tap: as the sliding Flutter sidebar's
/// settle haptic, once it lands within a point of the end it heads for
/// (before the spring comes to rest), and only when that end is not the
/// one it last rested at.
public struct DrawerSettleFeedback: Equatable, Sendable {
  /// Within this many points of its end, the drawer counts as there
  /// (`_kSettleLandingDistance`).
  public static let landingDistance = 1.0

  private var restedOpen = false
  private var heading: Bool?

  public init() {}

  /// A settle toward open (or closed) began.
  public mutating func settling(open: Bool) {
    heading = open == restedOpen ? nil : open
  }

  /// A finger caught it: the release settles it again.
  public mutating func interrupted() { heading = nil }

  /// It moved to `distanceToTarget` points from where it heads; true when
  /// that is the moment to tap.
  public mutating func moved(distanceToTarget: Double) -> Bool {
    guard let heading, distanceToTarget <= Self.landingDistance else { return false }
    self.heading = nil
    restedOpen = heading
    return true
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
  /// The histories the sidebar has, in its order: `chats` and `hermes`,
  /// either alone (`hermes` alone while Hermes is the only backend). Empty
  /// from a Flutter that does not say.
  public var histories: [String]
  /// The Hermes room Flutter shows.
  public var roomId: String?
  /// The history the sliding sidebar shows, `chats` or `hermes`
  /// (`sidebarSelectedHistoryTabProvider`): the switcher's choice.
  public var history: String
  /// The sidebar profile button's image as its native glass button draws
  /// it (PNG, a 44 pt canvas); nil while it loads.
  public var profileImage: Data?
  /// The pushed page's look: the radius its corners reach when open, its
  /// colour, and its text's colour (ARGB), as the sliding sidebar draws it.
  public var pageCornerRadius: Double
  public var pageColor: UInt32
  public var pageTextColor: UInt32

  public init(
    chatId: String? = nil,
    folderId: String? = nil,
    destination: String? = nil,
    destinations: [String] = [],
    histories: [String] = [],
    roomId: String? = nil,
    history: String = "chats",
    profileImage: Data? = nil,
    pageCornerRadius: Double = 36,
    pageColor: UInt32 = 0xFFFF_FFFF,
    pageTextColor: UInt32 = 0xFF00_0000
  ) {
    self.chatId = chatId
    self.folderId = folderId
    self.destination = destination
    self.destinations = destinations
    self.histories = histories
    self.roomId = roomId
    self.history = history
    self.profileImage = profileImage
    self.pageCornerRadius = pageCornerRadius
    self.pageColor = pageColor
    self.pageTextColor = pageTextColor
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
  /// The app's share sheet for the chat with this id.
  case shareChat(String)
  /// The Hermes session with this id, as `hermes.sessions` gives it.
  case openHermesSession(String)
  /// A new chat with Hermes, as the Hermes history's New Chat starts one.
  case newHermesChat
  /// The Scheduled Agents sheet, once the drawer has gone.
  case openScheduledAgents
  /// The Bot Chat of the bot with this profile name.
  case openHermesBot(String)
  /// The Hermes room with this id.
  case openHermesRoom(String)
  /// The sheet that makes a room, once the drawer has gone.
  case newHermesRoom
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
