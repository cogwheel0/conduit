import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// The transcript while a message of the chat waits to be sent.
@MainActor
final class TranscriptWaitingTests: XCTestCase {
  private func shown(_ messages: [ChatMessageDto]) async -> TranscriptModel {
    let host = FakeHost()
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(Methods.ChatsGet.self, TranscriptModelTests.chat("chat-tide", messages))
    let model = TranscriptModel(client: host) { _ in }
    await model.start()
    for _ in 0..<50 { await Task.yield() }
    return model
  }

  /// The core's cases (`answer_owed.json`), on the page's copy of the chat.
  func testTheSharedCasesOfAnAnswerStillToCome() throws {
    struct Column: Decodable { var id: String, streaming: Bool? }
    struct Answer: Decodable { var id: String, streaming: Bool?, waits: Bool?, columns: [Column]? }
    struct Case: Decodable { var name: String, answers: [Answer], ended: [String]?, owed: Bool }
    struct File: Decodable { var cases: [Case] }
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent().appendingPathComponent("answer_owed.json")
    let cases = try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).cases
    XCTAssertGreaterThanOrEqual(cases.count, 10)
    for one in cases {
      let stored = one.answers.flatMap { answer in
        var message = TranscriptModelTests.answer(answer.id, "", streaming: answer.streaming ?? false)
        message.queued = answer.waits == true ? QueuedCompletionDto() : nil
        message.versions = (answer.columns ?? []).map {
          ChatMessageVersionDto(id: $0.id, content: "", timestampMs: 0, streaming: $0.streaming ?? false)
        }
        return [TranscriptModelTests.question("q-\(answer.id)", "Low?"), message]
      }
      let live = Dictionary(uniqueKeysWithValues: (one.ended ?? []).map { ($0, TranscriptModel.Live(ended: true)) })
      XCTAssertEqual(TranscriptModel.owed(stored, live: live), one.owed, one.name)
    }
  }

  func testAnAnswerWaitingBehindOneBeingWrittenDoesNotHideIt() async {
    var waiting = TranscriptModelTests.answer("a2", "")
    waiting.queued = QueuedCompletionDto(failed: false, offline: false)
    let first = TranscriptModelTests.question("q1", "Low?")
    let second = TranscriptModelTests.question("q2", "High?")
    let written = await shown([first, TranscriptModelTests.answer("a1", "No", streaming: true), second, waiting])
    XCTAssertTrue(written.answering)
    // The newest cancelled, its question stays.
    let alone = await shown([first, TranscriptModelTests.answer("a1", "No", streaming: true), second])
    XCTAssertTrue(alone.answering)

    let ended = await shown([first, TranscriptModelTests.answer("a1", "Noon"), second, waiting])
    XCTAssertFalse(ended.answering)
    XCTAssertEqual(ended.rows[1].regenerate, .offered(enabled: false, retry: false))
  }
}
