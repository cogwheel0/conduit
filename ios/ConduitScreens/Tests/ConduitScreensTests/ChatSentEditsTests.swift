import XCTest

@testable import ConduitScreens

final class ChatSentEditsTests: XCTestCase {
  private var edits = SentEdits()

  private func send(_ words: String, in chat: String, question: String = "q1") -> Int {
    edits.sent(question, original: "Low tide?", words: words, in: chat)
  }

  /// The words that open in `chat` while it shows `shown`.
  private func opens(
    _ chat: String, showing shown: [String: String] = ["q1": "Low tide?"], olderRemain: Bool = false
  ) -> String? {
    edits.toOpen(in: chat, olderRemain: olderRemain) { shown[$0] }?.words
  }

  func testAnEditRefusedWhileAnotherChatIsOpenOpensInItsOwn() {
    let first = send("High tide?", in: "gull")
    XCTAssertNil(opens("gull"), "still on its way")
    edits.refused(first)
    XCTAssertNil(opens("tern"), "another chat, a fork with the same question too")
    XCTAssertEqual(opens("gull"), "High tide?")
    XCTAssertEqual(opens("gull"), "High tide?", "kept until it is taken or cancelled")
  }

  func testAnEditRefusedInItsChatIsKeptUntilItIsTakenOrCancelled() {
    edits.refused(send("High tide?", in: "gull"))
    let again = send("Spring tide?", in: "gull")
    XCTAssertNil(opens("gull"), "sent again")
    edits.refused(again)
    XCTAssertEqual(opens("gull"), "Spring tide?")
    edits.gaveUp("q2", in: "gull")
    XCTAssertEqual(opens("gull"), "Spring tide?", "another message's Cancel")
    edits.gaveUp("q1", in: "gull")
    XCTAssertNil(opens("gull"))
  }

  func testAnEditTakenWhileAnotherChatIsOpenLeavesNothing() {
    edits.taken(send("High tide?", in: "gull"))
    XCTAssertNil(opens("gull"))
    // Leaving the chat refused it, and the app sent it all the same.
    edits.refused(send("High tide?", in: "gull"))
    XCTAssertNil(opens("gull", showing: ["q2": "High tide?"]))
    XCTAssertNil(opens("gull"), "not when a pager shows the old question again")
  }

  func testAnEditSentInAnotherChatMeanwhileLeavesTheFirst() {
    let first = send("High tide?", in: "gull")
    let second = send("Neap tide?", in: "tern")
    edits.refused(first)
    XCTAssertNil(opens("tern"))
    edits.taken(second)
    XCTAssertEqual(opens("gull"), "High tide?")
  }

  func testAKeptEditWaitsForItsQuestionAmongOlderMessages() {
    edits.refused(send("High tide?", in: "gull"))
    XCTAssertNil(opens("gull", showing: [:], olderRemain: true))
    XCTAssertNil(opens("gull", showing: ["q1": "Ebb tide?"]), "changed meanwhile")
    XCTAssertEqual(opens("gull"), "High tide?")
  }
}
