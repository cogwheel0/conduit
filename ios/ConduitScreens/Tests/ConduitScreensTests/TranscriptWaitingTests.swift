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
