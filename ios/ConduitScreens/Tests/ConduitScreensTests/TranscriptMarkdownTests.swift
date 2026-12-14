import XCTest

@testable import ConduitScreens

/// Display formulas the native chat page names for the standard page: the
/// wire writes maths as `$…$` or a `$$` block (`MessageBlockDto`).
final class TranscriptMarkdownTests: XCTestCase {
  private func split(_ markdown: String) -> [String] {
    TranscriptMarkdown.splitMath(markdown).map { ($0.math ? "math: " : "text: ") + $0.text }
  }

  func testABlockFormulaIsCutOutOfItsProse() {
    XCTAssertEqual(
      split("The tide rises.\n\n$$\nh = a \\sin(t)\n$$\n\nThen it falls."),
      ["text: The tide rises.\n", "math: h = a \\sin(t)", "text: \nThen it falls."])
    XCTAssertEqual(split("$$ h = 2 $$"), ["math: h = 2"])
  }

  func testInlineMathAFencedBlockAndAnUnclosedFormulaStayText() {
    let inline = "The ratio $a/b$ is $$ inside $$ a line."
    XCTAssertEqual(split(inline), ["text: " + inline])
    let fenced = "```tex\n$$\nh = 2\n$$\n```"
    XCTAssertEqual(split(fenced), ["text: " + fenced])
    let unclosed = "Before\n$$\nh = 2"
    XCTAssertEqual(split(unclosed), ["text: " + unclosed])
  }

  func testSegmentsCarryTheFormula() {
    let segments = TranscriptMarkdown.segments("$$\nh = 2\n$$", style: .standard)
    XCTAssertEqual(segments, [.math("h = 2")])
  }

  func testAFenceClosesOnlyOnItsOwnKindAndLength() {
    // The port's fence rule (`StreamMarkdown.stableChunks`).
    let longer = "````md\n```\n$$\nh = 2\n$$\n```\n````"
    XCTAssertEqual(split(longer), ["text: " + longer])
    let tilde = "~~~\n```\n$$\nh = 2\n$$\n~~~"
    XCTAssertEqual(split(tilde), ["text: " + tilde])
    XCTAssertEqual(
      split("```\nx\n```\n$$\nh = 2\n$$"), ["text: ```\nx\n```", "math: h = 2"], "a closed fence")
  }

  func testIndentedCodeIsNoFormula() {
    let indented = "Before\n\n    $$\n    h = 2\n    $$"
    XCTAssertEqual(split(indented), ["text: " + indented])
  }

  func testALongerFenceClosesAndComesOffWhole() {
    // The producer's fence is longer than any run of dollars inside.
    XCTAssertEqual(split("$$$\na $$ b\n$$$"), ["math: a $$ b"])
    XCTAssertEqual(split("$$$ a $$ b $$$"), ["math: a $$ b"])
    XCTAssertEqual(split("$$\nh = 2\n$$"), ["math: h = 2"])
  }

  func testAnIndentedFenceMarkerNeitherOpensNorClosesAFence() {
    // Four columns of indentation make code: no fence opens there.
    XCTAssertEqual(
      split("    ```\n$$\nh = 2\n$$"), ["text:     ```", "math: h = 2"])
    // Nor does one close an open fence.
    let open = "```\n    ```\n$$\nh = 2\n$$\n```"
    XCTAssertEqual(split(open), ["text: " + open])
  }

  /// Maths inside a sentence is shown as written, its `_` and `*` not read
  /// as emphasis, and marked with its TeX; a price, a code span and code
  /// are not maths.
  func testInlineMathIsKeptAsWrittenAndMarked() throws {
    let markdown = "Fares rose \\$5 while $a_1*b_2*c$ held, not `$x$`.\n\n    $y$ in code"
    let segments = TranscriptMarkdown.segments(markdown, style: .standard)
    guard case .text(let text) = try XCTUnwrap(segments.first) else { return XCTFail("no text") }
    XCTAssertTrue(text.string.hasPrefix("Fares rose $5 while $a_1*b_2*c$ held, not $x$."), text.string)
    var marked: [String] = []
    text.enumerateAttribute(InlineMath.key, in: NSRange(location: 0, length: text.length)) { value, range, _ in
      guard let tex = value as? String else { return }
      marked.append(tex)
      XCTAssertEqual((text.string as NSString).substring(with: range), "$\(tex)$")
    }
    XCTAssertEqual(marked, ["a_1*b_2*c"])
    let italic = text.attributes(at: (text.string as NSString).range(of: "b_2").location, effectiveRange: nil)[.font]
    XCTAssertEqual(italic as? MarkdownFont, TranscriptMarkdown.Style.standard.body)
  }

  /// A segment's layout with its formulas drawn is kept for one look: the
  /// same segment in dark is another layout, and neither is its words alone.
  func testADrawnLayoutIsKeptForItsLook() {
    let words = SegmentKey(chunk: "Speed is $v$.", segment: 0, width: 320, textSize: "large")
    let light = InlineMath.drawnKey(words, look: "1 3.0")
    XCTAssertNotEqual(light, words)
    XCTAssertEqual(light, InlineMath.drawnKey(words, look: "1 3.0"))
    XCTAssertNotEqual(light, InlineMath.drawnKey(words, look: "2 3.0"))
  }
}
