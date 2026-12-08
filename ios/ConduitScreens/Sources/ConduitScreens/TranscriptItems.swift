/// One item of the measuring transcript's list: the unit the list recycles.
/// A row becomes several: its question, its model header, each stable chunk
/// of each markdown part, each note, its bar. Ids are `<message id>/<piece>`
/// and only grow at the end while an answer streams.
public struct TranscriptItem: Equatable, Sendable, Identifiable {
  public enum Content: Equatable, Sendable {
    case question(String)
    case header(String)
    /// A stable chunk of markdown; settled once it can no longer change.
    case chunk(String, settled: Bool)
    case note(String)
    case bar
  }

  public var id: String
  public var row: String
  public var content: Content
}

public enum TranscriptItems {
  /// The items of `rows`, in order. A live row's paced part shows the chunks
  /// `paced` gives for it (what the pace has released); every other
  /// markdown part is chunked whole.
  public static func items(
    _ rows: [TranscriptRow], paced: [String: LivePace] = [:],
    chunker: (String) -> [String] = chunks
  ) -> [TranscriptItem] {
    var items: [TranscriptItem] = []
    for row in rows {
      func add(_ piece: String, _ content: TranscriptItem.Content) {
        items.append(TranscriptItem(id: "\(row.id)/\(piece)", row: row.id, content: content))
      }
      if let header = row.header { add("h", .header(header)) }
      for (index, part) in row.parts.enumerated() {
        switch part {
        case .plain(let text): add("p\(index)", .question(text))
        case .note(let text): add("p\(index)", .note(text))
        case .markdown(let text):
          let chunks: [String]
          if row.live, let pace = paced[row.id], pace.part == index {
            chunks = pace.chunks()
          } else {
            chunks = chunker(text)
          }
          for (k, chunk) in chunks.enumerated() {
            add("p\(index)/c\(k)", .chunk(chunk, settled: !row.live || k < chunks.count - 1))
          }
        }
      }
      if row.ownsBar { add("bar", .bar) }
    }
    return items
  }

  public static func chunkId(_ row: String, part: Int, chunk: Int) -> String {
    "\(row)/p\(part)/c\(chunk)"
  }

  /// `markdown` split as the Mac splits it (`stable_chunks`).
  public static func chunks(_ markdown: String) -> [String] {
    let bytes = Array(markdown.utf8)
    var start = 0
    return StreamMarkdown.stableChunks(bytes).map { length in
      defer { start += length }
      return String(decoding: bytes[start..<(start + length)], as: UTF8.self)
    }
  }
}

// MARK: Pace

/// A live answer's paced part: the last markdown part of its row, released
/// by `StreamPace`, and its stable chunks so far.
public struct LivePace: Equatable, Sendable {
  /// Which part is paced (the row's last, when it is markdown).
  var part: Int?
  var bytes: [UInt8] = []
  var pace: StreamPace
  var shown = 0
  /// Where each chunk of what is shown starts; the last is the growing one.
  var chunkStarts = [0]
  var caughtUp = false

  /// What changed in the paced part: its chunks, from `from` on.
  public struct Change: Equatable, Sendable {
    var part: Int
    var chunks: [String]
    var from: Int
  }

  init(row: TranscriptRow, now: Double) {
    pace = StreamPace([], target: 0, now: now)
    restart(row: row, now: now)
  }

  static func pacedPart(_ row: TranscriptRow) -> (Int, String)? {
    guard let last = row.parts.indices.last, case .markdown(let text) = row.parts[last] else { return nil }
    return (last, text)
  }

  static func sameShape(_ a: TranscriptRow, _ b: TranscriptRow) -> Bool {
    zip(a.parts, b.parts).allSatisfy { pair in
      switch pair {
      case (.markdown, .markdown), (.note, .note), (.plain, .plain): true
      default: false
      }
    }
  }

  /// Whether `row`'s paced text no longer starts with what is shown.
  func replaced(by row: TranscriptRow) -> Bool {
    guard let (index, text) = Self.pacedPart(row), index == part else { return true }
    return !pace.extends(Array(text.utf8))
  }

  mutating func restart(row: TranscriptRow, now: Double) {
    guard let (index, text) = Self.pacedPart(row) else {
      part = nil
      caughtUp = true
      return
    }
    part = index
    bytes = Array(text.utf8)
    pace = StreamPace(bytes, target: StreamMarkdown.streamingCut(bytes), now: now)
    shown = pace.shown
    chunkStarts = [0]
    advanceChunks()
    caughtUp = false
  }

  /// Moves on to `now`; the change to draw, if anything moved.
  mutating func step(row: TranscriptRow?, done: Bool, now: Double) -> Change? {
    guard let row, let part, let (index, text) = Self.pacedPart(row), index == part else { return nil }
    if text.utf8.count != bytes.count { bytes = Array(text.utf8) }
    let target = pace.target(bytes, done: done)
    let next = pace.step(bytes, target: target, done: done, now: now)
    caughtUp = done && next >= bytes.count
    guard next != shown else { return nil }
    shown = next
    let before = chunkStarts.count
    advanceChunks()
    return Change(part: part, chunks: chunks(), from: before - 1)
  }

  /// Chunks only change at the end: only what follows the last start is
  /// split again.
  private mutating func advanceChunks() {
    guard let last = chunkStarts.last, last < shown else { return }
    var start = last
    for length in StreamMarkdown.stableChunks(Array(bytes[last..<shown])).dropLast() {
      start += length
      chunkStarts.append(start)
    }
  }

  func chunks() -> [String] {
    chunkStarts.indices.map { k in
      let end = k + 1 < chunkStarts.count ? chunkStarts[k + 1] : shown
      return String(decoding: bytes[chunkStarts[k]..<end], as: UTF8.self)
    }
  }
}
