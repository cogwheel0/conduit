import XCTest

@testable import ConduitProtocol

/// Wakes waiting tests when something they wait on may have changed. No
/// test waits on time: each waits for the milestone itself.
@MainActor
private final class Milestones {
  private var waiting: [(condition: () -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

  func poke() {
    let ready = waiting.filter { $0.condition() }
    waiting.removeAll { $0.condition() }
    for waiter in ready { waiter.continuation.resume() }
  }

  func until(_ condition: @escaping () -> Bool) async {
    if condition() { return }
    await withCheckedContinuation { waiting.append((condition, $0)) }
  }
}

@MainActor
private final class FakeChannel<Message>: HostMessageChannel {
  typealias Handler = @MainActor (Message?, @escaping @MainActor (Message?) -> Void) -> Void

  private(set) var handler: Handler?
  var onSend: @MainActor (Message, @escaping @MainActor (Message?) -> Void) -> Void = { $1(nil) }

  func send(_ message: Message, reply: @escaping @MainActor (Message?) -> Void) {
    onSend(message, reply)
  }

  func setMessageHandler(_ handler: Handler?) {
    self.handler = handler
  }
}

/// The Dart binding as the client sees it: `lib/platform/protocol_channel_host.dart`
/// over `InProcessSession`, with the session's hold of streaming frames.
@MainActor
private final class FakeHost {
  let control = FakeChannel<JSONValue>()
  let rpc = FakeChannel<String>()
  let milestones: Milestones

  var start = "start-a"
  var version = protocolVersion
  var answersHello = true
  var openError: String?
  var failsHandshake = false
  /// The next message the client sends is not taken (a null reply).
  var dropsNextMessage = false
  /// Methods the host takes and does not answer.
  var holds: Set<String> = []
  /// Unacknowledged messages past which `turn.delta` frames are held.
  var limit = Int.max

  private(set) var session: String?
  private(set) var hellos = 0
  private(set) var opens: [String] = []
  private(set) var closes: [String] = []
  private(set) var methods: [String] = []
  private(set) var handshakes: [HandshakeRequest] = []
  private(set) var unacknowledged = 0
  private(set) var mostHeld = 0
  /// For each acknowledgement, how many events the client had handed on.
  private(set) var acknowledgedAfter: [Int] = []
  var delivered: () -> Int = { 0 }

  private var seq = 0
  private var held: [(messageId: String, text: String)] = []

  init(milestones: Milestones) {
    self.milestones = milestones
    control.onSend = { [unowned self] message, reply in self.takeControl(message, reply) }
    rpc.onSend = { [unowned self] message, reply in self.takeRpc(message, reply) }
  }

  var readyMessage: JSONValue {
    .object([
      "op": .string("ready"), "protocolVersion": .string(version), "start": .string(start),
    ])
  }

  /// The binding's `ready` when it starts.
  func sayReady() {
    control.handler?(readyMessage) { _ in }
  }

  /// A hot restart: the Dart side's sessions are gone, and it starts again.
  func restart(as start: String) {
    session = nil
    seq = 0
    self.start = start
    sayReady()
  }

  /// The session ends on the host's side, as a failed send of its own ends it.
  func endSession() {
    guard let id = session else { return }
    session = nil
    control.handler?(.object(["op": .string("closed"), "session": .string(id)])) { _ in }
  }

  private func takeControl(_ message: JSONValue, _ reply: @escaping @MainActor (JSONValue?) -> Void) {
    defer { milestones.poke() }
    guard case .object(let message) = message, case .string(let op)? = message["op"] else {
      return reply(nil)
    }
    let id: String? = if case .string(let id)? = message["session"] { id } else { nil }
    switch op {
    case "hello":
      hellos += 1
      // Without the define nothing on the Dart side listens: no answer.
      if answersHello { reply(readyMessage) }
    case "open":
      guard let id else { return reply(nil) }
      if let openError { return reply(.object(["error": .string(openError)])) }
      opens.append(id)
      session = id
      seq = 0
      reply(.object(["ok": .bool(true)]))
    case "close":
      if let id { closes.append(id) }
      if session == id { session = nil }
      reply(.object(["ok": .bool(true)]))
    default:
      reply(.object(["error": .string("no such request")]))
    }
  }

  private func takeRpc(_ message: String, _ reply: @escaping @MainActor (String?) -> Void) {
    defer { milestones.poke() }
    if dropsNextMessage {
      dropsNextMessage = false
      return reply(nil)
    }
    guard let newline = message.firstIndex(of: "\n") else { return reply("malformed") }
    guard String(message[..<newline]) == session, let id = session else { return reply("closed") }
    reply("")
    guard
      case .object(let request) = try! JSONDecoder().decode(
        JSONValue.self, from: Data(message[message.index(after: newline)...].utf8)),
      case .string(let method)? = request["method"], let requestId = request["id"]
    else { return XCTFail("not a request") }
    methods.append(method)
    if holds.contains(method) { return }
    switch method {
    case Methods.SystemHandshake.name:
      handshakes.append(try! request["params"]!.decode(HandshakeRequest.self))
      if failsHandshake {
        return push(
          to: id,
          .object([
            "jsonrpc": .string("2.0"), "id": requestId,
            "error": RpcError(code: .protocolVersionMismatch).errorObject.json,
          ]))
      }
      answer(id, requestId, try! Goldens.json("handshakeResponse.json"))
    case Methods.ChatsList.name:
      answer(id, requestId, try! Goldens.json("chatList.json"))
    default:
      answer(id, requestId, .object([:]))
    }
  }

  private func answer(_ session: String, _ requestId: JSONValue, _ result: JSONValue) {
    push(to: session, .object(["jsonrpc": .string("2.0"), "id": requestId, "result": result]))
  }

  /// A `turn.delta` the services publish: held past the limit, each held
  /// frame replaced by the next for the same answer, and numbered only when
  /// it goes.
  func publishDelta(messageId: String, text: String) {
    if unacknowledged >= limit {
      held.removeAll { $0.messageId == messageId }
      held.append((messageId, text))
      mostHeld = max(mostHeld, held.count)
      return
    }
    sendDelta(messageId: messageId, text: text)
  }

  private func sendDelta(messageId: String, text: String) {
    guard let session else { return }
    seq += 1
    push(
      to: session,
      .object([
        "jsonrpc": .string("2.0"), "method": .string("event"),
        "params": .object([
          "event": .string("turn.delta"), "seq": .int(Int64(seq)), "scope": .string("chat-tide"),
          "payload": .object([
            "chatId": .string("chat-tide"), "messageId": .string(messageId), "text": .string(text),
          ]),
        ]),
      ]))
  }

  private func push(to session: String, _ message: JSONValue) {
    let json = String(decoding: try! JSONEncoder().encode(message), as: UTF8.self)
    guard let handler = rpc.handler else { return }
    unacknowledged += 1
    handler("\(session)\n\(json)") { [unowned self] reply in
      XCTAssertEqual(reply, "")
      self.unacknowledged -= 1
      self.acknowledgedAfter.append(self.delivered())
      while self.unacknowledged < self.limit, !self.held.isEmpty {
        let next = self.held.removeFirst()
        self.sendDelta(messageId: next.messageId, text: next.text)
      }
      self.milestones.poke()
    }
  }
}

extension ErrorObject {
  fileprivate var json: JSONValue { try! JSONValue(encoding: self) }
}

@MainActor
final class HostConnectionTests: XCTestCase {
  private var milestones: Milestones!
  private var host: FakeHost!
  private var connection: HostConnection!
  private var events: [HostConnectionEvent] = []

  override func setUp() async throws {
    milestones = Milestones()
    host = FakeHost(milestones: milestones)
    connection = HostConnection(
      control: host.control,
      rpc: host.rpc,
      identity: .init(clientName: "kit-test", clientVersion: "1", locale: "en")
    )
    events = []
    connection.onEvent = { [unowned self] event in
      dispatchPrecondition(condition: .onQueue(.main))
      self.events.append(event)
      self.milestones.poke()
    }
    host.delivered = { [unowned self] in self.deltas.count }
  }

  private var connects: Int {
    events.filter { if case .connected = $0 { true } else { false } }.count
  }

  private var disconnects: [HostDisconnect] {
    events.compactMap { if case .disconnected(let reason) = $0 { reason } else { nil } }
  }

  private var deltas: [(seq: Int, text: String)] {
    events.compactMap {
      guard case .event(let envelope, .success(.turnDelta(let delta))) = $0 else { return nil }
      return (envelope.seq, delta.text)
    }
  }

  private func connected(_ count: Int = 1) async {
    await milestones.until { self.connects >= count }
  }

  private func expectFailure<T>(
    _ code: ErrorCode, file: StaticString = #filePath, line: UInt = #line,
    _ call: () async throws -> T
  ) async {
    do {
      _ = try await call()
      XCTFail("the call succeeded", file: file, line: line)
    } catch let error as RpcError {
      XCTAssertEqual(error.code, code, file: file, line: line)
    } catch {
      XCTFail("not an RpcError: \(error)", file: file, line: line)
    }
  }

  func testItOpensOnceForAStartHandshakesAndCalls() async throws {
    XCTAssertEqual(connection.state, .idle)
    connection.start()
    // The binding's own ready and the answer to hello name the same start.
    host.sayReady()
    await connected()
    host.sayReady()

    XCTAssertEqual(host.hellos, 1)
    XCTAssertEqual(host.opens.count, 1)
    XCTAssertEqual(host.handshakes.first?.protocolVersion, protocolVersion)
    XCTAssertEqual(host.handshakes.first?.windowKind, .main)

    let list = try await connection.call(Methods.ChatsList.self)
    guard case .object(let golden) = try Goldens.json("chatList.json"),
      case .array(let chats)? = golden["chats"]
    else { return XCTFail("chatList.json has no chats") }
    XCTAssertEqual(list.chats.count, chats.count)
    XCTAssertEqual(host.opens.count, 1)
    XCTAssertTrue(disconnects.isEmpty)
    XCTAssertEqual(connection.state, .connected)
  }

  func testASessionTheHostEndsIsReplacedAndItsWaitingCallsFail() async throws {
    connection.start()
    await connected()
    let first = host.session
    host.holds = [Methods.ChatsList.name]
    let call = Task { try await connection.call(Methods.ChatsList.self) }
    await milestones.until { self.host.methods.contains(Methods.ChatsList.name) }

    host.endSession()
    await expectFailure(.daemonUnavailable) { try await call.value }
    await connected(2)

    XCTAssertEqual(disconnects, [.closedByHost])
    XCTAssertEqual(host.opens.count, 2)
    XCTAssertNotEqual(host.session, first)
    // The host ended it, so the client does not close it again.
    XCTAssertTrue(host.closes.isEmpty)
    host.holds = []
    _ = try await connection.call(Methods.ChatsList.self)
  }

  func testAFailedSendEndsTheSessionAndANewOneOpens() async throws {
    connection.start()
    await connected()
    let first = try XCTUnwrap(host.session)

    host.dropsNextMessage = true
    await expectFailure(.daemonUnavailable) { try await connection.call(Methods.ChatsList.self) }
    await connected(2)

    XCTAssertEqual(disconnects, [.sendFailed])
    XCTAssertEqual(host.closes, [first])
    XCTAssertEqual(host.opens.count, 2)
    _ = try await connection.call(Methods.ChatsList.self)
  }

  func testARestartOfTheDartSideOpensANewSessionOnItsStart() async throws {
    connection.start()
    await connected()
    host.holds = [Methods.ChatsList.name]
    let call = Task { try await connection.call(Methods.ChatsList.self) }
    await milestones.until { self.host.methods.contains(Methods.ChatsList.name) }

    host.restart(as: "start-b")
    await expectFailure(.daemonUnavailable) { try await call.value }
    await connected(2)

    XCTAssertEqual(disconnects, [.restarted])
    XCTAssertEqual(host.opens.count, 2)
    // Its sessions went with the old start: nothing to close.
    XCTAssertTrue(host.closes.isEmpty)
    // A second ready for the new start opens nothing more.
    host.sayReady()
    XCTAssertEqual(host.opens.count, 2)
  }

  func testAHostOfAnotherVersionGetsNoSession() async throws {
    host.version = "0.0.1"
    connection.start()
    await milestones.until { !self.events.isEmpty }

    guard case .incompatible(let version)? = events.first else {
      return XCTFail("not incompatible: \(events)")
    }
    XCTAssertEqual(version, "0.0.1")
    XCTAssertEqual(connection.state, .incompatible(hostVersion: "0.0.1"))
    XCTAssertTrue(host.opens.isEmpty)
    await expectFailure(.protocolVersionMismatch) { try await connection.call(Methods.ChatsList.self) }

    // A start that speaks this version is served.
    host.version = protocolVersion
    host.restart(as: "start-b")
    await connected()
    _ = try await connection.call(Methods.ChatsList.self)
  }

  func testWithoutAHostCallsFailAtOnceAndNothingOpens() async throws {
    host.answersHello = false
    connection.start()

    await expectFailure(.daemonUnavailable) { try await connection.call(Methods.ChatsList.self) }
    XCTAssertEqual(host.hellos, 1)
    XCTAssertTrue(host.opens.isEmpty)
    XCTAssertTrue(events.isEmpty)
    XCTAssertEqual(connection.state, .waiting)
  }

  func testARefusedOpenWaitsUntilReconnect() async throws {
    host.openError = "unavailable"
    connection.start()
    await milestones.until { !self.disconnects.isEmpty }

    XCTAssertEqual(disconnects, [.refused(.unavailable)])
    XCTAssertEqual(connection.state, .disconnected(.refused(.unavailable)))
    XCTAssertTrue(host.opens.isEmpty)
    await expectFailure(.daemonUnavailable) { try await connection.call(Methods.ChatsList.self) }

    host.openError = nil
    connection.reconnect()
    await connected()
  }

  func testAnObserverThatReconnectsDoesNotPutLaterObserversOutOfOrder() async throws {
    host.openError = "unavailable"
    var reconnected = false
    let first = connection.observe { [unowned self] event in
      guard case .disconnected(.refused) = event, !reconnected else { return }
      reconnected = true
      self.host.openError = nil
      self.connection.reconnect()
    }
    var heard: [String] = []
    let second = connection.observe { event in
      switch event {
      case .opening: heard.append("opening")
      case .disconnected: heard.append("disconnected")
      case .connected: heard.append("connected")
      default: break
      }
    }
    connection.start()
    await connected()

    XCTAssertEqual(heard, ["opening", "disconnected", "opening", "connected"])
    withExtendedLifetime((first, second)) {}
  }

  func testAFailedHandshakeEndsTheSessionAndDoesNotLoop() async throws {
    host.failsHandshake = true
    connection.start()
    await milestones.until { !self.disconnects.isEmpty }

    XCTAssertEqual(disconnects, [.handshakeFailed(.protocolVersionMismatch)])
    XCTAssertEqual(host.opens.count, 1)
    await milestones.until { self.host.closes.count == 1 }
    XCTAssertEqual(host.closes, host.opens)
  }

  func testStoppingClosesTheSessionAndFailsWaitingCalls() async throws {
    connection.start()
    await connected()
    let id = host.session
    host.holds = [Methods.ChatsList.name]
    let call = Task { try await connection.call(Methods.ChatsList.self) }
    await milestones.until { self.host.methods.contains(Methods.ChatsList.name) }

    connection.stop()
    await expectFailure(.daemonUnavailable) { try await call.value }
    XCTAssertEqual(host.closes, [id].compactMap { $0 })
    XCTAssertNil(host.control.handler)
    XCTAssertNil(host.rpc.handler)
    XCTAssertEqual(connection.state, .idle)
  }

  func testObserversHearEachEventAfterTheOwnerUntilTheyLetGo() async throws {
    var order: [String] = []
    connection.onEvent = { [unowned self] event in
      if case .connected = event { order.append("owner") }
      self.events.append(event)
      self.milestones.poke()
    }
    var kept: [HostConnectionState] = []
    let observation = connection.observe { [unowned self] event in
      kept.append(self.connection.state)
      if case .connected = event { order.append("observer") }
    }
    var released = 0
    _ = connection.observe { _ in released += 1 }

    connection.start()
    await connected()
    XCTAssertEqual(kept, [.opening, .connected])
    XCTAssertEqual(order, ["owner", "observer"])
    XCTAssertEqual(released, 0)

    // The host ends the session: it is replaced at once.
    observation.cancel()
    host.endSession()
    await connected(2)
    XCTAssertEqual(kept, [.opening, .connected])
    XCTAssertEqual(connection.state, .connected)
  }

  func testStoppingAsASessionOpensAsksTheHostForNone() async throws {
    connection.onEvent = { [unowned self] event in
      self.events.append(event)
      if case .opening = event { self.connection.stop() }
    }
    connection.start()

    // A close the host gets before the open does nothing there, so an open
    // sent after it would stay open with nobody to end it.
    XCTAssertTrue(host.opens.isEmpty)
    XCTAssertNil(host.session)
  }

  func testAnAnswerToAnEarlierStartOfTheClientIsIgnored() async throws {
    // The host holds its answer to the first hello.
    let answer = host.control.onSend
    var held: (@MainActor (JSONValue?) -> Void)?
    host.control.onSend = { message, reply in
      if held == nil, case .object(let fields) = message, fields["op"] == .string("hello") {
        held = reply
        return
      }
      answer(message, reply)
    }
    connection.start()
    let late = host.readyMessage
    connection.stop()

    host.start = "start-b"
    connection.start()
    await connected()
    held?(late)

    XCTAssertEqual(connection.hostStart, "start-b")
    XCTAssertEqual(host.opens.count, 1)
    XCTAssertTrue(disconnects.isEmpty)
  }

  func testAnAnswerToHelloAfterTheHostsOwnReadyIsIgnored() async throws {
    let answer = host.control.onSend
    var held: (@MainActor (JSONValue?) -> Void)?
    host.control.onSend = { message, reply in
      if held == nil, case .object(let fields) = message, fields["op"] == .string("hello") {
        held = reply
        return
      }
      answer(message, reply)
    }
    connection.start()
    let late = host.readyMessage

    // The Dart side starts again and says so before the held answer lands.
    host.start = "start-b"
    host.sayReady()
    await connected()
    held?(late)

    XCTAssertEqual(connection.hostStart, "start-b")
    XCTAssertEqual(host.opens.count, 1)
    XCTAssertTrue(disconnects.isEmpty)
  }

  func testASlowClientMakesTheHostHoldDeltasAndCatchesUpInOrder() async throws {
    host.limit = 2
    connection.start()
    await connected()

    // Published in one turn of the main actor, so the client has handled
    // none of them yet and acknowledged nothing.
    for text in ["The", "The tide", "The tide turns", "The tide turns at", "The tide turns at dusk"] {
      host.publishDelta(messageId: "answer-1", text: text)
    }
    XCTAssertEqual(host.mostHeld, 1)
    // Waits on the acknowledgements alone, so a frame acknowledged and not
    // handed on fails the checks below and does not leave this waiting.
    await milestones.until { self.host.unacknowledged == 0 }

    // The first two, then only the latest state of what was held, numbered
    // without a gap.
    XCTAssertEqual(deltas.map(\.text), ["The", "The tide", "The tide turns at dusk"])
    XCTAssertEqual(deltas.map(\.seq), [1, 2, 3])
    // Each acknowledgement came after the client handed the frame on.
    XCTAssertEqual(Array(host.acknowledgedAfter.suffix(3)), [1, 2, 3])

    // Caught up: the next goes at once.
    host.publishDelta(messageId: "answer-1", text: "The tide turns at dusk.")
    await milestones.until { self.host.unacknowledged == 0 }
    XCTAssertEqual(deltas.count, 4)
    XCTAssertEqual(deltas.last?.seq, 4)
  }
}
