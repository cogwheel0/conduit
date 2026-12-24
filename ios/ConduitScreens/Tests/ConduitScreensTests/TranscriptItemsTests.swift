import ConduitProtocol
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
    let reasoning = MessageBlockDto(kind: .reasoning, body: "First the moon.")
    let tools = MessageBlockDto(kind: .toolCalls, calls: [ToolCallDto(name: "tide_table")])
    var question = row("q1", .question, [.plain("When is high tide?")])
    question.files = [ChatFileDto(id: "f1", name: "chart.png", image: true)]
    question.held = true
    var answer = row(
      "a1", .answer, [.block(reasoning), .markdown(long), .block(tools), .aside(.mcpApp("tide_app"))],
      header: "tide-model", bar: true)
    answer.followUps = ["And low tide?"]
    let items = TranscriptItems.items([question, answer], open: ["a1/p0", "a1/p2"])
    let chunks = TranscriptItems.chunks(long)
    XCTAssertGreaterThan(chunks.count, 1)
    XCTAssertEqual(
      items.map(\.id),
      ["q1/files", "q1/p0", "q1/held", "a1/h", "a1/p0", "a1/p0/b0"]
        + chunks.indices.map { "a1/p1/c\($0)" } + ["a1/p2", "a1/p2/x", "a1/p3", "a1/bar", "a1/f"])
    XCTAssertEqual(items[0].content, .questionFiles(question.files))
    XCTAssertEqual(items[1].content, .question("When is high tide?"))
    XCTAssertEqual(items[3].content, .header("tide-model"))
    XCTAssertEqual(items[4].content, .block(reasoning, open: true))
    XCTAssertEqual(items[5].content, .chunk("First the moon.", settled: true))
    XCTAssertEqual(items[6].content, .chunk(chunks[0], settled: true))
    XCTAssertEqual(items.first { $0.id == "a1/p2/x" }?.content, .blockBody(tools))
    XCTAssertEqual(items.first { $0.id == "a1/p3" }?.content, .aside(.mcpApp("tide_app")))
    XCTAssertEqual(items.first { $0.id == "a1/f" }?.content, .followUps(["And low tide?"]))
    XCTAssertEqual(Set(items.map(\.id)).count, items.count)
  }

  /// Two sections with the second open, then the answer's files arrive above
  /// them: the same one is open, and only the files are new.
  func testAnOpenBlockStaysOpenWhenTheAnswersFilesArriveAboveIt() {
    let sections = ["First the moon.", "Then the wind."].map { MessageBlockDto(kind: .reasoning, body: $0) }
    let parts: [TranscriptRow.Part] = [.block(sections[0]), .block(sections[1]), .markdown("Six.")]
    let files = MessageBlockDto(
      kind: .files,
      files: [ChatFileDto(name: "tides.html", terminal: ChatFileTerminalDto(serverId: "box", path: "/srv/tides.html"))])
    let before = TranscriptItems.items([row("a1", .answer, parts)], open: ["a1/p1"])
    let after = TranscriptItems.items([row("a1", .answer, [.block(files)] + parts)], open: ["a1/p1"])
    XCTAssertTrue(before.contains { $0.content == .block(sections[1], open: true) })
    XCTAssertEqual(after.first?.content, .block(files, open: false))
    XCTAssertEqual(Array(after.dropFirst()), before)
  }

  func testAClosedBlockShowsOneRowAndAnUnfinishedAnswerNoBar() {
    let reasoning = MessageBlockDto(kind: .reasoning, body: "First the moon.")
    var answer = row("a1", .answer, [.block(reasoning), .markdown("Soon.")], bar: true)
    answer.finished = false
    let items = TranscriptItems.items([answer])
    XCTAssertEqual(items.map(\.id), ["a1/p0", "a1/p1/c0"])
    XCTAssertEqual(items[0].content, .block(reasoning, open: false))
    // A block with nothing to open stays closed whatever is asked.
    let empty = MessageBlockDto(kind: .reasoning, body: " ")
    XCTAssertEqual(
      TranscriptItems.items([row("a2", .answer, [.block(empty)])], open: ["a2/p0"]).map(\.content),
      [.block(empty, open: false)])
  }

  /// The display link runs until every pace has caught up. A regroup that
  /// moves the paced text to another part (a merged Hermes status went)
  /// leaves the pace pointing at the old part: it never catches up unless
  /// it starts again, which the page does when `replaced(by:)` says so.
  func testAPaceWhosePartMovedCatchesUpOnlyOnceStartedAgain() {
    let status = MessageBlockDto(kind: .status, statuses: [])
    let before = row("a1", .answer, [.block(status), .markdown("Low tide is at noon.")], live: true)
    var pace = LivePace(row: before, now: 0)
    let after = row("a1", .answer, [.markdown("Low tide is at noon.")], live: true)
    XCTAssertTrue(pace.replaced(by: after))
    var stale = pace
    for tick in 1...600 { _ = stale.step(row: after, done: true, now: Double(tick) / 60) }
    XCTAssertFalse(stale.caughtUp, "pointing at the old part, it never catches up")
    pace.restart(row: after, now: 0)
    for tick in 1...600 { _ = pace.step(row: after, done: true, now: Double(tick) / 60) }
    XCTAssertTrue(pace.caughtUp)
  }

  /// An answer that pauses (here inside a long code block) once its shown
  /// text has caught up asks for no frames until its text or its end
  /// changes.
  func testACaughtUpPausedAnswerAsksForNoFramesUntilItsTextChanges() {
    let code = "```swift\n" + (0..<200).map { "let tide\($0) = \($0)\n" }.joined()
    let live = row("a1", .answer, [.markdown(code)], live: true)
    var pace = LivePace(row: live, now: 0)
    var tick = 0
    while pace.wantsFrames, tick < 2_000 {
      tick += 1
      _ = pace.step(row: live, done: false, now: Double(tick) / 60)
    }
    XCTAssertFalse(pace.wantsFrames, "caught up with a paused answer")
    XCTAssertNil(pace.step(row: live, done: false, now: Double(tick + 1) / 60))
    let grown = row("a1", .answer, [.markdown(code + "let ebb = 0\n")], live: true)
    pace.wake()
    XCTAssertTrue(pace.wantsFrames, "a new frame")
    for more in 1...600 { _ = pace.step(row: grown, done: true, now: Double(tick + more) / 60) }
    XCTAssertTrue(pace.caughtUp)
    XCTAssertFalse(pace.wantsFrames)
  }

  func testAQueuedAnswerIsDrawnInPlaceWithNoActionRow() {
    var queued = row("a1", .answer, [.markdown("Noon."), .queued(QueuedCompletionDto(offline: true))], bar: true)
    queued.finished = true
    let items = TranscriptItems.items([queued])
    XCTAssertEqual(items.first { $0.id == "a1/p1" }?.content, .queued(QueuedCompletionDto(offline: true)))
    XCTAssertFalse(items.contains { $0.id == "a1/bar" })
  }

  func testTheBarChangesWithThePagerAndTheSourcesItShows() {
    var shown = row("a1", .answer, [.markdown("Third try.")], bar: true)
    shown.pager = .init(position: 2, count: 3)
    var earlier = shown
    earlier.pager = .init(position: 1, count: 3)
    var cited = shown
    cited.sources = [ChatSourceDto(label: "Tide almanac", url: "https://tides.invalid/almanac")]
    let bar = { (row: TranscriptRow) in TranscriptItems.items([row]).last }
    XCTAssertEqual(bar(shown)?.id, "a1/bar")
    XCTAssertNotEqual(bar(shown), bar(earlier), "another version: the bar is drawn again")
    XCTAssertNotEqual(bar(shown), bar(cited), "other sources: the bar is drawn again")
  }

  /// Streams `text` into a live row at 16 bytes a frame, waiting at each
  /// of `pauses` (byte offsets) until the pace has shown all it may, and
  /// checks every tick: ids only grow, only the live answer's last chunk
  /// item changes or new ones follow it, the pace's change names exactly
  /// those chunks, and other rows never change. Returns the last items and
  /// how many chunk items were added on the way.
  private func stream(
    _ text: String, pauses: [Int] = [], file: StaticString = #filePath, line: UInt = #line
  ) -> (items: [TranscriptItem], added: Int) {
    let bytes = Array(text.utf8)
    let question = row("q1", .question, [.plain("A survey, please")])
    let other = row("a0", .answer, [.markdown("An earlier answer.")], header: "tide-model", bar: true)
    var live = row("a1", .answer, [.markdown("")], live: true)
    var pace = LivePace(row: live, now: 0)
    var previous = TranscriptItems.items([other, question, live], paced: ["a1": pace])
    var now = 0.0
    var arrived = 0
    var pauses = pauses.sorted()
    var waited = 0
    var newChunks = 0
    for tick in 1...40_000 {
      now += 1.0 / 60
      var next = min(bytes.count, arrived + 16)
      if let pause = pauses.first, next >= pause {
        next = max(arrived, min(next, pause))
        if arrived == pause {
          // Held until the pace has shown what it may, and a while more.
          waited += 1
          if waited > 120 {
            pauses.removeFirst()
            waited = 0
          }
        }
      }
      arrived = next
      while !StreamPace.isBoundary(bytes, arrived) { arrived += 1 }
      live.parts = [.markdown(String(decoding: bytes[..<arrived], as: UTF8.self))]
      let done = arrived == bytes.count
      let change = pace.step(row: live, done: done, now: now)
      let items = TranscriptItems.items([other, question, live], paced: ["a1": pace])
      let before = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
      let changed = items.filter { before[$0.id] != nil && before[$0.id] != $0 }.map(\.id)
      let added = items.filter { before[$0.id] == nil }.map(\.id)
      let liveBefore = previous.filter { $0.row == "a1" }
      XCTAssertEqual(
        Array(items.prefix(previous.count)).map(\.id), previous.map(\.id), "ids only grow",
        file: file, line: line)
      if let change {
        XCTAssertTrue(
          changed.allSatisfy { $0 == liveBefore.last?.id }, "\(changed) at tick \(tick)",
          file: file, line: line)
        XCTAssertEqual(
          added, (liveBefore.count..<change.count).map { TranscriptItems.chunkId(row("a1", .answer, [.markdown("")]), part: 0, chunk: $0) },
          file: file, line: line)
        XCTAssertEqual(change.from, max(0, liveBefore.count - 1), file: file, line: line)
        // The change carries the chunks from `from` on, and only those.
        XCTAssertEqual(
          change.chunks,
          items.filter { $0.row == "a1" }.dropFirst(change.from).map {
            if case .chunk(let c, _) = $0.content { c } else { "" }
          }, file: file, line: line)
        newChunks += added.count
      } else {
        XCTAssertEqual(changed, [], file: file, line: line)
        XCTAssertEqual(added, [], file: file, line: line)
      }
      XCTAssertTrue(items.filter { $0.row != "a1" } == previous.filter { $0.row != "a1" })
      previous = items
      if done && pace.caughtUp { break }
    }
    return (previous, newChunks)
  }

  /// The settled answer: the same ids as at the end of its stream, plus its
  /// bar, and the same chunk texts.
  private func assertSettlesUnderTheSameIds(
    _ text: String, _ streamed: [TranscriptItem], file: StaticString = #filePath, line: UInt = #line
  ) {
    let settled = TranscriptItems.items([
      row("a0", .answer, [.markdown("An earlier answer.")], header: "tide-model", bar: true),
      row("q1", .question, [.plain("A survey, please")]),
      row("a1", .answer, [.markdown(text)], header: nil, bar: true),
    ])
    XCTAssertEqual(settled.map(\.id), streamed.map(\.id) + ["a1/bar"], file: file, line: line)
    XCTAssertEqual(
      settled.compactMap { if case .chunk(let c, _) = $0.content { c } else { nil } },
      streamed.compactMap { if case .chunk(let c, _) = $0.content { c } else { nil } },
      file: file, line: line)
  }

  /// As an answer streams, its items only grow at the end, and between two
  /// ticks only its last chunk item changes (or new ones follow it). Once
  /// settled, it has the ids it had at the end of its stream.
  func testAStreamedAnswerOnlyGrowsAtTheEndAndSettlesUnderTheSameIds() {
    let text = TranscriptSample.longAnswer
    let (items, added) = stream(text)
    XCTAssertGreaterThan(added, 10, "the answer went through many chunks")
    assertSettlesUnderTheSameIds(text, items)
  }

  /// A split the chunker makes before the next line can be told from a
  /// list item (`1` could be prose or `1.`) is not kept as settled.
  func testASplitBeforeAnUnfinishedLineIsNotKept() {
    let prose = Self.paragraph(bytes: 2_100)
    let text = prose + "1. first item\n2. second item\n\nMore words after the list.\n"
    let paused = prose.utf8.count + 1
    let (items, _) = stream(text, pauses: [paused])
    assertSettlesUnderTheSameIds(text, items)
  }

  /// A line holding only a non-breaking space is blank to the chunker, so
  /// it is blank to the keeping of splits too: the line after it decides.
  func testALineOfOnlyANonBreakingSpaceDoesNotDecideASplit() {
    let prose = Self.paragraph(bytes: 2_100)
    let text = prose + "\u{00A0}\n1. first item\n2. second item\n\nMore words after the list.\n"
    let paused = prose.utf8.count + "\u{00A0}\n1".utf8.count
    let (items, _) = stream(text, pauses: [paused])
    assertSettlesUnderTheSameIds(text, items)
  }

  /// After a split is kept, the rest is split by the same rule the whole
  /// settled answer is: a short rest is not left in one piece.
  func testTheRestAfterAKeptSplitIsSplitAsTheSettledAnswerIs() {
    let text = Self.paragraph(bytes: 1_000) + Self.paragraph(bytes: 1_000) + Self.paragraph(bytes: 500)
    XCTAssertEqual(TranscriptItems.chunks(text).count, 3)
    let (items, _) = stream(text)
    assertSettlesUnderTheSameIds(text, items)
  }

  /// A paced text rewritten to another of the same length shows the new one.
  func testARewriteOfTheSameLengthIsWhatIsShown() {
    var live = row("a1", .answer, [.markdown("tide")], live: true)
    var pace = LivePace(row: live, now: 0)
    live.parts = [.markdown("wave")]
    var now = 0.0
    for _ in 0..<60 {
      now += 1.0 / 60
      _ = pace.step(row: live, done: true, now: now)
    }
    XCTAssertEqual(pace.chunks(), ["wave"])
  }

  /// A change outside the paced part (an earlier part rewritten, as a
  /// correction that removes code does) builds the items again; text that
  /// only grows in the paced part does not.
  func testAChangeOutsideThePacedPartBuildsTheItemsAgain() {
    let old = row("a1", .answer, [.markdown("```swift\nlet a = 1\n```\n"), .markdown("Done.")], live: true)
    let corrected = row("a1", .answer, [.markdown(""), .markdown("Done.")], live: true)
    XCTAssertTrue(LivePace.needsRebuild(old: old, new: corrected, pace: LivePace(row: old, now: 0)))
    let grown = row("a1", .answer, [.markdown(""), .markdown("Done. And more.")], live: true)
    XCTAssertFalse(LivePace.needsRebuild(old: corrected, new: grown, pace: LivePace(row: corrected, now: 0)))
  }

  /// The list keeps a cell kind per view an item is drawn with. An item
  /// whose view changes under the same id (the thinking row became the
  /// error) needs another cell; text that grows keeps its cell.
  func testAnItemDrawnWithAnotherViewUnderItsIdNeedsAnotherCell() {
    let error = MessageBlockDto(kind: .error, body: "The model stopped.")
    let reasoning = MessageBlockDto(kind: .reasoning, body: "First the moon.")
    let thinking = TranscriptItem.Content.thinking
    XCTAssertNotEqual(thinking.reuseKind, TranscriptItem.Content.block(error, open: false).reuseKind)
    XCTAssertEqual(thinking.reuseKind, TranscriptItem.Content.block(reasoning, open: false).reuseKind)
    XCTAssertEqual(
      TranscriptItem.Content.chunk("Tide", settled: false).reuseKind,
      TranscriptItem.Content.chunk("Tide at noon.", settled: true).reuseKind)
    XCTAssertNotEqual(
      TranscriptItem.Content.chunk("Tide", settled: true).reuseKind,
      TranscriptItem.Content.question("Tide?").reuseKind)
  }

  /// A chunk's height is found again only for the same text, width and
  /// text size; a later measure replaces it; the cache stays bounded.
  func testAChunkHeightHoldsOnlyForItsTextWidthAndTextSize() {
    var sizes = ChunkSizes()
    let key = ChunkSizes.Key(text: "High tide at noon.", width: 370, textSize: "large")
    sizes.store(120, key)
    XCTAssertEqual(sizes.height(key), 120)
    var other = key
    other.text = "High tide at noon. Low tide at six."
    XCTAssertNil(sizes.height(other))
    other = key
    other.width = 402
    XCTAssertNil(sizes.height(other))
    other = key
    other.textSize = "extraLarge"
    XCTAssertNil(sizes.height(other))
    sizes.store(132, key)
    XCTAssertEqual(sizes.height(key), 132)
    for n in 0..<ChunkSizes.limit { sizes.store(10, .init(text: "\(n)", width: 370, textSize: "large")) }
    XCTAssertNil(sizes.height(key))
  }

  /// A segment laid out ahead is found only for its chunk, its place in it,
  /// the width and the text size it was laid out for; the cache keeps the
  /// most recently used and stays bounded.
  func testALaidOutSegmentIsFoundOnlyUnderItsOwnKeyAndTheCacheStaysBounded() {
    var cache = BoundedCache<SegmentKey, String>(limit: 2)
    let key = SegmentKey(chunk: "High tide at noon.", segment: 0, width: 370, textSize: "large 0")
    cache.put("laid out", key)
    XCTAssertEqual(cache.get(key), "laid out")
    for change in [
      { (k: inout SegmentKey) in k.chunk = "High tide at one." },
      { (k: inout SegmentKey) in k.segment = 2 },
      { (k: inout SegmentKey) in k.width = 402 },
      { (k: inout SegmentKey) in k.textSize = "extraLarge 0" },
      { (k: inout SegmentKey) in k.textSize = "large 1" },
    ] {
      var other = key
      change(&other)
      XCTAssertNil(cache.get(other))
    }
    var second = key
    second.segment = 1
    cache.put("second", second)
    _ = cache.get(key)
    var third = key
    third.segment = 2
    cache.put("third", third)
    XCTAssertEqual(cache.count, 2)
    XCTAssertTrue(cache.contains(key))
    XCTAssertFalse(cache.contains(second))
  }

  /// Two chunks that differ only in how an accent is written (one character
  /// or a letter and a combining mark) are equal as Swift strings, but their
  /// links can differ: each keeps its own layout.
  func testCanonicallyEquivalentChunksDoNotShareALayout() {
    let composed = "[caf\u{E9}](https://example.org/caf\u{E9})"
    let decomposed = "[cafe\u{301}](https://example.org/cafe\u{301})"
    XCTAssertEqual(composed, decomposed)
    var cache = BoundedCache<SegmentKey, String>(limit: 4)
    cache.put("composed", SegmentKey(chunk: composed, segment: 0, width: 370, textSize: "large 0"))
    XCTAssertNil(cache.get(SegmentKey(chunk: decomposed, segment: 0, width: 370, textSize: "large 0")))
  }

  /// A selection stays while its segment is shown unchanged (the answer grows
  /// in a later one) and goes when that segment changes or is gone.
  func testASelectionStaysOnlyWhileItsSegmentIsUnchanged() {
    let style = TranscriptMarkdown.Style.standard
    let before = TranscriptMarkdown.segments("Tides rise.\n\n```\nlet a = 1\n```\n\nThen", style: style)
    let grown = TranscriptMarkdown.segments("Tides rise.\n\n```\nlet a = 1\n```\n\nThen they fall.", style: style)
    guard case .text(let selected) = before[0] else { return XCTFail("text first") }
    XCTAssertTrue(ChunkSelection.stays(segment: 0, text: selected, in: grown))
    let changed = TranscriptMarkdown.segments("Tides rose.\n\nThen", style: style)
    XCTAssertFalse(ChunkSelection.stays(segment: 0, text: selected, in: changed))
    XCTAssertFalse(ChunkSelection.stays(segment: 1, text: selected, in: grown))
    XCTAssertFalse(ChunkSelection.stays(segment: 5, text: selected, in: grown))
    // With maths in a sentence: shown again as the same segment (parsed
    // again when the row is reconfigured), the selection stays; a changed
    // formula ends it.
    let maths = "Speed $v = 1$ and $v = 1$ here.\n\nThen"
    guard case .text(let held) = TranscriptMarkdown.segments(maths, style: style)[0] else { return XCTFail("text") }
    XCTAssertTrue(ChunkSelection.stays(segment: 0, text: held, in: TranscriptMarkdown.segments(maths, style: style)))
    let other = TranscriptMarkdown.segments("Speed $v = 2$ and $v = 1$ here.\n\nThen", style: style)
    XCTAssertFalse(ChunkSelection.stays(segment: 0, text: held, in: other))
  }

  /// A chunk with more text segments than the layout cache holds is not laid
  /// out ahead: it would be laid out again on every prefetch.
  func testAChunkWithMoreTextThanTheCacheHoldsIsNotPreparedAhead() {
    let style = TranscriptMarkdown.Style.standard
    let many = TranscriptMarkdown.segments(String(repeating: "a\n$$x$$\n", count: 241), style: style)
    XCTAssertFalse(ChunkPreparing.fits(many, limit: 240))
    let few = TranscriptMarkdown.segments("Tides rise.\n\n$$x$$\n\nThen they fall.", style: style)
    XCTAssertTrue(ChunkPreparing.fits(few, limit: 240))
  }

  /// A chunk of another shape takes views of the same kind, each once, and
  /// sets the rest aside; one of the same shape keeps its views in place.
  func testAChunkOfAnotherShapeTakesEachViewOfItsKindOnce() {
    XCTAssertEqual(SegmentViews.plan(have: [0, 1, 0], next: [0, 1, 0]).take, [0, 1, 2])
    let have = [0, 1, 0, 1]
    let next = [1, 1, 1, 0]
    let plan = SegmentViews.plan(have: have, next: next)
    XCTAssertEqual(plan.take, [1, 3, nil, 0])
    XCTAssertEqual(plan.left, [2])
    for (kind, index) in zip(next, plan.take) {
      if let index { XCTAssertEqual(have[index], kind) }
    }
    XCTAssertEqual(SegmentViews.plan(have: [0, 1], next: []).left, [0, 1])
  }

  /// Prose of exactly `bytes` UTF-8 bytes, ending in a blank line.
  static func paragraph(bytes: Int) -> String {
    let words = String(repeating: "word ", count: (bytes - 2) / 5)
    let body = words + String(repeating: "x", count: bytes - 2 - words.utf8.count)
    return body + "\n\n"
  }

  /// The last chunk of an answer settles once the answer has finished and
  /// its paced text has caught up, read back from the server or not.
  func testTheLastChunkSettlesOnceTheAnswerHasFinishedAndCaughtUp() {
    XCTAssertTrue(TranscriptItems.settled(chunk: 0, of: 2, live: true, finished: false, caughtUp: false))
    XCTAssertFalse(TranscriptItems.settled(chunk: 1, of: 2, live: true, finished: false, caughtUp: false))
    XCTAssertFalse(TranscriptItems.settled(chunk: 1, of: 2, live: true, finished: true, caughtUp: false))
    XCTAssertTrue(TranscriptItems.settled(chunk: 1, of: 2, live: true, finished: true, caughtUp: true))
    XCTAssertTrue(TranscriptItems.settled(chunk: 1, of: 2, live: true, finished: true, caughtUp: nil))
    XCTAssertTrue(TranscriptItems.settled(chunk: 1, of: 2, live: false, finished: true, caughtUp: nil))
  }
}
