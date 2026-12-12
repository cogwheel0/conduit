import XCTest

@testable import ConduitProtocol

/// The frame format against the case file the host's Dart test runs too
/// (`packages/conduit_services/test/fixtures/byte_frames.json`).
final class ByteFrameTests: XCTestCase {
  private struct Cases: Decodable {
    struct Frame: Decodable {
      var name: String
      var stream: UInt32
      var kind: String
      var flags: UInt8
      var payload: String
      var bytes: String
      var encodes: Bool
    }
    struct Malformed: Decodable {
      var name: String
      var bytes: String
      var zeros: Int
    }
    var headerLength: Int
    var maxChunk: Int
    var frames: [Frame]
    var malformed: [Malformed]
  }

  private func cases() throws -> Cases {
    let file = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // ConduitProtocolTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // ConduitProtocol
      .deletingLastPathComponent()  // ios
      .deletingLastPathComponent()  // repository root
      .appendingPathComponent("packages/conduit_services/test/fixtures/byte_frames.json")
    return try JSONDecoder().decode(Cases.self, from: Data(contentsOf: file))
  }

  private func data(_ hex: String, zeros: Int = 0) -> Data {
    var bytes = Data()
    var at = hex.startIndex
    while at < hex.endIndex {
      let next = hex.index(at, offsetBy: 2)
      bytes.append(UInt8(hex[at..<next], radix: 16)!)
      at = next
    }
    return bytes + Data(count: zeros)
  }

  func testTheHeaderAndTheLargestChunkAreTheCaseFiles() throws {
    let cases = try cases()
    XCTAssertEqual(ByteFrame.headerLength, cases.headerLength)
    XCTAssertEqual(ByteFrame.maxChunk, cases.maxChunk)
  }

  func testEachFrameDecodesAndEncodesAsTheHostsDo() throws {
    let cases = try cases()
    XCTAssertFalse(cases.frames.isEmpty)
    for entry in cases.frames {
      let bytes = data(entry.bytes)
      let frame = try ByteFrame.decode(bytes)
      XCTAssertEqual(frame.stream, entry.stream, entry.name)
      XCTAssertEqual("\(frame.kind)", entry.kind, entry.name)
      XCTAssertEqual(frame.flags, entry.flags, entry.name)
      XCTAssertEqual(frame.payload, data(entry.payload), entry.name)
      let encoded = try frame.encode()
      if entry.encodes {
        XCTAssertEqual(encoded, bytes, entry.name)
      } else {
        XCTAssertNotEqual(encoded, bytes, entry.name)
      }
    }
    // Every kind is in the file, so the order of the kinds is held too.
    XCTAssertEqual(
      Set(cases.frames.map(\.kind)), Set(ByteFrameKind.allCases.map { "\($0)" }))
  }

  func testEachMalformedFrameIsRefused() throws {
    let cases = try cases()
    XCTAssertFalse(cases.malformed.isEmpty)
    for entry in cases.malformed {
      XCTAssertThrowsError(try ByteFrame.decode(data(entry.bytes, zeros: entry.zeros)), entry.name)
    }
  }

  func testAChunkOfTheLargestSizeGoesAndOneByteMoreIsRefused() throws {
    let largest = try ByteFrame(stream: 1, kind: .chunk, payload: Data(count: ByteFrame.maxChunk))
      .encode()
    XCTAssertEqual(try ByteFrame.decode(largest).payload.count, ByteFrame.maxChunk)
    XCTAssertThrowsError(
      try ByteFrame(stream: 1, kind: .chunk, payload: Data(count: ByteFrame.maxChunk + 1)).encode())
  }
}

/// Lets the main actor's other work run until `condition` holds, at most
/// `limit` turns: a condition, not time, and a test that never sees it
/// fails rather than hangs.
@MainActor
private func until(_ condition: () -> Bool, limit: Int = 1_000) async -> Bool {
  for _ in 0..<limit {
    if condition() { return true }
    await Task.yield()
  }
  return condition()
}

/// A test's request that never reached the host.
private struct NeverSent: Error {}

/// One fetch and what it came to, once it has.
@MainActor
private final class Fetch {
  var task: Task<Void, Never>?
  var result: Result<FetchedBytes, Error>?

  init(_ fetch: @escaping @MainActor () async throws -> FetchedBytes) {
    task = Task { @MainActor in
      do {
        result = .success(try await fetch())
      } catch {
        result = .failure(error)
      }
    }
  }

