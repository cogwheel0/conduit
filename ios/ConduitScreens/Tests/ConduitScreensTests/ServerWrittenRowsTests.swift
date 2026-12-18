import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

/// A message Open WebUI's server wrote into a chat (a sub-agent's report, a
/// timer that fired, a message another chat sent) draws as the web client's
/// quiet line, never the user's bubble, and offers no action. Every chat is
/// invented.
@MainActor
final class ServerWrittenRowsTests: XCTestCase {
  private var host: FakeHost!
  private let words = TranscriptWords(ConduitStrings(languageTag: "en"))

  override func setUp() async throws {
    host = FakeHost()
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
  }

  private func started(_ messages: [ChatMessageDto]) async -> TranscriptModel {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-garden"))
    host.answer(
      Methods.ChatsGet.self,
      ChatResult(
        chat: ChatDetail(
          summary: ChatSummary(id: "chat-garden", title: "Garden", updatedAtMs: 0), messages: messages)))
    let model = TranscriptModel(client: host, retryDelay: .milliseconds(500)) { _ in }
    await withCheckedContinuation { (read: CheckedContinuation<Void, Never>) in
      var waiting: CheckedContinuation<Void, Never>? = read
      model.onMilestone = { milestone in
        guard case .fetched = milestone else { return }
        waiting?.resume()
        waiting = nil
      }
      Task { await model.start() }
    }
    model.onMilestone = nil
    return model
  }

  private func written(_ id: String, _ row: ServerWrittenRowDto) -> ChatMessageDto {
    ChatMessageDto(id: id, role: "user", content: "raw text", timestampMs: 0, serverRows: [row])
  }

  func testAReplyTheServersReportAndItsReplyAreOneAnswerWithOneBar() async {
    func answer(_ id: String, _ text: String) -> ChatMessageDto {
      ChatMessageDto(
        id: id, role: "assistant", content: text, timestampMs: 0, model: "tide-model",
        blocks: [MessageBlockDto(kind: .text, markdown: text)])
    }
    let model = await started([
      ChatMessageDto(id: "q1", role: "user", content: "Tide pool facts?", timestampMs: 0),
      answer("a1", "I'll hand that off."),
      written(
        "s1",
        ServerWrittenRowDto(
          kind: .subagent, outcome: .finished, title: "Tide pool facts", duration: "12.3s", body: "Three facts.")),
      answer("a2", "Anemones close at low tide."),
    ])
    XCTAssertEqual(model.rows.map(\.ownsBar), [false, false, false, true])
    XCTAssertEqual(model.rows[3].group, ["a1", "a2"])
  }

  func testAnOpenedTimerShowsItsPromptAsWrittenAndAReportItsMarkdownAndLinks() async {
    let model = await started([
      written(
        "s1",
        ServerWrittenRowDto(
          kind: .subagent, outcome: .finished, title: "Tide pool facts", duration: "12.3s",
          body: "See [the report](https://example.test/tide-report).")),
      written("t1", ServerWrittenRowDto(kind: .timer, body: "**Water** the [ferns](https://example.test)")),
    ])
    let open: Set<String> = ["s1/p0", "t1/p0"]
    let items = TranscriptItems.items(model.rows, open: open)
    // The report opens to markdown chunks; the timer to its prompt, as written.
    XCTAssertTrue(items.contains { $0.row == "s1" && { if case .chunk = $0.content { true } else { false } }($0) })
    XCTAssertFalse(items.contains { $0.row == "t1" && { if case .chunk = $0.content { true } else { false } }($0) })
    XCTAssertTrue(items.contains { $0.row == "t1" && { if case .blockBody = $0.content { true } else { false } }($0) })

    // An opened report's markdown is where VoiceOver finds its links; a closed
    // one's, and a timer's prompt, offer none.
    XCTAssertEqual(
      ServerWrittenRows.openedMarkdown(model.rows[0]) { open.contains($0) },
      ["See [the report](https://example.test/tide-report)."])
    XCTAssertEqual(ServerWrittenRows.openedMarkdown(model.rows[0]) { _ in false }, [])
    XCTAssertEqual(ServerWrittenRows.openedMarkdown(model.rows[1]) { open.contains($0) }, [])
  }

  func testAMessageTheServerWroteWhoseBodyIsNotReadAsRowsIsPlainTextNoTurnAndInItsAnswer() async {
    // A report whose delegation names no chat is not read as rows; the mark
    // still says the server wrote it.
    let report = "[ASYNC SUBAGENT COMPLETE - deleg_9]\nTide pool facts"
    func answer(_ id: String, _ text: String) -> ChatMessageDto {
      ChatMessageDto(
        id: id, role: "assistant", content: text, timestampMs: 0, model: "tide-model",
        blocks: [MessageBlockDto(kind: .text, markdown: text)])
    }
    let model = await started([
      TranscriptModelTests.question("q1", "Tide pool facts?"),
      answer("a1", "I'll hand that off."),
      ChatMessageDto(
        id: "x1", role: "user", content: report, timestampMs: 0, questionActions: ["edit", "copy", "delete"],
        serverWritten: .subagent),
      answer("a2", "Anemones close at low tide."),
    ])
    XCTAssertEqual(model.rows[2].parts, [.plain(report)])
    XCTAssertEqual(model.rows[2].menu, [])
    XCTAssertEqual(model.rows.map(\.ownsBar), [false, false, false, true])
    XCTAssertEqual(model.rows[3].group, ["a1", "a2"])
  }

