import Foundation

// The client side of the byte routes on the phone's in-app host: the frames
// of `packages/conduit_services/lib/src/byte_frames.dart` over the
// `conduit/protocol/bytes` channel, served by `InProcessProtocolHost`
// (contract in `docs/internals/phone-protocol-host.md`).

/// What a byte frame says. The wire value is the index, so the order is
/// part of the format.
public enum ByteFrameKind: UInt8, CaseIterable, Sendable {
  case open, chunk, end, cancel, responseHead, error
}

/// One frame of the byte routes: a 12-byte header (big-endian: the stream
/// as u32, the kind, the flags, two reserved bytes, the payload's length as
/// u32), then the payload.
public struct ByteFrame: Equatable, Sendable {
  public static let headerLength = 12
  /// The most a body chunk carries.
  public static let maxChunk = 64 * 1024

  public var stream: UInt32
  public var kind: ByteFrameKind
  public var flags: UInt8
  public var payload: Data

  public init(stream: UInt32, kind: ByteFrameKind, flags: UInt8 = 0, payload: Data = Data()) {
    self.stream = stream
    self.kind = kind
    self.flags = flags
    self.payload = payload
  }

  public struct Malformed: Error, Equatable {
    public var reason: String
  }

  /// Refuses a chunk over `maxChunk`, as the host does.
  public func encode() throws -> Data {
    if kind == .chunk, payload.count > Self.maxChunk {
      throw Malformed(reason: "a body chunk of \(payload.count) bytes is over \(Self.maxChunk)")
    }
    var bytes = Data(capacity: Self.headerLength + payload.count)
    bytes.append(contentsOf: Self.bigEndian(stream))
    bytes.append(kind.rawValue)
    bytes.append(flags)
    bytes.append(contentsOf: [0, 0])
    bytes.append(contentsOf: Self.bigEndian(UInt32(payload.count)))
    bytes.append(payload)
    return bytes
  }

  /// Refuses a frame shorter than its header, of an unknown kind, whose
  /// length is not what follows the header, or a chunk over `maxChunk`.
  public static func decode(_ bytes: Data) throws -> ByteFrame {
    guard bytes.count >= headerLength else {
      throw Malformed(reason: "a byte frame is shorter than its header")
    }
    let header = [UInt8](bytes.prefix(headerLength))
    guard let kind = ByteFrameKind(rawValue: header[4]) else {
      throw Malformed(reason: "unknown byte frame kind \(header[4])")
    }
    let length = Int(uint32(header, at: 8))
    guard length == bytes.count - headerLength else {
      throw Malformed(reason: "a byte frame says another length")
    }
    if kind == .chunk, length > maxChunk {
      throw Malformed(reason: "a body chunk of \(length) bytes is over \(maxChunk)")
    }
    return ByteFrame(
      stream: uint32(header, at: 0), kind: kind, flags: header[5],
      payload: Data(bytes.dropFirst(headerLength)))
  }

  /// The stream a frame names, read without decoding the rest.
  static func stream(of bytes: Data) -> UInt32? {
    guard bytes.count >= 4 else { return nil }
    return uint32([UInt8](bytes.prefix(4)), at: 0)
  }

  private static func bigEndian(_ value: UInt32) -> [UInt8] {
    [UInt8(value >> 24 & 0xff), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
  }

  private static func uint32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
  }
}

/// A byte route's answer with a success status.
public struct FetchedBytes: Equatable, Sendable {
  /// The largest answer a byte route on the phone gives: a file
  /// (`FilesService.maxFileBytes`, 50 MiB). A saved recording is at most
  /// ten minutes, about 19 MiB.
  public static let defaultLimit = 50 * 1024 * 1024

  public var body: Data
  public var contentType: String

  public init(body: Data, contentType: String) {
    self.body = body
    self.contentType = contentType
  }
}

extension ErrorCode {
  /// Client-side, as the Mac's link names it: the byte stream failed below
  /// the route's answer, or the route answered a failure without the core's
  /// error (`args["status"]` then holds its status).
  public static let transportHttp = ErrorCode.other("transport.http")
  /// Client-side: the answer passed the caller's limit, so it was abandoned
  /// (`args["limit"]`).
  public static let transportTooLarge = ErrorCode.other("transport.tooLarge")
}

/// `GET` requests on the host's byte routes, each a stream of frames.
///
/// An answer is kept in memory only, up to the caller's limit, and handed
/// to the caller whole: nothing is written to disk. A fetch whose task is
/// cancelled tells the host at once and lets go of what it had received.
/// A stream number is used once: one this side cancelled stays taken until
/// the host's last frame for it, so a late frame never reaches a new fetch.
@MainActor
final class ByteRouteClient {
  private let channel: any HostMessageChannel<Data>
  private var next: UInt32 = 1
  private var streams: [UInt32: Pending] = [:]
  /// Streams this side gave up on whose last frame from the host is still
  /// to come.
  private var retired: Set<UInt32> = []

  init(channel: any HostMessageChannel<Data>) {
    self.channel = channel
  }

  func listen() {
    channel.setMessageHandler { [weak self] message, reply in
      // Answered once handled: the host sends a stream's next frame only
      // then. With nobody here, nothing is taken and the host ends the
      // stream.
      guard let self else { return reply(nil) }
      if let message { self.receive(message) }
      reply(Data())
    }
  }

  /// Stops listening; what is waiting fails with `error`.
  func stop(failing error: RpcError) {
    channel.setMessageHandler(nil)
    failAll(error)
  }

  /// Fails what is waiting: the host's streams are gone with it.
  func failAll(_ error: RpcError) {
    let waiting = streams.values
    streams.removeAll()
    retired.removeAll()
    for pending in waiting { pending.finish(.failure(error)) }
  }

