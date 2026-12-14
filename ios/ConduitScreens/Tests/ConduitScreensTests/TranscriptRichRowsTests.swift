import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// The rows the page draws itself that used to open the standard page: an
/// Open WebUI compaction (in an answer, and where a chat was compacted) and
/// a Hermes reply's changed files. The host is a fake; every chat is
/// invented.
@MainActor
final class TranscriptRichRowsTests: XCTestCase {
  private let host = FakeHost()

  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private func shown(_ messages: [ChatMessageDto]) async -> TranscriptModel {
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "c1"))
    host.answer(Methods.ChatsGet.self, TranscriptModelTests.chat("c1", messages))
    let model = TranscriptModel(client: host) { _ in }
    await model.start()
    await settle()
    return model
  }

  private let done = MessageBlockDto(kind: .compaction, summary: "The tide tables so far: high at noon.")
  private let changed = MessageBlockDto(
    kind: .changedFiles,
    changedFiles: [ChangedFileDto(path: "/home/dev/app/src/tide.py", added: 2, removed: 1)])

  func testCompactionAndChangedFilesAreDrawnNotSteppedAsideFrom() {
    let running = MessageBlockDto(kind: .compaction, pending: true)
    XCTAssertEqual(
      TranscriptModel.parts([running, MessageBlockDto(kind: .text, markdown: "Noon."), changed]),
      [.block(running), .markdown("Noon."), .block(changed)])
    XCTAssertEqual(
      TranscriptModel.parts([MessageBlockDto(kind: .changedFiles, changedFiles: [])]), [],
      "no file changed: no block")
  }

  /// Where the chat was compacted, the message (a question or an answer)
  /// says so above its own content.
  func testAContextSummaryIsItsMessagesLine() async {
    var question = TranscriptModelTests.question("q1", "And the next one?")
    question.contextSummary = "We looked at the tide tables."
    var answer = TranscriptModelTests.answer("a1", "Noon.")
    answer.contextSummary = "Earlier: two tides a day."
    let model = await shown([question, answer, TranscriptModelTests.answer("a2", "Midnight.")])
    XCTAssertEqual(
      model.rows.map(\.contextSummary), ["We looked at the tide tables.", "Earlier: two tides a day.", nil])
    let items = TranscriptItems.items(model.rows, open: ["a1/cs"])
    let summary = MessageBlockDto(kind: .compaction, summary: "Earlier: two tides a day.")
    XCTAssertEqual(
      items.filter { $0.row == "a1" }.map(\.id), ["a1/h", "a1/cs", "a1/cs/x", "a1/p0/c0"],
      "above the answer, after its name, open to its summary")
    XCTAssertEqual(items.first { $0.id == "a1/cs" }?.content, .block(summary, open: true))
    XCTAssertEqual(items.first { $0.id == "a1/cs/x" }?.content, .blockBody(summary))
    XCTAssertEqual(items.filter { $0.row == "q1" }.map(\.id), ["q1/cs", "q1/p0"])
  }

  /// A compaction opens to its summary only once it is done with one; it is
  /// drawn with a summary's own view, and the changed files with theirs.
  func testOnlyADoneCompactionWithASummaryOpens() {
    let running = MessageBlockDto(kind: .compaction, pending: true)
    let failed = MessageBlockDto(kind: .compaction, isError: true)
    let empty = MessageBlockDto(kind: .compaction, summary: " ")
    XCTAssertEqual([done, running, failed, empty].map(TranscriptItems.opens), [true, false, false, false])
    XCTAssertFalse(TranscriptItems.opens(changed), "a file opens its sheet, not the row")
    let row = TranscriptRow(
      id: "a1", kind: .answer, parts: [.block(done), .block(changed)], header: nil, ownsBar: false, live: false)
    let items = TranscriptItems.items([row], open: ["a1/p0", "a1/p1"])
    XCTAssertEqual(items.map(\.id), ["a1/p0", "a1/p0/x", "a1/p1"])
    let kinds = items.map(\.content.reuseKind)
    XCTAssertEqual(Set(kinds).count, 3, "a line, a summary and a files block: each its own cell")
    XCTAssertNotEqual(kinds[1], TranscriptItem.Content.blockBody(MessageBlockDto(kind: .toolCalls)).reuseKind)
    XCTAssertTrue(kinds.allSatisfy(TranscriptItem.Content.reuseKinds.contains))
  }
}