  func testAnOpenedReportOffersThreadToItsSubAgentsChat() async {
    let model = await started([
      written(
        "s1",
        ServerWrittenRowDto(
          kind: .subagent, outcome: .finished, title: "Tide pool facts", duration: "12.3s",
          body: "Three facts.", chatId: "chat-sub-1")),
      written("t1", ServerWrittenRowDto(kind: .timer, body: "Water the ferns")),
      // No result text: it still opens, to its Thread.
      written(
        "s2",
        ServerWrittenRowDto(kind: .subagent, outcome: .stopped, title: "Rock pools", chatId: "chat-sub-2")),
    ])
    let threads = { (open: Set<String>) in
      TranscriptItems.items(model.rows, open: open).compactMap { item -> String? in
        if case .thread(let chat) = item.content { chat } else { nil }
      }
    }
    XCTAssertEqual(threads([]), [], "closed: no Thread")
    XCTAssertEqual(threads(["s1/p0", "t1/p0"]), ["chat-sub-1"], "only a report that names its chat")
    XCTAssertEqual(threads(["s2/p0"]), ["chat-sub-2"], "a report with no result text")
  }

  func testEachKindIsALineAndNotTheUsersBubbleWithNoMenu() async {
    let model = await started([
      TranscriptModelTests.question("q1", "Water the ferns?"),
      written(
        "s1",
        ServerWrittenRowDto(
          kind: .subagent, outcome: .finished, title: "Tide pool facts", duration: "12.3s",
          body: "Anemones close when the water leaves.")),
      written("t1", ServerWrittenRowDto(kind: .timer, body: "Water the ferns")),
      written("m1", ServerWrittenRowDto(kind: .message, title: "Garden log", body: "The build is green.")),
    ])
    // The person's own question is their bubble, with its menu.
    XCTAssertEqual(model.rows[0].parts, [.plain("Water the ferns?")])
    XCTAssertEqual(model.rows[0].menu, [.edit, .copy, .delete])

    var lines: [String] = []
    for row in model.rows.dropFirst() {
      XCTAssertEqual(row.menu, [], row.id)
      for part in row.parts {
        guard case .block(let block) = part else {
          XCTFail("\(row.id): \(part) draws as the user's bubble")
          continue
        }
        lines.append(words.title(block))
      }
    }
    XCTAssertEqual(
      lines,
      [
        "Sub-agent finished · Tide pool facts · 12.3s",
        "Timer · Water the ferns",
        "Garden log · The build is green.",
      ])
  }

  func testACommandIsItsLineAndOpensToItsOutputAsWrittenOrNoOutput() async {
    let model = await started([
      written(
        "p1",
        ServerWrittenRowDto(
          kind: .process, outcome: .failed, title: "cd survey\nmake report",
          body: "**not bold** [not a link](https://example.test/x)", exitCode: 2)),
      written("p2", ServerWrittenRowDto(kind: .process, outcome: .finished, title: "make survey-report")),
      written("p3", ServerWrittenRowDto(kind: .process, outcome: .lost, title: "tail -f log", body: "Step 1 of 3")),
    ])
    XCTAssertEqual(model.rows.map(\.menu), [[], [], []])
    let blocks = model.rows.flatMap(\.parts).compactMap { part -> MessageBlockDto? in
      if case .block(let block) = part { block } else { nil }
    }
    XCTAssertEqual(
      blocks.map(words.title),
      [
        "Command failed · cd survey make report · 2",
        "Command finished · make survey-report",
        "Command lost · tail -f log",
      ])

    // Each opens, the one with no output too, to its output as written: no
    // markdown, and no links for VoiceOver.
    XCTAssertTrue(blocks.allSatisfy(TranscriptItems.opens))
    let open: Set<String> = ["p1/p0", "p2/p0", "p3/p0"]
    let items = TranscriptItems.items(model.rows, open: open)
    XCTAssertFalse(items.contains { if case .chunk = $0.content { true } else { false } })
    XCTAssertEqual(
      items.filter { if case .blockBody = $0.content { true } else { false } }.map(\.row), ["p1", "p2", "p3"])
    XCTAssertEqual(ServerWrittenRows.openedMarkdown(model.rows[0]) { open.contains($0) }, [])
    XCTAssertEqual(words.processOutput(blocks[0]), "**not bold** [not a link](https://example.test/x)")
    XCTAssertEqual(words.processOutput(blocks[1]), "No output")
  }
}
