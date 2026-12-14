import Foundation
import os

// The client of the phone's in-app protocol host
// (`lib/platform/protocol_channel_host.dart`, contract in
// `docs/internals/phone-protocol-host.md`): its control and RPC channels, a
// session over them, a reconnect when the session ends, and the byte routes
// (`ByteRouteClient`).

/// One of the host's message channels, as a Flutter `FlutterBasicMessageChannel`
/// is: used on the main thread only.
@MainActor
public protocol HostMessageChannel<Message>: AnyObject {
  associatedtype Message

  /// Sends `message`. `reply` gets the host's answer, or nil when nothing on
  /// the host's side took it.
  func send(_ message: Message, reply: @escaping @MainActor (Message?) -> Void)

  /// Takes the host's messages, or stops taking them with nil. The handler
  /// answers every message through its reply, once.
  func setMessageHandler(
    _ handler: (@MainActor (Message?, @escaping @MainActor (Message?) -> Void) -> Void)?
  )
}

/// Why the host would not open a session: the binding's codes.
public enum HostOpenRefusal: String, Equatable, Sendable {
  /// The host could not start; the next open tries again.
  case unavailable
  /// The open was cancelled by a `close`.
  case closed
  /// A session of that name is already opening.
  case open
  /// The host is stopping.
  case stopped
  /// No answer, or one this client does not know.
  case other
}

/// Why a session ended.
public enum HostDisconnect: Equatable, Sendable {
  /// The open was refused. Nothing opens until the host's next start or
  /// `reconnect()`.
  case refused(HostOpenRefusal)
  /// The handshake failed. Nothing opens until the host's next start or
  /// `reconnect()`.
  case handshakeFailed(ErrorCode)
  /// The host ended the session. A new one opens at once if this one had
  /// connected.
  case closedByHost
  /// The host did not take a message. A new session opens at once if this
  /// one had connected.
  case sendFailed
  /// The Dart side started again; its sessions went with it. A new one opens
  /// on the new start.
  case restarted
}

/// What the connection tells its owner, on the main actor, in order.
public enum HostConnectionEvent: Sendable {
  /// A session is opening.
  case opening
  /// The session is open and handshaken: calls go through from now. A
  /// session numbers its events from 1, so whatever was shown is fetched
  /// again.
  case connected(HandshakeResponse)
  /// The session ended. Calls waiting on it failed with
  /// `rpc.daemonUnavailable`.
  case disconnected(HostDisconnect)
  /// The host speaks another protocol version, so no session opens until a
  /// start of the host that speaks this one.
  case incompatible(hostVersion: String)
  /// An event of the current session. It is acknowledged to the host once
  /// this returns, so a busy main actor is what holds the host's streaming
  /// frames back.
  case event(EventEnvelope, Result<ConduitEvent, Error>)
}

/// Where a connection stands, as its last event left it.
public enum HostConnectionState: Equatable, Sendable {
  /// Not started, or stopped.
  case idle
  /// Started, and the host has not said it is up. A build without the host
  /// stays here.
  case waiting
  case opening
  case connected
  case disconnected(HostDisconnect)
  case incompatible(hostVersion: String)
}

/// One observer of a connection's events, until it is cancelled or released.
@MainActor
public final class HostConnectionObservation {
  fileprivate var handler: ((HostConnectionEvent) -> Void)?

  fileprivate init(_ handler: @escaping (HostConnectionEvent) -> Void) {
    self.handler = handler
  }

  public func cancel() {
    handler = nil
  }
}

/// A connection to the in-app host: one session at a time, opened on each
/// start of the host and again when the host ends it.
@MainActor
public final class HostConnection {
  /// Who this client is, for the handshake.
  public struct Identity: Sendable {
    public var clientName: String
    public var clientVersion: String
    public var locale: String
    /// What the session asks the host for (`HandshakeRequest.features`);
    /// nil asks for nothing.
    public var features: [String]?

    public init(
      clientName: String, clientVersion: String, locale: String, features: [String]? = nil
    ) {
      self.clientName = clientName
      self.clientVersion = clientVersion
      self.locale = locale
      self.features = features
    }
  }

  /// The owner's handler of each event. Others observe with `observe(_:)`.
  public var onEvent: ((HostConnectionEvent) -> Void)?

  public private(set) var state: HostConnectionState = .idle
  private var observers: [WeakObservation] = []
  private var undelivered: [HostConnectionEvent] = []
  private var delivering = false

