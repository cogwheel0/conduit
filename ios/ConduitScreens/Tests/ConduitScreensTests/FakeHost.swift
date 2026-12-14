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
      await withCheckedContinuation { waiting[M.name, default: []].append($0) }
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
      await withCheckedContinuation { waiting[path, default: []].append($0) }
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
  func untilHeld(path: String, limit: Int = 1_000) async -> Bool {
    for _ in 0..<limit {
      if holding(path: path) { return true }
      await Task.yield()
    }
    return holding(path: path)
  }

  /// Whether a fetch of `path` is held.
  func holding(path: String) -> Bool { !(waiting[path] ?? []).isEmpty }

  func answer<M: ConduitMethod>(_ method: M.Type, _ results: M.Result...) {
    answers[M.name] = results.map { .success($0) }
  }

  func fail<M: ConduitMethod>(_ method: M.Type, _ code: ErrorCode) {
    answers[M.name] = [.failure(RpcError(code: code, debugMessage: "refused"))]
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

  /// Lets the caller's tasks run until a call of `method` is held, at most
  /// `limit` turns: true once one is, false if none came. A condition, not a
  /// count of turns to hope through.
  func untilHeld<M: ConduitMethod>(_ method: M.Type, limit: Int = 1_000) async -> Bool {
    for _ in 0..<limit {
      if holding(method) { return true }
      await Task.yield()
    }
    return holding(method)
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
