import Foundation

/// What arrives over a connection, for measuring (the native chat page's
/// measuring screen): the bytes of each frame by event name, and for each
/// reply its method, bytes, and the time to read it (`parse`, the frame
/// into a `JSONValue`) and to decode it (`decode`, that value into the
/// method's result). Counts and times only; no content.
public final class WireMeter: @unchecked Sendable {
  public struct Reply: Equatable, Sendable {
    public var method: String
    public var bytes: Int
    public var parseSeconds: Double
    public var decodeSeconds: Double
  }

  /// Frames and bytes received, by event name.
  public struct Count: Equatable, Sendable {
    public var frames = 0
    public var bytes = 0

    public init(frames: Int = 0, bytes: Int = 0) {
      self.frames = frames
      self.bytes = bytes
    }
  }

  private let lock = NSLock()
  private var events: [String: Count] = [:]
  private var messages: [String: [String: Count]] = [:]
  private var replies: Count = Count()
  private var replyHandler: (@Sendable (Reply) -> Void)?

  public init() {}

  /// Told each reply as its call returns, on the client's executor.
  public func onReply(_ handler: (@Sendable (Reply) -> Void)?) {
    lock.withLock { replyHandler = handler }
  }

  /// Every event frame received so far, by event name.
  public var eventCounts: [String: Count] { lock.withLock { events } }

  /// The frames an answer's own events came in (`turn.*` naming it), by
  /// event name: one answer's traffic apart from the others' (a Compare
  /// Models turn streams several at once).
  public func messageCounts(_ messageId: String) -> [String: Count] {
    lock.withLock { messages[messageId] ?? [:] }
  }

  /// Every reply frame received so far.
  public var replyCount: Count { lock.withLock { replies } }

  func received(event: String, bytes: Int, message: String? = nil) {
    lock.withLock {
      events[event, default: Count()].frames += 1
      events[event, default: Count()].bytes += bytes
      if let message {
        messages[message, default: [:]][event, default: Count()].frames += 1
        messages[message, default: [:]][event, default: Count()].bytes += bytes
      }
    }
  }

  func replied(_ reply: Reply) {
    let handler = lock.withLock {
      replies.frames += 1
      replies.bytes += reply.bytes
      return replyHandler
    }
    handler?(reply)
  }
}