  /// What it came to; a failed test when it never ends.
  func outcome(file: StaticString = #filePath, line: UInt = #line) async -> Result<
    FetchedBytes, Error
  >? {
    guard await until({ result != nil }) else {
      XCTFail("the fetch never ended", file: file, line: line)
      return nil
    }
    return result
  }

  func error(file: StaticString = #filePath, line: UInt = #line) async -> Error? {
    guard case .failure(let error)? = await outcome(file: file, line: line) else {
      XCTFail("the fetch did not fail", file: file, line: line)
      return nil
    }
    return error
  }

  func answer(file: StaticString = #filePath, line: UInt = #line) async -> FetchedBytes? {
    guard case .success(let answer)? = await outcome(file: file, line: line) else {
      XCTFail("the fetch did not succeed", file: file, line: line)
      return nil
    }
    return answer
  }
}

/// The host's side of the bytes channel: what the client sends, and the
/// host's frames pushed to the client with whether it took each.
@MainActor
private final class FakeBytes: HostMessageChannel {
  typealias Handler = @MainActor (Data?, @escaping @MainActor (Data?) -> Void) -> Void

  private(set) var handler: Handler?
  private(set) var sent: [ByteFrame] = []
  /// Answers each frame the client sends: taken (an empty reply) or not.
  var takes = true

  func send(_ message: Data, reply: @escaping @MainActor (Data?) -> Void) {
    sent.append(try! ByteFrame.decode(message))
    reply(takes ? Data() : nil)
  }

  func setMessageHandler(_ handler: Handler?) {
    self.handler = handler
  }

  /// Pushes `frame` to the client: whether it took it.
  @discardableResult
  func push(_ frame: ByteFrame) -> Bool {
    var taken: Data?
    handler?(try! frame.encode()) { taken = $0 }
    return taken != nil
  }

  func head(_ stream: UInt32, status: Int, headers: [String: String] = [:]) {
    let head = try! JSONSerialization.data(withJSONObject: ["status": status, "headers": headers])
    push(ByteFrame(stream: stream, kind: .responseHead, payload: head))
  }

  /// The streams the client opened, in order.
  var opened: [UInt32] { sent.filter { $0.kind == .open }.map(\.stream) }

  func cancels(_ stream: UInt32) -> Bool {
    sent.contains { $0.kind == .cancel && $0.stream == stream }
  }
}

@MainActor
final class ByteRouteClientTests: XCTestCase {
  private var bytes: FakeBytes!
  private var client: ByteRouteClient!
  private var fetches: [Fetch] = []

  override func setUp() async throws {
    bytes = FakeBytes()
    client = ByteRouteClient(channel: bytes)
    client.listen()
  }

  override func tearDown() async throws {
    // A fetch a failing test left waiting is let go, not left running.
    for fetch in fetches { fetch.task?.cancel() }
    fetches = []
  }

  /// A fetch under way, once its request has gone.
  private func fetching(
    _ path: String = "/recordings/r-1", query: [String: String] = [:],
    limit: Int = FetchedBytes.defaultLimit
  ) async throws -> (Fetch, UInt32) {
    let before = bytes.opened.count
    let client = client!
    let fetch = Fetch { try await client.fetch(path, query: query, limit: limit) }
    fetches.append(fetch)
    let opened = await until { [bytes] in bytes!.opened.count > before }
    guard opened else { throw NeverSent() }
    return (fetch, bytes.opened.last!)
  }

  func testAWholeBodyArrivesWithItsType() async throws {
    let (fetch, stream) = try await fetching(query: ["chatId": "c 1+", "folderId": "f/1"])
    let open = try XCTUnwrap(bytes.sent.first { $0.kind == .open })
    let request = try JSONSerialization.jsonObject(with: open.payload) as! [String: String]
    // As the host's `Uri.queryParameters` reads it back: `+` is not a space.
    XCTAssertEqual(
      request, ["method": "GET", "path": "/recordings/r-1", "query": "chatId=c%201%2B&folderId=f%2F1"])
    XCTAssertEqual(bytes.sent.last, ByteFrame(stream: stream, kind: .end))

    bytes.head(stream, status: 200, headers: ["Content-Type": "audio/wav"])
    XCTAssertTrue(bytes.push(ByteFrame(stream: stream, kind: .chunk, payload: Data([1, 2, 3]))))
    bytes.push(ByteFrame(stream: stream, kind: .end))

    let answer = await fetch.answer()
    XCTAssertEqual(answer, FetchedBytes(body: Data([1, 2, 3]), contentType: "audio/wav"))
  }

