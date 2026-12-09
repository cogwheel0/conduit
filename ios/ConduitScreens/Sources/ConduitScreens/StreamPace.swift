// A port of the Mac's `Pace` (desktop/crates/app/src/views/chat/pace.rs):
// a streaming answer's arrived text released a few characters every display
// frame, at a rate that follows the backlog, never ending inside a span that
// has not closed (`StreamMarkdown.streamingCut`). What is shown only grows.
// Offsets are UTF-8 bytes, as the Mac's are.

/// One text's release.
public struct StreamPace: Equatable, Sendable {
  /// How long the rate text arrives at is averaged over (seconds).
  public static let arrivalSmoothing = 0.3
  /// How much of the arrival rate the release keeps in hand (seconds).
  public static let delay = 0.15
  /// How quickly the release closes the gap to `delay` (seconds).
  public static let catchUp = 0.25
  /// The slowest release, in characters a second.
  public static let minRate = 60.0
  /// After the turn ends, everything shows within this (seconds).
  public static let drain = 0.25
  /// A backlog this long (characters) is shown at once.
  public static let maxBacklog = 6_000
  /// A frame's worth of time at most per step: a stalled frame never
  /// releases a lump.
  static let maxStep = 0.05
  /// Text at most this long when a pace starts is released from its start;
  /// longer text (a chat opened mid-answer) shows at once.
  public static let fresh = 400

  /// Bytes of the text released so far.
  public private(set) var shown: Int
  /// The part of a character owed from earlier frames.
  var carry = 0.0
  var last: Double
  /// What had arrived at the last step (bytes), and the smoothed rate it
  /// arrives at (characters a second).
  var arrived: Int
  var arrivalRate = 0.0
  /// When the turn ended, once it has.
  var ended: Double?
  /// Where a stable chunk starts at or before what was last looked at: open
  /// spans never cross it.
  var base = 0
  /// The end of what is shown, to tell text that grew from text replaced.
  var seen: Seen

  struct Seen: Equatable, Sendable {
    static let tail = 64
    var length: Int
    var tail: [UInt8]

    init(_ md: [UInt8], _ length: Int) {
      let from = StreamPace.floorBoundary(md, max(0, length - Self.tail))
      self.length = length
      tail = Array(md[from..<length])
    }

    /// Whether `md` still starts with what was shown.
    func holds(_ md: [UInt8]) -> Bool {
      let from = length - tail.count
      return md.count >= length && StreamPace.isBoundary(md, from)
        && StreamPace.isBoundary(md, length) && md[from..<length].elementsEqual(tail)
    }
  }

  /// A pace for text whose first `target` bytes are ready at `now`
  /// (seconds).
  public init(_ md: [UInt8], target: Int, now: Double) {
    let target = Self.floorBoundary(md, min(target, md.count))
    shown = target <= Self.fresh ? 0 : target
    last = now
    arrived = shown
    seen = Seen(md, shown)
  }

  /// How much of `md` may be drawn: all of it once `done`, else up to a span
  /// that has not closed, and never less than is shown.
  public mutating func target(_ md: [UInt8], done: Bool) -> Int {
    if done { return md.count }
    // Replaced text: the last text's chunk start means nothing in it.
    if !extends(md) { base = 0 }
    let base = chunkBase(md, md.count)
    return max(base + StreamMarkdown.streamingCut(Array(md[base...])), min(shown, md.count))
  }

  /// Whether `md` still starts with what is shown (else it was replaced).
  public func extends(_ md: [UInt8]) -> Bool { seen.holds(md) }

  /// The start of a stable chunk of `md` at or before `upto`, moved on from
  /// the last one found (chunks only grow at the end).
  mutating func chunkBase(_ md: [UInt8], _ upto: Int) -> Int {
    if !Self.isBoundary(md, base) { base = 0 }
    if upto < base { return StreamMarkdown.lastChunkStart(Array(md[..<upto])) }
    base += StreamMarkdown.lastChunkStart(Array(md[base..<upto]))
    return base
  }

  /// Everything up to `target` is out.
  public func caughtUp(_ target: Int) -> Bool { shown >= target }

  /// Text that does not start with what is shown (replaced outright): show
  /// `target` at once from here on.
  public mutating func reset(_ md: [UInt8], target: Int) {
    shown = Self.floorBoundary(md, min(target, md.count))
    arrived = shown
    carry = 0
    base = 0
    seen = Seen(md, shown)
  }

