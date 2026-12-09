import ConduitStrings
import XCTest

@testable import ConduitScreens

/// What a message's spoken words are kept by: everything they are made of.
final class TranscriptWordsTests: XCTestCase {
  func testTheSpokenWordsAreKeptByEverythingTheyRead() {
    var question = TranscriptRow(
      id: "q1", kind: .question, parts: [.plain("Low?")], header: nil, ownsBar: false, live: false)
    question.text = "Low?"
    var held = question
    held.held = true
    XCTAssertNotEqual(
      TranscriptWords.spokenKey(question, language: "en"), TranscriptWords.spokenKey(held, language: "en"))
    XCTAssertNotEqual(
      TranscriptWords.spokenKey(question, language: "en"), TranscriptWords.spokenKey(question, language: "de"))

    var answer = TranscriptRow(
      id: "a1", kind: .answer, parts: [.thinking], header: nil, ownsBar: true, live: true)
    var named = answer
    named.header = "Harbour host"
    XCTAssertNotEqual(
      TranscriptWords.spokenKey(answer, language: "en"), TranscriptWords.spokenKey(named, language: "en"))
    answer.parts = []
    XCTAssertNotEqual(
      TranscriptWords.spokenKey(answer, language: "en"),
      TranscriptWords.spokenKey(named, language: "en").withHeader(nil))
  }
}

extension TranscriptWords.SpokenKey {
  fileprivate func withHeader(_ header: String?) -> Self {
    var key = self
    key.header = header
    return key
  }
}
