import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// The port of the Mac's `stable_chunks` and `streaming_cut`: the shared
/// vectors (`Tests/Fixtures/stream_markdown.json`, written by running the
/// Rust functions), the Rust tests' own cases, and random splits of the
/// invented long answer.
final class StreamMarkdownTests: XCTestCase {
  static let fixture = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Fixtures/stream_markdown.json")

  private func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }

  private func shown(_ s: String) -> String {
    let b = bytes(s)
    return String(decoding: b[..<StreamMarkdown.streamingCut(b)], as: UTF8.self)
  }

  private func chunks(_ s: String) -> [String] {
    let b = bytes(s)
    var start = 0
    return StreamMarkdown.stableChunks(b).map { length in
      defer { start += length }
      return String(decoding: b[start..<(start + length)], as: UTF8.self)
    }
  }

  func testTheSharedVectorsHold() throws {
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture)) as! [String: Any]
    let texts = (file["texts"] as! [String]).map { Array($0.utf8) }
    var failures: [String] = []
    for case let entry as [Int] in file["cuts"] as! [Any] {
      let got = StreamMarkdown.streamingCut(Array(texts[entry[0]][..<entry[1]]))
      if got != entry[2] { failures.append("cut text \(entry[0]) end \(entry[1]): \(got), not \(entry[2])") }
    }
    for case let entry as [Any] in file["chunks"] as! [Any] {
      let (text, end, lengths) = (entry[0] as! Int, entry[1] as! Int, entry[2] as! [Int])
      let got = StreamMarkdown.stableChunks(Array(texts[text][..<end]))
      if got != lengths { failures.append("chunks text \(text) end \(end): \(got), not \(lengths)") }
    }
    XCTAssertEqual(failures.count, 0, failures.prefix(5).joined(separator: "\n"))
  }

  // MARK: The Rust tests' cases

  func testOpenMathWaitsForItsClosingDelimiter() {
    XCTAssertEqual(shown("The orbital speed is $v = \\sq"), "The orbital speed is ")
    XCTAssertEqual(shown("follows from\n\n$$T = 2"), "follows from\n\n")
    XCTAssertEqual(shown("from \\[ x + "), "from ")
    XCTAssertEqual(shown("so \\(x"), "so ")
  }

  func testMathTheHostEscapedMidStreamWaitsButPricesDoNot() {
    XCTAssertEqual(shown("The orbital speed is \\$v ="), "The orbital speed is ")
    XCTAssertEqual(shown("is \\$"), "is ")
    XCTAssertEqual(shown("is \\"), "is ")
    XCTAssertEqual(shown("follows from\n\n\\$\\$T = 2"), "follows from\n\n")
    XCTAssertEqual(shown("It costs \\$5 a month"), "It costs \\$5 a month")
    XCTAssertEqual(shown("echo \\$HOME\\$x"), "echo \\$HOME\\$x")
    XCTAssertEqual(shown("the \\$PATH var\nnext"), "the \\$PATH var\nnext")
    XCTAssertEqual(shown("pay \\$\\$ twice"), "pay \\$\\$ twice")
  }

  func testOpenCodeWaitsButCodeInAnOpenFenceShows() {
    XCTAssertEqual(shown("Call `orbit(pe"), "Call ")
    XCTAssertEqual(shown("Here:\n\n```pyt"), "Here:\n\n")
    XCTAssertEqual(shown("Here:\n\n```python\n"), "Here:\n\n")
    let first = "Here:\n\n```python\nd"
    XCTAssertEqual(shown(first), first)
    XCTAssertEqual(shown("```python\nx = 1\n``"), "```python\nx = 1\n")
    let code = "```\nprice = $5 * 3 **\n"
    XCTAssertEqual(shown(code), code)
  }

  func testOpenEmphasisAndLinksWaitUntilTheyClose() {
    XCTAssertEqual(shown("This is **bol"), "This is ")
    XCTAssertEqual(shown("This is **bold** and *it"), "This is **bold** and ")
    XCTAssertEqual(shown("A ~~gone"), "A ")
    XCTAssertEqual(shown("See [the docs](https://exa"), "See ")
    XCTAssertEqual(shown("See ![a chart](data:image/png"), "See ")
    XCTAssertEqual(shown("A list:\n\n-"), "A list:\n\n")
    XCTAssertEqual(shown("Next:\n\n##"), "Next:\n\n")
    for text in ["2*3 = 6 and more", "use snake_case_names here", "* item one\n* item two"] {
      XCTAssertEqual(shown(text), text)
    }
    let long = "a **" + String(repeating: "word ", count: 60)
    XCTAssertEqual(shown(long), long)
  }

  func testShortTextIsOneChunkAndLongTextSplitsBetweenParagraphs() {
    XCTAssertEqual(chunks("short"), ["short"])
    let text = (0..<40).map(Self.paragraph).joined()
    let pieces = chunks(text)
    XCTAssertGreaterThan(pieces.count, 3)
    XCTAssertEqual(pieces.joined(), text)
    for piece in pieces.dropLast() {
      XCTAssertGreaterThanOrEqual(piece.utf8.count, StreamMarkdown.chunkMin)
      XCTAssertTrue(piece.hasSuffix("\n\n"))
    }
  }

  // MARK: Random splits of the invented answer

  /// However much of the answer has arrived, no piece is cut inside a
  /// fence, display maths, a list or a table, and every piece but the last
  /// is the same as it was with less text.
  func testRandomSplitsNeverCutInsideABlockAndOnlyTheLastPieceChanges() {
    let answer = Array(TranscriptSample.longAnswer.utf8)
    var random = TranscriptSample.Generator(seed: 7)
    var ends = (0..<60).map { _ in random.next(answer.count) }
    ends.append(answer.count)
    ends.sort()
    var previous: [String] = []
    for end in ends {
      var end = end
      while !StreamPace.isBoundary(answer, end) { end -= 1 }
      let text = String(decoding: answer[..<end], as: UTF8.self)
      let pieces = chunks(text)
      XCTAssertEqual(pieces.joined(), text)
      for piece in pieces.dropLast() {
        let lines = piece.split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.filter { $0.hasPrefix("```") }.count % 2, 0, "a fence was cut")
        XCTAssertEqual(lines.filter { $0.hasPrefix("$$") }.count % 2, 0, "maths was cut")
        XCTAssertTrue(piece.hasSuffix("\n\n"))
      }
      for piece in pieces.dropFirst() {
        let first = piece.drop { $0 == "\n" }
        XCTAssertFalse(first.hasPrefix("- ") || first.hasPrefix("| ") || first.hasPrefix("  "), "a list or table was cut")
        XCTAssertFalse(first.first?.isNumber == true && first.dropFirst().hasPrefix(". "), "a list was cut")
      }
      // A piece that was not the growing tail never changes again.
      for k in 0..<max(0, min(previous.count, pieces.count) - 1) {
        XCTAssertEqual(previous[k], pieces[k], "piece \(k) changed at \(end)")
      }
      previous = pieces
      // What may be drawn is a whole-scalar prefix of what came.
      let cut = StreamMarkdown.streamingCut(Array(text.utf8))
      XCTAssertLessThanOrEqual(cut, end)
      XCTAssertTrue(StreamPace.isBoundary(Array(text.utf8), cut))
    }
  }

  static func paragraph(_ n: Int) -> String {
    "Paragraph \(n): \(String(repeating: "word ", count: 80))\n\n"
  }
}

