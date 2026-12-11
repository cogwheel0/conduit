import ConduitProtocol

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
      default: "line"
      }
    case .blockBody: "body"
    case .aside: "aside"
    case .thinking: "line"
    case .bar: "bar"
    case .followUps: "followUps"
    }
  }

  static let reuseKinds = [
    "chunk", "question", "files", "held", "notSent", "header", "error", "line", "body", "aside", "bar",
    "followUps",
  ]
}

/// The heights settled chunks measured at, so a chunk shown again is not
/// measured again. A height holds for the chunk's text at one width and one
/// text size; anything else that changes a chunk's look makes a new renderer,
/// and with it a new cache.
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
