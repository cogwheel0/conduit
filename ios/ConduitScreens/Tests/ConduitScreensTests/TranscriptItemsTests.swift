import XCTest

@testable import ConduitScreens

/// The measuring transcript's list items: a row becomes its pieces, each
/// stable chunk of an answer its own item, so the list recycles chunks and a
/// streaming tick touches one item.
final class TranscriptItemsTests: XCTestCase {
  private func row(
    _ id: String, _ kind: TranscriptRow.Kind, _ parts: [TranscriptRow.Part], header: String? = nil,
    bar: Bool = false, live: Bool = false
  ) -> TranscriptRow {
    TranscriptRow(id: id, kind: kind, parts: parts, header: header, ownsBar: bar, live: live)
  }

  func testARowBecomesItsPiecesInOrder() {
    let long = (0..<6).map(StreamMarkdownTests.paragraph).joined()
    let items = TranscriptItems.items([
      row("q1", .question, [.plain("When is high tide?"), .note("1 files (not drawn in M1)")]),
      row(
        "a1", .answer, [.note("reasoning (not drawn in M1)"), .markdown(long)], header: "tide-model",
        bar: true),
    ])
    let chunks = TranscriptItems.chunks(long)
    XCTAssertGreaterThan(chunks.count, 1)
    XCTAssertEqual(
      items.map(\.id),
      ["q1/p0", "q1/p1", "a1/h", "a1/p0"] + chunks.indices.map { "a1/p1/c\($0)" } + ["a1/bar"])
    XCTAssertEqual(items[0].content, .question("When is high tide?"))
    XCTAssertEqual(items[2].content, .header("tide-model"))
    XCTAssertEqual(items[4].content, .chunk(chunks[0], settled: true))
    XCTAssertEqual(items.last?.content, .bar)
    XCTAssertEqual(Set(items.map(\.id)).count, items.count)
  }

  /// As an answer streams, its items only grow at the end, and between two
  /// ticks only its last chunk item changes (or new ones follow it). Once
  /// settled, it has the ids it had at the end of its stream.
  func testAStreamedAnswerOnlyGrowsAtTheEndAndSettlesUnderTheSameIds() {
    let text = TranscriptSample.longAnswer
    let bytes = Array(text.utf8)
    let question = row("q1", .question, [.plain("A survey, please")])
    let other = row("a0", .answer, [.markdown("An earlier answer.")], header: "tide-model", bar: true)
    var live = row("a1", .answer, [.markdown("")], live: true)
    var pace = LivePace(row: live, now: 0)
    var previous = TranscriptItems.items([other, question, live], paced: ["a1": pace])
    var now = 0.0
    var arrived = 0
    var ticks = 0
    var newChunks = 0
    while ticks < 20_000 {
      ticks += 1
      now += 1.0 / 60
      // 16 bytes a frame, as a steady stream does.
      arrived = min(bytes.count, arrived + 16)
      while !StreamPace.isBoundary(bytes, arrived) { arrived += 1 }
      live.parts = [.markdown(String(decoding: bytes[..<arrived], as: UTF8.self))]
      let done = arrived == bytes.count
      let change = pace.step(row: live, done: done, now: now)
      let items = TranscriptItems.items([other, question, live], paced: ["a1": pace])
      let before = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
      let changed = items.filter { before[$0.id] != nil && before[$0.id] != $0 }.map(\.id)
      let added = items.filter { before[$0.id] == nil }.map(\.id)
      XCTAssertEqual(Array(items.prefix(previous.count)).map(\.id), previous.map(\.id), "ids only grow")
      if let change {
        // What the tick redraws is the item that changed, then new ones.
        let lastBefore = previous.last { $0.row == "a1" }?.id
        XCTAssertTrue(changed.allSatisfy { $0 == lastBefore }, "\(changed) at tick \(ticks)")
        XCTAssertEqual(
          added, (previous.filter { $0.row == "a1" }.count..<change.chunks.count).map {
            TranscriptItems.chunkId("a1", part: 0, chunk: $0)
          })
        XCTAssertEqual(change.from, max(0, previous.filter { $0.row == "a1" }.count - 1))
        newChunks += added.count
      } else {
        XCTAssertEqual(changed, [])
        XCTAssertEqual(added, [])
      }
      XCTAssertTrue(items.filter { $0.row != "a1" } == previous.filter { $0.row != "a1" })
      previous = items
      if done && pace.caughtUp { break }
    }
    XCTAssertGreaterThan(newChunks, 10, "the answer went through many chunks")
    let settled = TranscriptItems.items([
      other, question, row("a1", .answer, [.markdown(text)], header: nil, bar: true),
    ])
    XCTAssertEqual(settled.map(\.id), previous.map(\.id) + ["a1/bar"])
    XCTAssertEqual(
      settled.compactMap { if case .chunk(let c, _) = $0.content { c } else { nil } },
      previous.compactMap { if case .chunk(let c, _) = $0.content { c } else { nil } })
  }
}