/// The port of the Mac's `Pace`, with the Rust tests' scenarios.
final class StreamPaceTests: XCTestCase {
  static let frame = 1.0 / 60

  /// Frame-by-frame release of `md` arriving as `arrivals` (ms, bytes
  /// available) until `endMs`, the turn ending at `doneMs`: (ms, shown) per
  /// frame.
  private func run(_ text: String, _ arrivals: [(Double, Int)], doneMs: Double, endMs: Double) -> [(Double, Int)] {
    let md = Array(text.utf8)
    var pace = StreamPace(md, target: 0, now: 0)
    var out: [(Double, Int)] = []
    var k = 0.0
    while k * Self.frame * 1000 <= endMs {
      let ms = k * Self.frame * 1000
      var have = arrivals.filter { $0.0 <= ms }.map(\.1).max() ?? 0
      have = StreamPace.floorBoundary(md, have)
      let done = ms >= doneMs
      let target = done ? md.count : StreamMarkdown.streamingCut(Array(md[..<have]))
      out.append((ms, pace.step(md, target: target, done: done, now: ms / 1000)))
      k += 1
    }
    return out
  }

  private func longestHold(_ frames: [(Double, Int)], _ total: Int) -> Double {
    var hold = 0.0
    var since = frames[0].0
    var last = frames[0].1
    for (ms, shown) in frames {
      if shown != last {
        hold = max(hold, ms - since)
        since = ms
        last = shown
      } else if shown >= total {
        since = ms
      }
    }
    return hold
  }

  private func words(_ n: Int) -> String { (0..<n).map { "word\($0) " }.joined() }

  func testAWordEveryThirtyMsMovesOnEveryFrameOrTwo() {
    let md = words(60)
    let arrivals = (1...20).map { (Double($0) * 90, $0 * 21) }
    let frames = run(md, arrivals, doneMs: 1_900, endMs: 2_400)
    let streaming = frames.filter { $0.0 > 120 && $0.0 < 1_800 }
    XCTAssertLessThanOrEqual(longestHold(streaming, md.utf8.count), 50)
    for (ms, shown) in streaming {
      let have = arrivals.filter { $0.0 <= ms }.map(\.1).max() ?? 0
      XCTAssertLessThanOrEqual(have - shown, 70, "\(ms): \(shown) of \(have)")
    }
  }

