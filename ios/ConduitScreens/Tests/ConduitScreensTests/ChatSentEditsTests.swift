import ConduitProtocol
import XCTest

@testable import ConduitScreens

@MainActor
final class ChatSentEditsTests: XCTestCase {
  private let host = FakeHost()
  private lazy var edits = SentEdits(host)

  /// Edits the message `id` to `words`, as far as Send.
  private func send(_ words: String, for id: String = "q1") {
    edits.sent(id, original: "Low tide?", words: words)
  }

  private func start(_ id: String = "q1", reading text: String = "Low tide?") -> String {
    edits.start(id, text: text)
  }

  func testEditStartsWithTheWordsOfAnEditThatWasNotTaken() {
    XCTAssertEqual(start(), "Low tide?")
    send("High tide?")
    XCTAssertEqual(start(), "High tide?")
    XCTAssertEqual(start(), "High tide?", "left again without Cancel")
    send("Spring tide?")
    XCTAssertEqual(start(), "Spring tide?", "sent again, and refused again")
  }

  func testATakenOrCancelledEditLeavesNothing() {
    send("High tide?")
    edits.ended("q1")
    XCTAssertEqual(start(), "Low tide?")
  }

  func testEachMessageKeepsItsOwn() {
    send("High tide?")
    send("Neap tide?", for: "q2")
    edits.ended("q2")
    XCTAssertEqual(start("q2"), "Low tide?")
    XCTAssertEqual(start(), "High tide?")
  }

  func testWordsForAMessageChangedSinceAreDropped() {
    send("High tide?")
    XCTAssertEqual(start(reading: "Ebb tide?"), "Ebb tide?")
    XCTAssertEqual(start(), "Low tide?", "dropped, not kept for later")
  }

  func testAnotherAccountFindsNoWords() {
    send("High tide?")
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
    XCTAssertEqual(start(), "Low tide?")
  }
}
