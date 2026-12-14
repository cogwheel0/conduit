import ConduitProtocol
import Foundation

/// The scenes of the page's Mermaid diagrams, laid out by the core
/// (`diagrams.render`): one call per source and theme, kept for the page's
/// life. A diagram the core refuses (a syntax error, a kind it does not
/// draw, too large, too slow) is remembered as refused and not asked again
/// while it is among the last `keptRefusals` refused; one evicted past that
/// is asked again when it shows again, as is one that could not be asked
/// (no host, the connection down).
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
  private var scenes: [Key: Outcome] = [:]
  private var order: [Key] = []
  /// Refused diagrams, kept apart from the scenes so the scenes' turnover
  /// never asks for one again; bounded all the same.
  private var refused: Set<Key> = []
  private var refusedOrder: [Key] = []
  static let keptRefusals = 512
  /// The call out for each key, owned here rather than by the view that
  /// asked first, and who waits on it. A view leaving drops only its own
  /// wait; the call is cancelled only once nobody waits.
  private var asking:
    [Key: (id: UUID, call: Task<Void, Never>, waiters: [UUID: CheckedContinuation<Outcome, Never>])] = [:]
  static let kept = 64

  init(client: ScreenHostClient?) {
    self.client = client
  }

  /// Whether a diagram shown as its code offers the standard page.
  static func offersStandardPage(_ outcome: Outcome?, settled: Bool) -> Bool {
    settled && outcome == .refused
  }

  /// What is already known of `key`: its scene, or that it is refused.
  func known(_ key: Key) -> Outcome? { refused.contains(key) ? .refused : scenes[key] }

  /// A cancelled caller gets `.unanswered` at once; the call goes on for
  /// the others.
  func scene(_ key: Key) async -> Outcome {
    if let known = known(key) { return known }
    guard let client else { return .unanswered }
    let id = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (waiter: CheckedContinuation<Outcome, Never>) in
        guard !Task.isCancelled else { return waiter.resume(returning: .unanswered) }
        if asking[key] == nil {
          let callID = UUID()
          let call = Task { [weak self] in
            let outcome: Outcome
            do {
              outcome = .scene(
                try await client.call(Methods.DiagramsRender.self, DiagramQuery(code: key.code, dark: key.dark)))
            } catch let error as RpcError where error.code == .invalidParams || error.code == .timeout {
              outcome = .refused
            } catch {
              outcome = .unanswered
            }
            self?.answered(key, callID, outcome)
          }
          asking[key] = (callID, call, [:])
        }
        asking[key]?.waiters[id] = waiter
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.leave(key, id) }
    }
  }

  /// A call that was given up (everyone left) and a newer one started for
  /// the same key: its late answer is not the newer one's.
  private func answered(_ key: Key, _ callID: UUID, _ outcome: Outcome) {
    guard asking[key]?.id == callID, let waiters = asking.removeValue(forKey: key)?.waiters else { return }
    if outcome != .unanswered { keep(outcome, for: key) }
    for waiter in waiters.values { waiter.resume(returning: outcome) }
  }

  private func leave(_ key: Key, _ id: UUID) {
    guard let waiter = asking[key]?.waiters.removeValue(forKey: id) else { return }
    waiter.resume(returning: .unanswered)
    if asking[key]?.waiters.isEmpty == true {
      asking.removeValue(forKey: key)?.call.cancel()
    }
  }

  private func keep(_ outcome: Outcome, for key: Key) {
    if outcome == .refused {
      guard refused.insert(key).inserted else { return }
      refusedOrder.append(key)
      while refusedOrder.count > Self.keptRefusals { refused.remove(refusedOrder.removeFirst()) }
      return
    }
    scenes[key] = outcome
    order.append(key)
    while order.count > Self.kept { scenes[order.removeFirst()] = nil }
  }
}