  func fetch(_ path: String, query: [String: String], limit: Int) async throws -> FetchedBytes {
    try Task.checkCancellation()
    let id = allocate()
    let pending = Pending(limit: limit)
    streams[id] = pending
    let open: Data
    do {
      open = try JSONEncoder().encode(
        OpenRequest(method: "GET", path: path, query: query.isEmpty ? nil : Self.encode(query)))
    } catch {
      streams[id] = nil
      throw RpcError.internal("the request could not be written")
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        pending.continuation = continuation
        send(ByteFrame(stream: id, kind: .open, payload: open), of: id)
        send(ByteFrame(stream: id, kind: .end), of: id)
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.abandon(id, with: CancellationError()) }
    }
  }

  // MARK: Frames

  private func receive(_ message: Data) {
    let frame: ByteFrame
    do {
      frame = try ByteFrame.decode(message)
    } catch {
      // One whose stream can be named ends it: its answer cannot be whole.
      if let id = ByteFrame.stream(of: message) {
        abandon(id, with: Self.transport("a frame of this stream could not be read"))
      }
      return
    }
    let id = frame.stream
    if retired.contains(id) {
      if frame.kind == .end || frame.kind == .error { retired.remove(id) }
      return
    }
    guard let pending = streams[id] else { return }
    switch frame.kind {
    case .responseHead:
      guard pending.status == nil, let head = try? JSONDecoder().decode(Head.self, from: frame.payload)
      else { return abandon(id, with: Self.transport("an answer's head could not be read")) }
      pending.status = head.status
      pending.headers = Dictionary(
        head.headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
      if let length = pending.headers["content-length"].flatMap(Int.init), length > pending.limit {
        abandon(id, with: Self.tooLarge(pending.limit))
      }
    case .chunk:
      guard pending.status != nil else {
        return abandon(id, with: Self.transport("a body came before its head"))
      }
      guard pending.body.count + frame.payload.count <= pending.limit else {
        return abandon(id, with: Self.tooLarge(pending.limit))
      }
      pending.body.append(frame.payload)
    case .end:
      streams[id] = nil
      guard let status = pending.status else {
        return pending.finish(.failure(Self.transport("an answer ended without its head")))
      }
      pending.finish(Self.answer(status: status, headers: pending.headers, body: pending.body))
    case .error:
      streams[id] = nil
      pending.finish(.failure(Self.transport(String(decoding: frame.payload, as: UTF8.self))))
    case .cancel, .open:
      // The host has its answer: the rest of a body is not wanted, and a
      // `GET` sends none. A client opens; the host does not.
      break
    }
  }

  private func send(_ frame: ByteFrame, of id: UInt32) {
    guard let data = try? frame.encode() else {
      return abandon(id, with: RpcError.internal("a frame could not be written"))
    }
    channel.send(data) { [weak self] reply in
      // Not taken: the host is not there to answer it.
      if reply == nil { self?.abandon(id, with: Self.transport("a frame was not taken")) }
    }
  }

  /// Ends stream `id` on this side with `error`, and tells the host so.
  private func abandon(_ id: UInt32, with error: Error) {
    guard let pending = streams.removeValue(forKey: id) else { return }
    retired.insert(id)
    if let cancel = try? ByteFrame(stream: id, kind: .cancel).encode() {
      channel.send(cancel) { _ in }
    }
    pending.finish(.failure(error))
  }

  private func allocate() -> UInt32 {
    while true {
      let id = next
      next = next == .max ? 1 : next + 1
      if streams[id] == nil, !retired.contains(id) { return id }
    }
  }

  // MARK: Answers

  /// A success, or the core's error as the route answered it, else one named
  /// after the status, as the Mac's link reads them.
  private static func answer(status: Int, headers: [String: String], body: Data) -> Result<
    FetchedBytes, Error
  > {
    if (200..<300).contains(status) {
      return .success(
        FetchedBytes(body: body, contentType: headers["content-type"] ?? "application/octet-stream"))
    }
    if let error = try? JSONDecoder().decode(RpcError.self, from: body), !error.code.rawValue.isEmpty {
      return .failure(error)
    }
    return .failure(
      RpcError(code: .transportHttp, args: ["status": "\(status)"], debugMessage: "HTTP \(status)"))
  }

  private static func transport(_ reason: String) -> RpcError {
    RpcError(code: .transportHttp, debugMessage: reason, retryable: true)
  }

  private static func tooLarge(_ limit: Int) -> RpcError {
    RpcError(code: .transportTooLarge, args: ["limit": "\(limit)"], debugMessage: "over \(limit) bytes")
  }

  /// `query` as the host's `Uri.queryParameters` reads it back: every byte
  /// but the unreserved ones escaped, `+` included, in a stable order.
  static func encode(_ query: [String: String]) -> String {
    let unreserved = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    func escape(_ text: String) -> String {
      text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
    return query.sorted { $0.key < $1.key }.map { "\(escape($0.key))=\(escape($0.value))" }
      .joined(separator: "&")
  }

  private struct OpenRequest: Encodable {
    var method: String
    var path: String
    var query: String?
  }

  private struct Head: Decodable {
    var status: Int
    var headers: [String: String]

    private enum CodingKeys: String, CodingKey { case status, headers }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      status = try container.decode(Int.self, forKey: .status)
      headers = try container.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
    }
  }
}

/// One fetch while its answer comes.
@MainActor
private final class Pending {
  let limit: Int
  var continuation: CheckedContinuation<FetchedBytes, Error>?
  var status: Int?
  var headers: [String: String] = [:]
  var body = Data()

  init(limit: Int) {
    self.limit = limit
  }

  func finish(_ result: Result<FetchedBytes, Error>) {
    body = Data()
    continuation?.resume(with: result)
    continuation = nil
  }
}
