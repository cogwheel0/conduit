import ConduitProtocol
import Foundation

extension TranscriptItem.Content {
  /// The view an item is drawn with. The list keeps a cell kind for each, so
  /// a recycled cell never swaps its view for another; an item whose kind
  /// changes under the same id needs another cell, not the same one drawn
  /// again (UIKit refuses to reconfigure an item into another kind of cell).
  var reuseKind: String {
    switch self {
    case .chunk: "chunk"
    case .question: "question"
    case .questionFiles: "files"
    case .held: "held"
    case .notSent: "notSent"
    case .header: "header"
    case .block(let block, _):
      switch block.kind {
      case .error: "error"
      case .files: "files"
      case .changedFiles: "changedFiles"
      default: "line"
      }
    // A compaction's summary is plain prose, not a monospace box.
    case .blockBody(let block): block.kind == .compaction ? "summary" : "body"
    case .aside: "aside"
    case .columns: "columns"
    case .embed: "embed"
    case .artifact: "artifact"
    case .thinking, .merged: "line"
    case .queued: "queued"
    case .bar: "bar"
    case .followUps: "followUps"
    case .thread: "thread"
    }
  }

  static let reuseKinds = [
    "chunk", "question", "files", "held", "notSent", "header", "error", "line", "body", "aside", "queued",
    "bar", "followUps", "changedFiles", "summary", "embed", "columns", "thread",
    "artifact",
  ]
}

/// The heights a settled chunk's code and table boxes measured at, so a box
/// shown again is not measured again. A height holds for its chunk's text at
/// one width and one text size; anything else that changes a box's look makes
/// a new renderer, and with it a new cache, or clears this one.
struct ChunkSizes {
  struct Key: Hashable {
    var text: String
    var width: Double
    /// The text size, and the weight Bold Text gives.
    var textSize: String
  }

  /// Past this many the cache starts again: a bound, whatever the chat.
  static let limit = 4_000
  private var heights: [Key: Double] = [:]

  func height(_ key: Key) -> Double? { heights[key] }

  mutating func store(_ height: Double, _ key: Key) {
    if heights[key] == nil, heights.count >= Self.limit { heights = [:] }
    heights[key] = height
  }
}

/// How a chunk's views are reused when it shows a chunk of another shape.
enum SegmentViews {
  /// `have` holds the kinds of the views a chunk holds (those in use, in
  /// order, then its spares); `next` the kinds the next chunk needs. Each of
  /// `next` takes the first view of its kind not yet taken, or nil to make
  /// one; `left` are the views not taken, in order.
  static func plan(have: [Int], next: [Int]) -> (take: [Int?], left: [Int]) {
    var free: [Int: [Int]] = [:]
    for (index, kind) in have.enumerated() { free[kind, default: []].append(index) }
    var cursor: [Int: Int] = [:]
    let take = next.map { kind -> Int? in
      let position = cursor[kind, default: 0]
      guard let views = free[kind], position < views.count else { return nil }
      cursor[kind] = position + 1
      return views[position]
    }
    let taken = Set(take.compactMap { $0 })
    return (take, have.indices.filter { !taken.contains($0) })
  }
}

/// One text segment of a chunk laid out at one width and one text size (the
/// size category and Bold Text's weight). A layout made for one key is never
/// drawn for another: another text, width or size is another key.
struct SegmentKey: Hashable {
  var chunk: String
  var segment: Int
  var width: Double
  var textSize: String

  /// The chunk by its bytes: Swift strings that differ only in how an accent
  /// is written are equal, and their links may not be. The hash stays the
  /// string's, which equal bytes always share.
  static func == (a: SegmentKey, b: SegmentKey) -> Bool {
    a.segment == b.segment && a.width == b.width && a.textSize == b.textSize
      && a.chunk.utf8.elementsEqual(b.chunk.utf8)
  }
}

/// At most `limit` values, the least recently used going first: what is kept
/// is bounded whatever the length of the chat.
struct BoundedCache<Key: Hashable, Value> {
  let limit: Int
  private var values: [Key: (value: Value, used: Int)] = [:]
  private var clock = 0

  init(limit: Int) { self.limit = limit }

  var count: Int { values.count }

  /// The value, marked as just used.
  mutating func get(_ key: Key) -> Value? {
    guard let entry = values[key] else { return nil }
    clock += 1
    values[key] = (entry.value, clock)
    return entry.value
  }

  func contains(_ key: Key) -> Bool { values[key] != nil }

  mutating func put(_ value: Value, _ key: Key) {
    clock += 1
    values[key] = (value, clock)
    guard values.count > limit, let oldest = values.min(by: { $0.value.used < $1.value.used })?.key else { return }
    values[oldest] = nil
  }
}

enum ChunkSelection {
  /// Whether a selection made in segment `segment`, of `text`, stays when
  /// its chunk is shown again as `segments`: only while that segment is
  /// still text and unchanged (the answer may grow in a later one).
  static func stays(segment: Int, text: NSAttributedString, in segments: [TranscriptMarkdown.Segment]) -> Bool {
    guard segments.indices.contains(segment), case .text(let now) = segments[segment] else { return false }
    return now.isEqual(to: text)
  }
}

enum ChunkPreparing {
  /// Whether a chunk's text segments fit the layout cache: one that does not
  /// would be laid out again, whole, on every prefetch.
  static func fits(_ segments: [TranscriptMarkdown.Segment], limit: Int) -> Bool {
    segments.lazy.filter { if case .text = $0 { true } else { false } }.count <= limit
  }
}