  private let control: any HostMessageChannel<JSONValue>
  private let rpc: any HostMessageChannel<String>
  private let byteRoutes: ByteRouteClient?
  private let identity: Identity
  private var started = false
  /// Counts the calls of `start()`, so an answer to an earlier one's `hello`
  /// is told from this one's.
  private var listening = 0
  /// Names the host's current start, from its `ready`; nil until the host
  /// has answered. A new one means the Dart side started again.
  public private(set) var hostStart: String?
  private var hostVersion: String?
  private var live: Session?
  private var inbound: [(message: String, reply: @MainActor (String?) -> Void)] = []
  private var draining = false
  private let signposter: OSSignposter
  private let meter: WireMeter?

  /// `signposter` takes each session's reply intervals (`RpcClient`), and
  /// `meter` counts what each session receives, for measuring. Without
  /// `bytes`, every `fetch` fails.
  public init(
    control: any HostMessageChannel<JSONValue>,
    rpc: any HostMessageChannel<String>,
    bytes: (any HostMessageChannel<Data>)? = nil,
    identity: Identity,
    signposter: OSSignposter = .disabled,
    meter: WireMeter? = nil
  ) {
    self.control = control
    self.rpc = rpc
    byteRoutes = bytes.map(ByteRouteClient.init(channel:))
    self.identity = identity
    self.signposter = signposter
    self.meter = meter
  }

  /// Whether calls go through now.
  public var isConnected: Bool { live?.ready == true }

  /// Listens on the channels and asks the host whether it is up. A host that
  /// never answers (a build without it) leaves the connection waiting, and
  /// every call fails at once.
  public func start() {
    guard !started else { return }
    started = true
    state = .waiting
    // Handlers before the first message: one the host sends to no handler
    // is lost.
    control.setMessageHandler { [weak self] message, reply in
      reply(nil)
      self?.receiveControl(message)
    }
    rpc.setMessageHandler { [weak self] message, reply in
      guard let self else { return reply("") }
      self.enqueue(message, reply)
    }
    byteRoutes?.listen()
    listening += 1
    let listening = listening
    control.send(.object(["op": .string("hello")])) { [weak self] reply in
      // The answer says which start of the host was up when this client
      // began listening. One held past a stop and a new start, or past the
      // host's own `ready`, names a start this client has moved on from.
      guard let self, self.listening == listening, self.hostStart == nil else { return }
      self.receiveControl(reply)
    }
  }

  /// Ends the session and stops listening.
  public func stop() {
    guard started else { return }
    if let live { end(live, telling: nil, reopen: false) }
    started = false
    control.setMessageHandler(nil)
    rpc.setMessageHandler(nil)
    byteRoutes?.stop(failing: RpcError(code: .daemonUnavailable, debugMessage: "stopped"))
    hostStart = nil
    hostVersion = nil
    state = .idle
  }

  /// Opens a session again after a refusal or a failed handshake.
  public func reconnect() {
    guard started, live == nil else { return }
    open()
  }

  /// Tells `handler` each event after the owner's `onEvent`, while the
  /// returned observation is kept and not cancelled. Read `state` for where
  /// the connection stands when observing begins.
  public func observe(
    _ handler: @escaping (HostConnectionEvent) -> Void
  ) -> HostConnectionObservation {
    let observation = HostConnectionObservation(handler)
    observers.append(WeakObservation(observation: observation))
    return observation
  }

  /// Calls `method` on the current session. Without one it fails at once
  /// with `rpc.daemonUnavailable` (`rpc.protocolVersionMismatch` while the
  /// host speaks another version); the next `.connected` says when to try
  /// again. A call the session ends under fails with
  /// `rpc.daemonUnavailable`.
  public func call<M: ConduitMethod>(_ method: M.Type, _ params: M.Params) async throws -> M.Result {
    if let hostVersion, hostVersion != protocolVersion {
      throw RpcError(code: .protocolVersionMismatch, debugMessage: "host \(hostVersion)")
    }
    guard let live, live.ready else {
      throw RpcError(code: .daemonUnavailable, debugMessage: "no session")
    }
    return try await live.client.call(method, params)
  }

  /// Calls `method`, which takes no params.
  public func call<M: ConduitMethod>(_ method: M.Type) async throws -> M.Result
  where M.Params == EmptyParams {
    try await call(method, EmptyParams())
  }

