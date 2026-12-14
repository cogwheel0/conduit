import ConduitProtocol
import Foundation

/// The scenes of the page's Mermaid diagrams, laid out by the core
/// (`diagrams.render`): one call per source and theme, kept for the page's
/// life. A diagram the core refuses (a syntax error, a kind it does not
/// draw, too large, too slow) is remembered as refused and not asked again;
/// one that could not be asked (no host, the connection down) is asked
/// again when it shows again.
@MainActor
final class DiagramScenes {
  struct Key: Hashable, Sendable {
    var code: String
    var dark: Bool
  }

  enum Outcome: Equatable, Sendable {
    case scene(DiagramSceneDto)
    /// The core will not draw it: its code shows, with the standard page.
    case refused
    /// Not asked or not answered: its code shows until it is asked again.
    case unanswered
  }

  private let client: ScreenHostClient?
  private var known: [Key: Outcome] = [:]
  private var order: [Key] = []
  private var asking: [Key: [CheckedContinuation<Outcome, Never>]] = [:]
  static let kept = 64

  init(client: ScreenHostClient?) {
    self.client = client
  }

  /// What is already known of `key`: its scene, or that it is refused.
  func known(_ key: Key) -> Outcome? { known[key] }

  func scene(_ key: Key) async -> Outcome {
    if let known = known[key] { return known }
    guard let client else { return .unanswered }
    if asking[key] != nil {
      return await withCheckedContinuation { asking[key]?.append($0) }
    }
    asking[key] = []
    let outcome: Outcome
    do {
      outcome = .scene(try await client.call(Methods.DiagramsRender.self, DiagramQuery(code: key.code, dark: key.dark)))
    } catch let error as RpcError where error.code == .invalidParams || error.code == .timeout {
      outcome = .refused
    } catch {
      outcome = .unanswered
    }
    if outcome != .unanswered { keep(outcome, for: key) }
    for waiter in asking.removeValue(forKey: key) ?? [] { waiter.resume(returning: outcome) }
    return outcome
  }

  private func keep(_ outcome: Outcome, for key: Key) {
    known[key] = outcome
    order.append(key)
    while order.count > Self.kept { known[order.removeFirst()] = nil }
  }
}
