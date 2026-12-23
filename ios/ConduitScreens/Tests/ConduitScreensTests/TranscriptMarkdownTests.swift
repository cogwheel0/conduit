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
      guard let tex = (value as? InlineMath.Span)?.tex else { return }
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

  /// The ranges marked as maths in `markdown`'s first text, as shown.
  private func marked(_ markdown: String) throws -> (text: NSAttributedString, spans: [String]) {
    let segments = TranscriptMarkdown.segments(markdown, style: .standard)
    guard case .text(let text) = try XCTUnwrap(segments.first) else { throw XCTSkip("no text") }
    var spans: [String] = []
    text.enumerateAttribute(InlineMath.key, in: NSRange(location: 0, length: text.length)) { value, range, _ in
      if value != nil { spans.append((text.string as NSString).substring(with: range)) }
    }
    return (text, spans)
  }

  /// A code span running onto a second line is code there too.
  func testACodeSpanAcrossALineHoldsNoMaths() throws {
    let (text, spans) = try marked("A `two\nline $x$` span")
    XCTAssertEqual(spans, [])
    XCTAssertTrue(text.string.contains("$x$"), text.string)
  }

  /// Two formulas side by side (`\\(x\\)\\(x\\)` normalised) are two spans.
  func testTwoSameFormulasSideBySideAreTwo() throws {
    let (_, spans) = try marked("Both $x$$x$ here")
    XCTAssertEqual(spans, ["$x$", "$x$"])
  }

  /// Dollars and private-use characters in a link's address are the
  /// address's: the link goes where it says, in an autolink and in an inline
  /// link alike, and the words and the formula around it keep theirs.
  func testALinksAddressStaysAsWritten() throws {
    for held in ["$x$", "\u{E000}0\u{E001}"] {
      let address = "https://example.invalid/\(held)/guide"
      for link in ["<\(address)>", "[the guide](\(address))"] {
        let (text, spans) = try marked("Mark \u{E000}0\u{E001}, see \(link) and $y$")
        XCTAssertEqual(spans, ["$y$"], link)
        XCTAssertTrue(text.string.hasPrefix("Mark \u{E000}0\u{E001}, see "), text.string)
        var links: [String] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
          if let url = value as? URL { links.append(url.absoluteString) } else if let link = value as? String { links.append(link) }
        }
        XCTAssertEqual(links.map { $0.removingPercentEncoding }, [address], link)
      }
    }
  }

  /// A private-use character written as an entity reaches the parsed text
  /// without having been in the markdown: it is text, never a formula's
  /// place, whichever characters mark those.
  func testPrivateUseCharactersFromEntitiesAreText() throws {
    for (written, shown) in [
      ("&#xE000;", "\u{E000}"),
      ("&#xE000;0&#xE001;", "\u{E000}0\u{E001}"),
      ("&#57344;0&#X0e001;", "\u{E000}0\u{E001}"),
      ("\u{E000} &#xE001;0&#xE002;", "\u{E000} \u{E001}0\u{E002}"),
    ] {
      let (text, spans) = try marked("Mark \(written) and $y$")
      XCTAssertEqual(spans, ["$y$"], written)
      XCTAssertEqual(text.string, "Mark \(shown) and $y$", written)
    }
  }

  /// The core's cases: what the producer writes, lifted back out exactly.
  func testInlineMathLiftsWhatTheProducerWrites() throws {
    let cases = try TranscriptRulesTests.fixture("inline_math")
    XCTAssertEqual(cases.count, 19)
    for testCase in cases {
      let name = testCase["name"] as! String
      let (tex, outside) = InlineMath.spans(testCase["markdown"] as! String)
      XCTAssertEqual(tex, testCase["spans"] as! [String], name)
      XCTAssertEqual(outside, testCase["outside"] as! String, name)
    }
  }

  /// A selection's copy holds each formula's source where its picture
  /// stands, not the picture's object character.
  func testACopiedSelectionHoldsTheFormulasSource() {
    let text = NSMutableAttributedString(string: "Speed \u{FFFC} and \u{FFFC}.")
    let first = (text.string as NSString).range(of: "\u{FFFC}")
    let second = (text.string as NSString).range(of: "\u{FFFC}", options: .backwards)
    text.addAttribute(InlineMath.key, value: InlineMath.Span(tex: "v = 1", index: 0), range: first)
    text.addAttribute(InlineMath.key, value: InlineMath.Span(tex: "v = 1", index: 1), range: second)
    XCTAssertEqual(InlineMath.sourceText(text), "Speed $v = 1$ and $v = 1$.")
  }
}