  /// `GET path?query` on the host's byte routes, sessions or not: the whole
  /// answer, refused past `limit` bytes. Fails at once while the host has
  /// not said it is up, as `call` does; cancelling the calling task
  /// abandons it. `path` is escaped already, as the route names it.
  public func fetch(_ path: String, query: [String: String], limit: Int) async throws
    -> FetchedBytes
  {
    if let hostVersion, hostVersion != protocolVersion {
      throw RpcError(code: .protocolVersionMismatch, debugMessage: "host \(hostVersion)")
    }
    guard started, hostStart != nil, let byteRoutes else {
      throw RpcError(code: .daemonUnavailable, debugMessage: "no host")
    }
    return try await byteRoutes.fetch(path, query: query, limit: limit)
  }

  // MARK: Control

  private func receiveControl(_ message: JSONValue?) {
    guard started, case .object(let message)? = message else { return }
    switch message["op"] {
    case .string("ready"):
      guard case .string(let start)? = message["start"],
        case .string(let version)? = message["protocolVersion"]
      else { return }
      ready(start: start, version: version)
    case .string("closed"):
      guard case .string(let id)? = message["session"], let live, live.id == id else { return }
      end(live, telling: .closedByHost)
    default:
      break
    }
  }

  /// The host is up. The answer to `hello` and the host's own `ready` name the
  /// same start, so only a new start opens a session.
  private func ready(start: String, version: String) {
    guard start != hostStart else { return }
    let restarted = hostStart != nil
    hostStart = start
    hostVersion = version
    if let live {
      end(live, telling: restarted ? .restarted : nil, reopen: false, closeOnHost: false)
    }
    // The Dart side's byte streams went with its last start.
    if restarted {
      byteRoutes?.failAll(RpcError(code: .daemonUnavailable, debugMessage: "the host started again"))
    }
    guard version == protocolVersion else {
      emit(.incompatible(hostVersion: version))
      return
    }
    open()
  }

  private func open() {
    guard started, live == nil, hostStart != nil, hostVersion == protocolVersion else { return }
    let session = Session(
      id: "phone-\(UUID().uuidString)", connection: self, signposter: signposter, meter: meter)
    live = session
    emit(.opening)
    // The owner may have stopped in that event. Its close reached a host
    // that had no such session yet, so an open sent now would never end.
    guard live === session else { return }
    control.send(.object(["op": .string("open"), "session": .string(session.id)])) {
      [weak self] reply in
      guard let self else { return }
      let ok: Bool
      if case .object(let reply)? = reply, reply["ok"] == .bool(true) { ok = true } else { ok = false }
      guard self.live === session else {
        // Opened for a session this client has since let go.
        if ok { self.closeOnHost(session.id) }
        return
      }
      guard ok else {
        var code = HostOpenRefusal.other
        if case .object(let reply)? = reply, case .string(let raw)? = reply["error"] {
          code = HostOpenRefusal(rawValue: raw) ?? .other
        }
        self.end(session, telling: .refused(code), reopen: false, closeOnHost: false)
        return
      }
      Task { await self.handshake(session) }
    }
  }

  private func handshake(_ session: Session) async {
    let request = HandshakeRequest(
      protocolVersion: protocolVersion,
      clientName: identity.clientName,
      clientVersion: identity.clientVersion,
      windowKind: .main,
      locale: identity.locale,
      features: identity.features
    )
    do {
      let response = try await session.client.call(Methods.SystemHandshake.self, request)
      guard live === session else { return }
      session.ready = true
      emit(.connected(response))
    } catch {
      guard live === session else { return }
      end(session, telling: .handshakeFailed((error as? RpcError)?.code ?? .internal), reopen: false)
    }
  }

  /// Ends `session`: its waiting calls fail, the host is told unless it
  /// ended it, and a session that was in use is replaced at once.
  private func end(
    _ session: Session,
    telling reason: HostDisconnect?,
    reopen: Bool? = nil,
    closeOnHost: Bool = true
  ) {
    guard live === session else { return }
    live = nil
    let wasReady = session.ready
    let error = RpcError(code: .daemonUnavailable, debugMessage: "session ended")
    Task { await session.client.failAll(error) }
    if closeOnHost, reason != .closedByHost { self.closeOnHost(session.id) }
    if let reason { emit(.disconnected(reason)) }
    // Only a session that was in use is replaced by itself, so a host that
    // ends every session at once does not make this loop.
    if reopen ?? wasReady { open() }
  }

