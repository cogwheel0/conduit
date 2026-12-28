import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

/// What each item of the transcript says to VoiceOver. A list recycles its
/// items, so every chunk says its own prose; the lead of an answer also
/// names its model.
final class TranscriptWordsTests: XCTestCase {
  private let words = TranscriptWords(ConduitStrings(languageTag: "en"))

  private func item(_ id: String, _ row: String, _ content: TranscriptItem.Content) -> TranscriptItem {
    TranscriptItem(id: id, row: row, content: content)
  }

  func testEachChunkSaysItsOwnProseAndTheLeadNamesTheModel() {
    let items = [
      item("q1/p0", "q1", .question("When is high tide?")),
      item("q1/held", "q1", .held),
      item("a1/h", "a1", .header("Harbour host")),
      item("a1/p0", "a1", .block(.init(kind: .reasoning, body: "Moon"), open: false)),
      item("a1/p1/c0", "a1", .chunk("High tide is at **six**.\n\n", settled: true)),
      item("a1/p1/c1", "a1", .chunk("Low tide is at noon.", settled: true)),
      item("a1/bar", "a1", .bar(nil, sources: [], actions: BarActions())),
      item("a2/h", "a2", .header("Quay host")),
      item("a2/p0", "a2", .block(.init(kind: .toolCalls), open: false)),
      item("a3/p0", "a3", .thinking),
    ]
    let leads = TranscriptWords.leads(items)
    XCTAssertEqual(leads, ["q1/p0", "a1/p1/c0", "a2/h", "a3/p0"])
    func said(_ index: Int, header: String? = nil, held: Bool = false) -> String? {
      words.spoken(
        items[index], header: header, leads: leads.contains(items[index].id), held: held,
        style: .standard)
    }
    XCTAssertEqual(said(0, held: true), "You, When is high tide?, Waiting for the current reply to finish")
    XCTAssertNil(said(1), "the held caption is the question's")
    XCTAssertNil(said(2, header: "Harbour host"), "the first chunk names the model")
    XCTAssertNil(said(3), "a block row is a control of its own")
    XCTAssertEqual(said(4, header: "Harbour host"), "Harbour host, High tide is at six.")
    XCTAssertEqual(said(5, header: "Harbour host"), "Low tide is at noon.", "a later chunk says its own prose")
    XCTAssertEqual(said(4), "High tide is at six.", "no header shown: no name")
    XCTAssertEqual(said(7, header: "Quay host"), "Quay host", "no chunk: the header says the name")
    XCTAssertEqual(said(9, header: nil), "Thinking…")
    // An opened reasoning block's body is a chunk too: it says its prose.
    let body = item("a1/p0/b0", "a1", .chunk("First the moon.", settled: true))
    XCTAssertEqual(
      words.spoken(body, header: "Harbour host", leads: false, held: false, style: .standard),
      "First the moon.")
  }

  /// A diagram or display formula drawn as a picture is said by its own
  /// element: the message says its name in place of its source. One shown
  /// as its source is said as its source.
  func testADrawnDiagramOrFormulaIsNamedNotRead() {
    let chunk = item(
      "a1/p1/c0", "a1",
      .chunk("Ferry route:\n\n```mermaid\ngraph LR; Dock --> Isle\n```\n\n$$a^2 + b^2$$\n\nDone.", settled: true))
    let drawn = words.spoken(
      chunk, header: nil, leads: false, held: false, style: .standard, drawn: { $0 == 1 || $0 == 2 })
    XCTAssertEqual(drawn, "Ferry route:\n\nDiagram\n\nFormula\n\nDone.")
    let source = words.spoken(chunk, header: nil, leads: false, held: false, style: .standard)
    XCTAssertEqual(source, "Ferry route:\n\ngraph LR; Dock --> Isle\n\na^2 + b^2\n\nDone.")
  }

  /// A message with a drawn display formula says "Formula" where it is;
  /// the formula's own element, which follows, says its name and its
  /// source. A diagram's element says its labels, a label drawn twice in a
  /// row (a participant at its top and bottom) once.
  func testADrawnFormulaIsSaidByItsElement() {
    let chunk = item("a1/p1/c0", "a1", .chunk("Sides:\n\n$$a^2 + b^2 = c^2$$", settled: true))
    let message = words.spoken(chunk, header: nil, leads: false, held: false, style: .standard, drawn: { $0 == 1 })
    XCTAssertEqual(message, "Sides:\n\nFormula")
    XCTAssertEqual(TranscriptWords.elementLabel(name: "Formula", formula: "a^2 + b^2 = c^2"), "Formula, a^2 + b^2 = c^2")
    XCTAssertEqual(
      TranscriptWords.elementLabel(name: "Diagram", diagram: ["Ferry", "Harbour", "Request berth", "Request berth"]),
      "Diagram, Ferry, Harbour, Request berth, Request berth", "a message sent twice is said twice")
  }

  func testAQuestionOfFilesAloneIsHeardByItsFiles() {
    let words = TranscriptWords(ConduitStrings(languageTag: "en"))
    let files = [ChatFileDto(name: "shore.png", image: true), ChatFileDto(name: "tides.pdf")]
    let items = [
      TranscriptItem(id: "q1/files", row: "q1", content: .questionFiles(files)),
      TranscriptItem(id: "q2/files", row: "q2", content: .questionFiles(files)),
      TranscriptItem(id: "q2/p0", row: "q2", content: .question("Low tide?")),
    ]
    let leads = TranscriptWords.leads(items)
    XCTAssertEqual(leads, ["q1/files", "q2/p0"], "files lead only a question without words")
    XCTAssertEqual(
      words.spoken(items[0], header: nil, leads: true, held: false, style: .standard),
      "You", "said before the first file's name; each file stays a control")
    XCTAssertNil(
      words.spoken(items[1], header: nil, leads: false, held: false, style: .standard),
      "the question's own words say it")
  }

  func testAnAnswerSaysWhichFileItsModelRefusedAndTheLimit() {
    let strings = ConduitStrings(languageTag: "pl", preferredLanguages: [])
    func said(_ type: String, name: String? = nil, limit: Int? = nil) -> String {
      var block = MessageBlockDto(kind: .error, error: "Stored in English.")
      (block.type, block.errorName, block.errorLimit) = (type, name, limit)
      return TranscriptWords(strings).error(block)
    }
    XCTAssertEqual(said("tooManyImages", limit: 4), strings.fileRefusalTooManyImages(count: 4))
    XCTAssertEqual(
      said("fileTooLarge", name: "tides.pdf", limit: 8),
      strings.fileRefusalFileTooLarge(name: "tides.pdf", size: 8))
    XCTAssertEqual(said("aLaterReason"), "Stored in English.")
  }
}
