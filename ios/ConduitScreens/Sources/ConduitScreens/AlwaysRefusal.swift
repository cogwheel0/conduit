import ConduitProtocol
import ConduitStrings

/// A call refused because its server is set to Always use Tailscale while
/// Tailscale isn't connected, isn't in this build, or has no route to it:
/// the core's `net.tailscaleNotConnected` with `routing: always`; because the
/// server's device turned this one away on the tailnet (`reason: notAllowed`);
/// or because a list of saved servers couldn't be read (`reason:
/// savedServersUnread`). A
/// screen says it in these words, as Flutter's screens and the Mac do,
/// instead of its own failure line.
public enum AlwaysRefusal: Equatable, CaseIterable, Sendable {
  case notConnected, notInBuild, noRoute, notAllowed, listUnread

  /// The `reason` words the services name them with.
  static let reasons: Set<String> = [
    "off", "notInBuild", "noRoute", "notAllowed", "savedServersUnread",
  ]

  /// Nil for any other error.
  public init?(_ error: Error?) {
    guard let error = error as? RpcError, error.code == .tailscaleNotConnected else { return nil }
    self.init(args: error.args)
  }

  /// The same for an error of which only the args are kept (a queue's
  /// `refusalArgs`).
  public init?(args: [String: String]) {
    let reason = args["reason"]
    guard args["routing"] == "always" || reason == "notAllowed" || reason == "savedServersUnread"
    else { return nil }
    self.init(naming: reason)
  }

  /// From the refusal's `reason` as the wire names it (a queued answer's
  /// `alwaysRefused`); nil for none.
  public init?(reason: String?) {
    guard let reason else { return nil }
    self.init(naming: reason)
  }

  /// Why the last answer to a card the services put again was held back
  /// (`detail.heldBack`); nil when it was not.
  init?(heldBack detail: [String: JSONValue]) {
    guard case .object(let raw) = detail["heldBack"] else { return nil }
    self.init(args: raw.compactMapValues { if case .string(let value) = $0 { value } else { nil } })
  }

  private init(naming reason: String?) {
    self =
      switch reason {
      case "notInBuild": .notInBuild
      case "noRoute": .noRoute
      case "notAllowed": .notAllowed
      case "savedServersUnread": .listUnread
      default: .notConnected
      }
  }

  public func words(_ strings: ConduitStrings) -> String {
    switch self {
    case .notConnected: strings.tailscaleAlwaysNotConnected
    case .notInBuild: strings.tailscaleAlwaysNotInBuild
    case .noRoute: strings.tailscaleAlwaysNoRoute
    case .notAllowed: strings.tailscaleNotAllowed
    case .listUnread: strings.savedServersUnread
    }
  }
}
