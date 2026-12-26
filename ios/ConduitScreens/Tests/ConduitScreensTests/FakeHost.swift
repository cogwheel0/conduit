import ConduitProtocol
import Foundation

@testable import ConduitScreens

/// The in-app host as the screen sees it: answers per method, calls it can
/// hold, and events it sends.
@MainActor
final class FakeHost: ScreenHostClient {
  var state: HostConnectionState = .connected
  /// Each call, by method name and its params.
  private(set) var calls: [(method: String, params: Any)] = []
  /// Answers by method name: the next one each call takes; the last stays.
  var answers: [String: [Result<Any, Error>]] = [:]
  private var held: Set<String> = []
  private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
  /// Each `untilHeld` waiting, by its own id: the method or path it waits
  /// for a held call of, and how it ends.
  private var watchers: [UUID: (key: String, done: CheckedContinuation<Bool, Never>)] = [:]
  private var handlers: [(HostConnectionEvent) -> Void] = []
  private(set) var reconnects = 0
  /// The last token `watch` handed out, while its watcher keeps it.
  private(set) weak var token: AnyObject?

  func call<M: ConduitMethod>(_ method: M.Type, _ params: M.Params) async throws -> M.Result {
    calls.append((M.name, params))
    // Its answer is the one waiting when the call starts, whenever it lands.
    guard var queue = answers[M.name], let answer = queue.first else {
      throw RpcError(code: .methodNotFound, debugMessage: M.name)
    }
    if queue.count > 1 {
      queue.removeFirst()
      answers[M.name] = queue
    }
    if held.contains(M.name) {
      await withCheckedContinuation { park(M.name, $0) }
    }
    return try answer.get() as! M.Result
  }

  func watch(_ handler: @escaping (HostConnectionEvent) -> Void) -> AnyObject {
    handlers.append(handler)
    let token = NSObject()
    self.token = token
    return token
  }

  func reconnect() { reconnects += 1 }

  /// Each fetch, by path and query.
  private(set) var fetches: [(path: String, query: [String: String])] = []
  /// Answers by path: the next one each fetch takes; the last stays.
  var fetchAnswers: [String: [Result<FetchedBytes, Error>]] = [:]

  /// As `call`: held by path with `hold(path:)`, let go with
  /// `release(path:)`.
  func fetch(_ path: String, query: [String: String], limit: Int) async throws -> FetchedBytes {
    fetches.append((path, query))
    guard var queue = fetchAnswers[path], let answer = queue.first else {
      throw RpcError(code: .notFound, debugMessage: path)
    }
    if queue.count > 1 {
      queue.removeFirst()
      fetchAnswers[path] = queue
    }
    if held.contains(path) {
      await withCheckedContinuation { park(path, $0) }
    }
    return try answer.get()
  }

  func hold(path: String) { held.insert(path) }

  func release(path: String) {
    guard var queue = waiting[path], !queue.isEmpty else { return }
    let first = queue.removeFirst()
    waiting[path] = queue
    if queue.isEmpty { held.remove(path) }
    first.resume()
  }

  func unhold(path: String) { held.remove(path) }

  /// As `untilHeld(_:)` for a method: true once a fetch of `path` is held.
  func untilHeld(path: String, within limit: Duration = .seconds(10)) async -> Bool {
    await untilHeld(key: path, within: limit)
  }

  /// Whether a fetch of `path` is held.
  func holding(path: String) -> Bool { !(waiting[path] ?? []).isEmpty }

  func answer<M: ConduitMethod>(_ method: M.Type, _ results: M.Result...) {
    answers[M.name] = results.map { .success($0) }
  }

  func fail<M: ConduitMethod>(_ method: M.Type, _ code: ErrorCode, args: [String: String] = [:]) {
    answers[M.name] = [.failure(RpcError(code: code, args: args, debugMessage: "refused"))]
  }

  /// Fails as a server set to Always use Tailscale does while it is off.
  func refuse<M: ConduitMethod>(_ method: M.Type, reason: String = "off") {
    let error = RpcError(code: .tailscaleNotConnected, args: ["routing": "always", "reason": reason])
    answers[M.name] = [.failure(error)]
  }

  func hold<M: ConduitMethod>(_ method: M.Type) { held.insert(M.name) }

  /// Lets the oldest held call of `method` go on, or the `newest`.
  func release<M: ConduitMethod>(_ method: M.Type, newest: Bool = false) {
    guard var queue = waiting[M.name], !queue.isEmpty else { return }
    let first = newest ? queue.removeLast() : queue.removeFirst()
    waiting[M.name] = queue
    if queue.isEmpty { held.remove(M.name) }
    first.resume()
  }

  /// Waits until a call of `method` is held: true as soon as one is, false
  /// when none came within `limit` or the waiting task was cancelled. The
  /// limit only ends a test whose call never comes; one that comes ends the
  /// wait when it is held.
  func untilHeld<M: ConduitMethod>(_ method: M.Type, within limit: Duration = .seconds(10)) async -> Bool {
    await untilHeld(key: M.name, within: limit)
  }

  private func park(_ key: String, _ call: CheckedContinuation<Void, Never>) {
    waiting[key, default: []].append(call)
    for (id, watcher) in watchers where watcher.key == key { finish(id, held: true) }
  }

  private func untilHeld(key: String, within limit: Duration) async -> Bool {
    if !(waiting[key] ?? []).isEmpty { return true }
    if Task.isCancelled { return false }
    let id = UUID()
    let timer = Task { [weak self] in
      try? await Task.sleep(for: limit)
      self?.finish(id, held: false)
    }
    defer { timer.cancel() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { watchers[id] = (key, $0) }
    } onCancel: {
      Task { @MainActor [weak self] in self?.finish(id, held: false) }
    }
  }

  private func finish(_ id: UUID, held: Bool) {
    watchers.removeValue(forKey: id)?.done.resume(returning: held)
  }

  /// Stops holding `method`: for a test whose call never came, so one that
  /// comes late does not block it.
  func unhold<M: ConduitMethod>(_ method: M.Type) { held.remove(M.name) }

  /// Whether a call of `method` is held.
  func holding<M: ConduitMethod>(_ method: M.Type) -> Bool { !(waiting[M.name] ?? []).isEmpty }

  func emit(_ event: HostConnectionEvent) {
    handlers.forEach { $0(event) }
  }

  func send(_ event: ConduitEvent, named name: String) {
    emit(.event(EventEnvelope(event: name, seq: 1), .success(event)))
  }

  func count<M: ConduitMethod>(_ method: M.Type) -> Int {
    calls.filter { $0.method == M.name }.count
  }

  func params<M: ConduitMethod>(_ method: M.Type) -> [M.Params] {
    calls.filter { $0.method == M.name }.compactMap { $0.params as? M.Params }
  }
}

/// Hermes session `id` as its row named it, on the connection it was read from.
func ref(_ id: String) -> HermesSessionRef { HermesSessionRef(id: id, connection: "run1:2") }