  func testTheEndOfTheTurnIsNeverKeptWaitingAndStillMovesFrameByFrame() {
    let md = words(200)
    let frames = run(md, [(0, md.utf8.count)], doneMs: 0, endMs: 600)
    let at = frames.first { $0.1 == md.utf8.count }!.0
    XCTAssertLessThanOrEqual(at, StreamPace.drain * 1000 + 20)
    // It moved on frame by frame: many frames released text, not one jump.
    let releases = zip(frames, frames.dropFirst()).filter { $1.0 <= at && $1.1 > $0.1 }.count
    XCTAssertGreaterThanOrEqual(releases, 10)
  }

  func testASpanTheStreamHasClosedGoesOutWholeNeverRaw() {
    let md = "Plain words then **a bold phrase here** and `some code` done."
    let frames = run(md, [(0, md.utf8.count)], doneMs: 10_000, endMs: 1_500)
    for (_, shown) in frames {
      let drawn = Array(md.utf8)[..<shown]
      XCTAssertEqual(StreamMarkdown.streamingCut(Array(drawn)), shown, "raw markup shown")
    }
    XCTAssertEqual(frames.last?.1, md.utf8.count)
    XCTAssertLessThanOrEqual(longestHold(frames, md.utf8.count), 34)
  }

  func testMathStillOpenWaitsAndShowsWholeOnceClosed() {
    let md = "The speed is $v = \\sqrt{GM/r}$ for a circle."
    let open = Array(md.utf8).firstIndex(of: UInt8(ascii: "$"))! + 4
    let frames = run(md, [(0, open), (300, md.utf8.count)], doneMs: 10_000, endMs: 900)
    for (ms, shown) in frames {
      let drawn = String(decoding: Array(md.utf8)[..<shown], as: UTF8.self)
      if ms < 300 { XCTAssertFalse(drawn.contains("$"), "\(ms): \(drawn)") }
    }
    XCTAssertEqual(frames.last?.1, md.utf8.count)
  }

  func testWhatIsShownOnlyGrowsAndLandsOnScalarBoundaries() {
    let md = "Café — naïve 東京 emoji 🙂 and more text to show here."
    let total = md.utf8.count
    var arrivals = stride(from: 0, to: total, by: 5).map { (Double($0) * 8, $0) }
    arrivals.append((Double(total) * 8, total))
    var last = 0
    for (_, shown) in run(md, arrivals, doneMs: 10_000, endMs: 1_200) {
      XCTAssertGreaterThanOrEqual(shown, last)
      XCTAssertTrue(StreamPace.isBoundary(Array(md.utf8), shown))
      last = shown
    }
    XCTAssertEqual(last, total)
  }

  func testALongTextAlreadyThereShowsAtOnceAndAHugeBacklogIsLetGo() {
    let md = Array(words(200).utf8)
    XCTAssertEqual(StreamPace(md, target: md.count, now: 0).shown, md.count)
    XCTAssertEqual(StreamPace(md, target: 30, now: 0).shown, 0)
    let huge = Array(String(repeating: "x", count: StreamPace.maxBacklog + 10).utf8)
    var pace = StreamPace(huge, target: 0, now: 0)
    XCTAssertEqual(pace.step(huge, target: huge.count, done: false, now: Self.frame), huge.count)
  }

  func testALongAnswerIsReadFromItsLastChunkAndAReplacedOneIsNoticed() {
    var text = String(repeating: (0..<60).map { "Paragraph \($0) has a few plain words in it.\n\n" }.joined(), count: 2)
    text += "And then **bold"
    let md = Array(text.utf8)
    var pace = StreamPace(md, target: StreamMarkdown.streamingCut(md), now: 0)
    XCTAssertEqual(pace.target(md, done: false), StreamMarkdown.streamingCut(md))
    XCTAssertGreaterThan(pace.base, 0, "read from a chunk, not the top")
    XCTAssertTrue(pace.extends(Array((text + " words** done").utf8)))
    XCTAssertFalse(pace.extends(Array("Something else entirely.".utf8)))
  }

  func testAStalledFrameReleasesNoLump() {
    let md = Array(words(100).utf8)
    var pace = StreamPace(md, target: 0, now: 0)
    let before = pace.step(md, target: 60, done: false, now: Self.frame)
    let after = pace.step(md, target: 60, done: false, now: 0.417)
    XCTAssertLessThanOrEqual(after - before, 20)
  }
}