  /// Moves on to `now`: releases toward `target` (all of `md` once `done`,
  /// within `drain`). Returns how much is shown.
  public mutating func step(
    _ md: [UInt8], target: Int, done: Bool, now: Double, drain: Double = StreamPace.drain
  ) -> Int {
    let target = max(Self.floorBoundary(md, min(target, md.count)), min(shown, md.count))
    shown = Self.floorBoundary(md, min(shown, target))
    let dt = min(max(0, now - last), Self.maxStep)
    last = now
    if done && ended == nil { ended = now }
    // What came in since the last step, into the smoothed arrival rate.
    let from = Self.floorBoundary(md, min(arrived, target))
    let new = Double(Self.characters(md, from, target))
    arrived = target
    let keep = 1 - min(dt / Self.arrivalSmoothing, 1)
    arrivalRate = arrivalRate * keep + new / Self.arrivalSmoothing
    let backlog = Self.characters(md, shown, target)
    if backlog == 0 {
      carry = 0
      return shown
    }
    if backlog > Self.maxBacklog {
      shown = target
      carry = 0
      seen = Seen(md, shown)
      return shown
    }
    let v = arrivalRate
    var rate = max(v + (Double(backlog) - v * Self.delay) / Self.catchUp, Self.minRate)
    if let ended {
      let left = max(ended + drain - now, 1.0 / 60)
      rate = max(rate, Double(backlog) / left)
    }
    carry += rate * dt
    let whole = carry.rounded(.down)
    carry -= whole
    if whole < 1 { return shown }
    let p = Self.advance(md, shown, Int(whole), target)
    if p < target {
      let base = chunkBase(md, p)
      shown = max(Self.cleanEnd(md, base, p, target), shown)
    } else {
      shown = target
    }
    seen = Seen(md, shown)
    return shown
  }

  // MARK: Bytes

  static func isBoundary(_ md: [UInt8], _ at: Int) -> Bool {
    at == md.count || (at < md.count && md[at] & 0xC0 != 0x80)
  }

  /// The largest scalar boundary of `md` at or before `at`.
  static func floorBoundary(_ md: [UInt8], _ at: Int) -> Int {
    var at = min(at, md.count)
    while !isBoundary(md, at) { at -= 1 }
    return at
  }

  /// Unicode scalars in `md[from..<to]` (Rust's `chars().count()`).
  static func characters(_ md: [UInt8], _ from: Int, _ to: Int) -> Int {
    guard from < to else { return 0 }
    var count = 0
    for byte in md[from..<to] where byte & 0xC0 != 0x80 { count += 1 }
    return count
  }

  /// `n` characters on from `from`, at most `to`.
  static func advance(_ md: [UInt8], _ from: Int, _ n: Int, _ to: Int) -> Int {
    var seen = 0
    var i = from
    while i < to {
      if md[i] & 0xC0 != 0x80 {
        if seen == n { return i }
        seen += 1
      }
      i += 1
    }
    return to
  }

  /// Where a release reaching `p` may end: `p` itself when nothing is open
  /// there, else (inside a span the stream has closed by `target`) the first
  /// place after it where everything is closed again. Only the text from
  /// `base` (a chunk's start at or before `p`) is looked at.
  static func cleanEnd(_ md: [UInt8], _ base: Int, _ p: Int, _ target: Int) -> Int {
    if p >= target { return target }
    func open(_ e: Int) -> Bool { base + StreamMarkdown.streamingCut(Array(md[base..<e])) < e }
    if !open(p) { return p }
    // Places a span can close: after its delimiter, a line break, or the
    // next character; and after the first character of a line.
    let next = advance(md, p, 1, target)
    var candidates = [next]
    var i = p
    while i < target {
      let c = md[i]
      let end = StreamMarkdown.scalarEnd(md, i)
      if [
        StreamMarkdown.star, StreamMarkdown.underscore, StreamMarkdown.tilde,
        StreamMarkdown.backtick, StreamMarkdown.dollar, StreamMarkdown.close,
        StreamMarkdown.closeBracket, StreamMarkdown.newline,
      ].contains(c), end > next {
        candidates.append(end)
      }
      if c == StreamMarkdown.newline {
        var k = end
        while k < target, StreamMarkdown.isWhitespaceStart(md, k) {
          k = StreamMarkdown.scalarEnd(md, k)
        }
        if k < target, StreamMarkdown.scalarEnd(md, k) > next {
          candidates.append(StreamMarkdown.scalarEnd(md, k))
        }
      }
      // Never more are tried.
      if candidates.count > 65 { break }
      i = end
    }
    var tries = 0
    for e in candidates {
      if e >= target { return target }
      tries += 1
      if tries > 64 { return target }
      if !open(e) { return e }
    }
    return target
  }
}
