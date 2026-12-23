import ConduitProtocol
import ConduitStrings

/// A call refused because its server is set to Always use Tailscale while
/// Tailscale isn't connected, isn't in this build, or has no route to it:
/// the core's
/// `net.tailscaleNotConnected` with `routing: always`. A screen says it in
/// these words, as Flutter's screens and the Mac do, instead of its own
/// failure line.
public enum AlwaysRefusal: Equatable, Sendable {
  case notConnected, notInBuild, noRoute

  /// Nil for any other error.
  public init?(_ error: Error?) {
    guard let error = error as? RpcError, error.code == .tailscaleNotConnected,
      error.args["routing"] == "always"
    else { return nil }
    self.init(naming: error.args["reason"])
  }

  /// From the refusal's `reason` as the wire names it (a queued answer's
  /// `alwaysRefused`); nil for none.
  public init?(reason: String?) {
    guard let reason else { return nil }
    self.init(naming: reason)
  }

  private init(naming reason: String?) {
    self =
      switch reason {
      case "notInBuild": .notInBuild
      case "noRoute": .noRoute
      default: .notConnected
      }
  }

  public func words(_ strings: ConduitStrings) -> String {
    switch self {
    case .notConnected: strings.tailscaleAlwaysNotConnected
    case .notInBuild: strings.tailscaleAlwaysNotInBuild
    case .noRoute: strings.tailscaleAlwaysNoRoute
    }
  }
}