  func testAChunkedBodyIsJoinedInOrder() async throws {
    let (fetch, stream) = try await fetching()
    bytes.head(stream, status: 200)
    let first = Data(repeating: 1, count: ByteFrame.maxChunk)
    let second = Data(repeating: 2, count: ByteFrame.maxChunk)
    for part in [first, second, Data([3])] {
      bytes.push(ByteFrame(stream: stream, kind: .chunk, payload: part))
    }
    bytes.push(ByteFrame(stream: stream, kind: .end))

    let answer = await fetch.answer()
    XCTAssertEqual(answer?.body, first + second + Data([3]))
    XCTAssertEqual(answer?.contentType, "application/octet-stream")
  }

  func testARefusalIsTheCoresErrorOrOneNamedAfterItsStatus() async throws {
    let (refused, stream) = try await fetching()
    bytes.head(stream, status: 404, headers: ["content-type": "application/json"])
    bytes.push(
      ByteFrame(
        stream: stream, kind: .chunk,
        payload: Data(#"{"code":"resource.notFound","args":{"id":"r-1"}}"#.utf8)))
    bytes.push(ByteFrame(stream: stream, kind: .end))
    let error = await refused.error() as? RpcError
    XCTAssertEqual(error?.code, .notFound)
    XCTAssertEqual(error?.args, ["id": "r-1"])

    let (plain, other) = try await fetching("/nothing")
    bytes.head(other, status: 404)
    bytes.push(ByteFrame(stream: other, kind: .chunk, payload: Data("no such endpoint".utf8)))
    bytes.push(ByteFrame(stream: other, kind: .end))
    let named = await plain.error() as? RpcError
    XCTAssertEqual(named?.code, .transportHttp)
    XCTAssertEqual(named?.args, ["status": "404"])
  }

  func testAStreamTheHostFailsFailsTheFetch() async throws {
    let (fetch, stream) = try await fetching()
    bytes.push(ByteFrame(stream: stream, kind: .error, payload: Data("the route failed".utf8)))
    let error = await fetch.error() as? RpcError
    XCTAssertEqual(error?.code, .transportHttp)
    XCTAssertEqual(error?.retryable, true)
  }

  func testAnAnswerPastTheLimitIsAbandonedAndLetGo() async throws {
    let (fetch, stream) = try await fetching(limit: 5)
    bytes.head(stream, status: 200)
    bytes.push(ByteFrame(stream: stream, kind: .chunk, payload: Data([1, 2, 3])))
    bytes.push(ByteFrame(stream: stream, kind: .chunk, payload: Data([4, 5, 6])))
    bytes.push(ByteFrame(stream: stream, kind: .end))
    let error = await fetch.error() as? RpcError
    XCTAssertEqual(error?.code, .transportTooLarge)
    XCTAssertEqual(error?.args, ["limit": "5"])
    XCTAssertTrue(bytes.cancels(stream))

    // A stated length past it is refused before any of the body.
    let (stated, next) = try await fetching(limit: 5)
    bytes.head(next, status: 200, headers: ["content-length": "6"])
    bytes.push(ByteFrame(stream: next, kind: .end))
    let refused = await stated.error() as? RpcError
    XCTAssertEqual(refused?.code, .transportTooLarge)
    XCTAssertTrue(bytes.cancels(next))
  }

  /// A screen cancels its fetch when its owner changes: the host is told,
  /// the old stream's late answer is taken and dropped, and the next fetch
  /// gets a stream of its own and only its own answer.
  func testACancelledFetchTellsTheHostAndItsLateAnswerReachesNoOtherFetch() async throws {
    let (old, stream) = try await fetching()
    bytes.head(stream, status: 200)
    old.task?.cancel()
    let error = await old.error()
    XCTAssertTrue(error is CancellationError)
    XCTAssertTrue(bytes.cancels(stream))

    let (fresh, next) = try await fetching()
    XCTAssertNotEqual(next, stream)
    XCTAssertTrue(bytes.push(ByteFrame(stream: stream, kind: .chunk, payload: Data([9]))))
    bytes.push(ByteFrame(stream: stream, kind: .error, payload: Data("cancelled".utf8)))
    bytes.head(next, status: 200)
    bytes.push(ByteFrame(stream: next, kind: .chunk, payload: Data([1])))
    bytes.push(ByteFrame(stream: next, kind: .end))
    let answer = await fresh.answer()
    XCTAssertEqual(answer?.body, Data([1]))
  }

  func testAFrameTheHostDoesNotTakeFailsTheFetch() async throws {
    bytes.takes = false
    let (fetch, _) = try await fetching()
    let error = await fetch.error() as? RpcError
    XCTAssertEqual(error?.code, .transportHttp)
  }

  func testAnUnreadableFrameForAStreamEndsIt() async throws {
    let (fetch, stream) = try await fetching()
    var broken = try ByteFrame(stream: stream, kind: .chunk, payload: Data([1])).encode()
    broken.removeLast()
    var taken: Data?
    bytes.handler?(broken) { taken = $0 }
    XCTAssertNotNil(taken)
    let error = await fetch.error() as? RpcError
    XCTAssertEqual(error?.code, .transportHttp)
    XCTAssertTrue(bytes.cancels(stream))
  }

  func testStoppingFailsWhatWaitsAndTakesNothingMore() async throws {
    let (fetch, _) = try await fetching()
    client.stop(failing: RpcError(code: .daemonUnavailable))
    let error = await fetch.error() as? RpcError
    XCTAssertEqual(error?.code, .daemonUnavailable)
    XCTAssertNil(bytes.handler)
  }
}

/// The byte routes through `HostConnection`: refused without a host, and
/// failed when the host's streams go.
@MainActor
final class HostConnectionFetchTests: XCTestCase {
  private final class Control: HostMessageChannel {
    var handler: (@MainActor (JSONValue?, @escaping @MainActor (JSONValue?) -> Void) -> Void)?
    var answersHello = true
    func send(_ message: JSONValue, reply: @escaping @MainActor (JSONValue?) -> Void) {
      guard case .object(let message) = message else { return reply(nil) }
      if message["op"] == .string("hello"), answersHello { reply(Control.ready("start-a")) }
    }
    func setMessageHandler(
      _ handler: (@MainActor (JSONValue?, @escaping @MainActor (JSONValue?) -> Void) -> Void)?
    ) {
      self.handler = handler
    }
    static func ready(_ start: String) -> JSONValue {
      .object([
        "op": .string("ready"), "protocolVersion": .string(protocolVersion), "start": .string(start),
      ])
    }
  }

  private final class Rpc: HostMessageChannel {
    func send(_ message: String, reply: @escaping @MainActor (String?) -> Void) {}
    func setMessageHandler(
      _ handler: (@MainActor (String?, @escaping @MainActor (String?) -> Void) -> Void)?
    ) {}
  }

  private var control: Control!
  private var bytes: FakeBytes!
  private var connection: HostConnection!
  private var fetches: [Fetch] = []

  override func setUp() async throws {
    control = Control()
    bytes = FakeBytes()
    connection = HostConnection(
      control: control, rpc: Rpc(), bytes: bytes,
      identity: .init(clientName: "test", clientVersion: "1", locale: "en"))
  }

  override func tearDown() async throws {
    for fetch in fetches { fetch.task?.cancel() }
    fetches = []
    connection.stop()
  }

  private func fetch() -> Fetch {
    let connection = connection!
    let fetch = Fetch { try await connection.fetch("/x", query: [:], limit: 10) }
    fetches.append(fetch)
    return fetch
  }

  func testAFetchFailsAtOnceUntilTheHostIsUp() async throws {
    control.answersHello = false
    connection.start()
    let error = await fetch().error() as? RpcError
    XCTAssertEqual(error?.code, .daemonUnavailable)
    XCTAssertTrue(bytes.sent.isEmpty)
  }

  func testARestartOfTheHostFailsWhatWaits() async throws {
    connection.start()
    let waiting = fetch()
    let opened = await until { [bytes] in !bytes!.opened.isEmpty }
    guard opened else { throw NeverSent() }
    control.handler?(Control.ready("start-b")) { _ in }
    let error = await waiting.error() as? RpcError
    XCTAssertEqual(error?.code, .daemonUnavailable)
  }
}