  private func emit(_ event: HostConnectionEvent) {
    switch event {
    case .opening: state = .opening
    case .connected: state = .connected
    case .disconnected(let reason): state = .disconnected(reason)
    case .incompatible(let hostVersion): state = .incompatible(hostVersion: hostVersion)
    case .event: break
    }
    // One event reaches everyone before the next: a listener that acts in
    // its callback (a reconnect) raises another, which waits its turn.
    undelivered.append(event)
    guard !delivering else { return }
    delivering = true
    defer { delivering = false }
    while !undelivered.isEmpty {
      let next = undelivered.removeFirst()
      onEvent?(next)
      observers.removeAll { $0.observation == nil }
      for observer in observers { observer.observation?.handler?(next) }
    }
  }

  private func closeOnHost(_ id: String) {
    guard started else { return }
    control.send(.object(["op": .string("close"), "session": .string(id)])) { _ in }
  }

  // MARK: RPC

  /// The host's messages, taken one at a time and each answered only once
  /// the client has handled it: the answer is the acknowledgement the host's
  /// backpressure counts.
  private func enqueue(_ message: String?, _ reply: @escaping @MainActor (String?) -> Void) {
    guard let message else { return reply("") }
    inbound.append((message, reply))
    guard !draining else { return }
    draining = true
    Task { await drain() }
  }

  private func drain() async {
    while !inbound.isEmpty {
      let (message, reply) = inbound.removeFirst()
      await take(message)
      reply("")
    }
    draining = false
  }

  private func take(_ message: String) async {
    guard let newline = message.firstIndex(of: "\n"),
      let session = live,
      message[..<newline] == session.id
    else { return }
    await session.client.receive(Data(message[message.index(after: newline)...].utf8))
    let events = session.inbox.take()
    // Events of a session that ended meanwhile are not this session's.
    guard live === session else { return }
    for (envelope, event) in events {
      emit(.event(envelope, event))
      guard live === session else { return }
    }
  }

  fileprivate func send(_ frame: Data, on id: String) async throws {
    guard let session = live, session.id == id else {
      throw RpcError(code: .daemonUnavailable, debugMessage: "session ended")
    }
    let message = "\(session.id)\n\(String(decoding: frame, as: UTF8.self))"
    let taken: Bool = await withCheckedContinuation { continuation in
      // "" is taken; "closed", "malformed" or no answer at all is not.
      rpc.send(message) { reply in continuation.resume(returning: reply == "") }
    }
    guard taken else {
      end(session, telling: .sendFailed)
      throw RpcError(code: .daemonUnavailable, debugMessage: "message not taken")
    }
  }
}

private struct WeakObservation {
  weak var observation: HostConnectionObservation?
}

/// One session on the host.
@MainActor
private final class Session {
  let id: String
  let inbox: EventInbox
  let client: RpcClient
  var ready = false

  init(id: String, connection: HostConnection, signposter: OSSignposter, meter: WireMeter?) {
    self.id = id
    let inbox = EventInbox()
    self.inbox = inbox
    client = RpcClient(
      transport: SessionTransport(session: id, connection: connection),
      onEvent: { inbox.append($0, $1) },
      signposter: signposter,
      meter: meter
    )
  }
}

/// Events `RpcClient` decoded from a frame, until the main actor hands them
/// on: the client calls `onEvent` on its own executor.
private final class EventInbox: @unchecked Sendable {
  private let lock = NSLock()
  private var events: [(EventEnvelope, Result<ConduitEvent, Error>)] = []

  func append(_ envelope: EventEnvelope, _ event: Result<ConduitEvent, Error>) {
    lock.lock()
    events.append((envelope, event))
    lock.unlock()
  }

  func take() -> [(EventEnvelope, Result<ConduitEvent, Error>)] {
    lock.lock()
    defer { lock.unlock() }
    let taken = events
    events.removeAll()
    return taken
  }
}

private struct SessionTransport: RpcTransport {
  let session: String
  weak var connection: HostConnection?

  func send(_ frame: Data) async throws {
    guard let connection else {
      throw RpcError(code: .daemonUnavailable, debugMessage: "session ended")
    }
    try await connection.send(frame, on: session)
  }
}
